// Threads pulling one FIFO, not an actor on a custom executor: a job is a whole synchronous transaction, so an actor
// adds only a second queue, and a pool with no checkout step leaks no connection when its caller is cancelled.
import Dispatch
import Foundation
import Synchronization

/// One value given from the thread that made it to the one that takes it, which alone has it then: the first `take`
/// gives it, a later one nil.
final class Handover<Value>: Sendable {
  private let held: Mutex<Value?>

  init(_ value: sending Value) { held = Mutex(value) }

  /// What `look` says of the value while it is still held; nil once it was taken.
  func look<Seen: Sendable>(_ look: @Sendable (Value) -> Seen) -> Seen? {
    held.withLock { value in value.map { look($0) } }
  }

  func take() -> sending Value? {
    held.withLock { value in
      let taken = value
      value = nil
      return taken
    }
  }
}

final class Lane: Sendable {
  private struct State {
    /// The calls that wait for a thread. No number bounds them and none is refused for their count: each has a caller that
    /// waits for it, so there are as many as the program has calls under way. One whose caller was cancelled, or whose limit
    /// passed, stays until its turn as an empty `Job`: its body went as its caller was told.
    var jobs = FirstInFirstOut<@Sendable (Connection) -> Void>()
    var takesCalls = true
    var isClosed = false
    var isAbandoned = false
    var openConnections: Int
    var awaitingClose: [CheckedContinuation<Void, Never>] = []
  }

  private let queue: Mutex<State>
  private let ready = DispatchSemaphore(value: 0)
  /// Signalled once for each thread, by `begin()` or by `abandon()`.
  private let decided = DispatchSemaphore(value: 0)
  let threadCount: Int

  /// Its threads run once it returns, and touch no connection before `begin()`: until then the connections are the caller's,
  /// who then calls either that or `abandon()`. Where it throws, no thread of it stays.
  init(_ connections: [Handover<Connection>], name: String) throws(ThreadRefused) {
    threadCount = connections.count
    queue = Mutex(State(openConnections: connections.count))
    for (i, connection) in connections.enumerated() {
      do throws(ThreadRefused) {
        // SQLite recurses on deep expressions and triggers: a main thread's stack, not a secondary one's 512 KiB
        try SystemThread.start(named: "\(name) \(i)", stackSize: 8 << 20) { [self] in
          decided.wait()
          guard !queue.withLock({ $0.isAbandoned }) else { return }
          guard let connection = connection.take() else {
            fatalError(
              "a fault of OneSQLite: thread \(i) of its \(name)s found its connection taken already, wanted it for itself alone; look at who else calls take() on the Handover given to Lane.init"
            )
          }
          serve(connection)
        }
      } catch {
        abandon()
        throw error
      }
    }
  }

  func begin() { for _ in 0..<threadCount { decided.signal() } }

  /// In place of `begin()`: its threads end, and the connections stay the caller's.
  func abandon() {
    queue.withLock { $0.isAbandoned = true }
    for _ in 0..<threadCount { decided.signal() }
  }

  func stopTakingCalls() {
    queue.withLock { $0.takesCalls = false }
  }

  func close() {
    let isFirstClose = queue.withLock { state in
      defer {
        state.takesCalls = false
        state.isClosed = true
      }
      return !state.isClosed
    }
    if isFirstClose { for _ in 0..<threadCount { ready.signal() } }
  }

  func closeAndWait() async {
    close()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let alreadyClosed = queue.withLock { state in
        if state.openConnections == 0 { return true }
        state.awaitingClose.append(continuation)
        return false
      }
      if alreadyClosed { continuation.resume() }
    }
  }

  /// What the package does on the connection around a call's body, which waits outside meanwhile: so a caller that is
  /// cancelled, or whose limit passes, while `begin` waits for another program's lock goes on at once, and its body never runs.
  struct Frame: Sendable {
    let begin: @Sendable (Connection) throws -> Void
    /// Run where `begin` or the body threw, and where the caller went before its body could start.
    let undo: @Sendable (Connection) -> Void
    /// Run last, whatever happened, and before a caller that is still there goes on.
    let end: @Sendable (Connection) -> Void

    /// For work that is one call of SQLite's, or none, and so begins as its thread takes it.
    static let none = Frame(begin: { _ in }, undo: { _ in }, end: { _ in })
  }

  func perform<T: Sendable>(
    within limit: ReadLimit? = nil, in frame: Frame = .none,
    _ work: @Sendable (Connection) throws -> T
  ) async throws -> T {
    // the job holds `work` only until it runs or is refused, both before the caller resumes: it never escapes
    try await withoutActuallyEscaping(work) { work in
      let job = Job(work)
      let timer = limit.map { limit in
        Task {
          try await limit.waitUntilPassed()
          job.refuse(limit.neverStartedError)
          try await limit.interruptUntilCancelled()
        }
      }
      defer { timer?.cancel() }
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          guard job.arm(continuation) else { return }
          if !enqueue({ job.run(on: $0, in: frame) }) { job.refuse(SQLiteError.closed) }
        }
      } onCancel: {
        job.refuse(CancellationError())
      }
    }
  }

  private func enqueue(_ job: @escaping @Sendable (Connection) -> Void) -> Bool {
    let taken = queue.withLock { state in
      guard state.takesCalls else { return false }
      state.jobs.append(job)
      return true
    }
    if taken { ready.signal() }
    return taken
  }

  private enum Next {
    case job(@Sendable (Connection) -> Void)
    case nothing
    case closed
  }

  private func serve(_ connection: Connection) {
    while true {
      ready.wait()
      let next: Next = queue.withLock {
        if let job = $0.jobs.takeFirst() { return .job(job) }
        return $0.isClosed ? .closed : .nothing
      }
      switch next {
      case .job(let run): run(connection)
      case .nothing: continue
      case .closed:
        connection.close()
        let waiting = queue.withLock { state in
          state.openConnections -= 1
          guard state.openConnections == 0 else { return [CheckedContinuation<Void, Never>]() }
          defer { state.awaitingClose = [] }
          return state.awaitingClose
        }
        for continuation in waiting { continuation.resume() }
        return
      }
    }
  }
}

/// The work is dropped before the caller resumes, as `perform`'s `withoutActuallyEscaping` requires.
private final class Job<T: Sendable>: Sendable {
  typealias Work = @Sendable (Connection) throws -> T

  private enum State {
    case made(Work)
    case queued(Work, CheckedContinuation<T, any Error>)
    case refusedEarly(any Error)
    case running
    case finished
  }

  private let state: Mutex<State>

  init(_ work: @escaping Work) { state = Mutex(.made(work)) }

  /// False when the job was refused before: the caller has then been resumed with that error.
  func arm(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
    let refusal: (any Error)? = state.withLock { state in
      switch state {
      case .made(let work):
        state = .queued(work, continuation)
        return nil
      case .refusedEarly(let error):
        state = .finished
        return error
      case .queued, .running, .finished:
        fatalError(
          "a fault of OneSQLite: a call of the database was queued a second time (its Job is \(state)), wanted once; look at Lane.perform, which alone calls arm"
        )
      }
    }
    if let refusal { continuation.resume(throwing: refusal) }
    return refusal == nil
  }

  func refuse(_ error: any Error) {
    let waiting: CheckedContinuation<T, any Error>? = state.withLock { state in
      switch state {
      case .made:
        state = .refusedEarly(error)
        return nil
      case .queued(_, let continuation):
        state = .finished
        return continuation
      case .refusedEarly, .running, .finished: return nil
      }
    }
    waiting?.resume(throwing: error)
  }

  /// The job stays `queued` while the frame begins, and is taken only then: until its body runs it can be refused.
  func run(on connection: Connection, in frame: Lane.Frame) {
    guard isQueued else { return }
    do { try frame.begin(connection) } catch {
      frame.undo(connection)
      frame.end(connection)
      return refuse(error)
    }
    var work: Work?
    let continuation: CheckedContinuation<T, any Error>? = state.withLock { state in
      guard case .queued(let queuedWork, let continuation) = state else { return nil }
      work = queuedWork
      state = .running
      return continuation
    }
    guard let continuation else {
      frame.undo(connection)
      frame.end(connection)
      return
    }
    let result = Result<T, any Error> {
      guard let work else {
        fatalError(
          "a fault of OneSQLite: a queued call of the database had no body to run; look at Job.run, which takes the body with the continuation"
        )
      }
      return try work(connection)
    }
    if case .failure = result { frame.undo(connection) }
    frame.end(connection)
    work = nil
    state.withLock { $0 = .finished }
    continuation.resume(with: result)
  }

  /// False where it was refused while it waited its turn: nothing is begun for it.
  private var isQueued: Bool {
    state.withLock { state in
      if case .queued = state { return true }
      return false
    }
  }
}

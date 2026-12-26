// Threads pulling from one place, not an actor on a custom executor: a job is a whole synchronous transaction, so an actor
// adds only a second queue, and a pool with no checkout step leaks no connection when its caller is cancelled.
import Dispatch
import Foundation
import Synchronization

final class Lane: Sendable {
  private struct State {
    /// The calls that wait for a thread, but for those in `jobsBeforeOrdinary`, in the order called. No number bounds the two and
    /// none is refused for their count: each has a caller that waits for it, so there are as many as the program has calls under
    /// way. One whose caller was cancelled, or whose limit passed, stays until its turn as an empty `Job`: its body went as its
    /// caller was told. So the empty ones alone can outnumber the callers, as where `jobsBeforeOrdinary` is never empty for long.
    var ordinaryJobs = FirstInFirstOut<@Sendable (Connection) -> Void>()
    /// The writes called with `SQLiteWriteTurn.beforeOrdinaryWritesThatWait`, in the order called: none of `ordinaryJobs` is
    /// taken while one waits here, however long that is.
    var jobsBeforeOrdinary = FirstInFirstOut<@Sendable (Connection) -> Void>()
    /// The closes under way that wait here for the calls made before them: no call is taken meanwhile.
    var closesUnderWay = 0
    var isClosed = false
    var takesCalls: Bool { closesUnderWay == 0 && !isClosed }
    var callsUnderWay = 0
    var hasNoCall: Bool {
      callsUnderWay == 0 && ordinaryJobs.isEmpty && jobsBeforeOrdinary.isEmpty
    }
    var awaitingTheEndOfTheCalls: [CheckedContinuation<Void, Never>] = []
    var openConnections: Int
    /// Those that no thread has taken yet: each thread takes one as it first wakes.
    var withoutAThread: [Connection]
    var awaitingClose: [CheckedContinuation<Void, Never>] = []
  }

  // one-owner: outside-the-process: a connection of SQLite's takes one user at a time, its thread, which stands outside Swift's tasks and can await nothing: the calls and the connections that wait for a thread wait here
  private let queue: Mutex<State>
  // one-owner: outside-the-process: a connection of SQLite's takes one user at a time, its thread, which stands outside Swift's tasks and can await nothing: it sleeps here until a call comes, or the end
  private let ready = DispatchSemaphore(value: 0)
  let threadCount: Int

  /// The connections are its own from here on. Nothing touches one before a thread has it, and `takeBack()` gives them back
  /// until the first call.
  init(_ connections: sending [Connection]) {
    threadCount = connections.count
    queue = Mutex(State(openConnections: connections.count, withoutAThread: connections))
  }

  /// A thread for each connection. Where it throws, some may run, which `takeBack()` ends.
  func start(named name: String) throws(ThreadRefused) {
    for i in 0..<threadCount {
      // SQLite recurses on deep expressions and triggers: a main thread's stack, not a secondary one's 512 KiB
      try SystemThread.start(named: "\(name) \(i)", stackSize: 8 << 20) { [self] in
        ready.wait()
        // none where the open went no further, and took them back
        guard let connection = takeConnection() else { return }
        serve(connection)
      }
    }
  }

  /// The compiler takes a connection that stays in the state for one that was given away too, so it is taken out in the very
  /// call that gives it.
  private func takeConnection() -> sending Connection? {
    queue.withLock { $0.withoutAThread.popLast() }
  }

  /// For an open that goes no further, before any call: all connections, and its threads end.
  func takeBack() -> sending [Connection] {
    let connections = queue.withLock { state in
      let all = state.withoutAThread
      state.withoutAThread = []
      return all
    }
    guard connections.count == threadCount else {
      fatalError(
        "a fault of OneSQLite: an open that goes no further found \(connections.count) of the \(threadCount) connections of a lane without a thread, wanted all; look at SQLiteDatabase.init, which gives a lane no call before all its threads were started"
      )
    }
    for _ in 0..<threadCount { ready.signal() }
    return connections
  }

  /// Once for each close that begins, which either closes the lane or calls `takeCallsAgain()`.
  func stopTakingCalls() {
    queue.withLock { $0.closesUnderWay += 1 }
  }

  func takeCallsAgain() {
    queue.withLock { $0.closesUnderWay -= 1 }
  }

  /// Returns once every call taken has ended, which none is after it that `stopTakingCalls()` came before.
  func callsHaveEnded() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let haveEnded = queue.withLock { state in
        if state.hasNoCall { return true }
        state.awaitingTheEndOfTheCalls.append(continuation)
        return false
      }
      if haveEnded { continuation.resume() }
    }
  }

  /// What `work` gives on a connection's thread, once every call taken before has had its turn. No cancellation reaches it, and it runs
  /// also where the lane takes no calls. Nil where the lane is closed.
  func afterTheCalls<T: Sendable>(_ work: @escaping @Sendable (Connection) -> T) async -> T? {
    await withCheckedContinuation { continuation in
      let isTaken = queue.withLock { state in
        guard !state.isClosed else { return false }
        state.ordinaryJobs.append { continuation.resume(returning: work($0)) }
        return true
      }
      if isTaken { ready.signal() } else { continuation.resume(returning: nil) }
    }
  }

  func close() {
    let isFirstClose = queue.withLock { state in
      defer { state.isClosed = true }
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
    /// Run where the body returned. No limit of a read stops it: a statement that ends the transaction and is stopped halfway
    /// would leave it open.
    let commit: @Sendable (Connection) throws -> Void
    /// Run where `begin`, the body or `commit` threw, and where the caller went before its body could start.
    let undo: @Sendable (Connection) -> Void
    /// Run last, whatever happened, and before a caller that is still there goes on.
    let end: @Sendable (Connection) -> Void

    /// For work that is one call of SQLite's, or none, and so begins as its thread takes it.
    static let none = Frame(
      begin: { _ in }, commit: { _ in }, undo: { _ in }, end: { _ in })
  }

  func perform<T: Sendable>(
    turn: SQLiteWriteTurn = .ordinary, within limit: ReadLimit? = nil, in frame: Frame = .none,
    _ work: @Sendable (Connection) throws -> T
  ) async throws -> T {
    // here, in the caller's task: a connection's thread stands outside it. Nil in every program
    let listener = LockWaitListener.ofThisTask
    listener?.aCallIsMade()
    // the job holds `work` only until it runs or is refused, both before the caller resumes: it never escapes
    return try await withoutActuallyEscaping(work) { work in
      let job = Job(work)
      let timer = limit.map { limit in
        Task {
          try await limit.waitUntilPassed()
          job.refuse(limit.neverStartedError)
          // again and again: SQLite forgets an interrupt that came just before a statement started
          while true {
            job.interrupt()
            try await Task.sleep(for: .milliseconds(10))
          }
        }
      }
      defer { timer?.cancel() }
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          guard job.arm(continuation) else { return }
          let isTaken = enqueue(turn) { connection in
            connection.beginsACall(toldTo: listener)
            job.run(on: connection, in: frame)
          }
          if !isTaken { job.refuse(SQLiteError.closed) }
        }
      } onCancel: {
        job.refuse(CancellationError())
      }
    }
  }

  private func enqueue(_ turn: SQLiteWriteTurn, _ job: @escaping @Sendable (Connection) -> Void)
    -> Bool
  {
    let taken = queue.withLock { state in
      guard state.takesCalls else { return false }
      switch turn {
      case .ordinary: state.ordinaryJobs.append(job)
      case .beforeOrdinaryWritesThatWait: state.jobsBeforeOrdinary.append(job)
      }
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

  /// Called by a thread that `ready` has woken once, for the first of what it does here.
  private func serve(_ connection: Connection) {
    while true {
      let next: Next = queue.withLock {
        if let job = $0.jobsBeforeOrdinary.takeFirst() ?? $0.ordinaryJobs.takeFirst() {
          $0.callsUnderWay += 1
          return .job(job)
        }
        return $0.isClosed ? .closed : .nothing
      }
      switch next {
      case .job(let run):
        run(connection)
        let waiting = queue.withLock { state in
          state.callsUnderWay -= 1
          guard state.hasNoCall else { return [CheckedContinuation<Void, Never>]() }
          defer { state.awaitingTheEndOfTheCalls = [] }
          return state.awaitingTheEndOfTheCalls
        }
        for continuation in waiting { continuation.resume() }
      case .nothing: break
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
      ready.wait()
    }
  }
}

/// The work is dropped before the caller resumes, as `perform`'s `withoutActuallyEscaping` requires.
final class Job<T: Sendable>: Sendable {
  typealias Work = @Sendable (Connection) throws -> T

  private enum State {
    case made(Work)
    case queued(Work, CheckedContinuation<T, any Error>)
    case refusedEarly(any Error)
    /// Its body runs, on the connection that this stops.
    case running(Interrupter)
    /// Its caller was told, or its body has ended and its caller is about to be told.
    case finished
  }

  // one-owner: synchronous-caller: the onCancel of Swift's withTaskCancellationHandler refuses the job, and is called wherever the task is cancelled, may await nothing, and may run beside the thread of the job's connection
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

  /// Stops the statement that the body runs, and does nothing where none runs. Once the body has ended the connection is the
  /// package's own again, then another call's, and closed at last: none of these is stopped, as the lock is held while the
  /// interrupt is sent.
  func interrupt() {
    state.withLock { state in
      if case .running(let interrupter) = state { interrupter.interrupt() }
    }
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
      state = .running(connection.interrupter)
      return continuation
    }
    guard let continuation else {
      frame.undo(connection)
      frame.end(connection)
      return
    }
    let returned = Result<T, any Error> {
      guard let work else {
        fatalError(
          "a fault of OneSQLite: a queued call of the database had no body to run; look at Job.run, which takes the body with the continuation"
        )
      }
      return try work(connection)
    }
    work = nil
    // before the frame goes on with the connection, which no interrupt is to meet
    state.withLock { $0 = .finished }
    let result = Result<T, any Error> {
      let value = try returned.get()
      try frame.commit(connection)
      return value
    }
    if case .failure = result { frame.undo(connection) }
    frame.end(connection)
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

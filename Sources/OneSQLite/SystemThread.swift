import CSQLite
import Foundation

/// The system started no thread, by its own reason: an `errno`.
struct ThreadRefused: Error {
  let reason: Int32
}

/// A thread of the system's. Not started by Foundation's `Thread.start()`, which tells nobody where the system gives none: what
/// was to run there would then never run.
enum SystemThread {
  private final class Work: Sendable {
    let name: String
    let run: @Sendable () -> Void
    init(name: String, run: @escaping @Sendable () -> Void) {
      self.name = name
      self.run = run
    }
  }

  /// On Linux a thread's name has 15 bytes at most.
  static func start(
    named name: String, stackSize: Int, _ run: @escaping @Sendable () -> Void
  ) throws(ThreadRefused) {
    // given back by the thread, or below where there is none
    let work = unsafe Unmanaged.passRetained(Work(name: name, run: run))
    let refusal = unsafe csqlite_start_thread(
      stackSize,
      { work in
        if let work = unsafe work {
          let work = unsafe Unmanaged<Work>.fromOpaque(work).takeRetainedValue()
          Thread.current.name = work.name
          work.run()
        }
        return nil
      }, work.toOpaque())
    guard refusal == 0 else {
      unsafe work.release()
      throw ThreadRefused(reason: refusal)
    }
  }
}

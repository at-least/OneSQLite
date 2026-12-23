public import Dispatch
import Foundation
import Synchronization

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// A program that a test starts: the one way to start one beside tests that have databases open.
///
/// Not Foundation's Process: on Linux it reads the list of this process's open files before it starts a program, and past
/// some 1,300 of them reads beyond the end of its buffer, which at times ends the whole run of the tests with signal 11.
/// The tests run side by side, and each database holds several files open.
public struct Child: Sendable {
  public let pid: Int32
  private let output: Int32

  /// One child starts at a time, so that none is started between the making of another's pipe and its close-on-exec flags.
  private static let starting = Mutex(())

  /// `joiningErrors`: what the program writes to its standard error comes in its output, in the order written; else it
  /// goes where this process's own goes.
  public init(_ executable: String, arguments: [String], joiningErrors: Bool = false) throws {
    (pid, output) = try Self.starting.withLock { _ in
      try Self.start(executable, arguments: arguments, joiningErrors: joiningErrors)
    }
  }

  private static func start(_ executable: String, arguments: [String], joiningErrors: Bool) throws
    -> (Int32, Int32)
  {
    var pipe: [Int32] = [0, 0]
    guard unsafe Foundation.pipe(&pipe) == 0 else {
      let code = errno
      throw TestSupportFailure(
        "Child(_:arguments:joiningErrors:) got no pipe for the output of \(executable): pipe() failed with errno \(code), \(unsafe String(cString: strerror(code))), wanted two file descriptors: "
          + "the fix cannot be known from here; look at that error, and at how many files this test process holds open against ulimit -n"
      )
    }
    // no child keeps an end of a pipe but its own output: the output would not end while that child ran
    for end in pipe { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    #if canImport(Darwin)
      var actions: posix_spawn_file_actions_t?
    #else
      var actions = unsafe posix_spawn_file_actions_t()
    #endif
    unsafe posix_spawn_file_actions_init(&actions)
    defer { unsafe posix_spawn_file_actions_destroy(&actions) }
    unsafe posix_spawn_file_actions_adddup2(&actions, pipe[1], 1)
    if joiningErrors { unsafe posix_spawn_file_actions_adddup2(&actions, pipe[1], 2) }
    // a process group of its own, so that what the program started itself is killed with it, unless that took another group.
    // Allocated, as a variable of the type is unsafe to the compiler on macOS, where it holds a pointer, and not on Linux
    #if canImport(Darwin)
      let attributes = UnsafeMutablePointer<posix_spawnattr_t?>.allocate(capacity: 1)
    #else
      let attributes = UnsafeMutablePointer<posix_spawnattr_t>.allocate(capacity: 1)
    #endif
    defer { unsafe attributes.deallocate() }
    unsafe posix_spawnattr_init(attributes)
    defer { unsafe posix_spawnattr_destroy(attributes) }
    unsafe posix_spawnattr_setflags(attributes, Int16(POSIX_SPAWN_SETPGROUP))
    unsafe posix_spawnattr_setpgroup(attributes, 0)
    let argv: [UnsafeMutablePointer<CChar>?] =
      unsafe ([executable] + arguments).map { unsafe strdup($0) } + [nil]
    defer { for unsafe arg in unsafe argv { unsafe free(arg) } }
    var pid: pid_t = 0
    let code = unsafe posix_spawn(&pid, executable, &actions, attributes, argv, environ)
    close(pipe[1])
    guard code == 0 else {
      close(pipe[0])
      throw TestSupportFailure(
        "Child(_:arguments:joiningErrors:) could not start \(executable) with \(arguments): posix_spawn gave \(code), \(unsafe String(cString: strerror(code))), wanted 0: "
          + "run swift build --build-tests, which builds the programs the tests start, and look whether that file is there"
      )
    }
    return (pid, pipe[0])
  }

  /// The next line the program prints, or nil once its output has ended; a last line without its newline is dropped.
  public func nextLine() async -> String? {
    let output = output
    return await withCheckedContinuation { continuation in
      // its own: it is held until the program prints
      Thread {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while unsafe read(output, &byte, 1) == 1 {
          if byte == 10 {
            return continuation.resume(returning: String(decoding: bytes, as: UTF8.self))
          }
          bytes.append(byte)
        }
        continuation.resume(returning: nil)
      }.start()
    }
  }

  /// Kills the program and what it started in its process group, waits for its end and closes its output. Returns the signal
  /// that ended it: SIGKILL, another where one had ended it before this call, or 0 where it had exited.
  public func kill() -> Int32 {
    let status = killedStatus()
    close(output)
    return status & 0x7f
  }

  private func killedStatus() -> Int32 {
    _ = Foundation.kill(-pid, SIGKILL)
    return status()
  }

  /// As waitpid gives it, which waits for the program's end and gives its pid free.
  private func status() -> Int32 {
    var status: Int32 = 0
    unsafe waitpid(pid, &status, 0)
    return status
  }

  public struct Ended: Sendable {
    /// What the program exited with, or the signal that ended it: 0 only where it ended well.
    public let status: Int32
    public let printed: String
  }

  /// Holds its thread until the program has ended, and gives all that it printed. Called in place of `nextLine` and `kill`.
  /// Where the program has not ended within `patience` it is killed with what it started in its process group, and
  /// `NeverHappened` thrown.
  public func toItsEnd(
    within patience: DispatchTimeInterval, awaiting event: String,
    file: String = #fileID, line: Int = #line
  ) throws -> Ended {
    let printed = Printed()
    let ended = DispatchSemaphore(value: 0)
    Thread {
      printed.bytes.withLock { $0 = outputToItsEnd() }
      close(output)
      // the pid stays the program's until `status()`, so that the kill below can meet no other one
      _ = withUnsafeTemporaryAllocation(of: siginfo_t.self, capacity: 1) {
        unsafe waitid(P_PID, id_t(pid), $0.baseAddress, WEXITED | WNOWAIT)
      }
      ended.signal()
    }.start()
    guard ended.wait(timeout: .now() + patience) == .success else {
      _ = killedStatus()
      throw NeverHappened(event, waited: patience, file: file, line: line)
    }
    let status = status()
    let signal = status & 0x7f
    return Ended(
      status: signal == 0 ? status >> 8 & 0xff : signal,
      printed: String(decoding: printed.bytes.withLock { $0 }, as: UTF8.self))
  }

  private final class Printed: Sendable {
    let bytes = Mutex<[UInt8]>([])
  }

  private func outputToItsEnd() -> [UInt8] {
    var bytes: [UInt8] = []
    var some = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = unsafe read(output, &some, some.count)
      guard count > 0 else { return bytes }
      bytes += some.prefix(count)
    }
  }
}

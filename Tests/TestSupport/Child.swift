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
///
/// It is started with a core limit of 0, whatever the machine gives: one that ends by a trap, as a Swift program does by an error
/// that nothing caught, would leave a core file in the folder it runs in, which is the checkout, and the gate records no pass
/// for a checkout that changed under it. This process has that limit too from the first start of one on. The program may raise
/// it again, as far as the machine lets it.
public final class Child: Sendable {
  private let executable: String
  private let pid: Int32
  private let output: Int32
  /// Whether `kill()` or `toItsEnd(within:awaiting:)` was called, each of which gives `pid` and `output` free.
  private let isEnded = Mutex(false)

  /// One child starts at a time, so that none is started between the making of another's pipe and its close-on-exec flags.
  private static let starting = Mutex(())

  /// `joiningErrors`: what the program writes to its standard error comes in its output, in the order written; else it
  /// goes where this process's own goes. `raisingTheCoreLimitBefore`: for the test that the program has a core limit of 0 whatever
  /// this process had. The limit is one for all tests of the process, so it is raised here, while no other `Child` starts, and
  /// never by a test itself: another's program could be given it, or another's start lower it before it was seen.
  public init(
    _ executable: String, arguments: [String], joiningErrors: Bool = false,
    raisingTheCoreLimitBefore: Bool = false
  ) throws {
    self.executable = executable
    (pid, output) = try Self.starting.withLock { _ in
      if raisingTheCoreLimitBefore { try Self.setTheCoreLimit(asFarAsTheMachineLetsIt: true) }
      return try Self.start(executable, arguments: arguments, joiningErrors: joiningErrors)
    }
  }

  private static func start(_ executable: String, arguments: [String], joiningErrors: Bool) throws
    -> (Int32, Int32)
  {
    try setTheCoreLimit(asFarAsTheMachineLetsIt: false)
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

  /// To 0, or as far up as it goes. posix_spawn takes no limit for the program, which has the ones of this process as it starts.
  private static func setTheCoreLimit(asFarAsTheMachineLetsIt isRaised: Bool) throws {
    #if canImport(Glibc)
      let coreLimit = __rlimit_resource_t(RLIMIT_CORE.rawValue)
    #else
      let coreLimit = RLIMIT_CORE
    #endif
    var limit = rlimit()
    let isRead = unsafe getrlimit(coreLimit, &limit) == 0
    limit.rlim_cur = isRaised ? limit.rlim_max : 0
    guard isRead, unsafe setrlimit(coreLimit, &limit) == 0 else {
      let code = errno
      throw TestSupportFailure(
        "Child(_:arguments:joiningErrors:) could not set the core limit to \(limit.rlim_cur): \(isRead ? "setrlimit" : "getrlimit") failed with errno \(code), \(unsafe String(cString: strerror(code))), wanted 0: "
          + "the fix cannot be known from here; look at that error"
      )
    }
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
  /// that ended it: SIGKILL, another where one had ended it before this call, or 0 where it had exited. Stops the tests where
  /// `kill` or `toItsEnd` was called before.
  public func kill(file: String = #fileID, line: Int = #line) throws -> Int32 {
    endOnce(by: "kill()", file: file, line: line)
    defer { close(output) }
    signalKill()
    return try status() & 0x7f
  }

  private func endOnce(by call: String, file: String, line: Int) {
    let wasEnded = isEnded.withLock { isEnded in
      defer { isEnded = true }
      return isEnded
    }
    guard !wasEnded else {
      fatalError(
        "Child's \(call), called at \(file):\(line), found \(executable) ended by an earlier kill() or toItsEnd(within:awaiting:), wanted the one call that ends it: "
          + "its pid and its descriptor may be another program's and another test's by now; delete this call, or the earlier one"
      )
    }
  }

  /// To the program itself too: it may have left the group it was started in.
  private func signalKill() {
    _ = Foundation.kill(-pid, SIGKILL)
    _ = Foundation.kill(pid, SIGKILL)
  }

  /// As waitpid gives it, which waits for the program's end and gives its pid free.
  private func status() throws -> Int32 {
    while true {
      var status: Int32 = 0
      let answer = unsafe waitpid(pid, &status, 0)
      let code = errno
      if answer == pid { return status }
      if answer == -1, code == EINTR { continue }
      throw TestSupportFailure(
        "Child could not learn how \(executable) ended: waitpid(\(pid)) gave \(answer) with errno \(code), \(unsafe String(cString: strerror(code))), wanted \(pid): "
          + "the fix cannot be known from here; look for what else in this process waits for its children, or ignores SIGCHLD"
      )
    }
  }

  public struct Ended: Sendable {
    /// What the program exited with, or the signal that ended it: 0 only where it ended well.
    public let status: Int32
    public let printed: String
  }

  /// Holds its thread until the program has ended, and gives all that it printed. Called in place of `nextLine` and `kill`.
  /// Where the program has not ended within `patience` it is killed with what it started in its process group, and
  /// `NeverHappened` thrown, with what it had printed. Stops the tests where `kill` or `toItsEnd` was called before.
  public func toItsEnd(
    within patience: DispatchTimeInterval, awaiting event: String,
    file: String = #fileID, line: Int = #line
  ) throws -> Ended {
    endOnce(by: "toItsEnd(within:awaiting:)", file: file, line: line)
    let printed = Printed()
    let ended = DispatchSemaphore(value: 0)
    Thread { [self] in
      readToItsEnd(into: printed)
      close(output)
      // the pid stays the program's until `status()`, so that the kill below can meet no other one
      withUnsafeTemporaryAllocation(of: siginfo_t.self, capacity: 1) {
        // one that a signal cut short says nothing of the program
        while unsafe waitid(P_PID, id_t(pid), $0.baseAddress, WEXITED | WNOWAIT) == -1,
          errno == EINTR
        {}
      }
      ended.signal()
    }.start()
    guard ended.wait(timeout: .now() + patience) == .success else {
      signalKill()
      // for the last of what it printed; bounded, as a program that it started in another group may hold the output open.
      // Not by the caller's patience, which may be too short for the reading thread to run
      _ = ended.wait(timeout: .now() + TestSupport.patience)
      _ = try status()
      throw NeverHappened(
        "\(event) (it had printed \(printed.text.debugDescription))", waited: patience, file: file,
        line: line)
    }
    let status = try status()
    let signal = status & 0x7f
    return Ended(
      status: signal == 0 ? status >> 8 & 0xff : signal,
      printed: printed.text)
  }

  private final class Printed: Sendable {
    let bytes = Mutex<[UInt8]>([])
    var text: String { String(decoding: bytes.withLock { $0 }, as: UTF8.self) }
  }

  private func readToItsEnd(into printed: Printed) {
    var some = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = unsafe read(output, &some, some.count)
      guard count > 0 else { return }
      printed.bytes.withLock { $0 += some.prefix(count) }
    }
  }
}

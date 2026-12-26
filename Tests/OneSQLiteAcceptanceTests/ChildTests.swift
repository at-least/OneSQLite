import Foundation
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  /// What the tests that start a program need of TestSupport's `Child`.
  @Suite(.timeLimit(.minutes(testLimitInMinutes))) struct ChildTests {
    @Test func theOutputOfAChildEndsOnceTheChildClosesIt() async throws {
      // it stays, stopped, so that only its close can end the output
      let child = try Child("/bin/sh", arguments: ["-c", "exec 1>&-; kill -STOP $$"])
      defer { #expect(throws: Never.self) { try child.kill() } }
      let ended = Counter()
      Task { if await child.nextLine() == nil { ended.add() } }
      try await until({ ended.now == 1 }, awaiting: "the end of the output that sh closed")
    }

    @Test func aProgramsOutputAndErrorsComeInOneTextWithTheStatusItEndedWith() async throws {
      let ended = try await toItsEnd("echo a; echo b >&2; echo c; exit 3", within: patience)
      #expect(ended.printed == "a\nb\nc\n")
      #expect(ended.status == 3)
    }

    /// As a compiler that crashes: a status of 0 would say that it built.
    @Test func aProgramThatASignalEndedHasTheSignalAsItsStatus() async throws {
      let ended = try await toItsEnd("kill -KILL $$", within: patience)
      #expect(ended.status == SIGKILL)
    }

    @Test func aProgramThatDoesNotEndIsKilledWhereThePatienceRunsOut() async throws {
      try await withScratch { folder in
        let writing = try NamedPipe(in: folder)
        let child = try Child(
          "/bin/sh",
          arguments: ["-c", "echo said; exec 3>'\(writing.path)'; echo >&3; kill -STOP $$"],
          joiningErrors: true)
        // the patience begins after it: a pipe not open yet looks as one whose program was killed
        do { try await writing.untilAProgramWroteALine() } catch {
          _ = try child.kill()
          throw error
        }
        let late = await #expect(throws: NeverHappened.self) {
          try await onAThreadOfItsOwn {
            _ = try child.toItsEnd(within: .milliseconds(100), awaiting: "the end of sh")
          }
        }
        #expect(late?.event == "the end of sh (it had printed \"said\\n\")")
        try await writing.untilNoProgramWrites()
      }
    }

    /// It joins the group of the tests. Where nothing kills it, it exits by itself once `patience` is over, and `kill` gives 0.
    @Test func aProgramThatLeftItsGroupIsKilledToo() async throws {
      let child = try Child(
        "/usr/bin/perl",
        arguments: [
          "-e",
          "$| = 1; setpgrp(0, getpgrp(getppid)) or die $!; print getpgrp == $$ ? 'stayed' : 'left', qq(\\n); select(undef, undef, undef, \(patienceInSeconds))",
        ], joiningErrors: true)
      let said = await child.nextLine()
      #expect(try child.kill() == SIGKILL)
      #expect(said == "left")
    }

    /// In a process of its own, whose children the system forgets as they end. A status of 0 would say that it ended well.
    @Test func aProgramWhoseEndTheSystemDoesNotTellIsAnError() async {
      await #expect(processExitsWith: .success) {
        _ = signal(SIGCHLD, SIG_IGN)
        for end in [
          { try $0.kill() },
          { try $0.toItsEnd(within: patience, awaiting: "the end of sh").status },
        ] as [(Child) throws -> Int32] {
          let child = try Child("/bin/sh", arguments: ["-c", "exit 3"])
          let failure = #expect(throws: TestSupportFailure.self) { try end(child) }
          #expect(
            failure?.description.contains(
              "gave -1 with errno \(ECHILD), \(unsafe String(cString: strerror(ECHILD))), wanted ")
              == true)
        }
      }
    }

    /// With the core limit raised for this process: many a shell has 0, by which nothing would be seen here. A core file has the
    /// name and the place that the machine's `core_pattern` gives it, so the limit that the program has is what is asked first.
    @Test func aProgramThatATrapEndsHasACoreLimitOfZeroAndLeavesNoCoreFile() async throws {
      try await withScratch { folder in
        try raiseTheCoreLimit()
        let said = try await onAThreadOfItsOwn {
          try Child(
            "/bin/sh",
            arguments: ["-c", "cd \"$1\" && ulimit -S -c; kill -ILL $$", "sh", folder.path],
            joiningErrors: true
          ).toItsEnd(within: patience, awaiting: "the end of sh")
        }
        #expect(said.printed == "0\n")
        #expect(said.status == SIGILL)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
      }
    }

    /// In a folder of its own, and with its core limit raised to what the machine lets it have. By an error that left its main.swift
    /// Swift would end it by a trap, signal 4 or 5, and the system would write a core file for that.
    @Test func aRefusedCrashChildEndsByAStatusOfItsOwnAndLeavesNoFile() async throws {
      try await withScratch { folder in
        let path = folder.appending(path: "taken.db").path
        try Data("taken".utf8).write(to: URL(filePath: path))
        let ended = try await onAThreadOfItsOwn {
          [program = try productsFolder().appending(path: "OneSQLiteCrashChild").path] in
          try Child(
            "/bin/sh",
            arguments: [
              "-c",
              "cd \"$1\" && ulimit -S -c \"$(ulimit -H -c)\" && echo \"core limit $(ulimit -S -c)\" && exec \"$2\" taken.db",
              "sh", folder.path, program,
            ], joiningErrors: true
          ).toItsEnd(within: patience, awaiting: "the end of a refused OneSQLiteCrashChild")
        }
        #expect(ended.status == 3, "a signal's number stands here too: it printed \(ended.printed)")
        #expect(ended.printed.contains("something is at `taken.db` already"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["taken.db"])
        if ended.printed.hasPrefix("core limit 0\n") {
          print(
            "aRefusedCrashChildEndsByAStatusOfItsOwnAndLeavesNoFile: this machine's hard core limit is 0, so no core file could be written here, and the status alone was held"
          )
        }
      }
    }

    @Test func aSecondEndOfAProgramStopsTheTestsAndNamesTheCall() async throws {
      let killed = try await #require(
        processExitsWith: .failure, observing: [\.standardErrorContent]
      ) {
        let child = try Child("/bin/sh", arguments: ["-c", "exit 0"])
        _ = try child.toItsEnd(within: patience, awaiting: "the end of sh")
        _ = try child.kill()
      }
      let awaited = try await #require(
        processExitsWith: .failure, observing: [\.standardErrorContent]
      ) {
        let child = try Child("/bin/sh", arguments: ["-c", "exit 0"])
        _ = try child.kill()
        _ = try child.toItsEnd(within: patience, awaiting: "the end of sh")
      }
      for (stopped, call) in [(killed, "kill()"), (awaited, "toItsEnd(within:awaiting:)")] {
        let said = String(decoding: stopped.standardErrorContent, as: UTF8.self)
        #expect(
          said.contains("Child's \(call), called at OneSQLiteAcceptanceTests/ChildTests.swift:"))
        #expect(said.contains("found /bin/sh ended by an earlier kill() or toItsEnd"))
      }
    }

    /// As a shell's own programs, which stay in its process group; one that takes a group of its own is not reached. The one
    /// here waits for a line that nobody writes: one that had stopped, the system would end by itself once its parent is gone.
    @Test func aProgramIsKilledWithTheOneItStarted() async throws {
      try await withScratch { folder in
        let writing = try NamedPipe(in: folder)
        let child = try Child(
          "/bin/sh",
          arguments: [
            "-c",
            "/bin/sh -c 'exec 3<>\"\(writing.path)\"; echo started; read line <&3'; echo ended",
          ], joiningErrors: true)
        let said = await child.nextLine()
        #expect(try child.kill() == SIGKILL)
        #expect(said == "started")
        try await writing.untilNoProgramWrites()
      }
    }

    private func toItsEnd(_ script: String, within patience: DispatchTimeInterval) async throws
      -> Child.Ended
    {
      try await onAThreadOfItsOwn {
        try Child("/bin/sh", arguments: ["-c", script], joiningErrors: true)
          .toItsEnd(within: patience, awaiting: "the end of sh")
      }
    }
  }

  #if canImport(Glibc)
    private let coreLimit = __rlimit_resource_t(RLIMIT_CORE.rawValue)
  #else
    private let coreLimit = RLIMIT_CORE
  #endif

  /// As far as the machine lets it. The next start of a `Child`, by whichever test, lowers it again.
  private func raiseTheCoreLimit() throws {
    var limit = rlimit()
    try #require(unsafe getrlimit(coreLimit, &limit) == 0)
    limit.rlim_cur = limit.rlim_max
    try #require(unsafe setrlimit(coreLimit, &limit) == 0)
  }

  /// Shows whether a program that a test has killed still runs: it opens the pipe for writing, and its end closes it.
  private struct NamedPipe {
    let path: String
    private let reading: FileHandle

    init(in folder: URL) throws {
      path = folder.appending(path: "written-by-a-child").path
      let made = unsafe mkfifo(path, 0o600)
      try #require(made == 0, "mkfifo(\(path)) ended with \(made), want 0")
      let descriptor = unsafe open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
      try #require(
        descriptor >= 0, "\(path) opened for reading gave \(descriptor), want a descriptor")
      reading = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func untilAProgramWroteALine() async throws {
      var byte: UInt8 = 0
      try await until(
        { unsafe read(reading.fileDescriptor, &byte, 1) == 1 },
        awaiting: "an empty line written to \(path)")
    }

    func untilNoProgramWrites() async throws {
      var byte: UInt8 = 0
      try await until(
        // -1 while a program has it open for writing, as nothing is written
        { unsafe read(reading.fileDescriptor, &byte, 1) == 0 },
        awaiting: "the end of each program that has \(path) open for writing")
    }
  }
#endif

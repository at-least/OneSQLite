import Foundation
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  /// What the tests that start a program need of TestSupport's `Child`.
  @Suite(.timeLimit(.minutes(1))) struct ChildTests {
    @Test func theOutputOfAChildEndsOnceTheChildClosesIt() async throws {
      // it stays, stopped, so that only its close can end the output
      let child = try Child("/bin/sh", arguments: ["-c", "exec 1>&-; kill -STOP $$"])
      defer { _ = child.kill() }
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
        let late = await #expect(throws: NeverHappened.self) {
          _ = try await toItsEnd(
            "exec 3>'\(writing.path)'; kill -STOP $$", within: .milliseconds(500))
        }
        #expect(late?.event == "the end of sh")
        try await writing.untilNoProgramWrites()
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
        #expect(child.kill() == SIGKILL)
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

    func untilNoProgramWrites() async throws {
      var byte: UInt8 = 0
      try await until(
        // -1 while a program has it open for writing, as nothing is written
        { unsafe read(reading.fileDescriptor, &byte, 1) == 0 },
        awaiting: "the end of each program that has \(path) open for writing")
    }
  }
#endif

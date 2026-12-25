import Foundation
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  /// SQLite's own test/c/unix-closerace1.c, over the SQLite of the library: what it shows is in its first comment. A close
  /// that finds no lock of its process on the file must close the descriptor before another connection of the process can
  /// take one, which the system would drop with it. In an app: a `SQLiteDatabase` that was let go closes on threads of its
  /// own while the program opens the same path again.
  @Suite(.timeLimit(.minutes(testLimitInMinutes))) struct CloseRaceTests {
    @Test func aCloseDropsNoLockThatAnotherConnectionOfTheProcessHasJustTaken() async throws {
      try await withScratch { folder in
        // it makes its database in the folder it is started in
        let program = try Child(
          "/bin/sh",
          arguments: [
            "-c", "cd \"$1\" && exec \"$2\"", "sh", folder.path,
            try productsFolder().appending(path: "unix-closerace1").path,
          ], joiningErrors: true)
        let ended = try await onAThreadOfItsOwn {
          try program.toItsEnd(within: patience, awaiting: "the end of unix-closerace1")
        }
        #expect(
          ended.status == 0,
          "unix-closerace1 ended with \(ended.status) and printed \(ended.printed.debugDescription), wanted 0 and nothing: with \"other process got rc=0 instead of SQLITE_BUSY\" Sources/CSQLite/sqlite3.c lacks SQLite's check-in 33febc3642, which Sources/CSQLite/patches carries until a release has it"
        )
        #expect(ended.printed == "")
      }
    }
  }
#endif

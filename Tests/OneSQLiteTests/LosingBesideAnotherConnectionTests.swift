import CSQLite
import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

@Suite struct LosingBesideAnotherConnectionTests {
  /// It is taken for the writer of the open that comes after it, and in its journal mode no log is there to delete. In a
  /// process of its own, as `losing` makes a layer of its own SQLite's default, which these tests have another for.
  @Test func aConnectionThatTheBodyOpenedBeforeInAnotherJournalModeIsNamedAsTheCause() async {
    await #expect(processExitsWith: .success) {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db").path
        let refused = await #expect(throws: SQLiteTestingError.self) {
          try await losing(.log, duringTheOpenOf: path) {
            let other = unsafe try otherConnection(
              path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
              running: "PRAGMA journal_mode = DELETE; CREATE TABLE \"t\" (\"x\" INTEGER)")
            defer { unsafe sqlite3_close_v2(other) }
            try await SQLiteDatabase(path: path, file: .mustExist).closeWithEveryFileThere()
          }
        }
        #expect(
          refused?.description
            == "losing(_:duringTheOpenOf:) could not delete the file beside `\(path)`: No such file or directory: let no other connection open the database in the body before that open, let this process delete in that folder, and let nothing else delete the file while the body runs"
        )
      }
    }
  }

  /// The open is refused by every value as at the moment of `losing`, whose documentation leads here: a program's test that could
  /// have the file go before the writer has noted it would see nothing that `losing` does not show it.
  @Test(arguments: ["-wal", "-shm"])
  func aFileThatGoesBeforeTheWriterHasNotedItRefusesTheOpenByTheSameErrorAsLosing(_ end: String)
    async
  {
    await #expect(processExitsWith: .success) { [end] in
      try await withScratch { folder in
        try requireVFSByFileName()
        let name = VFSByFileName.actedOnOnceItsSharedMemoryIsOpen
        let path = try await killedDatabase(name, holding: 1, in: folder)
        VFSByFileName.once(in: folder) {
          unsafe unlink(path + end) == 0 ? SQLITE_OK : SQLITE_IOERR
        }
        let before = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
          try FileManager.default.removeItem(atPath: folder.appending(path: file).path)
        }
        _ = try await killedDatabase(name, holding: 1, in: folder)
        let atTheMomentOfLosing = try await #require(throws: SQLiteError.self) {
          try await losing(end == "-wal" ? .log : .sharedMemory, duringTheOpenOf: path) {
            _ = try SQLiteDatabase(path: path, file: .mustExist)
          }
        }
        #expect(before == atTheMomentOfLosing)
        #expect(before.description == atTheMomentOfLosing.description)
        guard case .cannotOpen(_, _, let failure) = before else {
          Issue.record("want SQLiteError.cannotOpen, found: \(before)")
          return
        }
        #expect(failure.filesChangedDuringTheOpen)
        #expect((failure.lostLog != nil) == (end == "-wal"))
      }
    }
  }
}

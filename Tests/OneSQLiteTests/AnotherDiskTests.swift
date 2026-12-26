import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// Another disk is mounted over the one of a database that is open, and has a database of the same number at the path. SQLite
/// goes by the number alone.
@Suite struct AnotherDiskTests {
  /// The files at `path` are moved into the folder `below`, as a mount hides them, and those at `new` are at the path then.
  /// False where the system refused it.
  private static func isMounted(_ new: String, over path: String, hidingIn below: String) -> Bool {
    let name = "/" + URL(filePath: path).lastPathComponent
    return ["", "-wal", "-shm"].allSatisfy { unsafe rename(path + $0, below + name + $0) == 0 }
      && ["", "-wal"].allSatisfy { unsafe rename(new + $0, path + $0) == 0 }
  }

  private func below(_ folder: URL) throws -> String {
    let below = folder.appending(path: "below").path
    try FileManager.default.createDirectory(atPath: below, withIntermediateDirectories: false)
    return below
  }

  private func numbers(ofTheFileAt path: String) throws -> stat {
    var found = stat()
    try #require(unsafe stat(path, &found) == 0)
    return found
  }

  @Test func aFileOfTheSameNumberOnAnotherDiskIsLostAndTheCloseLeavesTheLogsOfBoth() async throws {
    try await withScratch { folder in
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      let below = try below(folder)
      let logOfTheNew = try Data(contentsOf: URL(filePath: new + "-wal"))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await db.lostFiles() == [])
      try await FileNumbers.asOnAnotherDisk(theFileAt: new, numberedAs: path) {
        let before = try numbers(ofTheFileAt: path)
        try #require(Self.isMounted(new, over: path, hidingIn: below))
        let now = try numbers(ofTheFileAt: path)
        try #require(now.st_ino == before.st_ino)
        try #require(now.st_dev != before.st_dev)

        let own = try realPath(URL(filePath: path))
        #expect(
          try await db.lostFiles() == [
            SQLiteLostFile(path: own, loss: .replaced),
            SQLiteLostFile(path: own + "-wal", loss: .replaced),
            SQLiteLostFile(path: own + "-shm", loss: .missing),
          ])
        await db.closeGivingUpLostFiles()
      }
      #expect(FileManager.default.contents(atPath: path + "-wal") == logOfTheNew)
      #expect(try await rows(ofDatabaseAt: path) == [2])
      #expect(FileManager.default.fileExists(atPath: below + "/app.db-wal"))
      #expect(try await rows(ofDatabaseAt: below + "/app.db") == [1, 3])
    }
  }

  /// The file alone is another there: SQLite looks for the log by the path of the file, and deletes whichever is there.
  @Test func anOpenDuringWhichAnotherDiskIsMountedIsRefusedForTheFileAndBothKeepTheirRows()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      let below = try below(folder)
      try await FileNumbers.asOnAnotherDisk(theFileAt: new, numberedAs: path) {
        VFSByFileName.once(in: folder) {
          Self.isMounted(new, over: path, hidingIn: below) ? SQLITE_OK : SQLITE_IOERR
        }
        let refused = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        guard case .cannotOpen(path, _, let failure) = refused else { throw refused }
        #expect(
          failure.message.hasPrefix(
            "while this open was under way another file was put at the path. "),
          "it says: \(failure.message)")
        #expect(failure.lostLog == nil)
        #expect(failure.filesChangedDuringTheOpen)
      }
      #expect(try await rows(ofDatabaseAt: path) == [2])
      #expect(
        try await rows(ofDatabaseAt: below + "/" + VFSByFileName.actedOnBeforeItsSecondOpen) == [1])
    }
  }
}

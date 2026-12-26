import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The words for files that a test may not make, another user's and one on a disk that is mounted for reading alone, and a journal
/// that only another program makes.
@Suite struct FilesBesideWordsTests {
  @Test func aFileOfAnotherUserIsToldWithWhoseItIsAndItsPermissions() {
    var found = stat()
    found.st_uid = 0
    found.st_mode = S_IFREG | 0o640
    let words = FileLayer.wayToWrite(found, refusedFor: EACCES)
    #expect(
      words.hasPrefix(
        "it belongs to the user `root` (0) and has the permissions 0640, and this process runs as the user "
      ), "it says: \(words)")
    #expect(words.hasSuffix("(\(geteuid())): give this process the right to write it"))
  }

  @Test func aUserThatTheSystemHasNoNameOfIsToldByItsNumber() {
    var found = stat()
    found.st_uid = 3_999_999_999
    found.st_mode = S_IFREG | 0o600
    let words = FileLayer.wayToWrite(found, refusedFor: EACCES)
    #expect(words.hasPrefix("it belongs to the user 3999999999 and has"), "it says: \(words)")
  }

  /// No permission mends it, whoever's the file is.
  @Test func aFileOnADiskThatIsMountedForReadingAloneIsToldForItsDisk() {
    #expect(
      FileLayer.wayToWrite(stat(), refusedFor: EROFS)
        == "its disk is mounted for reading alone: have it mounted so that files on it can be written"
    )
  }

  /// A database in SQLite's own first journal mode, of 1,000 rows of 1, whose program was killed as it set each to 2: some pages of the
  /// file are of after the write, and the journal has them as they were before it.
  private func killedInAWrite(in folder: URL) throws -> String {
    let (open, path) = (
      folder.appending(path: "open.db").path, folder.appending(path: "app.db").path
    )
    // it writes into the file before the commit, as it may keep one page in memory
    let other = try unsafe otherConnection(
      open, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
      running: """
        CREATE TABLE "t" ("x" INTEGER NOT NULL, "wide" TEXT NOT NULL) STRICT;
        WITH RECURSIVE "n" ("i") AS (SELECT 1 UNION ALL SELECT "i" + 1 FROM "n" WHERE "i" < 1000)
        INSERT INTO "t" SELECT 1, hex(zeroblob(200)) FROM "n";
        PRAGMA cache_size = 1;
        BEGIN; UPDATE "t" SET "x" = 2
        """)
    defer { unsafe sqlite3_close_v2(other) }
    for end in ["", "-journal"] {
      try FileManager.default.copyItem(atPath: open + end, toPath: path + end)
    }
    return path
  }

  private func sums(ofDatabaseAt path: String) async throws -> [Int64] {
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    let sums: [Int64] = try await db.read { tx in try tx.values("SELECT sum(\"x\") FROM \"t\"") }
    await db.close()
    return sums
  }

  /// SQLite opens it for reading and for writing, as it deletes it once it has written its pages into the file.
  @Test(arguments: [mode_t(0), 0o444])
  func aJournalThatSQLiteMayNotOpenIsNamedAndKeptAndBringsTheRowsBackOnceItMay(_ mode: mode_t)
    async throws
  {
    try await withScratch { folder in
      let path = try killedInAWrite(in: folder)
      let journal = try realPath(folder) + "/app.db-journal"
      let before = FileManager.default.contents(atPath: journal)
      let file = FileManager.default.contents(atPath: path)
      try #require(unsafe chmod(journal, mode) == 0)
      if geteuid() != 0 {
        let refused = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        let words = refused.description
        #expect(
          words.contains(
            "and delete none beside it: the -wal can have rows that are in no other file, and the -journal what a database that is not in WAL needs to be whole again. What hinders it: "
          ), "it says: \(words)")
        #expect(
          words.contains(
            mode == 0
              ? "this process may not read `\(journal)` (Permission denied): give it the right to read and write that file"
              : "this process may read `\(journal)` and not write it (Permission denied): it belongs to the user "
          ), "it says: \(words)")
      }
      try #require(unsafe chmod(journal, 0o600) == 0)
      #expect(FileManager.default.contents(atPath: path) == file)
      #expect(FileManager.default.contents(atPath: journal) == before)
      #expect(try await sums(ofDatabaseAt: path) == [1000], "each row as before the write")
    }
  }

  @Test func withoutThatJournalTheRowsAreNeitherOfBeforeTheWriteNorOfAfterIt() async throws {
    try await withScratch { folder in
      let path = try killedInAWrite(in: folder)
      try FileManager.default.removeItem(atPath: path + "-journal")
      let sum = try #require(try await sums(ofDatabaseAt: path).first)
      #expect((1001...1999).contains(sum))
    }
  }
}

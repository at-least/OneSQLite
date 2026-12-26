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
    let words = FileLayer.wayToUse(found, refusedFor: EACCES, to: "write")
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
    let words = FileLayer.wayToUse(found, refusedFor: EACCES, to: "write")
    #expect(words.hasPrefix("it belongs to the user 3999999999 and has"), "it says: \(words)")
  }

  /// No permission mends it, whoever's the file is.
  @Test func aFileOnADiskThatIsMountedForReadingAloneIsToldForItsDisk() {
    #expect(
      FileLayer.wayToUse(stat(), refusedFor: EROFS, to: "write")
        == "its disk is mounted for reading alone: have it mounted so that files on it can be written"
    )
  }

  /// Another program deletes its journal at each commit, and the log and the `-shm` file as its last connection closes: an open that has
  /// seen one of them there asks for its rights once it is gone. So it is with the database's own file, where that is deleted.
  @Test(arguments: ["", "-wal", "-shm", "-journal"])
  func aFileThatIsGoneSinceItWasSeenHindersNothing(_ end: String) async throws {
    try await withScratch { folder in
      let file = try realPath(folder) + "/app.db" + end
      try Data("a file".utf8).write(to: URL(filePath: file))
      var found = stat()
      try #require(unsafe lstat(file, &found) == 0)
      try FileManager.default.removeItem(atPath: file)
      #expect(FileLayer.hindrance(at: Array(file.utf8CString), found) == nil)
    }
  }

  /// A folder that is gone counts so too, and one that may not be searched is told with the system's reason.
  @Test func aRightIsLackingOnlyWhereTheSystemSaysSo() async throws {
    try await withScratch { folder in
      let gone = Array((try realPath(folder) + "/gone").utf8CString)
      #expect(FileLayer.refusal(of: W_OK | X_OK, at: gone) == nil)
      let behindAFile = try realPath(folder) + "/file"
      try Data().write(to: URL(filePath: behindAFile))
      #expect(FileLayer.refusal(of: R_OK, at: Array((behindAFile + "/db").utf8CString)) == nil)
      if geteuid() == 0 { return }
      let shut = try realPath(folder) + "/shut"
      try Data().write(to: URL(filePath: shut))
      try #require(unsafe chmod(shut, 0) == 0)
      #expect(FileLayer.refusal(of: R_OK, at: Array(shut.utf8CString)) == EACCES)
    }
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
              ? "this process may not read `\(journal)` (Permission denied): it belongs to the user "
              : "this process may read `\(journal)` and not write it (Permission denied): it belongs to the user "
          ), "it says: \(words)")
      }
      try #require(unsafe chmod(journal, 0o600) == 0)
      #expect(FileManager.default.contents(atPath: path) == file)
      #expect(FileManager.default.contents(atPath: journal) == before)
      #expect(try await sums(ofDatabaseAt: path) == [1000], "each row as before the write")
    }
  }

  /// As a program leaves one in the journal modes TRUNCATE and PERSIST. It holds nothing, but SQLite writes there as it puts the
  /// database into WAL: it said "disk I/O error", and deleted the journal.
  @Test(arguments: [0, 512])
  func aJournalThatHoldsNothingAndMayOnlyBeReadIsNamedAndKept(_ zeros: Int) async throws {
    try await withScratch { folder in
      let path = try realPath(folder) + "/app.db"
      let other = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        running: "CREATE TABLE \"t\" (\"x\" INTEGER); INSERT INTO \"t\" VALUES (7)")
      unsafe sqlite3_close_v2(other)
      try Data(count: zeros).write(to: URL(filePath: path + "-journal"))
      try #require(unsafe chmod(path + "-journal", 0o444) == 0)
      let file = FileManager.default.contents(atPath: path)
      if geteuid() != 0 {
        let words = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }.description
        #expect(
          words.contains("this process may read `\(path)-journal` and not write it"),
          "it says: \(words)")
        #expect(FileManager.default.contents(atPath: path + "-journal") == Data(count: zeros))
        #expect(FileManager.default.contents(atPath: path) == file)
      }
      try #require(unsafe chmod(path + "-journal", 0o600) == 0)
      #expect(try await sums(ofDatabaseAt: path) == [7])
    }
  }

  /// A database in WAL needs no journal, and one that holds nothing has never kept it from being opened.
  @Test func suchAJournalBesideADatabaseInWALHindersNothing() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      await db.close()
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path + "-journal"))
      try #require(unsafe chmod(path + "-journal", 0o444) == 0)
      #expect(try await sums(ofDatabaseAt: path) == [7])
    }
  }

  /// The open puts it into WAL before it finds the `-shm` file, so its own file is not as it was, and the words say so of the rows
  /// alone.
  @Test func aDatabaseThatWasNotInWALIsRefusedForItsSharedMemoryWithEachRowAsItWas() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "app.db").path
      let other = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        running: "CREATE TABLE \"t\" (\"x\" INTEGER); INSERT INTO \"t\" VALUES (7)")
      unsafe sqlite3_close_v2(other)
      try Data(count: 32768).write(to: URL(filePath: path + "-shm"))
      try #require(unsafe chmod(path + "-shm", 0o444) == 0)
      if geteuid() != 0 {
        let words = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }.description
        #expect(
          words.contains("No row was changed, in the database's own file or in its log."),
          "it says: \(words)")
      }
      try #require(unsafe chmod(path + "-shm", 0o600) == 0)
      #expect(try await sums(ofDatabaseAt: path) == [7])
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

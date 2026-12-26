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
    try await db.closeWithEveryFileThere()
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
      try await db.closeWithEveryFileThere()
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path + "-journal"))
      try #require(unsafe chmod(path + "-journal", 0o444) == 0)
      #expect(try await sums(ofDatabaseAt: path) == [7])
    }
  }

  /// A database that is not in WAL, with the row 7, and the connection of another program that has it open. Its journal stays, as in the
  /// journal mode PERSIST, where `keepsItsJournal`.
  private func notInWAL(in folder: URL, keepsItsJournal: Bool = false) throws -> (
    path: String, other: OpaquePointer
  ) {
    let path = try realPath(folder) + "/app.db"
    let other = try unsafe otherConnection(
      path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
      running: """
        PRAGMA journal_mode = \(keepsItsJournal ? "PERSIST" : "DELETE");
        CREATE TABLE "t" ("x" INTEGER); INSERT INTO "t" VALUES (7)
        """)
    return unsafe (path, other)
  }

  /// What is at the path of a file that SQLite needs once the database is in WAL.
  enum BesideIt: String, CaseIterable, CustomTestStringConvertible {
    case logThatMayOnlyBeRead, sharedMemoryThatMayOnlyBeRead, sharedMemoryThatMayNotBeRead
    case sharedMemoryIsALink
    var testDescription: String { rawValue }

    var end: String { self == .logThatMayOnlyBeRead ? "-wal" : "-shm" }

    func befall(_ file: String) throws {
      if self == .sharedMemoryIsALink {
        try FileManager.default.createSymbolicLink(
          atPath: file, withDestinationPath: "elsewhere")
        return
      }
      try Data(count: 32768).write(to: URL(filePath: file))
      let mode: mode_t = self == .sharedMemoryThatMayNotBeRead ? 0 : 0o444
      try #require(unsafe chmod(file, mode) == 0)
    }

    func hindrance(at file: String) -> String {
      switch self {
      case .logThatMayOnlyBeRead, .sharedMemoryThatMayOnlyBeRead:
        "this process may read `\(file)` and not write it (Permission denied): "
      case .sharedMemoryThatMayNotBeRead:
        "this process may not read `\(file)` (Permission denied): "
      case .sharedMemoryIsALink: "a link is at `\(file)`, and SQLite follows none there: "
      }
    }
  }

  /// The open put it into WAL, and was refused after that: the program that has the database open could write nothing from then on.
  @Test(arguments: BesideIt.allCases)
  func aDatabaseThatIsNotInWALIsRefusedForWhatIsBesideItWithNoByteChanged(_ beside: BesideIt)
    async throws
  {
    try await withScratch { folder in
      let (path, other) = try unsafe notInWAL(in: folder)
      defer { unsafe sqlite3_close_v2(other) }
      try beside.befall(path + beside.end)
      let file = FileManager.default.contents(atPath: path)
      let isRefused = geteuid() != 0 || beside == .sharedMemoryIsALink
      if isRefused {
        let refused = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        #expect(
          refused.description.contains(
            "What hinders it: \(beside.hindrance(at: path + beside.end))"),
          "it says: \(refused)")
        #expect(FileManager.default.contents(atPath: path) == file)
        #expect(
          try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            == ["app.db", "app.db" + beside.end])
        // beside a log every program takes the database for one in WAL, whoever opened it before
        if beside.end == "-shm" {
          #expect(
            unsafe sqlite3_exec(other, "INSERT INTO \"t\" VALUES (8)", nil, nil, nil) == SQLITE_OK)
        }
      }
      try FileManager.default.removeItem(atPath: path + beside.end)
      #expect(try await sums(ofDatabaseAt: path) == [beside.end == "-shm" && isRefused ? 15 : 7])
    }
  }

  /// SQLite can write into a journal that is there, and so changed the file, and could not delete the journal after that.
  @Test(arguments: [false, true])
  func aDatabaseThatIsNotInWALIsRefusedForItsFolderWithNoByteChanged(_ isItsJournalThere: Bool)
    async throws
  {
    try await withScratch { folder in
      let home = folder.appending(path: "home")
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
      let (path, other) = try unsafe notInWAL(in: home, keepsItsJournal: isItsJournalThere)
      unsafe sqlite3_close_v2(other)
      let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
      #expect(names.contains("app.db-journal") == isItsJournalThere)
      let file = FileManager.default.contents(atPath: path)
      try #require(unsafe chmod(home.path, 0o500) == 0)
      // withScratch cannot delete it shut
      defer { #expect(unsafe chmod(home.path, 0o700) == 0) }
      if geteuid() != 0 {
        let refused = try #require(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        #expect(
          refused.description.hasSuffix(
            "What hinders it: this process may not make and delete files in the folder `\(try realPath(home))` (Permission denied), as SQLite does with a journal to put a database into WAL: give it the right to write in the folder"
          ), "it says: \(refused)")
        #expect(FileManager.default.contents(atPath: path) == file)
      }
      try #require(unsafe chmod(home.path, 0o700) == 0)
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

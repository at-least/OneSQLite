import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// What a file keeps of removed texts in its free space, and how a test makes and sees such a file with OneSQLiteTesting.
@Suite struct FreeSpaceTests {
  /// A note that stays, its id 1, and `count` after it that each begin with `textToForget`.
  private func notes(_ folder: URL, count: Int) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute(
        "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT NOT NULL) STRICT")
      try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES ('stays')")
      let filler = String(repeating: "x", count: 100)
      for _ in 0..<count {
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget + filler))")
      }
    }
    return db
  }

  private func freePages(of db: SQLiteDatabase) async throws -> Int {
    try await db.read { tx in try tx.oneValue("PRAGMA freelist_count") }
  }

  @Test func aTextAnotherSQLiteRemovedAndLeftInTheFileGoesWithAVacuumAndTheLogEmptied() async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let db = try await notes(folder, count: 1)
      let removed = try executeWithoutSecureDelete(
        "DELETE FROM \"notes\" WHERE \"id\" = \(2)", onDatabaseAt: path)
      #expect(removed == 1)
      try await db.emptyWriteAheadLog()
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == ["test.db"])
      try await db.vacuum()
      try await db.emptyWriteAheadLog()
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == [])
      try await db.closeWithEveryFileThere()
    }
  }

  /// README tells a caller so: a removed text stands in the free space of a page in use as in a free page, and a page this
  /// package freed holds zeros.
  @Test func theCountOfFreePagesDoesNotSayWhetherTheFileHoldsARemovedText() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let db = try await notes(folder, count: 1)
      try executeWithoutSecureDelete("DELETE FROM \"notes\" WHERE \"id\" > 1", onDatabaseAt: path)
      try await db.emptyWriteAheadLog()
      #expect(try await freePages(of: db) == 0)
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == ["test.db"])
      try await db.closeWithEveryFileThere()
    }
    try await withScratch { folder in
      let db = try await notes(folder, count: 300)
      try await db.write { tx in try tx.execute("DELETE FROM \"notes\" WHERE \"id\" > 1") }
      try await db.emptyWriteAheadLog()
      #expect(try await freePages(of: db) > 0)
      let path = folder.appending(path: "test.db").path
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == [])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func theFourFilesOfADatabaseAreSearchedAndNoOtherBesideThem() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let names = ["test.db", "test.db-wal", "test.db-shm", "test.db-journal"]
      for name in names + ["test.db-other"] {
        try Data("before \(textToForget) after".utf8).write(to: folder.appending(path: name))
      }
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == names)
    }
  }

  /// The file has 96 MB, all of them zeros that take no room on the disk, and the bound is a sixth of it.
  @Test func aFileFarLargerThanItsMemoryIsSearched() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let size = 96_000_000
      #expect(FileManager.default.createFile(atPath: path, contents: nil))
      #expect(unsafe truncate(path, off_t(size)) == 0)
      let measured = try await MeasuredRead("filesHolding", of: path)
      #expect(measured.count == 0)
      #expect(measured.kilobytesGrown < size / 1024 / 6)
    }
  }

  /// By the path of a link, or with a `/` at its end, no log stands under the path's own name: SQLite's is beside the file
  /// it opened.
  @Test(arguments: ["link.db", "test.db/", "missing/../test.db"])
  func aRemovedTextInTheLogIsFoundByEachPathThatSQLiteOpensTheDatabaseBy(_ name: String)
    async throws
  {
    try await withScratch { folder in
      let own = folder.appending(path: "test.db").path
      try FileManager.default.createSymbolicLink(
        atPath: folder.appending(path: "link.db").path, withDestinationPath: "test.db")
      try await freshDatabase(folder).closeWithEveryFileThere()
      let path = folder.path + "/" + name
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
      }
      try await db.write { tx in try tx.execute("DELETE FROM \"notes\"") }
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == ["test.db-wal"])
      #expect(try filesHolding(textToForget, ofDatabaseAt: own) == ["test.db-wal"])
      try await db.closeWithEveryFileThere()
    }
  }

  // Apple's file systems take no name that is not UTF-8
  #if os(Linux)
    /// A String of the target's bytes names another file, where nothing is.
    @Test func aTextIsFoundBesideTheTargetOfALinkWhoseNameIsNotUTF8() async throws {
      try await withScratch { folder in
        let link = folder.appending(path: "link.db").path
        let linked = unsafe symlink([CChar(bitPattern: 0xE9)] + ".db".utf8CString, link)
        try #require(linked == 0, "errno \(errno) as the link was made")
        let db = try SQLiteDatabase(path: link, file: .madeIfMissing)
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT NOT NULL) STRICT")
          try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
        }
        #expect(try filesHolding(textToForget, ofDatabaseAt: link) == ["\u{FFFD}.db-wal"])
        try await db.closeWithEveryFileThere()
      }
    }
  #endif

  @Test func aSearchThatWouldFindNothingWhateverTheFilesHoldIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let path = folder.appending(path: "test.db").path
      let empty = #expect(throws: SQLiteTestingError.self) {
        try filesHolding("", ofDatabaseAt: path)
      }
      #expect(
        empty?.description
          == "filesHolding(_:ofDatabaseAt:) was given an empty text, which no search finds: give the words to look for"
      )
      let loop = folder.appending(path: "loop.db").path
      try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: "loop.db")
      for noFilesName in [path + "\0", loop] {
        let refused = #expect(throws: SQLiteTestingError.self) {
          try filesHolding("a", ofDatabaseAt: noFilesName)
        }
        #expect(
          refused?.description
            == "filesHolding(_:ofDatabaseAt:) was given the path \(noFilesName.debugDescription), of which SQLite makes the name of no file, as it is empty, holds a NUL or is too long, as a link on the way leads back to itself, as a folder on the way is a file or one this process may not search, or as the path is relative and the folder this process runs in was deleted: give the path the database was opened with, mend such a link, and let this process search the folders"
        )
      }
      let folderThere = #expect(throws: SQLiteTestingError.self) {
        try filesHolding("a", ofDatabaseAt: folder.path)
      }
      #expect(
        folderThere?.description.hasSuffix(
          ": a database's file and the three beside it are files on disk, so look at what is there")
          == true, "it says: \(folderThere.map { "\($0)" } ?? "nothing")")
      let absent = folder.appending(path: "tset.db").path
      let absentLog = try realPath(folder) + "/tset.db-wal"
      let missing = #expect(throws: SQLiteTestingError.self) {
        try filesHolding("a", ofDatabaseAt: absent)
      }
      #expect(
        missing?.description
          == "filesHolding(_:ofDatabaseAt:) found no file at `\(absent)`: give the path the database was opened with"
      )
      #expect(throws: SQLiteError.noFile(path: absent, log: absentLog)) {
        try executeWithoutSecureDelete("DELETE FROM \"t\"", onDatabaseAt: absent)
      }
      try await db.closeWithEveryFileThere()
    }
  }
}

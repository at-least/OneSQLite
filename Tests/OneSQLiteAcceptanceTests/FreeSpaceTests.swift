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
    let pages: Int? = try await db.read { tx in try tx.value("PRAGMA freelist_count") }
    return try #require(pages)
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
      await db.close()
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
      await db.close()
    }
    try await withScratch { folder in
      let db = try await notes(folder, count: 300)
      try await db.write { tx in try tx.execute("DELETE FROM \"notes\" WHERE \"id\" > 1") }
      try await db.emptyWriteAheadLog()
      #expect(try await freePages(of: db) > 0)
      let path = folder.appending(path: "test.db").path
      #expect(try filesHolding(textToForget, ofDatabaseAt: path) == [])
      await db.close()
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
      let absent = folder.appending(path: "tset.db").path
      let missing = #expect(throws: SQLiteTestingError.self) {
        try filesHolding("a", ofDatabaseAt: absent)
      }
      #expect(
        missing?.description
          == "filesHolding(_:ofDatabaseAt:) found no file at `\(absent)`: give the path the database was opened with"
      )
      #expect(throws: SQLiteError.noFile(path: absent)) {
        try executeWithoutSecureDelete("DELETE FROM \"t\"", onDatabaseAt: absent)
      }
      await db.close()
    }
  }
}

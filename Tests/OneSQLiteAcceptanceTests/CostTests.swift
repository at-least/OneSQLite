import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite struct CostTests {
  /// The log grows by each page written while it is shorter than the 1000 pages SQLite empties it at.
  @Test func thePagesCountedAreThoseTheLogGrewBy() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      func logSize() throws -> Int64 {
        let log = folder.appending(path: "test.db-wal").path
        let size = try FileManager.default.attributesOfItem(atPath: log)[.size] as? NSNumber
        return try #require(size).int64Value
      }
      let pageSize = try await db.read { tx in
        let size: Int64? = try tx.value("PRAGMA page_size")
        return try #require(size)
      }
      let pagesBefore = try await db.pagesWritten()
      let sizeBefore = try logSize()
      try await db.write { tx in
        for n in 1...5_000 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))") }
      }
      let pages = try await db.pagesWritten() - pagesBefore
      #expect(pages > 10, "5000 rows took \(pages) pages")
      #expect(pages * (pageSize + 24) == (try logSize()) - sizeBefore)
      _ = try await rowCountOfT(in: db)
      let afterARead = try await db.pagesWritten() - pagesBefore
      #expect(afterARead == pages, "a read and a count wrote \(afterARead - pages) pages")
    }
  }

  @Test func totalChangesReadInAWriteCountsEveryRowEarlierWritesChangedATriggersIncluded()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"logged\" AFTER INSERT ON \"t\" BEGIN INSERT INTO \"log\" (\"x\") VALUES (NEW.\"x\"); END"
        )
      }
      func totalChanges() async throws -> Int64 {
        try await db.write { tx in
          let total: Int64? = try tx.value("SELECT total_changes()")
          return try #require(total)
        }
      }
      let before = try await totalChanges()
      let pagesBefore = try await db.pagesWritten()
      #expect(try await totalChanges() == before)
      #expect(try await db.pagesWritten() == pagesBefore, "reading the count wrote pages")
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)") }
      #expect(try await totalChanges() - before == 6)
      let ofAReader: Int64? = try await db.read { tx in try tx.value("SELECT total_changes()") }
      #expect(ofAReader == 0)
    }
  }

  @Test func totalChangesReadTwiceInAWriteCountsTheRowsItsStatementsTouchedAndNoChangeOfTheSchema()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let counts: [Int64] = try await db.write { tx in
        func totalChanges() throws -> Int64 {
          let total: Int64? = try tx.value("SELECT total_changes()")
          return try #require(total)
        }
        var counts = [try totalChanges()]
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
        counts.append(try totalChanges())
        try tx.execute("UPDATE \"t\" SET \"x\" = \"x\"")
        counts.append(try totalChanges())
        try tx.execute("DELETE FROM \"t\" WHERE \"x\" = 9")
        counts.append(try totalChanges())
        try tx.execute("CREATE TABLE \"u\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute("DROP TABLE \"u\"")
        try tx.execute("PRAGMA user_version = 7")
        counts.append(try totalChanges())
        return counts
      }
      let added = zip(counts.dropFirst(), counts).map { $0 - $1 }
      #expect(
        added == [3, 3, 0, 0],
        "an INSERT of 3, an UPDATE of 3 to what they were, a DELETE of none, the schema: \(added)")
    }
  }

  /// The keys of a refused statement are read with the write lock held, for an error a caller may expect. Each bound is some
  /// times what the fastest of ten took in a debug build, 4 ms where each table refers to two others and 40 where all refer
  /// to one: less than it takes to read the two tables of every key anew, or to compare each key with every write.
  @Test(
    arguments: [
      (400, false, "INSERT INTO \"t100\" (\"a\") VALUES (9)", 2, .milliseconds(30)),
      (800, true, "DELETE FROM \"t0\"", 1, .milliseconds(160)),
    ] as [(Int, Bool, SQL, Int, Duration)])
  func aRefusalByAForeignKeyAmongHundredsOfTablesTakesMilliseconds(
    _ tables: Int, _ allReferToOne: Bool, _ statement: SQL, _ keys: Int, _ bound: Duration
  ) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t0\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        for n in 1..<tables {
          try tx.execute(
            """
            CREATE TABLE \(identifier: "t\(n)") ("id" INTEGER PRIMARY KEY, \
            "a" INTEGER REFERENCES \(identifier: "t\(allReferToOne ? 0 : n - 1)") ("id") ON DELETE SET NULL, \
            "b" INTEGER REFERENCES \(identifier: "t\(allReferToOne ? 1 : n / 2)") ON DELETE CASCADE, "c" TEXT) STRICT
            """)
        }
        try tx.execute("CREATE TABLE \"last\" (\"a\" INTEGER REFERENCES \"t0\" (\"id\")) STRICT")
        try tx.execute("INSERT INTO \"t0\" (\"id\") VALUES (1)")
        try tx.execute("INSERT INTO \"last\" (\"a\") VALUES (1)")
      }
      let times = try await db.write { tx in
        try (0..<10).map { _ in
          var refused: SQLiteError?
          let time = ContinuousClock().measure {
            do throws(SQLiteError) { try tx.execute(statement) } catch { refused = error }
          }
          guard case .constraint(let failure) = refused else { throw try #require(refused) }
          #expect(failure.foreignKeys.count == keys)
          return time
        }
      }
      let fastest = try #require(times.min())
      #expect(fastest < bound, "the fastest of ten refusals took \(fastest)")
    }
  }
}

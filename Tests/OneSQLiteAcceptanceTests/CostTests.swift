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

  /// What `execute` returned for a statement, and by how much `total_changes()` grew.
  private struct Counts: Equatable {
    let changed: Int
    let counted: Int64
  }
  private static func counts(of sql: SQL, _ tx: SQLiteWriteTx) throws -> Counts {
    func totalChanges() throws -> Int64 {
      let total: Int64? = try tx.value("SELECT total_changes()")
      return try #require(total)
    }
    let before = try totalChanges()
    let changed = try tx.execute(sql)
    return Counts(changed: changed, counted: try totalChanges() - before)
  }

  private static func makeParentsAndChildren(_ tx: SQLiteWriteTx) throws {
    try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
    try tx.execute(
      """
      CREATE TABLE "children" ("parent" INTEGER REFERENCES "parents" ("id") DEFERRABLE INITIALLY DEFERRED) STRICT
      """)
    try tx.execute("INSERT INTO \"parents\" (\"id\") VALUES (1), (2), (3)")
  }

  /// SQLite deletes the rows of such a table before it drops it, and counts them.
  @Test func aDropOfATableThatAForeignKeyRefersToChangesNoRowsThoughTotalChangesCountsThem()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let dropped = try await db.write { tx in
        try Self.makeParentsAndChildren(tx)
        return try Self.counts(of: "DROP TABLE \"parents\"", tx)
      }
      #expect(dropped == Counts(changed: 0, counted: 3))
    }
  }

  /// So it does with those of one that has a deferred key, while a deferred reference of any table is broken: the drop may
  /// be what mends it.
  @Test(arguments: ["children", "others"])
  func aDropWhileADeferredReferenceIsBrokenChangesNoRowsThoughTotalChangesCountsThem(
    _ broken: String
  )
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let dropped = try await db.write { tx in
        try Self.makeParentsAndChildren(tx)
        try tx.execute(
          """
          CREATE TABLE "others" ("parent" INTEGER REFERENCES "parents" ("id") DEFERRABLE INITIALLY DEFERRED) STRICT
          """)
        try tx.execute("INSERT INTO \"children\" (\"parent\") VALUES (1), (2)")
        try tx.execute("INSERT INTO \(identifier: broken) (\"parent\") VALUES (9)")
        let dropped = try Self.counts(of: "DROP TABLE \"children\"", tx)
        // so that the write can commit
        try tx.execute("DELETE FROM \"others\"")
        return dropped
      }
      #expect(dropped == Counts(changed: 0, counted: broken == "children" ? 3 : 2))
    }
  }

  @Test func aDropWithoutForeignKeysIsCountedByNeither() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let dropped = try await db.writeWithoutForeignKeys { tx in
        try Self.makeParentsAndChildren(tx)
        return try Self.counts(of: "DROP TABLE \"parents\"", tx)
      }
      #expect(dropped == Counts(changed: 0, counted: 0))
    }
  }

  @Test func whatChangesTheSchemaChangesNoRowsThoughAFullTextIndexWritesItsOwn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let making: [SQL] = [
        "CREATE VIRTUAL TABLE \"found\" USING fts5(\"words\")",
        "ALTER TABLE \"found\" RENAME TO \"sought\"",
        "CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"",
      ]
      let others: [SQL] = [
        "DROP TABLE \"sought\"",
        "CREATE INDEX \"byX\" ON \"t\" (\"x\")",
        "ANALYZE",
        "ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER",
        "ALTER TABLE \"t\" DROP COLUMN \"y\"",
        "CREATE TABLE \"copy\" AS SELECT \"x\" FROM \"t\"",
        "DROP TABLE \"copy\"",
        "DROP INDEX \"byX\"",
        "REINDEX",
        "PRAGMA user_version = 3",
      ]
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)")
        for (n, sql) in making.enumerated() {
          // which the index keeps in memory, and writes at the next change of the schema
          if n > 0 {
            try tx.execute(
              "INSERT INTO \(identifier: n == 1 ? "found" : "sought") (\"words\") VALUES ('a'), ('b')"
            )
          }
          let counts = try Self.counts(of: sql, tx)
          #expect(counts.changed == 0, "\(sql.text)")
          #expect(counts.counted > 0, "\(sql.text)")
        }
        for sql in others {
          #expect(try Self.counts(of: sql, tx) == Counts(changed: 0, counted: 0), "\(sql.text)")
        }
      }
    }
  }

  /// Where statistics are there already, SQLite asks leave first to delete those of the table or index named: a write of
  /// rows by its kind, and not one of the caller's.
  @Test func anANALYZEAfterAnEarlierOneChangesNoRowsThoughAFullTextIndexWritesItsOwn() async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let analyzing: [(sql: SQL, theIndexWrites: Bool)] = [
        ("ANALYZE \"t\"", true), ("ANALYZE \"byX\"", true), ("ANALYZE main.\"t\"", true),
        ("REINDEX \"t\"", true), ("REINDEX \"byX\"", true), ("REINDEX", true), ("ANALYZE", false),
        ("ANALYZE \"shown\"", false),
        ("ANALYZE \"found\"", false), ("ANALYZE \"sqlite_schema\"", false),
      ]
      try await db.write { tx in
        try tx.execute("CREATE INDEX \"byX\" ON \"t\" (\"x\")")
        try tx.execute("CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute("CREATE VIRTUAL TABLE \"found\" USING fts5(\"words\")")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)")
        try tx.execute("ANALYZE")
      }
      for (sql, theIndexWrites) in analyzing {
        let counts = try await db.write { tx in
          try tx.execute("INSERT INTO \"found\" (\"words\") VALUES ('a'), ('b'), ('c')")
          return try Self.counts(of: sql, tx)
        }
        #expect(counts.changed == 0, "\(sql.text)")
        #expect((counts.counted > 0) == theIndexWrites, "\(sql.text)")
      }
    }
  }

  @Test func aDeleteOfTheStatisticsByTheCallerIsCounted() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let deleted = try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)")
        try tx.execute("ANALYZE")
        return try tx.execute("DELETE FROM \"sqlite_stat1\" WHERE \"tbl\" = 't'")
      }
      #expect(deleted == 1)
    }
  }
}

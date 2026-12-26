import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct ForEachRowTests {
  private static let all: SQL = "SELECT \"x\" FROM \"t\" ORDER BY \"x\""

  /// `t` holds 1, 2 and 3, and `log` nothing.
  private func database(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3), (1), (2)")
      try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER UNIQUE) STRICT")
    }
    return db
  }

  @Test func eachRowComesOnceInTheOrderOfTheStatementInAReadAndInAWrite() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let body: @Sendable (SQLiteReadTx) throws -> [Int64] = { tx in
        var seen: [Int64] = []
        try tx.forEachRow("SELECT \"x\" FROM \"t\" WHERE \"x\" > \(1) ORDER BY \"x\"") { row in
          seen.append(try row["x"])
        }
        try tx.forEachRow("SELECT \"x\" FROM \"t\" WHERE \"x\" > \(9)") { _ in seen.append(-1) }
        return seen
      }
      #expect(try await db.read(body) == [2, 3])
      #expect(try await db.write { tx in try body(tx) } == [2, 3])
    }
  }

  /// SQLite has made every change before the first row, so what the closure writes meets none of the rows still to come.
  @Test func theRowsOfAReturningComeEachOnceThoughTheClosureWritesToTheSameTable() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let seen = try await db.write { tx in
        var seen: [Int64] = []
        try tx.forEachRow("UPDATE \"t\" SET \"x\" = \"x\" * 10 RETURNING \"x\"") { row in
          let x: Int64 = try row["x"]
          seen.append(x)
          #expect(try tx.rows("SELECT 1 FROM \"t\" WHERE \"x\" < 10").isEmpty)
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x + 1))")
        }
        return seen.sorted()
      }
      #expect(seen == [10, 20, 30])
      let left: [Int64] = try await db.read { tx in try tx.values(Self.all) }
      #expect(left == [10, 11, 20, 21, 30, 31])
    }
  }

  /// The statement has not ended, though it has made its changes.
  @Test func aDropInTheClosureOfAReturningIsRefusedUntilTheCallHasReturned() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        for drop: SQL in ["DROP TABLE \"log\"", "DROP TABLE \"t\""] {
          let refused = #expect(throws: SQLiteError.self) {
            try tx.forEachRow("INSERT INTO \"t\" (\"x\") VALUES (4), (5) RETURNING \"x\"") { _ in
              try tx.execute(drop)
            }
          }
          #expect(
            refused?.description.hasSuffix(
              "; a tx.forEachRow of this transaction still reads: run this statement once it has returned"
            ) == true, "\(refused.map { "\($0)" } ?? "nothing")")
          try tx.execute(drop)
        }
      }
    }
  }

  private struct Enough: Error {}

  /// SQLite drops no table while a statement still reads: the DROP shows that the statement was let go.
  @Test func whatTheClosureThrowsLeavesTheCallAndTheTransactionGoesOn() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        var seen: [Int64] = []
        #expect(throws: Enough.self) {
          try tx.forEachRow(Self.all) { row in
            seen.append(try row["x"])
            if seen.count == 2 { throw Enough() }
          }
        }
        try tx.forEachRow(Self.all) { row in seen.append(try row["x"]) }
        #expect(seen == [1, 2, 1, 2, 3], "two rows, and then all from the first")
        try tx.execute("DROP TABLE \"t\"")
      }
      await #expect(throws: Enough.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"log\" (\"x\") VALUES (1)")
          try tx.forEachRow("SELECT \"x\" FROM \"log\"") { _ in throw Enough() }
        }
      }
      let written: Int64 = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"log\"")
      }
      #expect(written == 0, "the error that left the body rolled it back")
    }
  }

  /// The same text has a statement of its own inside, with its own values and its own place among the rows.
  @Test func theClosureRunsOtherStatementsAndTheSameOneAgain() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let body: @Sendable (SQLiteReadTx) throws -> [String] = { tx in
        func from(_ least: Int64) -> SQL {
          "SELECT \"x\" FROM \"t\" WHERE \"x\" >= \(least) ORDER BY \"x\""
        }
        var seen: [String] = []
        try tx.forEachRow(from(1)) { outer in
          let x: Int64 = try outer["x"]
          let taken: [Int64] = try tx.values(from(x))
          var given: [Int64] = []
          try tx.forEachRow(from(x)) { inner in given.append(try inner["x"]) }
          let largest: Int64 = try tx.oneValue("SELECT max(\"x\") FROM \"t\"")
          seen.append("\(x): \(taken) \(given) \(largest)")
        }
        return seen
      }
      let want = ["1: [1, 2, 3] [1, 2, 3] 3", "2: [2, 3] [2, 3] 3", "3: [3] [3] 3"]
      #expect(try await db.read(body) == want)
      #expect(try await db.write { tx in try body(tx) } == want)
      #expect(try await db.write { tx in try body(tx) } == want, "by the statements kept since")
    }
  }

  /// A connection keeps 128 statements and drops the one used longest ago, which the outer one is by then.
  @Test func moreStatementsThanAConnectionKeepsRunForOneRow() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let seen: [Int64] = try await db.read { tx in
        var seen: [Int64] = []
        try tx.forEachRow(Self.all) { row in
          for n in 0..<200 { _ = try tx.rows("SELECT \(literal: n) AS \"n\"") }
          seen.append(try row["x"])
        }
        return seen
      }
      #expect(seen == [1, 2, 3])
    }
  }

  @Test func theClosureWritesToATableThatIsNotRead() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let copied: [Int64] = try await db.write { tx in
        try tx.forEachRow(Self.all) { row in
          try tx.execute("INSERT INTO \"log\" (\"x\") VALUES (\(try row["x"] as Int64))")
        }
        return try tx.values("SELECT \"x\" FROM \"log\" ORDER BY \"x\"")
      }
      #expect(copied == [1, 2, 3])
    }
  }

  /// Each write to `t`, by the way that it takes there.
  static let writes: [(way: String, read: SQL, write: @Sendable (SQLiteWriteTx) throws -> Void)] = [
    ("an INSERT", all, { try $0.execute("INSERT INTO \"t\" (\"x\") VALUES (4)") }),
    ("an UPDATE", all, { try $0.execute("UPDATE \"T\" SET \"x\" = \"x\" + 10") }),
    ("a DELETE", all, { try $0.execute("DELETE FROM \"t\" WHERE \"x\" = 3") }),
    ("tx.insert", all, { try $0.insert("INSERT INTO \"t\" (\"x\") VALUES (4)") }),
    ("a RETURNING", all, { _ = try $0.rows("DELETE FROM \"t\" RETURNING \"x\"") }),
    ("a DROP", all, { try $0.execute("DROP TABLE \"t\"") }),
    ("a rename", all, { try $0.execute("ALTER TABLE \"t\" RENAME TO \"renamed\"") }),
    ("a column's rename", all, { try $0.execute("ALTER TABLE \"t\" RENAME \"x\" TO \"y\"") }),
    ("a trigger", all, { try $0.execute("INSERT INTO \"fires\" (\"x\") VALUES (4)") }),
    ("a foreign key's action", all, { try $0.execute("DELETE FROM \"parents\"") }),
    (
      "a write to what a view reads", "SELECT \"x\" FROM \"shown\"",
      { try $0.execute("DELETE FROM \"t\"") }
    ),
    (
      "a write to what is only counted",
      "SELECT 1 AS \"x\" FROM \"log\" WHERE (SELECT count(*) FROM \"t\") > 0",
      { try $0.execute("DELETE FROM \"t\"") }
    ),
    (
      "a write inside a forEachRow of another table", all,
      { tx in
        try tx.forEachRow("SELECT \"x\" FROM \"log\"") { _ in try tx.execute("DELETE FROM \"t\"") }
      }
    ),
  ]

  @Test(arguments: writes.map(\.way))
  func aWriteToATableThatIsReadIsRefusedWithNothingOfItRun(_ way: String) async throws {
    let (_, read, write) = try #require(Self.writes.first { $0.way == way })
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"log\" (\"x\") VALUES (7)")
        try tx.execute("CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute("CREATE TABLE \"fires\" (\"x\" INTEGER) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"fired\" AFTER INSERT ON \"fires\" BEGIN DELETE FROM \"t\"; END")
        try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "ALTER TABLE \"t\" ADD COLUMN \"parent\" INTEGER REFERENCES \"parents\" ON DELETE CASCADE"
        )
      }
      try await db.write { tx in
        var rows = 0
        let refused = #expect(throws: SQLiteError.self) {
          try tx.forEachRow(read) { _ in
            rows += 1
            try write(tx)
          }
        }
        guard case .writeOfWhatIsRead(_, let table, read.text) = refused else {
          Issue.record(
            "\(way) in the closure of forEachRow threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.writeOfWhatIsRead with readBy \(read.text)"
          )
          return
        }
        #expect(table?.lowercased() == "t")
        #expect(rows == 1)
        let left: [Int64] = try tx.values(Self.all)
        #expect(left == [1, 2, 3])
        // and once the call has returned it runs
        try write(tx)
      }
    }
  }

  /// None of these is a write to a table that has the rows, and each is refused by the name that is read.
  @Test(arguments: [
    ("SELECT \"x\" FROM \"shown\"", "DROP VIEW \"shown\"", "shown"),
    (
      "SELECT 1 FROM \"SQLITE_schema\"", "CREATE TABLE \"u\" (\"x\" INTEGER) STRICT",
      "sqlite_master"
    ),
    // the trigger of the view writes to a table that is not read: refused all the same, as every write to a name that is read
    ("SELECT \"x\" FROM \"shown\"", "INSERT INTO \"shown\" (\"x\") VALUES (9)", "shown"),
  ])
  func aChangeOfAViewOrOfTheSchemaThatIsReadIsRefused(
    _ read: String, _ write: String, _ table: String
  ) async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        try tx.execute("CREATE VIEW \"shown\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute(
          "CREATE TRIGGER \"kept\" INSTEAD OF INSERT ON \"shown\" BEGIN INSERT INTO \"log\" VALUES (new.\"x\"); END"
        )
        let (read, write) = (SQL(trusted: read), SQL(trusted: write))
        #expect(
          throws: SQLiteError.writeOfWhatIsRead(sql: write.text, table: table, readBy: read.text)
        ) {
          try tx.forEachRow(read) { _ in try tx.execute(write) }
        }
        try tx.execute(write)
      }
    }
  }

  /// SQLite names no table that a PRAGMA reads. Each row that this one reports was moved behind the last here, and so came
  /// again without an end.
  @Test func everyWriteIsRefusedWhileAPragmaGivesTheRows() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.writeWithoutForeignKeys { tx in
        try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"children\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER REFERENCES \"parents\") STRICT"
        )
        try tx.execute("INSERT INTO \"children\" (\"parent\") VALUES (7), (8)")
        let check: SQL = "PRAGMA foreign_key_check"
        var rows = 0
        let move: SQL = "UPDATE \"children\" SET \"id\" = \"id\" + 10 WHERE \"id\" = 1"
        #expect(
          throws: SQLiteError.writeOfWhatIsRead(
            sql: move.text, table: nil, readBy: check.text)
        ) {
          try tx.forEachRow(check) { _ in
            rows += 1
            try tx.execute(move)
          }
        }
        #expect(rows == 1)
        try tx.execute("DELETE FROM \"children\"")
      }
    }
  }

  /// 20 tables that the closure reads, each with a trigger by which an INSERT into it changes all others: one table chosen at
  /// random is the right one for one INSERT in 20.
  @Test func aWriteOfSeveralTablesThatAreReadNamesTheOneOfTheStatementAndElseTheFirstByName()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      // by the bytes, B is before a
      let names = (0..<10).flatMap { ["a\($0)", "B\($0)"] }.shuffled()
      try await db.write { tx in
        for name in names + ["outside", "Outside too"] {
          try tx.execute("CREATE TABLE \(identifier: name) (\"x\" INTEGER NOT NULL) STRICT")
        }
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        for name in names + ["outside", "Outside too"] {
          let updates = names.filter { $0 != name }.map { "UPDATE \"\($0)\" SET \"x\" = 1;" }
          try tx.execute(
            SQL(
              trusted:
                "CREATE TRIGGER \"of \(name)\" AFTER INSERT ON \"\(name)\" BEGIN \(updates.joined(separator: " ")) END"
            ))
        }
        let read = SQL(
          trusted: "SELECT \"x\" FROM \"t\""
            + names.map { " UNION ALL SELECT \"x\" FROM \"\($0)\"" }.joined())
        for name in names + ["outside", "Outside too"] {
          let write: SQL = "INSERT INTO \(identifier: name) (\"x\") VALUES (2)"
          #expect(
            throws: SQLiteError.writeOfWhatIsRead(
              sql: write.text, table: names.contains(name) ? name : "B0", readBy: read.text)
          ) {
            try tx.forEachRow(read) { _ in try tx.execute(write) }
          }
        }
      }
      try await db.closeWithEveryFileThere()
    }
  }

  /// The first write of each is one of the schema's own table. A DROP TABLE writes to `children` too, by the key's action, and that
  /// name is before `parents`, as `sqlite_master` is before `t`.
  @Test(arguments: [
    (
      "SELECT \"id\" FROM \"parents\" UNION ALL SELECT \"id\" FROM \"children\"",
      "DROP TABLE \"parents\"", "parents"
    ),
    (
      "SELECT \"x\" FROM \"t\" UNION ALL SELECT \"rootpage\" FROM \"sqlite_schema\"",
      "ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER", "t"
    ),
    (
      "SELECT \"x\" FROM \"v\" UNION ALL SELECT \"rootpage\" FROM \"sqlite_schema\"",
      "DROP VIEW \"v\"", "v"
    ),
    (
      "SELECT \"text\" FROM \"words\" UNION ALL SELECT \"rootpage\" FROM \"sqlite_schema\"",
      "DROP TABLE \"words\"", "words"
    ),
    // the view that is dropped is not read
    ("SELECT \"rootpage\" FROM \"sqlite_schema\"", "DROP VIEW \"v\"", "sqlite_master"),
  ])
  func aDropOrAnAlterationWhileSeveralTablesThatItWritesAreReadNamesItsOwn(
    _ read: String, _ write: String, _ table: String
  ) async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute("CREATE VIEW \"v\" AS SELECT \"x\" FROM \"t\"")
        try tx.execute("CREATE VIRTUAL TABLE \"words\" USING fts5(\"text\")")
        let (read, write) = (SQL(trusted: read), SQL(trusted: write))
        #expect(
          throws: SQLiteError.writeOfWhatIsRead(sql: write.text, table: table, readBy: read.text)
        ) {
          try tx.forEachRow(read) { _ in try tx.execute(write) }
        }
        try tx.execute(write)
      }
      try await db.closeWithEveryFileThere()
    }
  }

  /// By the parse alone it is the table's name: what the documentation names, with its way out.
  @Test func aWriteToTheTableWhoseNameAMaterializedCTEHasIsRefusedAndRunsByAnotherName()
    async throws
  {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        func reading(_ name: SQL) -> SQL {
          "WITH \(sql: name) AS MATERIALIZED (SELECT 1 AS \"x\" UNION ALL SELECT 2) SELECT 1 FROM \(sql: name)"
        }
        let write: SQL = "INSERT INTO \"t\" (\"x\") VALUES (4)"
        #expect(
          throws: SQLiteError.writeOfWhatIsRead(
            sql: write.text, table: "t", readBy: reading("\"t\"").text)
        ) {
          try tx.forEachRow(reading("\"t\"")) { _ in try tx.execute(write) }
        }
        try tx.forEachRow(reading("\"other\"")) { _ in try tx.execute(write) }
      }
      #expect(try await rowCountOfT(in: db) == 5)
    }
  }

  /// SQLite names no table that an FTS5 index reads by itself, and a program that marks what a search found may write to the
  /// one that has the texts.
  @Test func theClosureMarksInTheTextsTableWhatTheIndexOfItFinds() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let (found, marked): ([Int64], [Int64]) = try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT, \"seen\" INTEGER) STRICT"
        )
        try tx.execute(
          "CREATE VIRTUAL TABLE \"index\" USING fts5(\"body\", content='notes', content_rowid='id')"
        )
        try tx.execute(
          "INSERT INTO \"notes\" (\"body\") VALUES ('a boat'), ('a tree'), ('one boat')")
        try tx.execute("INSERT INTO \"index\" (\"index\") VALUES ('rebuild')")
        var found: [Int64] = []
        try tx.forEachRow(
          "SELECT rowid AS \"id\", \"body\" FROM \"index\" WHERE \"index\" MATCH 'boat'"
        ) { row in
          let id: Int64 = try row["id"]
          found.append(id)
          try tx.execute("UPDATE \"notes\" SET \"seen\" = 1 WHERE \"id\" = \(id)")
        }
        return (
          found, try tx.values("SELECT \"id\" FROM \"notes\" WHERE \"seen\" = 1 ORDER BY \"id\"")
        )
      }
      #expect(found == [1, 3])
      #expect(marked == [1, 3])
    }
  }

  /// The INSERT touched nothing that is read, until the trigger that the closure made.
  @Test func aTriggerMadeByTheClosureCountsFromTheNextWriteOn() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let logging: SQL = "INSERT INTO \"log\" (\"x\") VALUES (NULL)"
      try await db.write { tx in
        var rows = 0
        #expect(
          throws: SQLiteError.writeOfWhatIsRead(
            sql: logging.text, table: "t", readBy: Self.all.text)
        ) {
          try tx.forEachRow(Self.all) { _ in
            rows += 1
            try tx.execute(logging)
            if rows == 2 {
              try tx.execute(
                "CREATE TRIGGER \"fired\" AFTER INSERT ON \"log\" BEGIN DELETE FROM \"t\"; END")
            }
          }
        }
        #expect(rows == 3)
      }
    }
  }

  @Test func aDropOfAnotherTableIsRefusedBySQLiteAndToldToWait() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      try await db.write { tx in
        let refused = #expect(throws: SQLiteError.self) {
          try tx.forEachRow(Self.all) { _ in try tx.execute("DROP TABLE \"log\"") }
        }
        #expect(
          refused?.description
            == "SQLite failed (6): database table is locked, for `DROP TABLE \"log\"`; a tx.forEachRow of this transaction still reads: run this statement once it has returned"
        )
        try tx.execute("DROP TABLE \"log\"")
      }
    }
  }

  /// SQLite goes on giving rows of a transaction that it rolled back.
  @Test func noFurtherRowComesOnceSQLiteRolledTheTransactionBack() async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let rows = Counter()
      await #expect(throws: SQLiteError.rolledBack(sql: Self.all.text)) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"log\" (\"x\") VALUES (1)")
          try tx.forEachRow(Self.all) { _ in
            rows.add()
            #expect(throws: SQLiteError.self) {
              try tx.execute("INSERT OR ROLLBACK INTO \"log\" (\"x\") VALUES (1)")
            }
          }
        }
      }
      #expect(rows.now == 1)
    }
  }

  @Test(arguments: [
    "DELETE FROM \"t\" RETURNING \"x\"", "CREATE TABLE \"u\" (\"x\")", "SELECT ?1",
    "SELECT 1; SELECT 2",
    "", "COMMIT", "PRAGMA foreign_keys = OFF", "SELECT \"y\" FROM \"t\"",
    "SELECT CAST(x'FF' AS TEXT) AS \"x\"", "SELECT abs(-9223372036854775808)",
  ])
  func eachRefusalOfRowsIsOneOfForEachRowToo(_ text: String) async throws {
    try await withScratch { folder in
      let db = try await database(folder)
      let sql = SQL(trusted: text)
      let (ofRows, ofForEachRow) = try await db.read { tx in
        (
          #expect(throws: SQLiteError.self) { try tx.rows(sql) },
          #expect(throws: SQLiteError.self) { try tx.forEachRow(sql) { _ in } }
        )
      }
      #expect(ofForEachRow == ofRows)
    }
  }
}

/// Apart from the others for its limit: it writes 96 MB, reads them in two programs and deletes them in a third, and how long
/// that lasts is the disk's to say.
@Suite(.timeLimit(.minutes(10))) struct ForEachRowMemoryTests {
  /// The table has 96 MB, and the bound is a sixth of it.
  @Test func aTableFarLargerThanItsMemoryIsReadByForEachRowAndNotByRows() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let (rows, size) = (12_000, 8000)
      try await db.write { tx in
        try tx.execute("DROP TABLE \"t\"")
        try tx.execute("CREATE TABLE \"t\" (\"data\" BLOB NOT NULL) STRICT")
        try tx.execute(
          "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < \(rows)) INSERT INTO \"t\" SELECT randomblob(\(size)) FROM \"c\""
        )
      }
      try await db.closeWithEveryFileThere()
      func kilobytesGrown(by call: String) async throws -> Int {
        let measured = try await MeasuredRead(
          call, of: folder.appending(path: "test.db").path)
        try #require(measured.count == rows * size, "the bytes that \(call) read")
        return measured.kilobytesGrown
      }
      let bound = rows * size / 1024 / 6
      #expect(try await kilobytesGrown(by: "rows") > bound)
      #expect(try await kilobytesGrown(by: "forEachRow") < bound)
      // the last, as it deletes the rows
      #expect(try await kilobytesGrown(by: "forEachRowReturned") < bound)
    }
  }
}

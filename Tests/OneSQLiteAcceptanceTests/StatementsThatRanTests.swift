import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// The lines of a plan that can be of a table read whole. Excused are a table that stays small, and a list of the call's own.
func wholeReads(in plan: [String]) -> [String] {
  let excused: Set = [
    "SCAN settings", "SCAN json_each VIRTUAL TABLE INDEX 1:",
    "SEARCH json_each VIRTUAL TABLE INDEX 1:",
  ]
  return plan.filter { line in
    let isMinOrMax = line.hasPrefix("SEARCH ") && !line.contains(" USING ")
    return (line.hasPrefix("SCAN ") || line.contains(" AUTOMATIC ") || isMinOrMax)
      && !excused.contains(line)
  }
}

@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct StatementsThatRanTests {
  private func texts(
    ofWhatRunsOn db: SQLiteDatabase, _ body: () async throws -> Void
  ) async throws -> [String] {
    try await statementsThatRan(on: db, body).map(\.sql)
  }

  @Test func aStatementOfEachCallOfAWriteIsGivenOnceInTheOrderInWhichEachFirstRan() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in
          for n in 1...3 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(n))") }
          try tx.insert("INSERT INTO \"t\" (\"x\") VALUES (\(4) + 1)")
          _ = try tx.rows("SELECT 'rows' FROM \"t\"")
          _ = try tx.row("SELECT 'row'")
          let _: String? = try tx.value("SELECT 'value'")
          let _: String = try tx.oneValue("SELECT 'oneValue'")
          let _: [String] = try tx.values("SELECT 'values'")
          try tx.forEachRow("SELECT 'forEachRow' FROM \"t\"") { _ in
            try tx.execute("PRAGMA user_version = 3")
          }
        }
        try await db.writeWithoutForeignKeys { tx in try tx.execute("DELETE FROM \"t\"") }
      }
      #expect(
        texts == [
          "INSERT INTO \"t\" (\"x\") VALUES (:value1)",
          "INSERT INTO \"t\" (\"x\") VALUES (:value1 + 1)",
          "SELECT 'rows' FROM \"t\"", "SELECT 'row'", "SELECT 'value'", "SELECT 'oneValue'",
          "SELECT 'values'", "SELECT 'forEachRow' FROM \"t\"", "PRAGMA user_version = 3",
          "DELETE FROM \"t\"",
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementOfEachCallOfAReadIsGivenAndOneThatRanOnTheWriterTooIsGivenOnce()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in _ = try tx.rows("SELECT \"x\" FROM \"t\"") }
        try await db.read { tx in
          _ = try tx.rows("SELECT \"x\" FROM \"t\"")
          _ = try tx.row("SELECT 'row'")
          try tx.forEachRow("SELECT 'forEachRow'") { _ in }
        }
        try await db.read(within: longerThanPatience) { tx in _ = try tx.rows("SELECT 'within'") }
      }
      #expect(
        texts == [
          "SELECT \"x\" FROM \"t\"", "SELECT 'row'", "SELECT 'forEachRow'", "SELECT 'within'",
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementOnEachReaderIsGiven() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = try await texts(ofWhatRunsOn: db) {
        _ = try await onEveryReader(of: db) { tx, reader in
          try tx.rows("SELECT \(literal: reader)").count
        }
      }
      #expect(texts.sorted() == (1...db.readerCount).map { "SELECT \($0)" })
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementKeptFromBeforeTheBodyIsGivenAsItRunsAgainAndOneThatDoesNotIsNot()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let again: SQL = "SELECT count(*) FROM \"t\""
      @Sendable func runAgain(_ tx: SQLiteReadTx) throws { _ = try tx.rows(again) }
      _ = try await onEveryReader(of: db) { tx, _ in
        try runAgain(tx)
        _ = try tx.rows("SELECT 'before'")
      }
      try await db.write { tx in
        try tx.execute("DELETE FROM \"t\"")
        try tx.execute("UPDATE \"t\" SET \"x\" = 1")
      }
      #expect(
        try await self.texts(ofWhatRunsOn: db) { try await db.read(runAgain) } == [again.text])
      #expect(
        try await self.texts(ofWhatRunsOn: db) {
          try await db.write { tx in try tx.execute("DELETE FROM \"t\"") }
        } == ["DELETE FROM \"t\""])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementThatFailedAndThoseOfAWriteThatRolledBackAreGiven() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = try await texts(ofWhatRunsOn: db) {
        await #expect(throws: SQLiteError.self) {
          try await db.write { tx in
            try tx.execute("DELETE FROM \"t\"")
            try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(nil as Int?))")
          }
        }
        await #expect(throws: SQLiteError.self) {
          try await db.read { tx in _ = try tx.rows("SELECT abs(-9223372036854775808)") }
        }
      }
      #expect(
        texts == [
          "DELETE FROM \"t\"", "INSERT INTO \"t\" (\"x\") VALUES (:value1)",
          "SELECT abs(-9223372036854775808)",
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  /// A statement of the package's own has a scan of the schema, by which a test would refuse what no program wrote.
  @Test func whatNoCallerRanIsLeftOut() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in
          try tx.prepare("SELECT 'prepared'")
          _ = try tx.rows("EXPLAIN QUERY PLAN SELECT 'explained'")
          #expect(throws: SQLiteError.self) { try tx.rows("SELECT 1 FROM \"missing\"") }
          #expect(throws: SQLiteError.self) { try tx.rows("DELETE FROM \"t\"") }
          try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
          try tx.execute(
            "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\")) STRICT")
          #expect(throws: SQLiteError.self) { try tx.execute("INSERT INTO \"c\" VALUES (1)") }
        }
        await #expect(throws: SQLiteError.self) {
          try await db.read { tx in _ = try tx.rows("DELETE FROM \"t\" RETURNING \"x\"") }
        }
        try await db.vacuum()
        try await db.writeCopy(to: folder.appending(path: "copy.db").path)
        try await db.emptyWriteAheadLog()
        _ = try await db.pagesWritten()
        _ = try await db.lostFiles()
      }
      #expect(
        texts == [
          "CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT",
          "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\")) STRICT",
          "INSERT INTO \"c\" VALUES (1)",
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func eachPlanIsByTheSchemaAfterTheBodyOnTheWriterAndOnAReader() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      func plans() async throws -> [[String]] {
        try await statementsThatRan(on: db) {
          try await db.write { tx in
            try tx.execute("DELETE FROM \"t\" WHERE \"x\" < \(3)")
            try tx.insert("INSERT INTO \"t\" (\"x\") VALUES (\(3))")
          }
          try await db.read { tx in _ = try tx.rows("SELECT \"x\" FROM \"t\" WHERE \"x\" = \(3)") }
        }.map { try $0.plan }
      }
      let before = try await plans()
      #expect(before == [["SCAN t"], [], ["SCAN t"]])
      let made = try await statementsThatRan(on: db) {
        try await db.read { tx in _ = try tx.rows("SELECT \"x\" FROM \"t\" WHERE \"x\" = \(3)") }
        try await db.write { tx in try tx.execute("CREATE INDEX \"byX\" ON \"t\" (\"x\")") }
      }
      #expect(try made[0].plan == ["SEARCH t USING COVERING INDEX byX (x=?)"])
      let after = try await plans()
      #expect(
        after == [
          ["SEARCH t USING INDEX byX (x<?)"], [],
          ["SEARCH t USING COVERING INDEX byX (x=?)"],
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite searches an index for a GLOB only where it knows that the pattern begins with a letter, and not with a `*`.
  @Test func aPlanIsByTheValuesOfTheFirstRun() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"n\" (\"name\" TEXT NOT NULL) STRICT")
        try tx.execute("CREATE INDEX \"byName\" ON \"n\" (\"name\")")
      }
      func plan(ofPatterns patterns: [String]) async throws -> [String] {
        let statements = try await statementsThatRan(on: db) {
          try await db.read { tx in
            for pattern in patterns {
              _ = try tx.rows("SELECT \"name\" FROM \"n\" WHERE \"name\" GLOB \(pattern)")
            }
          }
        }
        try #require(statements.count == 1)
        return try statements[0].plan
      }
      let ofABeginning = try await plan(ofPatterns: ["a*", "*a"])
      #expect(
        ofABeginning == [
          "SEARCH n USING COVERING INDEX byName (name>? AND name<?)"
        ])
      let ofAnEnd = try await plan(ofPatterns: ["*a", "a*"])
      #expect(ofAnEnd == ["SCAN n"])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementThatTheSchemaAfterTheBodyTakesNoMoreThrowsWhyAsItsPlanIsRead() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER) STRICT")
          _ = try tx.rows("SELECT \"x\" FROM \"t\"")
          try tx.execute("DROP TABLE \"t\"")
        }
      }
      let words = statements.map { statement in
        do { return "\(try statement.plan)" } catch { return "\(error)" }
      }
      try #require(words.count == 3)
      #expect(words[0].contains("table \"u\" already exists"), "\(words[0])")
      #expect(words[1].contains("no such table: t"), "\(words[1])")
      #expect(words[2].contains("no such table: t"), "\(words[2])")
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite finds out as it runs a kept statement that the schema changed, so it has begun by then.
  @Test func aStatementKeptOnAReaderIsGivenThoughItsTableIsGone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      _ = try await onEveryReader(of: db) { tx, _ in try tx.rows("SELECT \"x\" FROM \"t\"").count }
      try await db.write { tx in try tx.execute("DROP TABLE \"t\"") }
      let statements = try await statementsThatRan(on: db) {
        await #expect(throws: SQLiteError.self) {
          try await db.read { tx in _ = try tx.rows("SELECT \"x\" FROM \"t\"") }
        }
      }
      #expect(statements.map(\.sql) == ["SELECT \"x\" FROM \"t\""])
      #expect(throws: SQLiteError.self) { try statements[0].plan }
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func theFunctionOfREADMEIsTheOneTestedHere() throws {
    let firstWords = "/// The lines of a plan that can be of a table read whole"
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    #expect(
      try function(in: readme, beginningWith: firstWords)
        == function(
          in: String(contentsOfFile: #filePath, encoding: .utf8), beginningWith: firstWords),
      "README's wholeReads(in:) under \"Ask a statement's plan\" is not the one of this file: write there what stands here"
    )
  }

  /// What the sample of README finds in the plan of each statement, by the text of the statement.
  private func wholeReads(
    ofWhatRunsOn db: SQLiteDatabase, _ body: @escaping @Sendable (SQLiteWriteTx) throws -> Void
  ) async throws -> [String: [String]] {
    let statements = try await statementsThatRan(on: db) { try await db.write(body) }
    return try Dictionary(
      uniqueKeysWithValues: statements.map {
        ($0.sql, OneSQLiteAcceptanceTests.wholeReads(in: try $0.plan))
      })
  }

  @Test func theSampleOfREADMERefusesAMinOfAColumnWithoutAnIndexAndNoneOfAList() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"settings\" (\"n\" INTEGER) STRICT")
        try tx.execute(
          "CREATE TABLE \"n\" (\"id\" INTEGER PRIMARY KEY, \"a\" INTEGER, \"b\" INTEGER) STRICT")
        try tx.execute("CREATE INDEX \"byA\" ON \"n\" (\"a\")")
      }
      let found = try await wholeReads(ofWhatRunsOn: db) { tx in
        _ = try tx.rows("SELECT min(\"b\") FROM \"n\"")
        _ = try tx.rows("SELECT max(\"a\") FROM \"n\"")
        _ = try tx.rows("SELECT max(\"id\") FROM \"n\"")
        _ = try tx.rows("SELECT \"b\" FROM \"n\"")
        _ = try tx.rows("SELECT \"b\" FROM \"n\" WHERE \"id\" IN (\([1, 2]))")
        _ = try tx.rows("SELECT min(\"value\") FROM json_each(\("[1, 2]"))")
        _ = try tx.rows("SELECT 1 FROM \"t\" JOIN \"n\" ON \"t\".\"x\" = \"n\".\"b\"")
        _ = try tx.rows("SELECT \"n\" FROM \"settings\"")
      }
      #expect(
        found == [
          "SELECT min(\"b\") FROM \"n\"": ["SEARCH n"],
          "SELECT max(\"a\") FROM \"n\"": [],
          // it reads one row, and its line does not tell
          "SELECT max(\"id\") FROM \"n\"": ["SEARCH n"],
          "SELECT \"b\" FROM \"n\"": ["SCAN n"],
          "SELECT \"b\" FROM \"n\" WHERE \"id\" IN (SELECT \"value\" FROM json_each(:value1))": [],
          "SELECT min(\"value\") FROM json_each(:value1)": [],
          "SELECT 1 FROM \"t\" JOIN \"n\" ON \"t\".\"x\" = \"n\".\"b\"": [
            "SCAN t", "SEARCH n USING AUTOMATIC COVERING INDEX (b=?)",
          ],
          "SELECT \"n\" FROM \"settings\"": [],
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  /// A parent `p`, a child with an index for its key and one without, one whose key is deferred, and one that goes with its
  /// parent and is a parent itself.
  private func databaseWithKeys(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.writeWithoutForeignKeys { tx in
      try tx.execute(
        "CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT NOT NULL) STRICT")
      try tx.execute(
        "CREATE TABLE \"with\" (\"id\" INTEGER PRIMARY KEY, \"p\" INTEGER REFERENCES \"p\" (\"id\") ON DELETE CASCADE) STRICT"
      )
      try tx.execute("CREATE INDEX \"byP\" ON \"with\" (\"p\")")
      try tx.execute(
        "CREATE TABLE \"without\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") ON DELETE SET NULL) STRICT"
      )
      try tx.execute(
        "CREATE TABLE \"grandchild\" (\"with\" INTEGER REFERENCES \"with\" (\"id\") ON DELETE CASCADE) STRICT"
      )
      try tx.execute("CREATE TABLE \"d\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT) STRICT")
      try tx.execute(
        "CREATE TABLE \"later\" (\"d\" INTEGER REFERENCES \"d\" (\"id\") DEFERRABLE INITIALLY DEFERRED) STRICT"
      )
      try tx.execute("INSERT INTO \"p\" VALUES (1, 'a')")
    }
    return db
  }

  /// What README says of the lines by which SQLite looks for the rows that refer to one.
  @Test func aForeignKeyHasLinesInEachStatementThatCanLeaveARowWithoutItsParent() async throws {
    try await withScratch { folder in
      let db = try await databaseWithKeys(folder)
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in
          try tx.execute("DELETE FROM \"p\" WHERE \"id\" = 9")
          try tx.execute("UPDATE \"p\" SET \"id\" = 8 WHERE \"id\" = 9")
          try tx.execute("UPDATE \"p\" SET \"name\" = 'b' WHERE \"id\" = 9")
          try tx.execute("REPLACE INTO \"p\" VALUES (2, 'b')")
          try tx.execute(
            "INSERT INTO \"p\" VALUES (1, 'b') ON CONFLICT (\"id\") DO UPDATE SET \"id\" = 3")
          try tx.execute(
            "INSERT INTO \"p\" VALUES (2, 'b') ON CONFLICT (\"id\") DO UPDATE SET \"name\" = 'c'")
          try tx.execute("INSERT INTO \"p\" VALUES (4, 'd')")
          try tx.execute("INSERT INTO \"p\" VALUES (5, 'e'), (6, 'f')")
          try tx.execute("INSERT INTO \"without\" VALUES (4)")
          try tx.execute("INSERT INTO \"d\" VALUES (1, 'a')")
          try tx.execute("DELETE FROM \"with\" WHERE \"id\" = 9")
        }
        try await db.writeWithoutForeignKeys { tx in
          try tx.execute("DELETE FROM \"p\" WHERE \"id\" = 10")
        }
      }
      let search = "SEARCH p USING INTEGER PRIMARY KEY (rowid=?)"
      // `grandchild` is in none of them: what a key's action does has no line
      let children = ["SCAN without", "SEARCH with USING COVERING INDEX byP (p=?)"]
      let plans = try statements.map { try $0.plan }
      try #require(plans.count == 12)
      #expect(plans[0] == [search] + children)
      #expect(plans[1] == [search] + children + children)
      #expect(plans[2] == [search])
      for lookedFor in [plans[3], plans[4]] {
        #expect(Set(lookedFor) == Set(children))
      }
      #expect(plans[5] == [])
      #expect(plans[6] == [])
      #expect(plans[7] == ["SCAN 2-ROW VALUES CLAUSE"] + children)
      #expect(plans[8] == [])
      #expect(plans[9] == ["SCAN later"])
      #expect(plans[10] == ["SEARCH with USING INTEGER PRIMARY KEY (rowid=?)", "SCAN grandchild"])
      #expect(plans[11] == [search] + children)
      #expect(
        OneSQLiteAcceptanceTests.wholeReads(in: plans[0]) == ["SCAN without"],
        "README's sample refuses the key without an index, and not the one with it")
      try await db.closeWithEveryFileThere()
    }
  }

  /// The table that is written to decides, for a DELETE of all rows and for a copy of a whole table.
  @Test func aWriteOfAWholeTableHasALineWhereAForeignKeyOrATriggerIsOnIt() async throws {
    try await withScratch { folder in
      let db = try await databaseWithKeys(folder)
      try await db.write { tx in
        for table in ["plain", "plain2", "fired", "indexed"] {
          try tx.execute(
            "CREATE TABLE \(identifier: table) (\"id\" INTEGER PRIMARY KEY, \"p\" INTEGER) STRICT")
        }
        try tx.execute("CREATE INDEX \"byPToo\" ON \"indexed\" (\"p\")")
        try tx.execute(
          "CREATE TRIGGER \"gone\" AFTER DELETE ON \"fired\" BEGIN DELETE FROM \"plain\" WHERE \"p\" = OLD.\"p\"; END"
        )
      }
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in
          try tx.execute("DELETE FROM \"plain\"")
          try tx.execute("DELETE FROM \"fired\"")
          try tx.execute("DELETE FROM \"grandchild\"")
          try tx.execute("DELETE FROM \"p\"")
          try tx.execute("INSERT INTO \"plain\" SELECT * FROM \"plain2\"")
          try tx.execute("INSERT INTO \"plain\" SELECT * FROM \"with\"")
          try tx.execute("INSERT INTO \"with\" SELECT * FROM \"plain\"")
          try tx.execute("INSERT INTO \"indexed\" SELECT * FROM \"plain\"")
        }
      }
      let children = ["SCAN without", "SEARCH with USING COVERING INDEX byP (p=?)"]
      let plans = try statements.map { try $0.plan }
      #expect(
        plans == [
          [], ["SCAN fired"], ["SCAN grandchild"], ["SCAN p"] + children, [], [],
          ["SCAN plain", "SCAN grandchild"], ["SCAN plain"],
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  /// What README says of the lines of a table that is read whole with no `SCAN`.
  @Test func aTableReadWholeCanHaveNoLineWithSCAN() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in
          _ = try tx.rows("SELECT max(\"x\") FROM \"t\"")
          _ = try tx.rows("SELECT 1 FROM \"t\" JOIN \"u\" ON \"t\".\"x\" = \"u\".\"x\"")
          try tx.execute("INSERT INTO \"u\" SELECT * FROM \"t\"")
          try tx.execute("DELETE FROM \"t\"")
          try tx.execute("ANALYZE")
        }
      }
      let plans = try statements.map { try $0.plan }
      #expect(
        plans == [
          ["SEARCH t"],
          ["SCAN t", "BLOOM FILTER ON u (x=?)", "SEARCH u USING AUTOMATIC COVERING INDEX (x=?)"],
          [], [], [],
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func ofAFullTextIndexThereIsOneLineAndOfATriggerNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE VIRTUAL TABLE \"f\" USING fts5(\"words\")")
        try tx.execute("CREATE TABLE \"log\" (\"x\" INTEGER) STRICT")
        try tx.execute(
          "CREATE TRIGGER \"gone\" AFTER DELETE ON \"t\" BEGIN DELETE FROM \"log\" WHERE \"x\" = OLD.\"x\"; END"
        )
      }
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try tx.execute("DELETE FROM \"t\" WHERE \"rowid\" = 1")
          try tx.execute("INSERT INTO \"f\" (\"words\") VALUES ('a')")
          _ = try tx.rows("SELECT \"words\" FROM \"f\" WHERE \"f\" MATCH 'a'")
          _ = try tx.rows("SELECT \"x\" FROM \"t\" WHERE \"rowid\" IN (\([1, 2]))")
        }
      }
      let plans = try statements.map { try $0.plan }
      #expect(
        plans == [
          [], ["SEARCH t USING INTEGER PRIMARY KEY (rowid=?)"], [],
          ["SCAN f VIRTUAL TABLE INDEX 0:M1"],
          [
            "SEARCH t USING INTEGER PRIMARY KEY (rowid=?)", "LIST SUBQUERY 1",
            "SCAN json_each VIRTUAL TABLE INDEX 1:",
          ],
        ])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aThousandTextsAreGivenAndOneMoreIsRefusedWithItsWords() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      @Sendable func run(_ numbers: ClosedRange<Int>, _ tx: SQLiteReadTx) throws {
        for n in numbers { _ = try tx.rows("SELECT \(literal: n)") }
      }
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in
          try run(1...600, tx)
          try run(1...600, tx)
        }
        try await db.read { tx in try run(400...1_000, tx) }
      }
      #expect(texts == (1...1_000).map { "SELECT \($0)" })
      let words =
        "more than 1000 statements with different texts ran in the body of statementsThatRan(on:_:), which keeps no more; the next was `SELECT 1001`. Where the texts differ by their values alone, write each value as \\(value), and not by \\(sql:), \\(literal:) or SQL(trusted:); else call it for each part of the program by itself"
      let onOne = await #expect(throws: SQLiteTestingError.self) {
        try await statementsThatRan(on: db) {
          try await db.write { tx in try run(1...1_100, tx) }
        }
      }
      #expect(onOne?.description == words)
      // no connection past the bound by itself, and then the reader too
      for last in [1_100, 1_700] {
        let onTwo = await #expect(throws: SQLiteTestingError.self) {
          try await statementsThatRan(on: db) {
            try await db.write { tx in try run(1...600, tx) }
            try await db.read { tx in try run(601...last, tx) }
          }
        }
        #expect(onTwo?.description == words, "with \(last) texts")
      }
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aSecondCallForOneDatabaseIsRefusedAndTheFirstGoesOn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.read { tx in _ = try tx.rows("SELECT 'before'") }
        let refused = await #expect(throws: SQLiteTestingError.self) {
          try await statementsThatRan(on: db) { Issue.record("the refused call ran its body") }
        }
        #expect(
          refused?.description
            == "statementsThatRan(on:_:) was called for a database while another call of it for that one was under way, and each would be given the statements of both: give each test a database of its own, and call it once around all that the program does"
        )
        let ofTheOther = try await self.texts(ofWhatRunsOn: other) {
          try await other.read { tx in _ = try tx.rows("SELECT 'other'") }
        }
        #expect(ofTheOther == ["SELECT 'other'"])
        try await db.write { tx in _ = try tx.rows("SELECT 'after'") }
      }
      #expect(texts == ["SELECT 'before'", "SELECT 'after'"])
      try await other.closeWithEveryFileThere()
      try await db.closeWithEveryFileThere()
    }
  }

  /// Where the documentation sends a test's own statements that have to run in the middle of the program's.
  @Test func aTestsOwnStatementsOnASecondDatabaseAtThePathAreLeftOutAndReadWhatWasCommitted()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let second = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      var counts: [Int64] = []
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        counts.append(try await rowCountOfT(in: second))
        try await second.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
        try await db.write { tx in try tx.execute("DELETE FROM \"t\"") }
        counts.append(try await rowCountOfT(in: second))
      }
      #expect(texts == ["INSERT INTO \"t\" (\"x\") VALUES (1)", "DELETE FROM \"t\""])
      #expect(counts == [1, 0])
      try await second.closeWithEveryFileThere()
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aBodyThatRanNothingOnTheDatabaseIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      let refused = await #expect(throws: SQLiteTestingError.self) {
        try await statementsThatRan(on: db) {
          try await other.read { tx in _ = try tx.rows("SELECT 1") }
        }
      }
      #expect(
        refused?.description
          == "statementsThatRan(on:_:) saw no statement run on the database in its body: give it the very SQLiteDatabase that the program uses, not another one at the same path, and await the program's calls inside the body"
      )
      try await other.closeWithEveryFileThere()
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aDatabaseThatTheBodyClosedIsToldAndOneClosedBeforeIsClosed() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteTestingError.self) {
        try await statementsThatRan(on: db) {
          try await db.read { tx in _ = try tx.rows("SELECT 1") }
          try await db.closeWithEveryFileThere()
        }
      }
      #expect(
        refused?.description
          == "statementsThatRan(on:_:) found the database closed after its body, and a closed one gives no plan: close it after the call has returned"
      )
      await #expect(throws: SQLiteError.closed) { try await statementsThatRan(on: db) {} }
    }
  }

  /// Both ways out leave no connection noting, by which the next call would be refused, or given what ran before it.
  @Test func aBodyThatThrowsIsThrownAndACancelledTestLeavesNothingBehind() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: NeverHappened.self) {
        try await statementsThatRan(on: db) {
          _ = try await onEveryReader(of: db) { tx, _ in try tx.rows("SELECT 'thrown'").count }
          throw NeverHappened("a body's own error")
        }
      }
      let inside = Latch()
      let test = Task {
        try await statementsThatRan(on: db) {
          try await db.read { tx in
            _ = try tx.rows("SELECT 'cancelled'")
            try inside.hold()
          }
          try Task.checkCancellation()
        }
      }
      try await inside.waitEntered()
      test.cancel()
      inside.release()
      await #expect(throws: CancellationError.self) { _ = try await test.value }
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.write { tx in _ = try tx.rows("SELECT 'next'") }
      }
      #expect(texts == ["SELECT 'next'"])
      try await db.closeWithEveryFileThere()
    }
  }

  /// Of two calls at once, while every reader is held, one is refused: the other has the writer then, and waits for the readers.
  @Test func aTestCancelledWhileTheCallWaitsForAReaderLeavesNothingBehind() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let latches = (0..<db.readerCount).map { _ in Latch() }
      let reads = latches.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      defer { for latch in latches { latch.release() } }
      for latch in latches { try await latch.waitEntered() }
      let refused = Counter()
      let calls = (0..<2).map { _ in
        Task {
          do {
            _ = try await statementsThatRan(on: db) { try Task.checkCancellation() }
          } catch is SQLiteTestingError {
            refused.add()
          }
        }
      }
      try await until({ refused.now == 1 }, awaiting: "the refusal of one of two calls at once")
      for call in calls { call.cancel() }
      for latch in latches { latch.release() }
      for read in reads { try await read.value }
      for call in calls { _ = await call.result }
      let texts = try await texts(ofWhatRunsOn: db) {
        try await db.read { tx in _ = try tx.rows("SELECT 'next'") }
      }
      #expect(texts == ["SELECT 'next'"])
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite reads the statistics with the schema, and a second ANALYZE does not tell the other connections that they changed.
  @Test func aPlanIsByTheStatisticsOfTheConnectionThatRanTheStatement() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"e\" (\"a\" INTEGER, \"b\" INTEGER) STRICT")
        try tx.execute("CREATE INDEX \"byA\" ON \"e\" (\"a\")")
        try tx.execute("CREATE INDEX \"byB\" ON \"e\" (\"b\")")
        for n in 1...500 { try tx.execute("INSERT INTO \"e\" VALUES (\(n), 1)") }
        try tx.execute("ANALYZE")
      }
      func plans(_ db: SQLiteDatabase) async throws -> [String] {
        try await statementsThatRan(on: db) {
          try await db.read { tx in
            _ = try tx.rows("SELECT 'read' FROM \"e\" WHERE \"a\" = 1 AND \"b\" = 1")
          }
          try await db.write { tx in
            _ = try tx.rows("SELECT 'write' FROM \"e\" WHERE \"a\" = 1 AND \"b\" = 1")
          }
        }.flatMap { try $0.plan }
      }
      let byA = "SEARCH e USING INDEX byA (a=?)"
      let byB = "SEARCH e USING INDEX byB (b=?)"
      _ = try await onEveryReader(of: db) { tx, _ in
        try tx.rows("SELECT * FROM \"e\" LIMIT 1").count
      }
      let byTheFirst = try await plans(db)
      #expect(byTheFirst == [byA, byA])
      try await db.write { tx in
        try tx.execute("UPDATE \"e\" SET \"a\" = \"b\", \"b\" = \"a\"")
        try tx.execute("ANALYZE")
      }
      let byTheSecond = try await plans(db)
      #expect(byTheSecond == [byA, byB])
      try await db.closeWithEveryFileThere()
      let again = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      let openedAgain = try await plans(again)
      #expect(openedAgain == [byB, byB])
      try await again.closeWithEveryFileThere()
    }
  }
}

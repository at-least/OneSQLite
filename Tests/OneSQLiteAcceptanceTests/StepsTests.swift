import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// A line for each statement that took more than half as many steps again on the larger database.
func grown(from small: [StatementThatRan], to large: [StatementThatRan]) -> [String] {
  // by its bytes, as SQLite reads it: two Strings are equal also where only the way an accent is written differs
  let before = Dictionary(
    small.map { (Array($0.sql.utf8), $0) }, uniquingKeysWith: { first, _ in first })
  return large.compactMap { statement in
    let (runs, steps) = before[Array(statement.sql.utf8)].map { ($0.runs, $0.steps) } ?? (0, 0)
    guard statement.steps > steps * 3 / 2 else { return nil }
    return
      "`\(statement.sql)` ran \(runs) times in \(steps) steps on the small database, and \(statement.runs) times in \(statement.steps) on the larger one"
  }
}

/// `steps` and `runs` of `statementsThatRan(on:_:)`, whose other promises `StatementsThatRanTests` has.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct StepsTests {
  private typealias Body = @Sendable (SQLiteWriteTx) throws -> Void

  /// One write on a database of its own, which `prepare` has filled.
  private func ran(after prepare: Body, _ body: Body) async throws -> [StatementThatRan] {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write(prepare)
      let statements = try await statementsThatRan(on: db) { try await db.write(body) }
      try await db.closeWithEveryFileThere()
      return statements
    }
  }

  /// The texts of those that grew from 20 rows to 2,000.
  private func grownTexts(
    with prepare: @escaping @Sendable (SQLiteWriteTx, _ rows: Int) throws -> Void, _ body: Body
  ) async throws -> [String] {
    let small = try await ran(after: { try prepare($0, 20) }, body)
    let large = try await ran(after: { try prepare($0, 2_000) }, body)
    return large.filter { !grown(from: small, to: [$0]).isEmpty }.map(\.sql)
  }

  /// `n`, with an index of `done`, which is 0 in every row.
  @Sendable private static func makeN(_ tx: SQLiteWriteTx, rows: Int) throws {
    try tx.execute(
      "CREATE TABLE \"n\" (\"id\" INTEGER PRIMARY KEY, \"done\" INTEGER, \"v\" INTEGER) STRICT")
    try tx.execute("CREATE INDEX \"byDone\" ON \"n\" (\"done\")")
    for n in 1...rows { try tx.execute("INSERT INTO \"n\" VALUES (\(n), 0, \(n))") }
  }

  @Test func theFunctionOfREADMEIsTheOneTestedHere() throws {
    let firstWords = "/// A line for each statement that took more than half as many steps again"
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    #expect(
      try function(in: readme, beginningWith: firstWords)
        == function(
          in: String(contentsOfFile: #filePath, encoding: .utf8), beginningWith: firstWords),
      "README's grown(from:to:) under \"Ask a statement's plan\" is not the one of this file: write there what stands here"
    )
  }

  @Test func theFunctionOfREADMESaysOfEachThatGrewHowOftenItRanAndTheStepsAndNothingOfTheOthers()
    async throws
  {
    let body: Body = { tx in
      _ = try tx.rows("SELECT \"v\" FROM \"n\" WHERE \"id\" = \(7)")
      try tx.execute("UPDATE \"n\" SET \"v\" = 0")
    }
    let small = try await ran(after: { try Self.makeN($0, rows: 20) }, body)
    let large = try await ran(after: { try Self.makeN($0, rows: 200) }, body)
    #expect(
      grown(from: small, to: large) == [
        "`UPDATE \"n\" SET \"v\" = 0` ran 1 times in \(small[1].steps) steps on the small database, and 1 times in \(large[1].steps) on the larger one"
      ])
    #expect(grown(from: small, to: small) == [])
    // one that ran on the larger database alone
    #expect(grown(from: [], to: small).count == 2)
  }

  private static let texts = "CREATE VIRTUAL TABLE \"f\" USING fts5(\"words\")" as SQL
  private static let writeIntoF = "INSERT INTO \"f\" (\"words\") VALUES ('new')" as SQL

  @Test func aSearchWhoseRowsGrowWithTheDatabaseTakesMoreStepsThoughItsPlanIsTheSame() async throws
  {
    let search: SQL = "SELECT \"id\" FROM \"n\" WHERE \"done\" = 0 AND \"v\" = 7"
    let found = try await grownTexts(with: Self.makeN) { tx in _ = try tx.rows(search) }
    #expect(found == [search.text])
    let plan = try await ran(after: { try Self.makeN($0, rows: 20) }) { tx in
      _ = try tx.rows(search)
    }.map { try $0.plan }
    #expect(plan == [["SEARCH n USING INDEX byDone (done=?)"]])
  }

  /// A seek is one step, however deep the tree is: the same number, and no larger one.
  @Test func aReadAndWritesByAKeyTakeTheSameStepsWhateverTheSizeOfTheTable() async throws {
    let body: Body = { tx in
      _ = try tx.rows("SELECT \"v\" FROM \"n\" WHERE \"id\" = \(7)")
      try tx.execute("UPDATE \"n\" SET \"v\" = 0 WHERE \"id\" = \(7)")
      try tx.execute("DELETE FROM \"n\" WHERE \"id\" = \(7)")
      try tx.execute("INSERT INTO \"n\" VALUES (\(7), 1, 1)")
    }
    let small = try await ran(after: { try Self.makeN($0, rows: 20) }, body).map(\.steps)
    let large = try await ran(after: { try Self.makeN($0, rows: 20_000) }, body).map(\.steps)
    #expect(small == large)
    #expect(small.allSatisfy { $0 > 0 }, "\(small)")
  }

  @Test func aStatementThatIsRunForEachRowGrowsByItsRuns() async throws {
    func runs(among rows: Int) async throws -> StatementThatRan? {
      let prepare: Body = { try Self.makeN($0, rows: rows) }
      return try await ran(after: prepare) { tx in
        for id in 1...rows { try tx.execute("UPDATE \"n\" SET \"v\" = 0 WHERE \"id\" = \(id)") }
      }.first
    }
    let (small, large) = (
      try #require(try await runs(among: 20)), try #require(try await runs(among: 2_000))
    )
    #expect(small.runs == 20)
    #expect(large.runs == 2_000)
    #expect(large.steps == small.steps * 100)
  }

  @Test func whatATriggerReadsIsInTheStepsOfTheStatementThatFiresIt() async throws {
    let prepare: @Sendable (SQLiteWriteTx, Int) throws -> Void = { tx, rows in
      try Self.makeN(tx, rows: rows)
      try tx.execute(
        "CREATE TRIGGER \"put\" AFTER INSERT ON \"t\" BEGIN UPDATE \"n\" SET \"done\" = 1 WHERE \"v\" = -NEW.\"x\"; END"
      )
    }
    let found = try await grownTexts(with: prepare) { tx in
      try tx.execute("INSERT INTO \"t\" VALUES (1)")
    }
    #expect(found == ["INSERT INTO \"t\" VALUES (1)"])
  }

  /// The table without an index is met by the action alone, so the plan of the DELETE has no line for it.
  @Test func whatAForeignKeysActionReadsIsInTheStepsOfTheStatementThatStartsIt() async throws {
    let prepare: @Sendable (SQLiteWriteTx, Int) throws -> Void = { tx, rows in
      try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
      try tx.execute(
        "CREATE TABLE \"c\" (\"id\" INTEGER PRIMARY KEY, \"p\" INTEGER REFERENCES \"p\" (\"id\") ON DELETE CASCADE) STRICT"
      )
      try tx.execute("CREATE INDEX \"byP\" ON \"c\" (\"p\")")
      try tx.execute(
        "CREATE TABLE \"g\" (\"c\" INTEGER REFERENCES \"c\" (\"id\") ON DELETE CASCADE) STRICT")
      try tx.execute("INSERT INTO \"p\" VALUES (1), (2)")
      try tx.execute("INSERT INTO \"c\" VALUES (1, 1), (2, 2)")
      for _ in 1...rows { try tx.execute("INSERT INTO \"g\" VALUES (2)") }
    }
    let delete: SQL = "DELETE FROM \"p\" WHERE \"id\" = 1"
    #expect(try await grownTexts(with: prepare) { tx in try tx.execute(delete) } == [delete.text])
    let plans = try await ran(after: { try prepare($0, 20) }) { tx in try tx.execute(delete) }
      .map { try $0.plan }
    #expect(
      plans == [
        [
          "SEARCH p USING INTEGER PRIMARY KEY (rowid=?)",
          "SEARCH c USING COVERING INDEX byP (p=?)",
        ]
      ])
  }

  /// Fifteen writes leave a piece of the index each, and the sixteenth, by `transactions`, makes one of them all.
  private static func theSixteenthWrite(wordsBefore words: Int, _ transactions: [Body]) async throws
    -> [StatementThatRan]
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(Self.texts)
        try tx.execute("INSERT INTO \"f\" (\"f\", \"rank\") VALUES ('automerge', 0)")
        try tx.execute("INSERT INTO \"t\" VALUES (1), (2)")
      }
      for piece in 1...15 {
        let text = (1...words).map { "p\(piece)w\($0)" }.joined(separator: " ")
        try await db.write { tx in
          try tx.execute("INSERT INTO \"f\" (\"words\") VALUES (\(text))")
        }
      }
      let statements = try await statementsThatRan(on: db) {
        for transaction in transactions { try await db.write(transaction) }
      }
      try await db.closeWithEveryFileThere()
      return statements
    }
  }

  @Test func whatAFullTextIndexWritesAtTheCommitIsInTheStepsOfTheStatementThatWroteIntoIt()
    async throws
  {
    let write: Body = { tx in try tx.execute(Self.writeIntoF) }
    let small = try await Self.theSixteenthWrite(wordsBefore: 20, [write])
    let large = try await Self.theSixteenthWrite(wordsBefore: 5_000, [write])
    try #require(small.map(\.sql) == [Self.writeIntoF.text])
    #expect(large.map(\.runs) == [1])
    #expect(grown(from: small, to: large).count == 1, "\(small[0].steps), \(large[0].steps)")
  }

  /// A statement that runs in the same transaction after a write into an index, by what the documentation of `steps` says of it.
  enum AfterAWriteIntoAnIndex: String, CaseIterable, CustomTestStringConvertible {
    case updateOfSeveralRows = "an UPDATE of several rows"
    case insertCall = "tx.insert"
    case insertOfSeveralRows = "an INSERT of several rows"
    case changeOfTheSchema = "a CREATE TABLE"
    case insertOfOneRow = "an INSERT of one row by execute"
    case search = "a search of the index"
    var testDescription: String { rawValue }

    var takesWhatTheIndexWrites: Bool { ![.insertOfOneRow, .search].contains(self) }

    func run(_ tx: SQLiteWriteTx) throws {
      switch self {
      case .updateOfSeveralRows: try tx.execute("UPDATE \"t\" SET \"x\" = 1")
      case .insertCall: try tx.insert("INSERT INTO \"t\" VALUES (3)")
      case .insertOfSeveralRows: try tx.execute("INSERT INTO \"t\" VALUES (3), (4)")
      case .changeOfTheSchema: try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER) STRICT")
      case .insertOfOneRow: try tx.execute("INSERT INTO \"t\" VALUES (3)")
      case .search: _ = try tx.rows("SELECT \"rowid\" FROM \"f\" WHERE \"f\" MATCH 'new'")
      }
    }
  }

  /// And a transaction of its own for the index's write, or the sum over the statements, tells what grew where the statement does not.
  @Test(arguments: AfterAWriteIntoAnIndex.allCases)
  func whatAnIndexKeptInMemoryCountsForALaterStatementThatHasSQLiteWriteItBeforeTheCommit(
    _ later: AfterAWriteIntoAnIndex
  ) async throws {
    let write: Body = { tx in try tx.execute(Self.writeIntoF) }
    func whetherEachGrew(_ transactions: [Body]) async throws -> (grew: [Bool], sums: [Int]) {
      let small = try await Self.theSixteenthWrite(wordsBefore: 20, transactions)
      let large = try await Self.theSixteenthWrite(wordsBefore: 5_000, transactions)
      return (
        large.map { !grown(from: small, to: [$0]).isEmpty },
        [small, large].map { $0.reduce(0) { $0 + $1.steps } }
      )
    }
    let together = try await whetherEachGrew([
      { tx in
        try write(tx)
        try later.run(tx)
      }
    ])
    #expect(
      together.grew == (later.takesWhatTheIndexWrites ? [false, true] : [true, false]),
      "whether the write into the index and \(later.rawValue) grew")
    #expect(together.sums[1] > together.sums[0] * 3 / 2, "the sums \(together.sums)")
    let apart = try await whetherEachGrew([write, { tx in try later.run(tx) }])
    #expect(apart.grew == [true, false], "each in a transaction of its own")
  }

  /// Else such a write to another table would be told as what cost the index's work. This is of an INSERT of one row by `execute`,
  /// and not of each statement: the test above has those that take what the index writes before the commit.
  @Test func whatAnIndexWritesAtTheCommitCountsForTheLastStatementThatWroteIntoOne() async throws {
    let makeF: Body = { tx in try tx.execute(Self.texts) }
    let alone = try await ran(after: makeF) { tx in try tx.execute(Self.writeIntoF) }
    let other: SQL = "INSERT INTO \"t\" VALUES (1)"
    let otherAlone = try await ran(after: makeF) { tx in try tx.execute(other) }
    let both = try await ran(after: makeF) { tx in
      try tx.execute(Self.writeIntoF)
      try tx.execute(other)
    }
    #expect(both.map(\.steps) == (alone + otherAlone).map(\.steps))
  }

  /// Such an index runs no statement of its own before the commit.
  @Test func whatAnIndexThatKeepsItsWordsAloneWritesAtTheCommitCountsForTheStatementThatWrote()
    async throws
  {
    let makeW: Body = { tx in
      try tx.execute("CREATE VIRTUAL TABLE \"w\" USING fts5(\"words\", content='', columnsize=0)")
      try tx.execute(Self.texts)
    }
    let write: SQL = "INSERT INTO \"w\" (\"rowid\", \"words\") VALUES (1, 'new')"
    let committed = try await ran(after: makeW) { tx in try tx.execute(write) }
    let afterARollback = try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write(makeW)
      let statements = try await statementsThatRan(on: db) {
        await #expect(throws: NeverHappened.self) {
          try await db.write { tx in
            try tx.execute(Self.writeIntoF)
            throw NeverHappened("a body's own error")
          }
        }
        try await db.write { tx in try tx.execute(write) }
      }
      try await db.closeWithEveryFileThere()
      return statements
    }
    try #require(afterARollback.count == 2)
    #expect(afterARollback[1].steps == committed.first?.steps)
    let rolledBack = try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write(makeW)
      let statements = try await statementsThatRan(on: db) {
        await #expect(throws: NeverHappened.self) {
          try await db.write { tx in
            try tx.execute(write)
            throw NeverHappened("a body's own error")
          }
        }
      }
      try await db.closeWithEveryFileThere()
      return statements
    }
    #expect(try #require(committed.first).steps > #require(rolledBack.first).steps)
  }

  /// What SQLite runs inside a statement ends inside a step of that one, whichever other runs between two of its rows.
  @Test func ofTwoSearchesOfWhichOneRunsInsideTheOtherEachHasItsOwnSteps() async throws {
    let outer: SQL = "SELECT \"words\" FROM \"f\" WHERE \"f\" MATCH 'a' ORDER BY \"rank\""
    let inner: SQL = "SELECT \"words\" FROM \"f\" WHERE \"f\" MATCH 'b'"
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(Self.texts)
        for _ in 1...10 { try tx.execute("INSERT INTO \"f\" (\"words\") VALUES ('a b')") }
      }
      func steps(_ body: Body) async throws -> [Int] {
        // the connection reads the settings of the index at its first search
        try await db.write(body)
        return try await statementsThatRan(on: db) { try await db.write(body) }.map(\.steps)
      }
      let outerAlone = try await steps { tx in try tx.forEachRow(outer) { _ in } }
      let innerAlone = try await steps { tx in for _ in 1...10 { _ = try tx.rows(inner) } }
      let together = try await steps { tx in
        try tx.forEachRow(outer) { _ in _ = try tx.rows(inner) }
      }
      try #require(together.count == 2)
      #expect(together[0] == outerAlone[0])
      // SQLite asks whether another program wrote only where no search of the index is under way
      #expect((innerAlone[0] * 9 / 10...innerAlone[0]).contains(together[1]), "\(together[1])")
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func whatAKeptStatementRanBeforeTheBodyDoesNotCount() async throws {
    let body: Body = { tx in
      _ = try tx.rows("SELECT \"v\" FROM \"n\" WHERE \"v\" > 3")
      try tx.execute(Self.writeIntoF)
    }
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try Self.makeN(tx, rows: 200)
        try tx.execute(Self.texts)
      }
      try await db.write(body)
      let second = try await statementsThatRan(on: db) { try await db.write(body) }
      for _ in 1...3 { try await db.write(body) }
      let third = try await statementsThatRan(on: db) { try await db.write(body) }
      #expect(second.map(\.runs) == [1, 1])
      #expect(third.map(\.runs) == [1, 1])
      #expect(third.map(\.steps) == second.map(\.steps))
      try await db.closeWithEveryFileThere()
    }
  }

  /// What the documentation of `steps` says of the first run after another connection changed the schema.
  @Test func theFirstRunAfterAChangeOfTheSchemaTakesAFewStepsMoreAndTheNextNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let second = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      func steps() async throws -> Int {
        let statements = try await statementsThatRan(on: db) {
          try await db.write { tx in try tx.execute("DELETE FROM \"t\" WHERE \"rowid\" = 1") }
        }
        return try #require(statements.first).steps
      }
      _ = try await steps()
      let before = try await steps()
      try await second.write { tx in try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER) STRICT") }
      let after = try await steps()
      #expect((before + 1...before + 5).contains(after), "\(before), and then \(after)")
      #expect(try await steps() == before)
      try await second.closeWithEveryFileThere()
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aStatementThatIsLeftOffOrFailsCountsWhatItRan() async throws {
    let all: SQL = "SELECT \"v\" FROM \"n\""
    let failing: SQL = "UPDATE \"n\" SET \"v\" = abs(iif(\"id\" = 1000, -9223372036854775808, 1))"
    let prepare: Body = { try Self.makeN($0, rows: 1_000) }
    let whole = try #require(
      try await ran(after: prepare) { tx in _ = try tx.rows(all) }.first)
    let leftOff = try await ran(after: prepare) { tx in
      #expect(throws: NeverHappened.self) {
        try tx.forEachRow(all) { _ in throw NeverHappened("the reader's own error") }
      }
    }
    #expect(leftOff.count == 1)
    #expect((1..<whole.steps / 100).contains(leftOff[0].steps), "\(leftOff[0].steps)")
    let ofSeveral = try await ran(after: prepare) { tx in
      #expect(throws: SQLiteError.self) { try tx.row(all) }
    }
    #expect((1..<whole.steps / 100).contains(ofSeveral[0].steps), "\(ofSeveral[0].steps)")
    let failed = try await ran(after: prepare) { tx in
      #expect(throws: SQLiteError.self) { try tx.execute(failing) }
    }
    #expect(failed[0].steps > 1_000, "\(failed[0].steps)")
  }

  /// The body whose write rolls back has no commit, and else runs the same.
  @Test func theCommitAndWhatThePackageRunsByItselfCountNowhere() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let write: SQL = "UPDATE \"n\" SET \"v\" = 1 WHERE \"id\" = 2"
      try await db.write { tx in
        try Self.makeN(tx, rows: 200)
        try tx.execute(write)
      }
      let rolledBack = try await statementsThatRan(on: db) {
        await #expect(throws: NeverHappened.self) {
          try await db.write { tx in
            try tx.execute(write)
            throw NeverHappened("a body's own error")
          }
        }
      }
      let committed = try await statementsThatRan(on: db) {
        try await db.write { tx in try tx.execute(write) }
        try await db.emptyWriteAheadLog()
        try await db.writeCopy(to: folder.appending(path: "copy.db").path)
        try await db.vacuum()
      }
      #expect(committed.map(\.sql) == [write.text])
      #expect(committed.map(\.steps) == rolledBack.map(\.steps))
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func theStepsAndTheRunsAreThoseOfEveryConnectionTogether() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try Self.makeN(tx, rows: 50) }
      let read: SQL = "SELECT \"v\" FROM \"n\""
      let onOne = try await statementsThatRan(on: db) {
        try await db.write { tx in _ = try tx.rows(read) }
      }
      let onAll = try await statementsThatRan(on: db) {
        _ = try await onEveryReader(of: db) { tx, _ in try tx.rows(read).count }
        try await db.write { tx in _ = try tx.rows(read) }
      }
      #expect(onAll.map(\.runs) == [db.readerCount + 1])
      #expect(onAll.map(\.steps) == [onOne[0].steps * (db.readerCount + 1)])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func theSameWorkOnTwoDatabasesOfTheSameRowsTakesTheSameSteps() async throws {
    func work() async throws -> [String] {
      try await ran(
        after: { tx in
          try Self.makeN(tx, rows: 300)
          try tx.execute(Self.texts)
        },
        { tx in
          for n in 1...20 {
            try tx.execute("INSERT INTO \"f\" (\"words\") VALUES (\("word\(n) common"))")
          }
          _ = try tx.rows(
            "SELECT \"words\" FROM \"f\" WHERE \"f\" MATCH 'common' ORDER BY \"rank\"")
          try tx.execute("DELETE FROM \"n\" WHERE \"v\" % 3 = 0")
          _ = try tx.rows("SELECT \"done\", count(*) FROM \"n\" GROUP BY \"done\"")
        }
      ).map { "\($0.runs) \($0.steps) \($0.sql)" }
    }
    let first = try await work()
    #expect(first.count == 4)
    #expect(try await work() == first)
  }

  /// What the documentation of `steps` says that they do not tell. Each reads more in the larger database.
  @Test func whatSQLiteDoesWithinOneStepDoesNotGrowTheSteps() async throws {
    let prepare: @Sendable (SQLiteWriteTx, Int) throws -> Void = { tx, rows in
      try Self.makeN(tx, rows: rows)
      try tx.execute(Self.texts)
      for n in 1...rows {
        try tx.execute("INSERT INTO \"f\" (\"words\") VALUES (\(n % 2 == 0 ? "even" : "odd"))")
      }
      try tx.execute("CREATE TABLE \"long\" (\"text\" TEXT) STRICT")
      try tx.execute(
        "INSERT INTO \"long\" VALUES (\(String(repeating: "x", count: rows * 1_000)))")
    }
    let found = try await grownTexts(with: prepare) { tx in
      _ = try tx.rows("SELECT count(*) FROM \"n\"")
      _ = try tx.rows("SELECT \"text\" LIKE '%y%' FROM \"long\"")
      _ = try tx.rows("SELECT \"rowid\" FROM \"f\" WHERE \"f\" MATCH 'even odd'")
      try tx.execute("DELETE FROM \"n\"")
    }
    #expect(found == [])
  }
}

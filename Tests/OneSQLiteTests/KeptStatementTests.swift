import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct KeptStatementTests {
  private func writer(in folder: URL) throws -> Connection {
    let connection = try Connection(
      writing: folder.appending(path: "kept.db").path, file: .madeIfMissing,
      busyTimeout: .seconds(1))
    try run("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", on: connection)
    return connection
  }

  private func run(_ sql: String, on connection: Connection) throws {
    _ = try connection.execute(sql, binding: [], pieces: [sql])
  }

  @Test func aConnectionKeepsAsManyAs128StatementsAndNoMore() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      // the CREATE is the first of them
      for n in 2...128 { try run("INSERT INTO \"t\" (\"x\") VALUES (\(n))", on: connection) }
      #expect(
        connection.keptCount == 128,
        "after 128 statements the connection keeps \(connection.keptCount), want each of them")
      try run("INSERT INTO \"t\" (\"x\") VALUES (129)", on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (130)", on: connection)
      #expect(
        connection.keptCount == 128,
        "after 130 statements the connection keeps \(connection.keptCount), want 128")
    }
  }

  @Test func theStatementUsedLongestAgoGoesFirstWhenItWasMadeIsNotLookedAt() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      let usedAgain = "UPDATE \"t\" SET \"x\" = \"x\" WHERE \"x\" < 0"
      let usedOnce = "INSERT INTO \"t\" (\"x\") VALUES (0)"
      try run(usedAgain, on: connection)
      try run(usedOnce, on: connection)
      for n in 4...Connection.keptLimit {
        try run("INSERT INTO \"t\" (\"x\") VALUES (\(n))", on: connection)
      }
      try run(usedAgain, on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (-1)", on: connection)
      try run("INSERT INTO \"t\" (\"x\") VALUES (-2)", on: connection)
      #expect(
        connection.keeps(usedAgain),
        "the connection dropped \(usedAgain), made second but used again just before the last two statements: want it kept"
      )
      #expect(
        !connection.keeps(usedOnce),
        "the connection still keeps \(usedOnce), made third and never used again: want it dropped, as the last two statements each drop the one used longest ago, the CREATE and then this"
      )
    }
  }

  /// A test may run a program for long that writes its values into its SQL.
  @Test func ofStatementsNotedForATestNoMoreAreHeldThanAThousandAndTheOneTooMany() {
    let notes = StatementNotes()
    for n in 1...3_000 { _ = notes.note("SELECT \(n)", pieces: ["SELECT \(n)"], binds: []) }
    #expect(notes.inOrder.map(\.sql) == (1...1_001).map { "SELECT \($0)" })
  }

  /// The count of a statement goes on by itself in every program, and is taken away at the end of each run while a test asks.
  @Test func stepsAreTakenWhileATestAsksForThemAndNeitherBeforeNorAfter() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      let sql = "UPDATE \"t\" SET \"x\" = 1"
      try run(sql, on: connection)
      let ofOneRun = try #require(connection.takeSteps(ofKept: sql))
      #expect(ofOneRun > 0)
      for _ in 1...2 { try run(sql, on: connection) }
      #expect(connection.takeSteps(ofKept: sql) == 2 * ofOneRun)
      #expect(connection.beginNotingStatements())
      try run(sql, on: connection)
      #expect(connection.takeSteps(ofKept: sql) == 0)
      let notes = try #require(connection.endNotingStatements())
      #expect(notes.inOrder.map(\.steps) == [ofOneRun])
      for _ in 1...2 { try run(sql, on: connection) }
      #expect(connection.takeSteps(ofKept: sql) == 2 * ofOneRun)
    }
  }

  /// SQLite prepares a kept statement again at its step when the schema changed since: its columns are read after.
  @Test func aKeptStatementReadAfterItsTableGainedAColumnHasThatColumnToo() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      try run("INSERT INTO \"t\" (\"x\") VALUES (1)", on: connection)
      let all = "SELECT * FROM \"t\""
      func columns() throws -> [String]? {
        try connection.rows(
          all, binding: [], pieces: [all], readOnly: true, atMostOne: false,
          oneColumn: false
        ).first?.columns.names
      }
      #expect(try columns() == ["x"])
      try run("ALTER TABLE \"t\" ADD COLUMN \"y\" INTEGER NOT NULL DEFAULT 7", on: connection)
      #expect(connection.keeps(all), "the SELECT is no longer kept, so this test reads a new one")
      #expect(try columns() == ["x", "y"])
    }
  }

  /// The statements that read the keys are the package's own, and none of the 128 kept for the caller goes for one.
  @Test func aRefusalByAForeignKeyKeepsNoStatementButTheCallers() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      try run("CREATE TABLE \"c\" (\"t\" INTEGER REFERENCES \"p\") STRICT", on: connection)
      try run("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT", on: connection)
      let before = connection.keptCount
      let refused = #expect(throws: SQLiteError.self) {
        try run("INSERT INTO \"c\" (\"t\") VALUES (9)", on: connection)
      }
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "the INSERT of a row that refers to none threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(failure.foreignKeys.map(\.table) == ["c"])
      #expect(connection.keptCount == before + 1)
      #expect(try connection.foreignKeyViolations() == [])
      #expect(connection.keptCount == before + 1)
    }
  }

  /// Each write is asked for apart, and only the parse of a refused statement keeps more than the first.
  @Test func anOrdinaryParseKeepsTheFirstWriteAndNoneOfACascades() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      try run("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT", on: connection)
      try run(
        "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" ON DELETE CASCADE) STRICT",
        on: connection)
      try run("DELETE FROM \"p\"", on: connection)
      #expect(connection.writesOfLastParse == .init(hasFirst: true, kept: 0))
    }
  }

  /// A program that makes a table for each day would else keep a statement for each until it closes the database.
  @Test func anInsertIntoEachOfThreeTablesKeepsAsManyOwnStatementsAsIntoOne() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      var kept: [Int] = []
      for day in 1...3 {
        try run("CREATE TABLE \"day\(day)\" (\"x\" INTEGER NOT NULL) STRICT", on: connection)
        let sql = "INSERT INTO \"day\(day)\" (\"x\") VALUES (\(day))"
        _ = try connection.insertion(of: sql, pieces: [sql])
        kept.append(connection.ownKeptCount)
      }
      #expect(
        kept == [kept[0], kept[0], kept[0]],
        "after an insert into one, two and three tables the connection keeps \(kept) statements of its own"
      )
    }
  }

  /// What a call of one column costs that runs often: the statement that is kept, and none of the package's own. Only one
  /// that writes and returns the columns of its table by a `*` is prepared anew, after a look at the schema.
  @Test func aCallOfOneColumnAsksNothingMoreOfSQLiteUnlessItsRETURNINGHoldsAStar() async throws {
    try await withScratch { folder in
      let connection = try writer(in: folder)
      defer { connection.close() }
      func ownRuns(ofASecondCallOf sql: String) throws -> Int {
        func call() throws {
          _ = try connection.rows(
            sql, binding: [], pieces: [sql], readOnly: false, atMostOne: false, oneColumn: true)
        }
        try call()
        let before = connection.ownRuns
        try call()
        return connection.ownRuns - before
      }
      #expect(try ownRuns(ofASecondCallOf: "SELECT * FROM \"t\"") == 0)
      #expect(try ownRuns(ofASecondCallOf: "SELECT count(*) FROM \"t\"") == 0)
      #expect(
        try ownRuns(ofASecondCallOf: "UPDATE \"t\" SET \"x\" = \"x\" * 2 RETURNING \"x\" * 3") == 0)
      #expect(
        try ownRuns(ofASecondCallOf: "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING \"x\"") == 0)
      #expect(try ownRuns(ofASecondCallOf: "INSERT INTO \"t\" (\"x\") VALUES (1) RETURNING *") == 1)
    }
  }
}

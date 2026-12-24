import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The keys of a refused statement are read with the write lock held, for an error a caller may expect, in a schema of any
/// size. What is counted is the same on every machine, as no time is.
@Suite struct RefusalCostTests {
  private struct Cost: Equatable, CustomStringConvertible {
    let runsOfOwnStatements: Int
    let looksAtWrites: Int
    var description: String {
      "\(runsOfOwnStatements) runs of the package's own statements, \(looksAtWrites) looks at what is written"
    }
  }

  /// Of a DELETE from `t0`, whose rows `referring` tables refer to with an action, each with a second key to `t1`,
  /// from which a trigger deletes rows too where there is one, and a third to itself. That one is named, as the first's
  /// SET NULL updates its table, after the key of `last`, which refers to the table that the DELETE itself writes.
  private func cost(ofARefusalAmong referring: Int, withTrigger: Bool = false) async throws -> Cost
  {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "cost.db").path, file: .madeIfMissing,
        busyTimeout: .seconds(1))
      defer { connection.close() }
      func run(_ sql: String) throws {
        _ = try connection.execute(sql, binding: [], pieces: [sql])
      }
      try connection.control("BEGIN", during: .beginWrite)
      for parent in ["t0", "t1"] {
        try run("CREATE TABLE \"\(parent)\" (\"id\" INTEGER PRIMARY KEY) STRICT")
      }
      for n in 0..<referring {
        try run(
          """
          CREATE TABLE "c\(n)" ("id" INTEGER PRIMARY KEY, "a" INTEGER REFERENCES "t0" ("id") ON DELETE SET NULL, \
          "b" INTEGER REFERENCES "t1" ("id") ON DELETE CASCADE, \
          "c" INTEGER REFERENCES "c\(n)" ("id") ON DELETE SET NULL) STRICT
          """)
      }
      try run("CREATE TABLE \"last\" (\"a\" INTEGER REFERENCES \"t0\" (\"id\")) STRICT")
      if withTrigger {
        try run("CREATE TRIGGER \"also\" AFTER DELETE ON \"t0\" BEGIN DELETE FROM \"t1\"; END")
      }
      try run("INSERT INTO \"t0\" (\"id\") VALUES (1)")
      try run("INSERT INTO \"last\" (\"a\") VALUES (1)")
      let runs = connection.ownRuns
      let refused = try #require(throws: SQLiteError.self) { try run("DELETE FROM \"t0\"") }
      guard case .constraint(let failure) = refused else { throw refused }
      try #require(
        failure.foreignKeys.map(\.table) == ["last"] + (0..<referring).map { "c\($0)" }.sorted())
      let runsOfOwnStatements = connection.ownRuns - runs
      // the very work of the refusal once more, as the error that a caller gets holds no count
      let again = connection.namingForeignKeys(in: failure, of: "DELETE FROM \"t0\"")
      try #require(again.named == failure)
      return Cost(runsOfOwnStatements: runsOfOwnStatements, looksAtWrites: again.looks)
    }
  }

  @Test func aRefusalReadsEachTableOnceHoweverManyKeysReferToIt() async throws {
    for referring in [20, 40] {
      let cost = try await cost(ofARefusalAmong: referring)
      // the tables that refer, `last`, `t0` and `t1`, each once; the keys, the schema's objects and its STRICT tables
      #expect(
        cost.runsOfOwnStatements == referring + 3 + 3,
        "with \(referring) tables that refer: \(cost)")
    }
  }

  /// A look at every table written for each key would take four times as many for twice the tables.
  @Test(arguments: [false, true])
  func theLooksARefusalTakesGrowAsTheKeysDo(withTrigger: Bool) async throws {
    var looks: [Int] = []
    for referring in [20, 40, 60] {
      looks.append(
        try await cost(ofARefusalAmong: referring, withTrigger: withTrigger).looksAtWrites)
    }
    #expect(looks[1] > looks[0])
    #expect(
      looks[2] - looks[1] == looks[1] - looks[0],
      "with 20, 40 and 60 tables that refer, a refusal looked \(looks) times at what is written, want as many more each time"
    )
  }
}

import Foundation
import OneSQLite
import TestSupport
import Testing

/// In a schema where one statement reaches many tables, the keys of its own table are the first to look at, so they do not
/// stand among those of tables whose names merely sort before.
@Suite struct ForeignKeyOrderTests {
  /// `anchors` go with their harbor. By name, `arrivals` and `barnacles`, which refer to them, sort before `ropes` and
  /// `voyages`, which refer to `harbors`.
  private func port(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      let statements: [SQL] = [
        "CREATE TABLE \"harbors\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"anchors\" (\"id\" INTEGER PRIMARY KEY, \"harbor\" INTEGER REFERENCES \"harbors\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"arrivals\" (\"anchor\" INTEGER REFERENCES \"anchors\" (\"id\")) STRICT",
        "CREATE TABLE \"barnacles\" (\"anchor\" INTEGER REFERENCES \"anchors\" (\"id\")) STRICT",
        "CREATE TABLE \"ropes\" (\"harbor\" INTEGER REFERENCES \"harbors\" (\"id\")) STRICT",
        "CREATE TABLE \"voyages\" (\"harbor\" INTEGER REFERENCES \"harbors\" (\"id\")) STRICT",
        "INSERT INTO \"harbors\" (\"id\") VALUES (1)",
        "INSERT INTO \"anchors\" (\"id\", \"harbor\") VALUES (1, 1)",
        "INSERT INTO \"barnacles\" (\"anchor\") VALUES (1)",
        "INSERT INTO \"ropes\" (\"harbor\") VALUES (1)",
        "INSERT INTO \"voyages\" (\"harbor\") VALUES (1)",
        "CREATE TRIGGER \"arrived\" AFTER INSERT ON \"voyages\" BEGIN INSERT INTO \"arrivals\" (\"anchor\") VALUES (9); END",
        "CREATE TRIGGER \"diverted\" AFTER UPDATE ON \"voyages\" BEGIN INSERT INTO \"arrivals\" (\"anchor\") VALUES (9); END",
        "CREATE TABLE \"logs\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"logged\" AFTER INSERT ON \"logs\" BEGIN INSERT INTO \"voyages\" (\"harbor\") VALUES (9); END",
      ]
      for statement in statements { try tx.execute(statement) }
    }
    return db
  }

  private func refusal(of statement: SQL) async throws -> (keys: [String], words: String) {
    try await withScratch { folder in
      let db = try await port(folder)
      let error = try await #require(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(statement) }
      }
      try await db.closeWithEveryFileThere()
      guard case .constraint(let failure) = error else {
        throw TestSupportFailure(
          "\(statement.text) threw \(error), want SQLiteError.constraint of a foreign key: look at the rows that port(_:) makes"
        )
      }
      return (
        failure.foreignKeys.map { "\($0.table) to \($0.parent)" },
        "\(SQLiteError.constraint(failure))"
      )
    }
  }

  @Test func aDeleteNamesTheKeysToItsOwnTableBeforeThoseItsCascadeReaches() async throws {
    let refused = try await refusal(of: "DELETE FROM \"harbors\"")
    #expect(
      refused.keys == [
        "ropes to harbors", "voyages to harbors", "arrivals to anchors", "barnacles to anchors",
      ])
  }

  @Test(
    arguments: [
      "INSERT INTO \"voyages\" (\"harbor\") VALUES (9)", "UPDATE \"voyages\" SET \"harbor\" = 9",
    ] as [SQL])
  func anInsertAndAnUpdateNameTheKeyOfTheirOwnTableBeforeThatOfATriggers(_ statement: SQL)
    async throws
  {
    let refused = try await refusal(of: statement)
    #expect(refused.keys == ["voyages to harbors", "arrivals to anchors"])
  }

  @Test func aDropTableNamesTheKeysToTheTableDroppedBeforeThoseItsCascadeReaches() async throws {
    let refused = try await refusal(of: "DROP TABLE \"harbors\"")
    #expect(
      refused.keys == [
        "ropes to harbors", "voyages to harbors", "arrivals to anchors", "barnacles to anchors",
      ])
  }

  @Test func theErrorSaysWhichKeysComeFirstWhereTheListHoldsBothParts() async throws {
    let refused = try await refusal(of: "UPDATE \"voyages\" SET \"harbor\" = 9")
    #expect(
      refused.words
        == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `UPDATE \"voyages\" SET \"harbor\" = 9`; a row would refer to a row that is not there, by one of these foreign keys, or another, as they are told from the schema, first those from or to the table that the statement itself writes: `voyages` (`harbor`) to `harbors` (`id`); `arrivals` (`anchor`) to `anchors` (`id`): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
    )
  }

  /// All to the table that the statement writes, and all reached by its trigger alone.
  @Test(
    arguments: [
      (
        "UPDATE \"harbors\" SET \"id\" = 2",
        "`anchors` (`harbor`) to `harbors` (`id`); `ropes` (`harbor`) to `harbors` (`id`); `voyages` (`harbor`) to `harbors` (`id`)"
      ),
      (
        "INSERT INTO \"logs\" (\"line\") VALUES ('a')",
        "`arrivals` (`anchor`) to `anchors` (`id`); `voyages` (`harbor`) to `harbors` (`id`)"
      ),
    ] as [(SQL, String)])
  func theErrorSaysNothingOfAnOrderWhereTheListHoldsOnePart(_ statement: SQL, _ keys: String)
    async throws
  {
    let refused = try await refusal(of: statement)
    #expect(
      refused.words.contains(
        "by one of these foreign keys, or another, as they are told from the schema: \(keys): insert"
      ), "it says: \(refused.words)")
  }
}

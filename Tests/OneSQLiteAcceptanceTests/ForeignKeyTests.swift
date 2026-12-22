import Foundation
import OneSQLite
import TestSupport
import Testing

/// SQLite says of a refused foreign key only that one failed: which it can have been is read from the schema.
@Suite struct ForeignKeyTests {
  private static let clubOfMember = "members (club) to Clubs (id)"
  private static let memberOfLoan = "loans (member) to members (id)"
  private static let clubOfBadge = "badges (club) to clubs (id)"
  private static let seatOfTicket = "tickets (row, number) to seats (row, number)"
  private static let clubOfVisit = "visits (club) to clubs (id)"

  private func written(_ keys: [SQLiteForeignKey]) -> [String] {
    keys.map {
      "\($0.table) (\($0.columns.joined(separator: ", "))) to \($0.parent) (\($0.parentColumns.joined(separator: ", ")))"
    }
  }

  /// `members` go with their club, which their loans may hinder; `badges` lose theirs and `visits` fall back on club 7,
  /// which is not there; the key of `members` names its parent in another case, and no column of it.
  private func club(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      let statements: [SQL] = [
        "CREATE TABLE \"clubs\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT UNIQUE) STRICT",
        "CREATE TABLE \"members\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT, \"club\" INTEGER REFERENCES \"Clubs\" ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"loans\" (\"member\" INTEGER REFERENCES \"members\" (\"id\")) STRICT",
        "CREATE TABLE \"badges\" (\"club\" INTEGER REFERENCES \"clubs\" (\"id\") ON DELETE SET NULL ON UPDATE RESTRICT) STRICT",
        "CREATE TABLE \"visits\" (\"club\" INTEGER DEFAULT 7 REFERENCES \"clubs\" (\"id\") ON DELETE SET DEFAULT ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"seats\" (\"row\" INTEGER, \"number\" INTEGER, PRIMARY KEY (\"row\", \"number\")) STRICT",
        "CREATE TABLE \"tickets\" (\"row\" INTEGER, \"number\" INTEGER, FOREIGN KEY (\"row\", \"number\") REFERENCES \"seats\") STRICT",
        "CREATE TABLE \"log\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"logged\" AFTER INSERT ON \"log\" BEGIN INSERT INTO \"loans\" (\"member\") VALUES (99); END",
        "CREATE TABLE \"halls\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"doors\" (\"hall\" INTEGER REFERENCES \"halls\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TRIGGER \"moved\" AFTER DELETE ON \"halls\" BEGIN UPDATE \"doors\" SET \"hall\" = 99; END",
        "INSERT INTO \"halls\" (\"id\") VALUES (1)",
        "INSERT INTO \"doors\" (\"hall\") VALUES (1)",
        "INSERT INTO \"clubs\" (\"id\", \"name\") VALUES (1, 'chess'), (2, 'go')",
        "INSERT INTO \"members\" (\"id\", \"club\") VALUES (10, 1)",
        "INSERT INTO \"loans\" (\"member\") VALUES (10)",
        "INSERT INTO \"badges\" (\"club\") VALUES (2)",
        "INSERT INTO \"visits\" (\"club\") VALUES (2)",
        "INSERT INTO \"seats\" (\"row\", \"number\") VALUES (3, 4)",
        "INSERT INTO \"tickets\" (\"row\", \"number\") VALUES (3, 4)",
      ]
      for statement in statements { try tx.execute(statement) }
    }
    return db
  }

  /// A statement that a foreign key refuses, and the keys its error is to name.
  struct Refused: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let statement: SQL
    let keys: [String]
  }

  @Test(arguments: [
    Refused(
      testDescription: "an INSERT: the keys of its own table",
      statement: "INSERT INTO \"members\" (\"club\") VALUES (\(9))", keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE: the key whose column it sets",
      statement: "UPDATE \"members\" SET \"club\" = 9", keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE of a key referred to: the keys whose action does not mend them",
      statement: "UPDATE \"clubs\" SET \"id\" = 3 WHERE \"id\" = 2",
      keys: [clubOfBadge, clubOfMember]),
    Refused(
      testDescription: "a DELETE: the key of a cascade's rows, and the one a SET DEFAULT writes",
      statement: "DELETE FROM \"clubs\" WHERE \"id\" = 1", keys: [memberOfLoan, clubOfVisit]),
    Refused(
      testDescription: "a key of two columns, whose parent's are not named",
      statement: "DELETE FROM \"seats\"", keys: [seatOfTicket]),
    Refused(
      testDescription: "a trigger's INSERT",
      statement: "INSERT INTO \"log\" (\"line\") VALUES ('a')",
      keys: [memberOfLoan]),
    Refused(
      testDescription: "a trigger's UPDATE of a column that its key's SET NULL sets too",
      statement: "DELETE FROM \"halls\"", keys: ["doors (hall) to halls (id)"]),
    Refused(
      testDescription: "a REPLACE, which deletes the row in its way",
      statement: "REPLACE INTO \"members\" (\"id\", \"club\") VALUES (10, 9)",
      keys: [memberOfLoan, clubOfMember]),
    Refused(
      testDescription: "a DROP TABLE", statement: "DROP TABLE \"seats\"", keys: [seatOfTicket]),
  ])
  func aStatementAForeignKeyRefusesNamesTheKeysItCanBreak(_ refused: Refused) async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(refused.statement) }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "\(refused.statement.text) threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint of a foreign key"
        )
        return
      }
      #expect(failure.message == "FOREIGN KEY constraint failed")
      #expect(written(failure.foreignKeys) == refused.keys)
    }
  }

  @Test func aRowReadBackFromAnInsertAForeignKeyRefusesNamesTheKeyToo() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        _ = try await db.write { tx in
          try tx.insert("INSERT INTO \"members\" (\"club\") VALUES (\(9))")
        }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "tx.insert of a member whose club, 9, is not there threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == [Self.clubOfMember])
      #expect(failure.sql == "INSERT INTO \"members\" (\"club\") VALUES (:value1)")
    }
  }

  @Test func oneKeyIsNamedAsTheOneAndSeveralAsThoseItCanHaveBeen() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let several = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("DELETE FROM \"clubs\" WHERE \"id\" = 1") }
      }
      #expect(
        several?.description
          == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `DELETE FROM \"clubs\" WHERE \"id\" = 1`; a row would refer to a row that is not there, by one of these foreign keys, of which SQLite does not say which: `loans` (`member`) to `members` (`id`); `visits` (`club`) to `clubs` (`id`): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
      )
      let one = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("DELETE FROM \"seats\"") }
      }
      #expect(
        one?.description.contains(
          "a row that is not there, by the foreign key of `tickets` (`row`, `number`) to `seats` (`row`, `number`): insert"
        ) == true, "one key says: \(one.map { "\($0)" } ?? "no SQLiteError")")
    }
  }

  @Test func aConstraintOfAnotherKindNamesNoForeignKey() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"members\" (\"id\", \"club\") VALUES (10, 9)")
        }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "the INSERT of a member whose id, 10, is taken threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == [])
    }
  }

  /// What the words of a refused commit tell the caller to run.
  @Test func aBodyReadsTheRowsThatItsCommitWouldBeRefusedFor() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let tables = try await db.write { tx in
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") DEFERRABLE INITIALLY DEFERRED) STRICT"
        )
        try tx.execute("INSERT INTO \"c\" (\"p\") VALUES (9)")
        let left = try tx.rows("PRAGMA foreign_key_check").map { row in
          "\(try row["table"] as String) \(try row["rowid"] as Int) \(try row["parent"] as String)"
        }
        try tx.execute("DELETE FROM \"c\"")
        return left
      }
      #expect(tables == ["c 1 p"])
    }
  }
}

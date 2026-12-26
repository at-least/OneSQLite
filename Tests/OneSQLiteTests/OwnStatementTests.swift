import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct OwnStatementTests {
  /// SQLite has no way to make one of the package's own statements fail on purpose: one that cannot run stands for it.
  @Test func aFailureOfAStatementOfThePackageInsideACallNamesTheCallersStatement() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "own.db").path
      let connection = try Connection(
        writing: path, file: .madeIfMissing, busyTimeout: .seconds(1))
      defer { connection.close() }
      let callers = "INSERT INTO \"t\" (\"x\") VALUES (1)"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try connection.answerOfOwn("SELECT \"x\" FROM \"missing\"", inCallOf: callers)
      }
      let log = try logPath(besideFileAt: path)
      #expect(
        refused
          == .failed(
            SQLiteFailure(
              code: SQLITE_ERROR, extendedCode: SQLITE_ERROR, message: "no such table: missing",
              sql: callers, step: .statement, busyTimeout: .seconds(1), log: log)))
    }
  }

  /// Only another program gives a table such a name.
  @Test func aViolationInATableWhoseNameIsNotUTF8IsToldWithItsBrokenCharacterReplaced() async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "named.db").path
      unsafe sqlite3_close_v2(
        try otherConnection(
          path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
          running: """
            PRAGMA foreign_keys = OFF;
            CREATE TABLE "p" ("id" INTEGER PRIMARY KEY);
            CREATE TABLE "cZ" ("p" INTEGER REFERENCES "p" ("id"));
            INSERT INTO "cZ" VALUES (7);
            PRAGMA writable_schema = ON;
            UPDATE sqlite_schema SET "name" = 'c' || CAST(X'FF' AS TEXT), "tbl_name" = 'c' || CAST(X'FF' AS TEXT),
              "sql" = replace("sql", 'Z', CAST(X'FF' AS TEXT)) WHERE "name" = 'cZ';
            """))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      await #expect(
        throws: SQLiteError.foreignKeyViolations([
          SQLiteForeignKeyViolation(table: "c\u{FFFD}", rowID: 1, parent: "p")
        ])
      ) {
        try await db.writeWithoutForeignKeys { _ in }
      }
      try await db.closeWithEveryFileThere()
    }
  }

  /// Only another program gives a table such a name: `m\u{FFFD}` refers to `p`, and the statement breaks the key of `c`.
  @Test func aTableWhoseNameIsNotUTF8SilencesNoForeignKeyAndItsOwnIsNamed() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "named.db").path
      unsafe sqlite3_close_v2(
        try otherConnection(
          path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
          running: """
            CREATE TABLE "p" ("id" INTEGER PRIMARY KEY);
            CREATE TABLE "c" ("p" INTEGER REFERENCES "p" ("id"));
            CREATE TABLE "mZ" ("p" INTEGER REFERENCES "p" ("id"));
            INSERT INTO "p" VALUES (1);
            INSERT INTO "c" VALUES (1);
            PRAGMA writable_schema = ON;
            UPDATE sqlite_schema SET "name" = 'm' || CAST(X'FF' AS TEXT), "tbl_name" = 'm' || CAST(X'FF' AS TEXT),
              "sql" = replace("sql", 'Z', CAST(X'FF' AS TEXT)) WHERE "name" = 'mZ';
            """))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("DELETE FROM \"p\"") }
      }
      if case .constraint(let failure) = refused {
        #expect(failure.foreignKeys.map(\.table) == ["c", "m\u{FFFD}"])
      } else {
        Issue.record(
          "the DELETE of a row referred to threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
      }
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite opens no file with such a schema. A connection that has read the schema reads it no second time while its
  /// version stays, which a write of another program to `sqlite_schema` itself leaves as it was.
  @Test(arguments: ["tbl_name", "rootpage"])
  func aSchemaThatHoldsWhatSQLiteWritesInNoneIsToldAsThatByARefusal(_ column: String) async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      unsafe sqlite3_close_v2(
        try otherConnection(
          folder.appending(path: "test.db").path, flags: SQLITE_OPEN_READWRITE,
          running:
            "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET \"\(column)\" = NULL WHERE \"name\" = 'parents'"
        ))
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("UPDATE \"children\" SET \"parent\" = 9") }
      }
      #expect(
        refused?.description
          == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `UPDATE \"children\" SET \"parent\" = 9`; a row would refer to a row that is not there, by a foreign key that is not known, as a row of the schema holds NULL as its `\(column)`, which SQLite writes in none and another program did (SELECT * FROM sqlite_schema shows it): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
      )
      try await db.closeWithEveryFileThere()
    }
  }
}

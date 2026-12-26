import Foundation
import OneSQLite
import TestSupport
import Testing

private let wordsOfEachRefusal: [(SQLiteError, String)] = [
  (.noStatement(sql: "  "), "no statement in `  `: give the call one SQL statement"),
  (
    .severalStatements(sql: "A; B"),
    "more than one statement in one call: `A; B`; call tx.execute once per statement"
  ),
  (
    .transactionControl(sql: "COMMIT"),
    "a body may not begin, commit, roll back or make a savepoint: `COMMIT`; the transaction ends with the body, and a throw rolls it back"
  ),
  (
    .connectionSetting(sql: "S"),
    "this statement would change a setting the package fixes, copy the write-ahead log, or keep data outside the file: `S`; a body sets only PRAGMA user_version, and keeps its data in the file's own tables (no ATTACH, nothing temporary); to rebuild a table others refer to with foreign keys off, call db.writeWithoutForeignKeys; to empty the write-ahead log, call db.emptyWriteAheadLog() outside any body"
  ),
  (
    .nulInSQL(sql: "S"),
    "the SQL holds a NUL character, where SQLite would stop reading: `S`; the NUL came in the literal, in SQL(trusted:) or in \\(identifier:): a text that may hold one is interpolated as \\(value)"
  ),
  (
    .notANumber(sql: "S", valueNumber: 2),
    "interpolated value 2 (shown as :value2) of `S` is a Double that is NaN, which SQLite stores as NULL: interpolate nil, or a number"
  ),
  (
    .handParameter(sql: "S"),
    "`S` has a parameter written by hand: write each value where it goes as \\(value), never ?, ?1 or :name"
  ),
  (
    .valueNotAParameter(sql: "S", valueNumber: 3),
    "interpolated value 3 (shown as :value3) of `S` stands inside quotes or a comment, where it is text and no parameter: join it in SQL, as in LIKE '%' || \\(value) || '%'"
  ),
  (
    .valueOrdersNothing(sql: "S", valueNumber: 1),
    "interpolated value 1 (shown as :value1) of `S` stands where ORDER BY, GROUP BY or PARTITION BY takes a column, and a value there is a constant that orders nothing: write a column's name as \\(identifier:), and a direction or an expression in the SQL itself"
  ),
  (
    .listTakenForOneValue(sql: "S", valueNumber: 2),
    "interpolated value 2 (shown as :value2) of `S` is a list, or the JSON of one, beside an operator that takes one value there: right after =, <>, <, IS, LIKE, BETWEEN, AND or another, or right before =, <>, <, IS, LIKE, BETWEEN, IN or another; SQLite would use the list's first element alone: write \"x\" IN (\\(ids)), the list on the right, for what is equal to any of its elements, \"x\" NOT IN (\\(ids)) for what is equal to none, or interpolate the one value that is meant in place of the list; to compare with the first element of a SELECT FROM json_each that you wrote, end it with LIMIT 1"
  ),
  (
    .wrongCall(sql: "S", returnsRows: true),
    "`S` returns rows: read them with tx.rows or tx.row (one column with tx.values, tx.value or tx.oneValue), not tx.execute"
  ),
  (
    .wrongCall(sql: "S", returnsRows: false),
    "`S` returns no rows: run it with tx.execute inside db.write, not tx.rows or tx.row"
  ),
  (.writeInRead(sql: "S"), "`S` writes: run it inside db.write, not db.read"),
  (
    .writeOfWhatIsRead(sql: "S", table: nil, readBy: "R"),
    "`S` writes while tx.forEachRow gives the rows of `R`, a PRAGMA, for which SQLite does not say what tables it reads, nor whether a row so written comes too: take its rows with tx.rows, and write then"
  ),
  (
    .writeOfWhatIsRead(sql: "S", table: "t", readBy: "R"),
    "`S` changes `t`, itself or by a trigger or a foreign key, while tx.forEachRow reads it for `R`, where SQLite does not say whether a row so written comes too: write once tx.forEachRow has returned, or read the rows in parts by a key with tx.rows (WHERE \"id\" > \\(last) ORDER BY \"id\" LIMIT 1000) and write between two parts"
  ),
  (
    .notUTF8(column: "c", sql: "S"),
    "column `c` of `S` holds TEXT that is not UTF-8, which a String would hold changed: select its bytes with CAST(… AS BLOB) and read them as Data"
  ),
  (
    .severalRows(sql: "S"),
    "`S` returned more than one row where one is read (tx.row, tx.value, tx.oneValue, tx.insert): make it give one (a key, or ORDER BY … LIMIT 1), or read tx.rows or tx.values"
  ),
  (
    .noRow(sql: "S"),
    "`S` returned no row, where tx.oneValue reads one: where none may come, read it with tx.value, which gives nil then; where one must come, look at what left it out (the WHERE, a LIMIT, the rows that the tables hold)"
  ),
  (
    .noValue(column: "c", sql: "S", wanted: "Int64"),
    "column `c` of `S` is NULL, where tx.oneValue reads a value: where a NULL may come, as max() and sum() give over no rows, read it with tx.value as Int64?, which is nil then, or give the SQL what stands for it (COALESCE(sum(…), 0))"
  ),
  (
    .notOneColumn(sql: "S", columns: ["a", "b"]),
    "`S` returns 2 columns (`a`, `b`) to tx.value, tx.oneValue or tx.values, which read one: select the one column, or read the rows with tx.row or tx.rows"
  ),
  (
    .nothingInserted(sql: "S"),
    "`S` inserted no row, so tx.insert has no id to return: where inserting none is expected (OR IGNORE, ON CONFLICT DO NOTHING, INSERT … SELECT), end the statement with a RETURNING of the row's id (RETURNING \"id\", or RETURNING rowid) and read it with tx.value as an Int64?, which gives nil where no row was inserted; the statement itself wrote no row, but a trigger of its table can have written some by now: let this error leave the body, which rolls them back, as a body that catches it and goes on commits them"
  ),
  (
    .notAnInsert(sql: "S"),
    "tx.insert runs an INSERT or a REPLACE with no RETURNING of its own, which `S` is not: run it with tx.execute, or with tx.row or tx.rows when it has a RETURNING"
  ),
  (
    .insertWithoutRowid(sql: "S", table: .withoutRowid),
    "`S` inserts into a WITHOUT ROWID table, which has no rowid for tx.insert to give back: end the INSERT with a RETURNING of the table's key and read it with tx.row"
  ),
  (
    .insertWithoutRowid(sql: "S", table: .view),
    "`S` inserts into a view, whose INSTEAD OF trigger makes the row, and tx.insert gives back only a row its own statement made: insert into the table the view shows"
  ),
  (
    .insertWithoutRowid(sql: "S", table: .virtual),
    "`S` inserts into a virtual table, which gives tx.insert -1 for the rowid SQLite chose: run it with tx.execute and read SELECT last_insert_rowid()"
  ),
  (
    .insertWithoutRowid(sql: "S", table: .rowidNamesTaken),
    "`S` inserts into a table with columns named rowid, _rowid_ and oid, which hide its rowid from tx.insert's RETURNING: rename one of those columns"
  ),
  (
    .noSuchColumn(column: "c", sql: "S", columns: ["a", "b"]),
    "no column `c` in the rows of `S`; its columns are `a`, `b`: name it with AS"
  ),
  (
    .noSuchColumn(column: "c", sql: "S", columns: [":value1"]),
    "no column `c` in the rows of `S`; its columns are `:value1`: a value stands where a column's name is wanted, so write the name as \\(identifier:)"
  ),
  (
    .ambiguousColumn(column: "c", sql: "S"),
    "column `c` appears more than once in the rows of `S`: give each its own name with AS"
  ),
  (
    .mismatch(column: "c", sql: "S", wanted: "Int64", found: .null),
    "column `c` of `S` is NULL: read it as Int64?"
  ),
  (
    .mismatch(column: "c", sql: "S", wanted: "Int64", found: .text("x")),
    "column `c` of `S` holds TEXT, which does not read as Int64: read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)"
  ),
  (
    .mismatch(column: "c", sql: "S", wanted: "Int", found: .real(2.5)),
    "column `c` of `S` holds REAL, which does not read as Int: read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)"
  ),
  (
    .mismatch(column: "c", sql: "S", wanted: "String", found: .blob(Data([0, 1, 2]))),
    "column `c` of `S` holds BLOB, which does not read as String: read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)"
  ),
  (
    .mismatch(column: "c", sql: "S", wanted: "Date?", found: .integer(5)),
    "column `c` of `S` holds INTEGER, which does not read as Date? (TEXT YYYY-MM-DD HH:MM:SS.SSS, UTC): read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)"
  ),
  (
    .dateOutOfRange(
      Date(timeIntervalSinceReferenceDate: 252_423_993_600), sql: "S", valueNumber: 2),
    "interpolated value 2 (shown as :value2) of `S` is the Date 252423993600.0 s since 2001, outside years 1601 to 9999, the stored form's range: interpolate a Date inside them, or nil"
  ),
  (
    .timedOut(sql: "S", limit: .seconds(10)),
    "this read reached its limit of 10.0 seconds and was stopped at `S`: make it read less (a narrower WHERE, an index that serves it), or give db.read(within:) a longer limit"
  ),
  (
    .timedOut(sql: nil, limit: .milliseconds(100)),
    "this read waited its whole limit of 0.1 seconds for a free reader, or for another program's lock on the file, so its body never ran: call again; give the long reads that hold the readers a limit with db.read(within:), and where another program keeps the file locked, end its transaction or the program"
  ),
  (
    .timedOut(sql: nil, limit: .zero),
    "this read was given a limit of 0.0 seconds, so its body never ran: give db.read(within:) a limit above zero"
  ),
  (
    .transactionEnded,
    "this transaction value was used after its body returned: use it only inside the body it was given to"
  ),
  (
    .rolledBack(sql: "S"),
    "SQLite rolled this transaction back after an earlier error, so `S` was not run, or not to its end: do not catch that error inside the body, or throw it again"
  ),
  (
    .rolledBack(sql: nil),
    "SQLite rolled this transaction back after an error the body caught, so nothing was committed: do not catch that error inside the body, or throw it again"
  ),
]

private let checkTheStatement =
  "; SQLite's words above are all that is known: check the statement, its values, and the tables and columns it names against them"

@Suite struct WordsTests {
  @Test(arguments: wordsOfEachRefusal)
  func aRefusalSaysWhatIsWrongAndItsFix(_ refusal: SQLiteError, _ words: String) {
    #expect(refusal.description == words)
  }

  @Test func aSyntaxErrorAtASelectWithNoListIsNotToldOfLists() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in try tx.rows("SELECT 1 AS \"x\" SELECT 2") }
      }
      let words = refused?.description ?? ""
      #expect(
        words
          == "SQLite failed (1): near \"SELECT\": syntax error, for `SELECT 1 AS \"x\" SELECT 2`"
          + checkTheStatement,
        "a syntax error at a SELECT in a statement with no list says: \(words)")
    }
  }

  @Test func aNULLThatAWriteReturnsIsToldWithTheRowThatIsWrittenAndACatchCommits() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"n\" (\"x\") VALUES (NULL) RETURNING \"x\""
      let refused = try await db.write { tx in
        try tx.execute("CREATE TABLE \"n\" (\"x\" INTEGER) STRICT")
        return #expect(throws: SQLiteError.self) { try tx.oneValue(sql) as Int64 }
      }
      let count: Int64 = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"n\"") }
      #expect(count == 1)
      #expect(refused == .noValue(column: "x", sql: sql.text, wanted: "Int64"))
      let words = "\(refused.map { "\($0)" } ?? "")"
      #expect(
        words.contains("; the statement has changed its rows by now: let this error leave"),
        "\(words)")
    }
  }

  @Test func aValueInTheBodyOfATriggerOrAViewIsToldThatItTakesNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let limit: Int64 = 9
      let refusals: [(SQL, String)] = [
        (
          "CREATE TRIGGER \"no9\" BEFORE INSERT ON \"t\" WHEN NEW.\"x\" = \(limit) BEGIN SELECT RAISE(ABORT, 'no 9'); END",
          "trigger cannot use variables"
        ),
        (
          "CREATE TRIGGER \"g\" AFTER INSERT ON \"t\" BEGIN DELETE FROM \"t\" WHERE \"x\" = \(limit); END",
          "trigger cannot use variables"
        ),
        (
          "CREATE VIEW \"large\" AS SELECT \"x\" FROM \"t\" WHERE \"x\" > \(limit)",
          "parameters are not allowed in views"
        ),
      ]
      for (sql, sqlitesWords) in refusals {
        let refused = await #expect(throws: SQLiteError.self) {
          try await db.write { tx in try tx.execute(sql) }
        }
        let words = refused?.description ?? ""
        #expect(
          words
            == "SQLite failed (1): \(sqlitesWords), for `\(sql.text)`; the body of a trigger or a view takes no value: write an integer there as \\(literal:), any other in the SQL itself",
          "a value interpolated there says: \(words)")
      }
    }
  }

  @Test func aValueInAnExpressionTheSchemaKeepsIsToldThatItTakesNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let prohibited =
        "; an expression the schema keeps (a CHECK, a generated column, an index) takes no value: write an integer there as \\(literal:), any other in the SQL itself"
      let inDefault =
        "; if a value stands in that DEFAULT, which the schema keeps and which takes none, write an integer there as \\(literal:), any other in the SQL itself"
      let refusals: [(SQL, String, String)] = [
        (
          "CREATE TABLE \"d\" (\"a\" INTEGER DEFAULT (\(1)))",
          "default value of column [a] is not constant", inDefault
        ),
        (
          "CREATE TABLE \"d\" (\"a\" INTEGER CHECK (\"a\" > \(1)))",
          "parameters prohibited in CHECK constraints", prohibited
        ),
        (
          "CREATE TABLE \"d\" (\"a\" INTEGER, \"b\" AS (\"a\" + \(1)))",
          "parameters prohibited in generated columns", prohibited
        ),
        (
          "CREATE INDEX \"i\" ON \"t\" (\"x\" + \(1))",
          "parameters prohibited in index expressions",
          prohibited
        ),
        (
          "CREATE INDEX \"i\" ON \"t\" (\"x\") WHERE \"x\" > \(1)",
          "parameters prohibited in partial index WHERE clauses", prohibited
        ),
        // SQLite's words do not say what in the DEFAULT is not constant, so the hint is an if
        (
          "CREATE TABLE \"d\" (\"a\" INTEGER, \"b\" INTEGER DEFAULT (\"a\" + 1), \"c\" INTEGER CHECK (\"c\" > \(1)))",
          "default value of column [b] is not constant", inDefault
        ),
        (
          "CREATE TABLE \"d\" (\"a\" INTEGER, \"b\" INTEGER DEFAULT (\"a\" + 1))",
          "default value of column [b] is not constant", checkTheStatement
        ),
      ]
      for (sql, sqlitesWords, hint) in refusals {
        let refused = await #expect(throws: SQLiteError.self) {
          try await db.write { tx in try tx.execute(sql) }
        }
        let words = refused?.description ?? ""
        #expect(
          words == "SQLite failed (1): \(sqlitesWords), for `\(sql.text)`\(hint)",
          "a value interpolated there says: \(words)")
      }
    }
  }

  @Test func aRowidReadFromATableWithoutOneIsNotToldOfInsert() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"coded\" (\"code\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
          return try tx.rows("SELECT rowid FROM \"coded\"")
        }
      }
      let words = refused?.description ?? ""
      #expect(
        words == "SQLite failed (1): no such column: rowid, for `SELECT rowid FROM \"coded\"`"
          + checkTheStatement,
        "a rowid read by a statement tx.insert did not make says: \(words)")
    }
  }

  @Test func aFileSQLiteCannotOpenIsToldWhatAFileNeeds() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "no-such-folder/test.db").path
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      let words = refused?.description ?? ""
      #expect(
        words
          == "SQLite cannot open `\(path)` (14): unable to open database file; its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database",
        "a file in a folder that is not there says: \(words)")
    }
  }

  @Test func aPathHoldingANULIsToldToNameAFile() async throws {
    let path = "short\0.db"
    let refused = #expect(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
    }
    let words = refused?.description ?? ""
    #expect(
      words
        == "cannot open `\(path)`: the path holds a NUL character: give the path of a file on disk",
      "a path holding a NUL says: \(words)")
  }

  @Test func aFailureOfTheCheckOfForeignKeysSaysItCameFromThatCheck() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in
          try tx.execute("CREATE TABLE \"p\" (\"a\" INTEGER) STRICT")
          try tx.execute("CREATE TABLE \"c\" (\"a\" INTEGER REFERENCES \"p\" (\"a\")) STRICT")
          try tx.execute("INSERT INTO \"c\" (\"a\") VALUES (1)")
        }
      }
      let words = refused?.description ?? ""
      #expect(
        words.hasSuffix(
          ", in the check of every foreign key before the commit; a foreign key refers to columns that are not its table's PRIMARY KEY and have no UNIQUE index: refer to the key, or make a UNIQUE index of those columns first"
        ),
        "a reference that cannot be checked says: \(words)")
    }
  }

  @Test func aConstraintIsToldWhatMeetsIt() async throws {
    try await withScratch { folder in
      let db = try await family(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute(
          "CREATE TRIGGER \"kept\" BEFORE DELETE ON \"t\" BEGIN SELECT RAISE(ABORT, 'the rows of t are kept'); END"
        )
      }
      let refusals: [(SQL, String)] = [
        (
          "INSERT INTO \"parents\" (\"id\") VALUES (1)",
          "SQLite refused by a constraint (1555): UNIQUE constraint failed: parents.id, for `INSERT INTO \"parents\" (\"id\") VALUES (1)`; change the values, or the rows already there that conflict, to meet the constraint named"
        ),
        (
          "INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 2)",
          "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `INSERT INTO \"children\" (\"id\", \"parent\") VALUES (11, 2)`; a row would refer to a row that is not there, by the foreign key of `children` (`parent`) to `parents` (`id`) (told from the schema, so it can be another): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
        ),
        (
          "DELETE FROM \"t\"",
          "SQLite refused by a constraint (1811): the rows of t are kept, for `DELETE FROM \"t\"`; a trigger refused it, and the words are the trigger's: look at the triggers of the table written to"
        ),
      ]
      for (sql, want) in refusals {
        let refused = await #expect(throws: SQLiteError.self) {
          try await db.write { tx in try tx.execute(sql) }
        }
        #expect(refused?.description == want)
      }
    }
  }

  @Test func aStringWhereAPartOfAStatementWasMeantIsToldToJoinItAsSQL() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let part = "SELECT 1"
      let refused = await #expect(throws: SQLiteError.self) {
        _ = try await db.read { tx in try tx.rows("SELECT * FROM (\(part))") }
      }
      let words = refused?.description ?? ""
      #expect(
        words
          == "SQLite failed (1): near \":value1\": syntax error, for `SELECT * FROM (:value1)`; if a value stands there where SQLite takes no parameter, write a table's or column's name as \\(identifier:), a part of the statement as \\(sql:), an integer as \\(literal:)",
        "a part given as a String says: \(words)")
    }
  }

  @Test func anOpenThatADirectoryAtItsWALPathStopsIsToldToLookThere() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try FileManager.default.createDirectory(
        atPath: path + "-wal", withIntermediateDirectories: false)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      let said = refused?.description ?? "nothing"
      #expect(
        said.hasSuffix(
          "; look at the disk the file is on, and at what stands at its path with -wal and with -shm after it: SQLite makes a file at each, so no directory may be there, and this process must be allowed to read and write them"
        ), "it says: \(said)")
    }
  }
}

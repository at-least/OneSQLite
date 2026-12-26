import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct ParameterTests {
  @Test(arguments: [
    (names: [":value1", ":value3"], valueCount: 3, want: 2),
    (names: [], valueCount: 2, want: 1),
    (names: [":value3"], valueCount: 3, want: 1),
    (names: [":value1", nil], valueCount: 2, want: 2),
    (names: [":value1", ":name", ":value3"], valueCount: 3, want: 2),
  ])
  func aValueThatIsNoParameterIsNamedTheLowestFirst(
    names: [String?], valueCount: Int, want: Int
  ) {
    let got = SQL.parameterFault(names: names, valueCount: valueCount)
    #expect(
      got == .valueNotAParameter(valueNumber: want),
      "the fault of the names \(names) for \(valueCount) values is \(String(describing: got)), want value \(want) named"
    )
  }

  @Test func valuesStandApartAsParametersNumberedAboveEveryValuesOwn() throws {
    let got = try #require(SQL.valuesApart(in: ["SELECT ", ", ?1 WHERE \"x\" = ", ""]))
    #expect(got.text == "SELECT  ?3 , ?1 WHERE \"x\" =  ?4 ")
    #expect(got.asParameters, "the two values stand apart as NULL, want as parameters")
  }

  @Test func aStatementWithNoValueHasNoneToSetApart() {
    let got = SQL.valuesApart(in: ["SELECT ?1"])
    #expect(got == nil, "the text apart of a statement with no value is \(String(describing: got))")
  }

  @Test func theHighestParameterNumberIsTheLimitOfTheSQLiteLinked() throws {
    var handle: OpaquePointer?
    defer { unsafe sqlite3_close_v2(handle) }
    let code = unsafe sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil)
    try #require(code == SQLITE_OK)
    let limit = unsafe sqlite3_limit(handle, SQLITE_LIMIT_VARIABLE_NUMBER, -1)
    #expect(SQL.highestParameterNumber == Int(limit))
  }

  @Test func halfOfSQLitesParameterNumbersInValuesStillStandApartAsParameters() throws {
    let got = try #require(SQL.valuesApart(in: Array(repeating: ",", count: 16384)))
    #expect(got.asParameters, "16383 values stand apart as NULL, want as parameters")
  }

  @Test func pastHalfOfSQLitesParameterNumbersNULLStandsForEachValue() throws {
    let got = try #require(SQL.valuesApart(in: Array(repeating: ",", count: 16385)))
    #expect(!got.asParameters, "16384 values stand apart as parameters, want as NULL")
    #expect(got.text.prefix(15) == ", NULL , NULL ,")
    #expect(!got.text.contains("?"), "the text apart of 16384 values holds a parameter, want none")
  }

  struct Parameters: Sendable, CustomTestStringConvertible {
    let what: String
    let valueCount: Int
    let names: [String?]
    let namesApart: [String?]?
    var apartAsParameters = true
    let isByHand: Bool

    var testDescription: String { what }
  }

  private func isByHand(_ statement: Parameters) -> Bool {
    SQL.writesAValuesParameterByHand(
      valueCount: statement.valueCount, names: statement.names, namesApart: statement.namesApart,
      apartAsParameters: statement.apartAsParameters)
  }

  @Test(arguments: [
    Parameters(
      what: "no parameter apart", valueCount: 2, names: [":value1", ":value2"],
      namesApart: [], apartAsParameters: false, isByHand: false),
    Parameters(
      what: "a ? apart", valueCount: 2, names: [":value1", ":value2"], namesApart: [nil],
      apartAsParameters: false, isByHand: true),
    Parameters(
      what: "a value's own name apart", valueCount: 2, names: [":value1", ":value2"],
      namesApart: [":value2"], apartAsParameters: false, isByHand: true),
    Parameters(
      what: "a number above the values' own apart", valueCount: 2,
      names: [":value1", ":value2"], namesApart: [nil, nil, "?3"], apartAsParameters: false,
      isByHand: true),
  ])
  func withNULLForEachValueAnyParameterInTheTextApartIsByHand(_ statement: Parameters) {
    let got = isByHand(statement)
    #expect(
      got == statement.isByHand,
      "with \(statement.what), whether a value's parameter is written by hand is \(got), want \(statement.isByHand)"
    )
  }

  /// SQLite takes a statement with a value inside a quoted name only as it is: its text apart is refused.
  @Test(arguments: [
    Parameters(
      what: "every value's name, as many parameters", valueCount: 1, names: [":value1"],
      namesApart: nil, isByHand: true),
    Parameters(
      what: "every value's name in another order", valueCount: 2,
      names: [":value2", ":value1"], namesApart: nil, isByHand: true),
    Parameters(
      what: "one value's name missing", valueCount: 2, names: [":value2"], namesApart: nil,
      isByHand: false),
    Parameters(
      what: "a name that is no value's in place of one", valueCount: 2,
      names: [":value1", ":name"], namesApart: nil, isByHand: false),
    Parameters(
      what: "a parameter more than the values", valueCount: 1, names: [":value1", nil],
      namesApart: nil, isByHand: false),
    Parameters(
      what: "no parameter", valueCount: 1, names: [], namesApart: nil, isByHand: false),
  ])
  func whereTheTextApartIsRefusedEveryValuesNameAmongAsManyParametersIsByHand(
    _ statement: Parameters
  ) {
    let got = isByHand(statement)
    #expect(
      got == statement.isByHand,
      "with \(statement.what), whether a value's parameter is written by hand is \(got), want \(statement.isByHand)"
    )
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ""],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", ""],
    ["SELECT rank() OVER (PARTITION BY ", ") AS \"r\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" order by ", ""],
    ["SELECT \"x\" FROM \"t\"\nGROUP\n\tBY\n", "\n"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ", \"x\""],
    ["SELECT \"x\" FROM (SELECT \"x\" FROM \"t\" ORDER BY ", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", ";"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " ASC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " desc"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE NOCASE"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE NOCASE DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " collate \"NOCASE\", \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", (", ") COLLATE BINARY COLLATE [NOCASE]"],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", " COLLATE NOCASE)"],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", " COLLATE NOCASE) DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ((", ") COLLATE NOCASE)"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", ((", " COLLATE NOCASE) COLLATE BINARY), 1"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " nulls LAST"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " Limit 1"],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", " ORDER BY \"n\""],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY ", " having count(*) > 1"],
    ["SELECT rank() OVER (PARTITION BY ", " ORDER BY \"x\") AS \"r\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" GROUP BY ", " WINDOW \"w\" AS ()"],
    ["SELECT sum(\"x\") OVER (PARTITION BY ", " ROWS 1 PRECEDING) AS \"s\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" GROUP BY ", " UNION SELECT 1"],
    // as a later term
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" DESC NULLS LAST, ", " LIMIT 1"],
    ["SELECT \"x\" FROM \"t\" ORDER BY coalesce(\"x\", 1), (", "), \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" IN (SELECT \"x\" FROM \"t\" LIMIT 1), ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY (SELECT 1 ORDER BY 1, ", ")"],
    ["SELECT count(*) AS \"n\" FROM \"t\" GROUP BY \"x\", ", " HAVING count(*) > 1"],
    ["SELECT rank() OVER (PARTITION BY \"x\", ", " ORDER BY \"x\") AS \"r\" FROM \"t\""],
    ["SELECT rank() OVER (PARTITION BY \"x\" ORDER BY \"x\", ", ") AS \"r\" FROM \"t\""],
    ["SELECT group_concat(\"x\", ',' ORDER BY \"x\", ", ") AS \"all\" FROM \"t\""],
    ["INSERT INTO \"t\" SELECT \"x\" FROM \"t\" ORDER BY \"x\", ", " RETURNING \"x\""],
    ["INSERT INTO \"t\" SELECT 1 GROUP BY ", " ON CONFLICT DO NOTHING"],
    // after the name of a base window, of which SQLite refuses each that is there
    ["SELECT rank() OVER (\"w\" PARTITION BY ", ") AS \"r\" FROM \"t\""],
    ["SELECT 1 FROM \"t\" WINDOW \"w\" AS (PARTITION BY ", ")"],
    ["SELECT 1 FROM \"t\" WINDOW \"w\" AS (\"base\" PARTITION BY ", ")"],
    ["SELECT 1 FROM \"t\" window w as (base partition by \"x\", ", ")"],
    // columns named partition, with the alias by, beside a window
    ["SELECT partition by, rank() OVER (PARTITION BY partition, ", ") FROM \"t\""],
    // a column named by
    ["SELECT by FROM \"t\" ORDER BY by, ", ""],
  ])
  func aValueThatIsAWholeTermOfAnOrderingIsNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: SQL.tokens(of: pieces))
    #expect(
      got == 1, "the value that orders nothing in \(pieces) is \(String(describing: got)), want 1")
  }

  @Test func ofSeveralValuesTheFirstThatOrdersNothingIsNamedByItsNumberAmongThemAll() {
    let got = SQL.orderingValueNumber(
      in: SQL.tokens(of: [
        "SELECT \"x\" FROM \"t\" WHERE \"x\" > ", " GROUP BY ", ", \"x\" ORDER BY ", " DESC",
      ]))
    #expect(
      got == 2,
      "of three values, the second after GROUP BY and the third after ORDER BY, the one named is \(String(describing: got)), want 2"
    )
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" = ", " ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " = \"x\" DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " + \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " || \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " ascending"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " IS NULL"],
    // the collation is the value's own, and the expression goes on after it
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE NOCASE = \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", ", " COLLATE NOCASE = \"x\" DESC"],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", ") COLLATE NOCASE = \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", " COLLATE NOCASE) = \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", " COLLATE NOCASE = \"x\")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ((", ") COLLATE NOCASE) COLLATE BINARY = \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", coalesce((", " COLLATE NOCASE), \"x\")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE \"NOCASE\" IN (\"x\", 'a')"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE BINARY COLLATE NOCASE = \"x\""],
    // a collation of that name
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " COLLATE \"collate\" = \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" + ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY 1, \"x\" + ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY 1, ", " + \"x\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY 1, (", " + \"x\")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY coalesce(\"x\", ", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", coalesce(\"x\", ", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\", abs(", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" IN (1, ", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" LIMIT 1, ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" LIMIT ", " OFFSET 1"],
    ["SELECT \"x\", ", " FROM \"t\" ORDER BY \"x\""],
    ["SELECT \"x\" FROM \"t\" GROUP BY \"x\" UNION SELECT 1, ", ""],
    ["SELECT \"x\" FROM \"t\" GROUP BY \"x\" UNION VALUES (1), (", ")"],
    ["SELECT (SELECT 1 ORDER BY 1), ", ""],
    ["INSERT INTO \"t\" (\"x\", \"y\") VALUES (1, ", ")"],
    ["INSERT INTO \"t\" SELECT 1 GROUP BY 1 RETURNING \"x\", ", ""],
    ["UPDATE \"t\" SET \"x\" = 1, \"y\" = ", ""],
    ["UPDATE \"t\" SET (\"x\", \"y\") = (1, ", ")"],
    ["SELECT group_concat(\"x\", ", " ORDER BY \"x\") AS \"all\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" IS NOT DISTINCT FROM \"BY\" BY ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER ", ""],
    // columns with SQLite's words that are names too, and the alias by
    ["SELECT partition by, ", ", \"x\" FROM \"t\""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " -- this one first\r\n = \"x\""],
    // inside a word U+FEFF is a letter of it
    ["SELECT \"x\" FROM \"t\" ORDER BY\u{FEFF} ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " /*/ , */ = \"x\""],
  ])
  func aValueThatOrdersSomethingOrStandsElsewhereIsNotNamed(_ pieces: [String]) {
    let got = SQL.orderingValueNumber(in: SQL.tokens(of: pieces))
    #expect(
      got == nil,
      "the value that orders nothing in \(pieces) is \(String(describing: got)), want none")
  }

  /// Each word that the two refusals read and that is a name to SQLite too, as a name: PARTITION and BY, those that end a term
  /// of an ordering, and those that take one value.
  @Test(
    arguments: [
      "SELECT partition by, \(1), \"x\" FROM \"t\"", "SELECT partition by, (\(1)) FROM \"t\"",
      "SELECT \"x\", partition by, \(1), \"x\" FROM \"t\"",
      "SELECT DISTINCT partition by, \(1), \"x\" FROM \"t\"",
      "SELECT * FROM (SELECT partition by, \(1), \"x\" FROM \"t\")",
      "SELECT \"x\" IN (SELECT partition by FROM \"t\"), \(1), \"x\" FROM \"t\"",
      "WITH \"a\" AS (SELECT partition by, \(1), \"x\" FROM \"t\") SELECT * FROM \"a\"",
      "WITH \"a\" AS MATERIALIZED (SELECT ALL partition by, \(1), \"x\" FROM \"t\") SELECT * FROM \"a\"",
      "SELECT rank() OVER (ORDER BY (SELECT partition by FROM \"t\")), \(1), \"x\" FROM \"t\"",
      "SELECT asc, desc, nulls, window, rows, range, groups, \(1) FROM \"t\"",
      "SELECT 1 AS asc, \(1) AS rows, \(2) AS window FROM \"t\" ORDER BY desc, rows, nulls",
      "SELECT like, glob, match, (\([2, 3])) FROM \"t\"",
      "SELECT 1 FROM \"t\" AS like, (\([2, 3])) AS match",
      "SELECT 1 FROM \"t\", (\([2, 3])) like, (\([2, 3])) glob WHERE \"t\".match",
      "SELECT like(\"x\", (\([2, 3]))) FROM \"t\"",
      "SELECT offset, (\([2, 3])) FROM \"t\" LIMIT 1 OFFSET 0",
      "SELECT 1 FROM \"t\" AS offset, (\([2, 3])) AS \"more\" WHERE offset.offset = 1",
    ] as [SQL])
  func aStatementWithNamesThatAreWordsOfTheRefusalsIsValidAndNotRefused(_ sql: SQL) async throws {
    let tokens = SQL.tokens(of: sql.pieces)
    #expect(SQL.orderingValueNumber(in: tokens) == nil, "\(sql.text)")
    #expect(SQL.numberOfAListTakenForOneValue(in: tokens) == nil, "\(sql.text)")
    #expect(try await refusalBySQLite(of: sql) == nil, "\(sql.text)")
  }

  /// The words with which SQLite itself refuses to prepare it, with a table `t` whose columns have the names of its words. Nil
  /// where it is valid.
  private func refusalBySQLite(of sql: SQL) async throws -> String? {
    try await withScratch { folder in
      let made = try unsafe otherConnection(
        folder.appending(path: "a.db").path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        running:
          "CREATE TABLE \"t\" (\"x\", partition, asc, desc, nulls, window, rows, range, groups, like, glob, match, offset)"
      )
      defer { unsafe sqlite3_close_v2(made) }
      var statement: OpaquePointer?
      let code = unsafe sqlite3_prepare_v2(made, sql.text, -1, &statement, nil)
      let words = unsafe String(cString: sqlite3_errmsg(made))
      unsafe sqlite3_finalize(statement)
      return code == SQLITE_OK ? nil : words
    }
  }

  @Test(arguments: [
    ["SELECT \"x\" FROM \"t\" ORDER BY \"x\" -- by name, then\n, ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " -- the newest first"],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " /* the newest first */"],
    ["SELECT \"x\" FROM \"t\" ORDER BY (", ")"],
    ["SELECT \"x\" FROM \"t\" ORDER BY -- by its name\n", ""],
    ["SELECT \"x\" FROM \"t\" WHERE \"x\" != '--' ORDER BY ", ""],
    ["SELECT \"x\" FROM \"t\" -- all\r\nORDER BY ", ""],
    ["SELECT \"x\" FROM \"t\" /*/ that's all */ ORDER BY ", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " /*/ the newest first */"],
    // a quote or a mark of a comment that is one Character with what joins it
    ["SELECT \"x\" AS \"\u{301}y\" FROM \"t\" ORDER BY ", ""],
    ["SELECT \"x\" FROM \"t\" --\u{301} that's all\nORDER BY ", ""],
    ["SELECT \"x\" FROM \"t\" /*\u{301} that's all */ORDER BY ", ""],
    // to SQLite a letter, and to Swift equal to the quote `
    ["SELECT \"x\" AS \u{1FEF} FROM \"t\" ORDER BY ", ""],
    // to SQLite a blank
    ["SELECT \"x\" FROM \"t\" ORDER BY \u{FEFF}", ""],
    ["SELECT \"x\" FROM \"t\" ORDER BY ", " \u{FEFF}DESC"],
  ])
  func aValueThatIsAWholeTermOfAnOrderingIsNamedBesideACommentOrInParentheses(
    _ pieces: [String]
  ) {
    let got = SQL.orderingValueNumber(in: SQL.tokens(of: pieces))
    #expect(
      got == 1, "the value that orders nothing in \(pieces) is \(String(describing: got)), want 1")
  }

  /// Each as SQLite itself tells it, by whether its statement would write the file.
  @Test(arguments: [
    ("INSERT INTO \"t\" (\"x\") VALUES (1)", true),
    ("; -- one\n replace INTO \"t\" VALUES (1)", true),
    ("Update \"t\" SET \"x\" = 1", true), ("DELETE FROM \"t\" RETURNING *", true),
    ("SELECT replace('a', 'b', 'c')", false), ("VALUES (1)", false),
    ("SELECT 'INSERT' AS \"DELETE\"", false), ("PRAGMA table_info('t')", false),
    ("WITH \"a\" AS (SELECT 1) SELECT replace('a', 'b', 'c') FROM \"a\"", false),
    ("WITH replace AS (SELECT 1) SELECT 1 FROM replace", false),
    ("WITH \"a\" AS (SELECT ')') INSERT INTO \"t\" SELECT 1", true),
    (
      "WITH \"a\" (\"x\") AS NOT MATERIALIZED (SELECT (1)), \"b\" AS (SELECT 2) DELETE FROM \"t\"",
      true
    ),
    ("WITH RECURSIVE \"a\" (\"x\") AS (SELECT 1) UPDATE \"t\" SET \"x\" = 2", true),
    ("WITH \"a\" (\"x\") AS (SELECT 1) VALUES (1)", false),
  ])
  func aStatementThatChangesRowsIsToldByItsOwnWord(_ sql: String, _ want: Bool) async throws {
    #expect(SQL.changesRows(sql) == want)
    try await withScratch { folder in
      let made = try unsafe otherConnection(
        folder.appending(path: "a.db").path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        running: "CREATE TABLE \"t\" (\"x\" INTEGER)")
      defer { unsafe sqlite3_close_v2(made) }
      var statement: OpaquePointer?
      let code = unsafe sqlite3_prepare_v2(made, sql, -1, &statement, nil)
      defer { unsafe sqlite3_finalize(statement) }
      try #require(code == SQLITE_OK)
      #expect(unsafe (sqlite3_stmt_readonly(statement) == 0) == want, "as SQLite tells it")
    }
  }

  private static let ids = [2, 3]

  @Test(
    arguments: [
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\(ids))", "SELECT 1 FROM \"t\" WHERE \"x\" == (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" <> (\(ids))", "SELECT 1 FROM \"t\" WHERE \"x\" != (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" < (\(ids))", "SELECT 1 FROM \"t\" WHERE \"x\" > (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" <= (\(ids))", "SELECT 1 FROM \"t\" WHERE \"x\" >= (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" IS (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" is not (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\"=(\(ids)) AND 1",
      "SELECT 1 FROM \"t\" WHERE \"x\" = ((\(ids)))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = ( \(ids) )",
      "SELECT 1 FROM \"t\" WHERE \"x\" = /* any of them */ (\(ids) -- all\n)",
      "SELECT 1 FROM \"t\" WHERE \"x\" IS -- not\r\n NOT (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" IS DISTINCT FROM (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" is not distinct from ((\(ids)))",
      "SELECT 1 FROM \"t\" WHERE \"x\" LIKE (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" NOT LIKE (\(ids)) ESCAPE '!'",
      "SELECT 1 FROM \"t\" WHERE \"x\" GLOB (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"t\" MATCH (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" BETWEEN (\(ids)) AND 9",
      "SELECT 1 FROM \"t\" WHERE \"x\" NOT BETWEEN 1 AND (\(ids))",
      // no comparison, and not told from the AND of a BETWEEN: SQLite asks whether the first element is 0
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND (\(ids)) IS 3",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND (\(ids)) NOT IN (3)",
      // no test for NULL: what is in the parentheses begins with NULL, and is 1
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS (NULL OR 1)",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS ((NULL) OR 1)",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS (NULL IS NULL)",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS NOT (NULL OR 1)",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS NOT DISTINCT FROM (NULL OR 1)",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND (\(ids)) IS (NULL OR 1)",
      // the one character that escapes, also where the LIKE is compared
      "SELECT 1 FROM \"t\" WHERE \"x\" LIKE '1a' ESCAPE (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" LIKE '1a' escape (\(ids)) = 1",
      // not of the list alone: the sum, and whether the comparison is NULL
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\(ids)) + 1",
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\(ids)) IS NULL",
      // on the left
      "SELECT 1 FROM \"t\" WHERE (\(ids)) = \"x\"", "SELECT 1 FROM \"t\" WHERE (\(ids))==\"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) <> \"x\"", "SELECT 1 FROM \"t\" WHERE (\(ids)) != \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) < \"x\"", "SELECT 1 FROM \"t\" WHERE (\(ids)) > \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) <= \"x\"", "SELECT 1 FROM \"t\" WHERE (\(ids)) >= \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) is not \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS DISTINCT FROM \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IS NOT DISTINCT FROM \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) LIKE \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) not like '2'",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) GLOB (\"x\")",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) NOT GLOB x",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) MATCH \(1)", "SELECT 1 FROM \"t\" WHERE (\(ids)) LIKE -1",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) BETWEEN 1 AND \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) NOT BETWEEN 1 AND 2",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) IN (\"x\", 9)",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) NOT IN (\(ids))",
      "SELECT 1 FROM \"t\" WHERE ((\(ids))) /* any */ = \"x\"",
      "SELECT 1 FROM \"t\" WHERE (\(ids)) COLLATE NOCASE = \"x\"",
      "SELECT 1 FROM \"t\" WHERE \"x\" = ((\(ids)) COLLATE NOCASE)",
      "SELECT 1 FROM \"t\" WHERE ((\(ids)) = \"x\")",
      "SELECT 1 FROM \"t\" WHERE NOT (\(ids)) = \"x\"",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 OR (\(ids)) = \"x\"",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND (\(ids)) = \"x\"",
      "SELECT 1 FROM \"t\" JOIN \"t\" AS \"u\" ON (\(ids)) = \"x\"",
      "SELECT (\(ids)) = \"x\" FROM \"t\"", "SELECT DISTINCT (\(ids)) = \"x\" FROM \"t\"",
      "SELECT 1, (\(ids)) LIKE \"x\" FROM \"t\"", "SELECT coalesce((\(ids)) = \"x\", 0) FROM \"t\"",
      "SELECT 1 FROM \"t\" GROUP BY \"x\" HAVING (\(ids)) = \"x\"",
      "SELECT 1 FROM \"t\" ORDER BY (\(ids)) = \"x\"",
      "SELECT 1 FROM \"t\" LIMIT (\(ids)) = 2", "SELECT 1 FROM \"t\" LIMIT 1 OFFSET (\(ids)) = 2",
      "SELECT 1 FROM \"t\" LIMIT 1, (\(ids)) = 2",
      "SELECT CASE WHEN (\(ids)) = \"x\" THEN 1 ELSE 0 END FROM \"t\"",
      "UPDATE \"t\" SET \"x\" = 1 WHERE (\(ids)) = \"x\"",
      // the sum is what is compared, and it is of the first element alone
      "SELECT 1 FROM \"t\" WHERE 1 + (\(ids)) = \"x\"",
      "DELETE FROM \"t\" WHERE \"x\" = (\([String]()))", "UPDATE \"t\" SET \"x\" = (\(ids))",
    ] as [SQL])
  func aListThatSQLiteWouldTakeForOneValueIsNamed(_ sql: SQL) {
    let got = SQL.numberOfAListTakenForOneValue(in: SQL.tokens(of: sql.pieces))
    #expect(got == 1, "the list in \(sql.text) taken for one value")
  }

  @Test(
    arguments: [
      "SELECT 1 FROM \"t\" WHERE \"x\" IN (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" NOT IN (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND \"x\" IN /* = */ (\(ids))",
      "SELECT 1 FROM (\(ids))", "SELECT 1 WHERE EXISTS (\(ids))",
      "WITH \"ids\" AS (\(ids)) SELECT 1 FROM \"ids\"",
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\(1))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = '=' AND 1 IN (\(ids))",
      "SELECT DISTINCT \"value\" FROM (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" BETWEEN 1 AND 2 AND \"x\" IN (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = 1 AND EXISTS (\(ids))",
      "SELECT 1 FROM \"t\" WHERE \"x\" LIKE (\(ids) LIMIT 1)",
      // whether the list is empty, which AND leaves whole
      "SELECT 1 WHERE (\(ids)) IS NULL", "SELECT 1 WHERE 1 AND (\(ids)) IS NULL",
      "SELECT 1 WHERE 1 AND ((\(ids))) is not null", "SELECT 1 WHERE 1 AND (\(ids)) ISNULL",
      "SELECT 1 WHERE 1 AND (\(ids)) NOTNULL", "SELECT 1 WHERE 1 AND (\(ids)) NOT NULL",
      "SELECT 1 WHERE 1 AND (\(ids)) IS NOT DISTINCT FROM NULL",
      "SELECT 1 WHERE 1 AND (\(ids)) IS DISTINCT FROM NULL AND 1",
      "SELECT 1 WHERE NOT (\(ids)) IS NULL", "SELECT 1 WHERE (\(ids)) IS NOT NULL",
      "SELECT 1 WHERE 0 OR (\(ids)) ISNULL", "SELECT 1 WHERE (\(ids)) NOTNULL",
      "SELECT 1 WHERE (\(ids)) NOT NULL", "SELECT 1 WHERE ((\(ids))) IS NOT DISTINCT FROM NULL",
      "SELECT 1 WHERE (\(ids)) IS DISTINCT FROM NULL", "SELECT (\(ids)) IS (NULL)",
      "SELECT (\(ids)) IS ((NULL)) = 1", "SELECT 1 WHERE (\(ids)) IS NOT (NULL) OR 0",
      "SELECT 1 WHERE 1 AND (\(ids)) IS NOT DISTINCT FROM (NULL) AND 1",
      "SELECT 1 WHERE ((\(ids)) IS NULL) IS 1", "SELECT (\(ids)) IS (NOT NULL)",
      "SELECT 1 WHERE (\(ids)) COLLATE NOCASE IS NULL",
      // what stands before the list takes it whole, whatever follows
      "SELECT 1 FROM \"t\" WHERE \"x\" IN (\(ids)) = 1",
      "SELECT 1 FROM \"t\" WHERE \"x\" IN ((\(ids))) = 1",
      "SELECT 1 FROM \"t\" WHERE \"x\" NOT IN (\(ids)) IS TRUE",
      "SELECT 1 FROM \"t\" WHERE \"x\" IN (\(ids)) IN (1)", "SELECT 1 WHERE EXISTS (\(ids)) = 0",
      "SELECT 1 WHERE NOT EXISTS (\(ids)) IS 1", "SELECT abs((\(ids))) = 1",
      "SELECT \"abs\"((\(ids))) = 1", "SELECT max((\(ids)), 1) = 1",
      "WITH \"ids\" AS (\(ids)), \"more\" AS NOT MATERIALIZED (\(ids)) SELECT 1 FROM \"ids\"",
      "SELECT 1 FROM (\(ids)) WHERE 1", "SELECT 1 FROM \"t\" JOIN (\(ids)) ON \"x\" = 1",
      // and there LIKE, GLOB and MATCH are names that the list is given
      "SELECT 1 FROM (\(ids)) like", "SELECT 1 FROM \"t\", (\(ids)) glob WHERE 1",
      "SELECT 1 FROM \"t\", (\(ids)) match, (\(ids)) like ORDER BY 1",
      "SELECT 1 FROM ((\(ids)) match JOIN \"t\")", "SELECT 1 FROM ((\(ids)) match)",
      "SELECT 1 FROM \"t\", (\(ids)) glob LEFT JOIN \"t\" AS \"u\" ON 1",
      // the caller's own subquery, of the largest
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\(ids) ORDER BY 1 DESC LIMIT 1)",
      "SELECT 1 FROM \"t\" WHERE \"x\" = (SELECT max(\"value\") FROM (\(ids)))",
      "SELECT 1 FROM \"t\" WHERE \"x\" = (\"x\" IN (\(ids)))",
      // no comparison
      "SELECT 1 << (\(ids))", "SELECT 1 >> (\(ids))", "SELECT '[1]' -> (\(ids))",
      "SELECT '[1]' ->> (\(ids))", "SELECT (\(ids)) << 1", "SELECT (\(ids)) >> 1",
      "SELECT (\(ids)) -> 1", "SELECT (\(ids)) ->> 1",
    ] as [SQL])
  func aListThatIsTakenWholeOrStandsElsewhereIsNotNamed(_ sql: SQL) async throws {
    let got = SQL.numberOfAListTakenForOneValue(in: SQL.tokens(of: sql.pieces))
    #expect(got == nil, "the list in \(sql.text) taken for one value")
    #expect(try await refusalBySQLite(of: sql) == nil, "\(sql.text)")
  }

  /// The tokens of a statement, and how many times one was read.
  private struct CountedTokens: RandomAccessCollection {
    final class Reads { var count = 0 }
    let tokens: [SQL.Token]
    let reads = Reads()
    var startIndex: Int { tokens.startIndex }
    var endIndex: Int { tokens.endIndex }
    subscript(position: Int) -> SQL.Token {
      reads.count += 1
      return tokens[position]
    }
  }

  private static let manyValues: [(what: String, makes: @Sendable (Int) -> [String])] = [
    (
      "the rows of an INSERT",
      { n in ["INSERT INTO \"t\" (\"x\") VALUES ("] + Array(repeating: "), (", count: n - 1) + [")"]
      }
    ),
    (
      "the terms of an ORDER BY",
      { n in ["SELECT 1 ORDER BY 1 + "] + Array(repeating: ", 1 + ", count: n - 1) + [""] }
    ),
    (
      "lists",
      { n in
        ["SELECT 1 IN (\(SQL.listOpening)"]
          + Array(repeating: ")), 1 IN (\(SQL.listOpening)", count: n - 1) + ["))"]
      }
    ),
    (
      "lists asked whether they are empty",
      { n in
        ["SELECT ((\(SQL.listOpening)"]
          + Array(
            repeating: "))) IS NOT DISTINCT FROM (NULL) OR ((\(SQL.listOpening)", count: n - 1)
          + [")) COLLATE NOCASE) IS NULL"]
      }
    ),
    (
      "lists beside a name that is a word of SQLite's too",
      { n in
        ["SELECT 1 FROM (\(SQL.listOpening)"]
          + Array(repeating: ")) like, (\(SQL.listOpening)", count: n - 1) + [")) match WHERE 1"]
      }
    ),
    (
      "values in parentheses in parentheses",
      { n in [String(repeating: "(", count: n)] + Array(repeating: ") + ", count: n - 1) + [")"] }
    ),
  ]

  /// Counted, as a time is another on each machine. A look from each value at all that stands before it would take four times
  /// as many reads for twice the values.
  @Test(arguments: manyValues.indices)
  func theTokensReadForTheTwoRefusalsGrowAsTheValuesDo(_ n: Int) {
    let (what, makes) = Self.manyValues[n]
    let reads = [1000, 2000, 3000].map { count in
      let pieces = makes(count)
      #expect(pieces.count == count + 1)
      let tokens = CountedTokens(tokens: SQL.tokens(of: pieces))
      #expect(SQL.orderingValueNumber(in: tokens) == nil, "\(what)")
      #expect(SQL.numberOfAListTakenForOneValue(in: tokens) == nil, "\(what)")
      return tokens.reads.count
    }
    #expect(reads[0] >= 2000, "\(what)")
    #expect(
      reads[2] - reads[1] == reads[1] - reads[0],
      "\(what): with 1000, 2000 and 3000 values the tokens were read \(reads) times, want as many more each time"
    )
  }

  @Test(arguments: [
    (statement: "DELETE FROM \"t\" RETURNING *", want: true),
    (statement: "DELETE FROM \"t\" returning*", want: true),
    (statement: "DELETE FROM \"t\" RETURNING -- all\r\n /* of it */ *", want: true),
    (statement: "DELETE FROM \"t\" RETURNING \"x\", *", want: true),
    (statement: "DELETE FROM \"t\" RETURNING \"x\" * 2", want: false),
    (statement: "DELETE FROM \"t\" RETURNING (SELECT count(*) FROM \"t\")", want: false),
    (statement: "DELETE FROM \"t\" /* RETURNING * */", want: false),
    (statement: "UPDATE \"t\" SET \"y\" = 'x, *' RETURNING \"x\"", want: false),
    (statement: "UPDATE \"t\" SET \"x\" = \"x\"*2 RETURNING \"x\"", want: false),
  ])
  func aStarThatStandsForTheColumnsOfATableIsToldFromAProduct(statement: String, want: Bool) {
    #expect(SQL.mayReturnTheColumnsOfATable(statement) == want, "\(statement)")
  }
}

import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// SQLite reads bytes. Swift takes two spellings of one accent as equal, and a quote or a line's end as one Character with
/// what joins it: so names stand here as escapes, and what is wanted is a number or the bytes of a text.
@Suite struct SpellingTests {
  /// One é, and an e with the accent after it: equal as Strings, and two names to SQLite.
  private static let names = ["caf\u{E9}", "cafe\u{301}"]

  @Test func ofTwoTablesNamedByTwoSpellingsOfOneAccentEachStatementReachesTheOneItNames()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let found = try await db.write { tx in
        try tx.execute("CREATE TABLE \(identifier: Self.names[0]) (\"x\" INTEGER NOT NULL) STRICT")
        // two blanks, so that no text of the second CREATE is taken for the first's
        try tx.execute("CREATE  TABLE \(identifier: Self.names[1]) (\"x\" INTEGER NOT NULL) STRICT")
        var steps: [[[Int64]]] = []
        func noteBoth() throws {
          steps.append(
            try Self.names.map { name in
              try tx.rows("SELECT \"x\" FROM \(identifier: name) ORDER BY \"x\"").map {
                try $0["x"]
              }
            })
        }
        for (n, name) in Self.names.enumerated() {
          try tx.execute("INSERT INTO \(identifier: name) (\"x\") VALUES (\(n + 1))")
        }
        try noteBoth()
        for (n, name) in Self.names.enumerated() {
          let id = try tx.insert("INSERT INTO \(identifier: name) (\"x\") VALUES (\(n + 11))")
          #expect(id == 2, "the second row of table \(n + 1) got the id \(id)")
        }
        try noteBoth()
        for (n, name) in Self.names.enumerated() {
          try tx.execute("UPDATE \(identifier: name) SET \"x\" = \"x\" + \(100 * (n + 1))")
        }
        try noteBoth()
        for (n, name) in Self.names.enumerated() {
          try tx.execute("DELETE FROM \(identifier: name) WHERE \"x\" = \(101 * (n + 1))")
        }
        try noteBoth()
        return steps
      }
      #expect(found[0] == [[1], [2]], "after a row into each by execute")
      #expect(found[1] == [[1, 11], [2, 12]], "after a row into each by insert")
      #expect(found[2] == [[101, 111], [202, 212]], "after an UPDATE of each")
      #expect(found[3] == [[111], [212]], "after a DELETE from each")
    }
  }

  @Test func twoStatementsThatDifferByTheSpellingOfAnAccentAreEachGivenWithAPlan() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let texts = Self.names.map { "SELECT '\($0)'" }
      let statements = try await statementsThatRan(on: db) {
        try await db.write { tx in for text in texts { _ = try tx.rows(SQL(trusted: text)) } }
        try await db.read { tx in for text in texts { _ = try tx.rows(SQL(trusted: text)) } }
      }
      #expect(statements.map { Array($0.sql.utf8) } == texts.map { Array($0.utf8) })
      try await db.closeWithEveryFileThere()
    }
  }

  /// By README's `grown(from:to:)`. The first of the two takes many steps where the second is to be told, and few where not.
  @Test(arguments: [
    (rowsOfTheFirst: 5, small: 100, large: 100, isTold: false),
    (rowsOfTheFirst: 100, small: 5, large: 50, isTold: true),
  ])
  func ofTwoStatementsThatDifferByTheSpellingOfAnAccentEachIsComparedWithItself(
    rowsOfTheFirst: Int, small: Int, large: Int, isTold: Bool
  ) async throws {
    let reads = Self.names.map { "SELECT \"x\" FROM \"\($0)\"" }
    func ran(besideRows rowsOfTheSecond: Int) async throws -> [StatementThatRan] {
      try await withScratch { folder in
        let db = try await freshDatabase(folder)
        try await db.write { tx in
          for (name, rows) in zip(Self.names, [rowsOfTheFirst, rowsOfTheSecond]) {
            try tx.execute("CREATE TABLE \(identifier: name) (\"x\" INTEGER) STRICT")
            for _ in 1...rows { try tx.execute("INSERT INTO \(identifier: name) VALUES (1)") }
          }
        }
        let statements = try await statementsThatRan(on: db) {
          try await db.read { tx in for read in reads { _ = try tx.rows(SQL(trusted: read)) } }
        }
        try await db.closeWithEveryFileThere()
        return statements
      }
    }
    let lines = grown(from: try await ran(besideRows: small), to: try await ran(besideRows: large))
    #expect(lines.count == (isTold ? 1 : 0), "\(lines)")
    #expect(lines.allSatisfy { Array($0.utf8).starts(with: Array("`\(reads[1])` ran".utf8)) })
  }

  @Test func aTextWrittenIntoTheStatementIsReadInItsOwnSpelling() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let lengths: [Int64?] = try await db.read { tx in
        try Self.names.map { try tx.oneValue(SQL(trusted: "SELECT length(CAST('\($0)' AS BLOB))")) }
      }
      #expect(lengths == [5, 6])
    }
  }

  @Test func twoColumnsNamedByTwoSpellingsOfOneAccentAreReadEachByItsOwn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL =
        "SELECT 1 AS \(identifier: Self.names[0]), 2 AS \(identifier: Self.names[1])"
      let read: [Int64] = try await db.read { tx in
        let row = try #require(try tx.row(sql))
        return try Self.names.map { try row[$0] }
      }
      #expect(read == [1, 2])
    }
  }

  /// The KELVIN SIGN is equal to a K as a String, and holds no accent.
  @Test(arguments: [names, ["\u{212A}", "K"]])
  func aColumnAskedForInAnotherSpellingIsRefusedByWordsThatSaySo(_ names: [String]) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "SELECT 1 AS \(identifier: names[0])"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in try tx.row(sql)?[names[1]] as Int64? }
      }
      let words = refused?.description ?? ""
      #expect(
        words.hasSuffix(
          "SQLite compares names by their bytes, and one of these columns differs from the name asked for only in how the same letters are encoded (an é is \\u{e9}, or e and \\u{301}): write the name as the table or the AS has it"
        ), "it says: \(words)")
    }
  }

  @Test(arguments: [
    (name: "a\"\u{301}b", quoted: "\"a\"\"\u{301}b\""),
    (name: "a\"\u{FE0F}b", quoted: "\"a\"\"\u{FE0F}b\""),
    (name: "a\"\u{200D}b", quoted: "\"a\"\"\u{200D}b\""),
    (name: "a\u{600}\"b", quoted: "\"a\u{600}\"\"b\""),
    (name: "\"\u{301}", quoted: "\"\"\"\u{301}\""),
  ])
  func eachQuoteOfANameIsDoubledWhateverJoinsIt(name: String, quoted: String) async throws {
    let sql: SQL = "\(identifier: name)"
    #expect(Array(sql.text.utf8) == Array(quoted.utf8))
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let (kept, read) = try await db.write { tx in
        try tx.execute("CREATE TABLE \(identifier: name) (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \(identifier: name) (\"x\") VALUES (1)")
        try tx.insert("INSERT INTO \(identifier: name) (\"x\") VALUES (2)")
        let kept: [String] = try tx.values(
          "SELECT \"name\" FROM \"sqlite_schema\" WHERE \"name\" <> 't'")
        let read: [Int64] = try tx.values("SELECT \"x\" FROM \(identifier: name) ORDER BY \"x\"")
        return (kept, read)
      }
      #expect(kept.map { Array($0.utf8) } == [Array(name.utf8)])
      #expect(read == [1, 2])
    }
  }

  @Test func aNameWhoseRestWouldBeAUnionReadsNoOtherTable() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let name = "t\"\u{301} UNION SELECT words FROM secret --"
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"secret\" (\"words\" ANY) STRICT")
        try tx.execute("INSERT INTO \"secret\" (\"words\") VALUES (42)")
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in
          let read: [Int64] = try tx.values("SELECT \"x\" FROM \(identifier: name)")
          return read
        }
      }
      guard case .failed(let failure) = refused else {
        Issue.record(
          "a read of a table that is not there threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      #expect(Array(failure.message.utf8) == Array("no such table: \(name)".utf8))
    }
  }

  @Test func aCommentBesideAnOrderingEndsAtTheLineFeedOfACRLF() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let first = 2
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
        let right: [Int64] = try tx.values(
          "SELECT \"x\" FROM \"t\" ORDER BY \(first) -- this one first\r\n = \"x\" DESC, \"x\"")
        #expect(right == [2, 1, 3])
        let wrong: SQL = "SELECT \"x\" FROM \"t\" -- all\r\nORDER BY \(first)"
        #expect(throws: SQLiteError.valueOrdersNothing(sql: wrong.text, valueNumber: 1)) {
          try tx.rows(wrong)
        }
      }
    }
  }

  /// Swift makes a small k of the KELVIN SIGN, and SQLite of the letters of ASCII alone.
  @Test func aPragmaIsAllowedByTheNameThatSQLiteReads() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "PRAGMA quic\u{212A}_check(1)"
      await #expect(throws: SQLiteError.connectionSetting(sql: sql.text)) {
        try await db.write { tx in try tx.execute(sql) }
      }
      let checked: String = try await db.read { tx in try tx.oneValue("PRAGMA QUICK_CHECK(1)") }
      #expect(checked == "ok")
    }
  }
}

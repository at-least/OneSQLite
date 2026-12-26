import OneSQLite
import TestSupport
import Testing

/// The statements by which SQLite's own tests show the faults of FTS5 that the patches of Sources/CSQLite/patches mend. Each
/// test names the check-in and the case of that check-in's test file. One of them fails where sqlite3.c has not the change of
/// the check-in, in a patch or in the release. OverloadedOperatorTests has the test for 72c47a9d75, as the package has no way to
/// add a function, and with it the one for the check of c4b3ee0d69, which the test here does not hold. Where a change has a
/// place that no test holds, the head of its patch says so.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct SQLiteCheckInTests {
  /// Runs `body` in a write of a new database, which is one connection from its first statement to its last.
  private func inANewDatabase(_ body: @Sendable (SQLiteWriteTx) throws -> Void) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write(body)
      try await db.closeWithEveryFileThere()
    }
  }

  /// Runs each statement in a write of its own, as SQLite's tests do: an index is written into its pages by the commit.
  private func write(_ statements: [SQL], into db: SQLiteDatabase) async throws {
    for statement in statements { try await db.write { tx in try tx.execute(statement) } }
  }

  /// What the package says of the statement that SQLite refuses, or that it was not refused.
  private func refusal(_ tx: SQLiteWriteTx, of statement: SQL) -> String {
    do {
      return "not refused: it gave \(try tx.rows(statement).count) rows"
    } catch {
      return "\(error)"
    }
  }

  private let alphaBeta: SQL =
    "INSERT INTO t1 VALUES (replace(hex(zeroblob(1024)), '00', 'alpha beta '))"

  /// c4b3ee0d69, fts5aux.test 18.2 as that check-in has it: `highlight()` is given the number of a cursor that has come to its
  /// end. This fails where sqlite3.c has neither that check-in nor e9fd3210bc, which refuses each number, whatever the cursor.
  /// So it does not hold the check of a cursor at its end: OverloadedOperatorTests does.
  @Test func aCursorAtItsEndIsRefusedByAnAuxiliaryFunction() async throws {
    try await inANewDatabase { tx in
      try tx.execute("CREATE VIRTUAL TABLE t1 USING fts5(x)")
      try tx.execute("CREATE VIRTUAL TABLE t2 USING fts5(y)")
      try tx.execute(alphaBeta)
      try tx.execute("INSERT INTO t2 VALUES (2)")
      // cursors are numbered from 1 on each connection, so that the next one is 2
      _ = try tx.rows("SELECT rowid FROM t1('alpha')")
      let said = refusal(
        tx,
        of: """
          SELECT (SELECT sum(rowid) FROM (SELECT rowid FROM t1('alpha OR beta') ORDER BY rank)),
            (SELECT length(highlight(y, 0, '[', ']')) FROM t2)
          """)
      #expect(said.contains("no such cursor"), "SQLite said: \(said)")
    }
  }

  /// e9fd3210bc, fts5aux.test 18.1 and 18.2: a cursor of the statement that reads the view of an external content table is no
  /// cursor to the statement that reads the table. The first needs db2cd47f6f too.
  @Test(
    arguments: [
      "SELECT 1 AS id, t1 AS body FROM t1('alpha OR beta') ORDER BY rank",
      """
      SELECT 1 AS id, h AS body, sum(r) AS s
        FROM (SELECT t1 AS h, rowid AS r FROM t1('alpha OR beta') ORDER BY rank)
      """,
    ] as [SQL])
  func aCursorOfAnotherStatementIsRefusedByAnAuxiliaryFunction(_ view: SQL) async throws {
    try await inANewDatabase { tx in
      try tx.execute("CREATE VIRTUAL TABLE t1 USING fts5(x)")
      try tx.execute(alphaBeta)
      try tx.execute("CREATE VIEW v1 AS \(sql: view)")
      try tx.execute(
        "CREATE VIRTUAL TABLE a1 USING fts5(body, content=v1, content_rowid=id)")
      try tx.execute("INSERT INTO a1 (rowid, body) VALUES (1, 'one')")
      let said = refusal(tx, of: "SELECT length(highlight(body, 0, '[', ']')) FROM a1('one')")
      #expect(said.contains("no such cursor"), "SQLite said: \(said)")
    }
  }

  /// e9fd3210bc, fts5aux.test 19.1 and 19.2.
  @Test func theColumnNamedAsItsTableIsNullAndANumberIsNoCursor() async throws {
    try await inANewDatabase { tx in
      try tx.execute("CREATE VIRTUAL TABLE t1 USING fts5(x)")
      try tx.execute("INSERT INTO t1 VALUES (1), (2), (3)")
      #expect(try tx.values("SELECT typeof(t1) FROM t1('1')") == ["null"])
      let said = refusal(tx, of: "SELECT highlight(x, 0, '[', ']') FROM t1")
      #expect(said.contains("no such cursor"), "SQLite said: \(said)")
    }
  }

  /// e9fd3210bc, by the statements of the report that it mends, https://sqlite.org/bugs/forumpost/84df900bc8: those of
  /// fts5content.test 15 need a function `once()`, and the package has no way to add one. `highlight()` ended the statement that
  /// ran it, whose memory it then read.
  @Test func highlightInTheViewOfAnExternalContentTableDoesNotEndItsOwnStatement() async throws {
    try await inANewDatabase { tx in
      try tx.execute("CREATE VIRTUAL TABLE b USING fts5(x)")
      try tx.execute("INSERT INTO b VALUES (1)")
      try tx.execute(
        """
        CREATE VIEW v AS SELECT 1 AS id,
          CASE WHEN b = 2 THEN highlight(b.x, 0, printf('%04100d', x), ']') ELSE 'alpha' END AS body
          FROM b
        """)
      try tx.execute("CREATE VIRTUAL TABLE a USING fts5(body, content=v, content_rowid=id)")
      try tx.execute("INSERT INTO a (rowid, body) VALUES (1, 'alpha')")
      let read: String? = try tx.value("SELECT substr(body, 1, 24) FROM a('alpha')")
      #expect(read == "alpha")
    }
  }

  /// 89c3edfb3a, fts5secure.test 11.1 and 11.2: a row deleted and put in again while fts5vocab reads the same index. The first
  /// wrote a wrong rowid into the index, and the second memory that is not its own. An index with `detail=none` is read by a
  /// function of its own, which the check-in mends too, with no case of its own for it: the row was not found there.
  @Test(
    arguments: ["'aa aa'", "'aa ' || replace(hex(zeroblob(253)), '00', 'x ') || 'aa'"] as [SQL],
    ["full", "none"] as [SQL])
  func aRowPutInAgainWhileItsIndexIsReadIsFound(_ body: SQL, detail: SQL) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE VIRTUAL TABLE ft USING fts5(body, content='', detail=\(sql: detail))")
        try tx.execute("INSERT INTO ft (ft, rank) VALUES ('secure-delete', 1)")
        try tx.execute("INSERT INTO ft (rowid, body) VALUES (3, 'aa'), (4, 'zz')")
        try tx.execute("CREATE VIRTUAL TABLE vv USING fts5vocab(ft, instance)")
        try tx.execute("CREATE TABLE dr (i INTEGER PRIMARY KEY, lo)")
        try tx.execute("INSERT INTO dr VALUES (1, 'zz'), (2, 'a')")
      }
      try await db.write { tx in
        try tx.execute(
          """
          INSERT INTO ft (rowid, body, ft)
            SELECT CASE WHEN dr.i = 1 THEN 2 ELSE 3 END,
              CASE WHEN dr.i = 1 THEN 'a0 aa' WHEN vv.term = 'a0' THEN 'aa' ELSE \(sql: body) END,
              CASE WHEN dr.i = 2 AND vv.term = 'a0' THEN 'delete' END
            FROM dr CROSS JOIN vv WHERE vv.term >= dr.lo LIMIT 3
          """)
      }
      let found: [Int] = try await db.read { tx in
        try tx.values("SELECT rowid FROM ft('aa') ORDER BY rowid")
      }
      #expect(found == [2, 3])
      try await db.closeWithEveryFileThere()
    }
  }

  /// 89c3edfb3a, fts5secure.test 12: the lists that the same fault leaves, of 216 columns, were merged past the end of a buffer.
  /// Without the change the tests' process ends here with signal 6, as the memory's owner finds it written over.
  @Test func aPrefixQueryOverManyColumnsMergesTheirListsWithinItsBuffer() async throws {
    let count = 216
    let columns = (0..<count).map { "c\($0)" }.joined(separator: ",")
    let rows = (0..<count).map { "(\(5 + $0 * ($0 + 1) / 2), 'ab')" }.joined(separator: ",")
    let further = (1..<count).map {
      """
      CASE WHEN dr.i = 2 AND vv.term = 'aa' THEN replace(hex(zeroblob(126)), '00', 'x ')
        || replace(hex(zeroblob(\($0 == count - 1 ? 65 : 64))), '00', 'aa ') END
      """
    }.joined(separator: ",")
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          SQL(trusted: "CREATE VIRTUAL TABLE ft USING fts5(\(columns), pad, last, content='')"))
        try tx.execute("INSERT INTO ft (rowid, c0) VALUES (3, 'aa'), (4, 'zz')")
        try tx.execute(SQL(trusted: "INSERT INTO ft (rowid, last) VALUES \(rows)"))
        try tx.execute(
          "INSERT INTO ft (rowid, c0) VALUES (1000000, replace(hex(zeroblob(270)), '00', 'ab '))")
        try tx.execute("CREATE VIRTUAL TABLE vv USING fts5vocab(ft, instance)")
        try tx.execute("CREATE TABLE dr (i INTEGER PRIMARY KEY, low TEXT)")
        try tx.execute("INSERT INTO dr VALUES (1, 'zz'), (2, 'a')")
      }
      try await db.write { tx in
        try tx.execute(
          SQL(
            trusted: """
              INSERT INTO ft (rowid, ft, \(columns))
                SELECT CASE WHEN dr.i = 1 THEN 2 ELSE 3 END,
                  CASE WHEN dr.i = 2 AND vv.term = 'a0' THEN 'delete' END,
                  CASE WHEN dr.i = 1 THEN 'a0 aa' WHEN vv.term = 'a0' THEN 'aa'
                    ELSE 'aa ' || replace(hex(zeroblob(125)), '00', 'x ')
                      || 'aa ' || replace(hex(zeroblob(63)), '00', 'aa ') END,
                  \(further)
                FROM dr CROSS JOIN vv WHERE vv.term >= dr.low LIMIT 3
              """))
      }
      let found: Int = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM ft('a*')") }
      #expect(found == 219)
      try await db.closeWithEveryFileThere()
    }
  }

  private static let largestPages: [(pageSize: Int, words: Int)] =
    [65536, 65535, 65534].flatMap { size in [131000, 131001].map { (size, $0) } }

  /// bbbd431a20, fts5misc.test 34.0 to 34.2 and 34.6: a page of the index that is larger than its 16 bits of length can say.
  @Test(arguments: [(65536, 200_000)] + largestPages)
  func anIndexOfTheLargestPagesIsWholeAfterALongText(pageSize: Int, words: Int) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await write(
        [
          "CREATE VIRTUAL TABLE ft USING fts5(body)",
          "INSERT INTO ft (ft, rank) VALUES ('pgsz', \(pageSize))",
          """
          INSERT INTO ft (rowid, body) VALUES (1, replace(hex(zeroblob(\(words))), '00', 'a ')
            || replace(hex(zeroblob(100)), '00', replace(hex(zeroblob(150)), '00', 'x ') || 'a '))
          """,
        ], into: db)
      let found: [Int] = try await db.read { tx in try tx.values("SELECT rowid FROM ft('a')") }
      #expect(found == [1])
      try await write(["INSERT INTO ft (ft) VALUES ('integrity-check')"], into: db)
      try await db.closeWithEveryFileThere()
    }
  }

  /// bbbd431a20, fts5misc.test 34.3 to 34.5: in such a page SQLite found a term `aa` that no text has, and the query wrote past
  /// the end of a buffer.
  @Test func aNearQueryForATermThatNoTextHasFindsNone() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await write(
        [
          "CREATE VIRTUAL TABLE ft USING fts5(body, tokenize=ascii)",
          "INSERT INTO ft (ft, rank) VALUES ('pgsz', 65536)",
          """
          INSERT INTO ft (rowid, body) VALUES
            (1, replace(hex(zeroblob(16350)), '00', 'a ') || replace(hex(zeroblob(45)), '00', 'x ') || 'a '
              || replace(hex(zeroblob(94)), '00', 'x ') || 'a ' || replace(hex(zeroblob(94)), '00', 'x ')
              || 'a ' || replace(hex(zeroblob(49171)), '00', 'a ')),
            (9223372036854775807, 'a ' || printf('%.62c', 'c') || CAST(x'81' AS TEXT) || printf('%.64c', 'e'))
          """,
        ], into: db)
      let found: [Int] = try await db.read { tx in
        try tx.values("SELECT rowid FROM ft('NEAR(aa aa, 2147483600)') LIMIT 1")
      }
      #expect(found == [])
      try await write(["INSERT INTO ft (ft) VALUES ('integrity-check')"], into: db)
      try await db.closeWithEveryFileThere()
    }
  }

  /// bbbd431a20, fts5misc.test 34.9: a list that ends within a number, as a damaged file can have it. Without the change SQLite
  /// reads one byte past the end of a buffer, which AddressSanitizer alone sees: this holds that the row is still found.
  @Test func aNearQueryOverAListCutWithinANumberFindsItsRow() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let blocks: SQL =
        "SELECT length(block) || ' ' || hex(substr(block, 74)) FROM ft_data WHERE id > 10"
      try await write(
        [
          "CREATE VIRTUAL TABLE ft USING fts5(body)",
          "INSERT INTO ft (rowid, body) VALUES (1, replace(hex(zeroblob(64)), '00', 'a '))",
        ], into: db)
      let whole: [String] = try await db.read { tx in try tx.values(blocks) }
      #expect(whole == ["75 0304"])
      try await write(
        [
          """
          UPDATE ft_data SET block = CAST(substr(block, 1, 73) || x'81' || substr(block, 75) AS BLOB)
            WHERE id > 10
          """
        ], into: db)
      let cut: [String] = try await db.read { tx in try tx.values(blocks) }
      #expect(cut == ["75 8104"])
      let found: [Int] = try await db.read { tx in
        try tx.values("SELECT rowid FROM ft('NEAR(a a, 10)')")
      }
      #expect(found == [1])
      try await db.closeWithEveryFileThere()
    }
  }
}

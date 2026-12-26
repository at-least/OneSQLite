import Foundation
import OneSQLite
import TestSupport
import Testing

/// Who changes the schema between two calls of one statement.
enum Changer: String, CaseIterable, Sendable {
  case theSameWrite
  case anotherConnection
}

/// SQLite prepares a statement again at its step where the schema changed since, and until then tells of it, and of the
/// tables, what was so before.
@Suite struct SchemaChangedTests {
  /// Calls `body` in a write, changes the schema by `change`, and calls `body` again in a write.
  private func twice<T: Sendable>(
    _ folder: URL, making: SQL, changing change: SQL, by changer: Changer,
    _ body: @escaping @Sendable (SQLiteWriteTx) throws -> T
  ) async throws -> (T, T) {
    let db = try await freshDatabase(folder)
    try await db.write { tx in try tx.execute(making) }
    let answers: (T, T)
    switch changer {
    case .theSameWrite:
      answers = try await db.write { tx in
        let before = try body(tx)
        try tx.execute(change)
        return (before, try body(tx))
      }
    case .anotherConnection:
      let before = try await db.write(body)
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      try await other.write { tx in try tx.execute(change) }
      answers = (before, try await db.write(body))
      try await other.closeWithEveryFileThere()
    }
    try await db.closeWithEveryFileThere()
    return answers
  }

  /// SQLite makes the answers of these from the schema that the connection read last, and does not look whether it changed: a
  /// reader that had read before gave no row of a table made since. `db.read` takes any of the four, so each reads both times.
  @Test(
    arguments: [
      "PRAGMA foreign_key_check", "PRAGMA foreign_key_list(\"c\")", "PRAGMA index_list(\"c\")",
      "PRAGMA index_info(\"sqlite_autoindex_c_1\")",
    ] as [SQL])
  func aPRAGMAAnswersByTheSchemaAsItStandsWhateverWasReadBefore(_ pragma: SQL) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      func rowsOfEachReader(afterAStatement: Bool) async throws -> [Int] {
        let latches = (0..<db.readerCount).map { _ in Latch() }
        defer { for latch in latches { latch.release() } }
        let reads = latches.map { latch in
          Task {
            try await db.read { tx in
              if afterAStatement { let _: Int = try tx.oneValue("SELECT count(*) FROM \"t\"") }
              let count = try tx.rows(pragma).count
              try latch.hold()
              return count
            }
          }
        }
        for latch in latches { try await latch.waitEntered() }
        for latch in latches { latch.release() }
        var counts: [Int] = []
        for read in reads { counts.append(try await read.value) }
        return counts
      }
      #expect(try await rowsOfEachReader(afterAStatement: true) == [0, 0, 0, 0])
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      try await other.write { tx in
        try tx.execute(
          "CREATE TABLE \"c\" (\"id\" INTEGER PRIMARY KEY, \"slug\" TEXT UNIQUE, \"parent\" INTEGER REFERENCES \"c\" (\"id\") ON DELETE SET NULL) STRICT"
        )
        try tx.execute(
          "INSERT INTO \"c\" (\"id\", \"slug\", \"parent\") VALUES (1, 'a', NULL), (2, 'b', 1)")
        // SQLite takes it, and row 2 then refers to row 1, which it replaced
        try tx.execute("UPDATE OR REPLACE \"c\" SET \"slug\" = 'a' WHERE \"id\" = 2")
      }
      try await other.closeWithEveryFileThere()
      #expect(try await rowsOfEachReader(afterAStatement: false) == [1, 1, 1, 1])
      try await db.closeWithEveryFileThere()
    }
  }

  /// What `values` gave: its values, or the columns it was refused for.
  private enum Read: Equatable {
    case values([Int64])
    case refused(columns: [String])
  }
  private static func read(_ sql: SQL, _ tx: SQLiteReadTx) throws -> Read {
    do {
      return .values(try tx.values(sql))
    } catch .notOneColumn(let named, let columns) where named == sql.text {
      return .refused(columns: columns)
    }
  }

  @Test(arguments: Changer.allCases)
  func valuesRefusesAStatementThatGainedASecondColumn(_ changer: Changer) async throws {
    try await withScratch { folder in
      let answers = try await twice(
        folder, making: "CREATE TABLE \"n\" (\"a\" INTEGER) STRICT",
        changing: "ALTER TABLE \"n\" ADD COLUMN \"b\" INTEGER", by: changer
      ) { tx in
        // with a row, and with none: a table of two columns is refused either way
        [
          try Self.read("SELECT * FROM (SELECT 1) JOIN \"n\"", tx),
          try Self.read("SELECT * FROM \"n\"", tx),
        ]
      }
      #expect(
        answers.0 == [.refused(columns: ["1", "a"]), .values([])], "before the second column")
      #expect(
        answers.1 == [.refused(columns: ["1", "a", "b"]), .refused(columns: ["a", "b"])],
        "after it")
    }
  }

  @Test(arguments: Changer.allCases)
  func valuesReadsAStatementThatIsLeftWithOneColumn(_ changer: Changer) async throws {
    try await withScratch { folder in
      let answers = try await twice(
        folder, making: "CREATE TABLE \"n\" AS SELECT 7 AS \"a\", 8 AS \"b\"",
        changing: "ALTER TABLE \"n\" DROP COLUMN \"b\"", by: changer
      ) { tx in
        [try Self.read("SELECT * FROM \"n\"", tx), try Self.read("SELECT * FROM \"n\"", tx)]
      }
      #expect(
        answers.0 == [.refused(columns: ["a", "b"]), .refused(columns: ["a", "b"])],
        "before the drop")
      #expect(answers.1 == [.values([7]), .values([7])], "after it, twice")
    }
  }

  /// The refusal comes before the rows are written: a body that catches it goes on and commits.
  @Test(arguments: Changer.allCases)
  func valuesRefusesARETURNINGThatGainedASecondColumnBeforeItsRowsAreWritten(_ changer: Changer)
    async throws
  {
    try await withScratch { folder in
      let answers = try await twice(
        folder, making: "CREATE TABLE \"n\" (\"a\" INTEGER) STRICT",
        changing: "ALTER TABLE \"n\" ADD COLUMN \"b\" INTEGER", by: changer
      ) { tx in
        let read = try Self.read("INSERT INTO \"n\" (\"a\") VALUES (5) RETURNING *", tx)
        let rows: Int64 = try tx.oneValue("SELECT count(*) FROM \"n\"")
        return (read, rows)
      }
      #expect(answers.0 == (.values([5]), 1))
      #expect(answers.1 == (.refused(columns: ["a", "b"]), 1), "want no second row written")
    }
  }

  /// The statement is kept from when it had two columns, and SQLite prepares it again by itself as it comes down to one.
  @Test
  func valuesRefusesARETURNINGThatCameDownToOneColumnAndGainedOneAgainBeforeItsRowsAreWritten()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        let returning: SQL = "INSERT INTO \"n\" (\"a\") VALUES (5) RETURNING *"
        try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER, \"b\" INTEGER) STRICT")
        #expect(try tx.rows(returning).count == 1)
        try tx.execute("ALTER TABLE \"n\" DROP COLUMN \"b\"")
        #expect(try tx.rows(returning).count == 1)
        try tx.execute("ALTER TABLE \"n\" ADD COLUMN \"b\" INTEGER")
        #expect(try Self.read(returning, tx) == .refused(columns: ["a", "b"]))
        #expect(try tx.oneValue("SELECT count(*) FROM \"n\"") == 2, "want no third row written")
      }
    }
  }

  /// Each reader keeps its own statements, and reads the schema by itself.
  @Test(.timeLimit(.minutes(testLimitInMinutes)))
  func eachOfTheFourReadersReadsATableAsAnotherConnectionLeftIt() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER) STRICT") }
      // four reads under way at one time are on four readers
      @Sendable func readOnEach() async throws -> [[Read]] {
        let latches = (0..<db.readerCount).map { _ in Latch() }
        return try await withThrowingTaskGroup { group in
          for latch in latches {
            group.addTask {
              try await db.read { tx in
                let sql: SQL = "SELECT * FROM \"n\""
                let read = [try Self.read(sql, tx), .refused(columns: try tx.prepare(sql))]
                try latch.hold()
                return read
              }
            }
          }
          for latch in latches { try await latch.waitEntered() }
          for latch in latches { latch.release() }
          return try await group.reduce(into: []) { $0.append($1) }
        }
      }
      #expect(
        try await readOnEach()
          == Array(repeating: [.values([]), .refused(columns: ["a"])], count: db.readerCount))
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      try await other.write { tx in
        try tx.execute("ALTER TABLE \"n\" ADD COLUMN \"b\" INTEGER")
      }
      try await other.closeWithEveryFileThere()
      let both = Read.refused(columns: ["a", "b"])
      #expect(try await readOnEach() == Array(repeating: [both, both], count: db.readerCount))
      try await db.closeWithEveryFileThere()
    }
  }

  /// The version of the schema goes back with the rollback, and the next change gives the same number again.
  @Test func aRETURNINGPreparedInAWriteThatWasRolledBackIsCountedAnew() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      struct Undone: Error {}
      let returning: SQL = "INSERT INTO \"n\" (\"a\") VALUES (5) RETURNING *"
      await #expect(throws: Undone.self) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER) STRICT")
          #expect(try Self.read(returning, tx) == .values([5]))
          throw Undone()
        }
      }
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER, \"b\" INTEGER) STRICT")
        #expect(try Self.read(returning, tx) == .refused(columns: ["a", "b"]))
        #expect(try tx.oneValue("SELECT count(*) FROM \"n\"") == 0)
      }
    }
  }

  @Test func insertGivesTheRowsIdAfterAWriteThatMadeItsTableOtherwiseWasRolledBack() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      struct Undone: Error {}
      let sql: SQL = "INSERT INTO \"n\" VALUES (7)"
      await #expect(throws: Undone.self) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER) STRICT")
          #expect(try tx.insert(sql) == 1)
          throw Undone()
        }
      }
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"n\" (\"rowid\" INTEGER) STRICT")
        return try tx.insert(sql)
      }
      #expect(id == 1, "insert gave \(id), want the row's id, and 7 is the column named rowid")
    }
  }

  /// By a deferred key, for which SQLite refuses the COMMIT and leaves the transaction open.
  @Test func insertGivesTheRowsIdAfterACommitThatFailedOfAWriteThatMadeItsTableOtherwise()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"n\" VALUES (7)"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
          try tx.execute(
            "CREATE TABLE \"n\" (\"a\" INTEGER REFERENCES \"p\" DEFERRABLE INITIALLY DEFERRED) STRICT"
          )
          #expect(try tx.insert(sql) == 1)
        }
      }
      guard case .constraint(let failure) = refused, failure.step == .commit else {
        Issue.record(
          "a write that leaves a deferred reference broken threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint at the commit"
        )
        return
      }
      let id = try await db.write { tx in
        // as many changes of the schema as in the write before, so that its version is the same number
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute("CREATE TABLE \"n\" (\"rowid\" INTEGER) STRICT")
        return try tx.insert(sql)
      }
      #expect(id == 1, "insert gave \(id), want the row's id, and 7 is the column named rowid")
    }
  }

  /// By an OR ROLLBACK, in a body that goes on after it.
  @Test func insertGivesTheRowsIdAfterSQLiteItselfRolledBackAWriteThatMadeItsTableOtherwise()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let sql: SQL = "INSERT INTO \"n\" VALUES (7)"
      await #expect(throws: SQLiteError.rolledBack(sql: nil)) {
        try await db.write { tx in
          try tx.execute("CREATE TABLE \"n\" (\"a\" INTEGER UNIQUE) STRICT")
          #expect(try tx.insert(sql) == 1)
          #expect(throws: SQLiteError.self) {
            try tx.execute("INSERT OR ROLLBACK INTO \"n\" VALUES (7)")
          }
        }
      }
      let id = try await db.write { tx in
        try tx.execute("CREATE TABLE \"n\" (\"rowid\" INTEGER) STRICT")
        return try tx.insert(sql)
      }
      #expect(id == 1, "insert gave \(id), want the row's id, and 7 is the column named rowid")
    }
  }

  @Test(arguments: Changer.allCases)
  func prepareGivesTheColumnsOfTheSchemaAsItStandsNow(_ changer: Changer) async throws {
    try await withScratch { folder in
      let answers = try await twice(
        folder, making: "CREATE TABLE \"n\" (\"a\" INTEGER) STRICT",
        changing: "ALTER TABLE \"n\" ADD COLUMN \"b\" INTEGER", by: changer
      ) { tx in try tx.prepare("SELECT * FROM \"n\"") }
      #expect(answers == (["a"], ["a", "b"]))
    }
  }
}

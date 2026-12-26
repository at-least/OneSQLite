public import OneSQLite

/// A statement that ran in the body of `statementsWithPlans(runOn:_:)`.
public struct StatementWithPlan: Sendable {
  /// Its text as the program wrote it, with `:value1`, `:value2`, … in the place of its values: the same text for each run
  /// with other values.
  public let sql: String
  private let answer: Result<[String], SQLiteError>

  /// The lines that `EXPLAIN QUERY PLAN` gives for it, as `SCAN notes` or `SEARCH notes USING INTEGER PRIMARY KEY (rowid=?)`.
  /// None does not say that no table is read: most INSERTs of one row and most PRAGMAs have none, and so have `ANALYZE` and
  /// most changes of the schema. A DELETE of all rows has none where its table has no trigger and no foreign key, neither one
  /// of its own nor one that refers to it, and there an `INSERT INTO … SELECT *` from a table of the same columns can have none
  /// too.
  ///
  /// A foreign key has lines of its own in the statements on the table that it refers to, by which a key without an index is
  /// found. README says in which, under "Ask a statement's plan". They are there also for a statement that
  /// `writeWithoutForeignKeys` ran, which looked for no such row: the plan is made with the keys enforced.
  ///
  /// Throws what SQLite says where it takes the statement no more by the schema after the body, as a CREATE TABLE of a table that
  /// is there by then, and each statement on a table that is gone, by a DROP or as the write that made it rolled back. So it is
  /// too with a statement whose text begins with a `;`, after which no EXPLAIN can stand.
  public var plan: [String] { get throws(SQLiteError) { try answer.get() } }

  init(sql: String, answer: Result<[String], SQLiteError>) {
    self.sql = sql
    self.answer = answer
  }
}

/// For a test: runs `body`, and gives each statement that ran on `db` meanwhile, by its text once, in the order in which each
/// first began, with its lines of `EXPLAIN QUERY PLAN`. So a test finds a statement that scans a table with no list of the
/// program's statements, a new one too:
///
///     let statements = try await statementsWithPlans(runOn: db) { try await program.sweep() }
///     for statement in statements {
///       #expect(try !statement.plan.contains { $0.hasPrefix("SCAN notes") }, "\(statement.sql)")
///     }
///
/// A statement counts as it begins to run, by `execute`, `insert`, `rows`, `row`, `value`, `oneValue`, `values` or `forEachRow`: also
/// one that was kept from an earlier call, one that then failed, and one whose write rolled back. Left out are:
/// - one refused before SQLite ran anything of it, as for a table that is not there, and what `prepare` was given. But one that
///   ran on the same connection before, and whose table is gone since, counts, as SQLite looks at the schema again only as it runs;
/// - an `EXPLAIN` of the program's own, which runs nothing;
/// - what the package runs by itself: the begin and the end of a transaction, its looks at the schema, and all of `vacuum()`,
///   `writeCopy(to:)` and `emptyWriteAheadLog()`;
/// - what SQLite runs inside a statement: the plan of one that fires a trigger has no line for the trigger's statements, that of
///   one by which a foreign key acts (`ON DELETE CASCADE`) none for what the action deletes or changes, and a full-text index's
///   work on its own tables is one line, `SCAN … VIRTUAL TABLE …`, where it is read, and none where it is written;
/// - what runs on another `SQLiteDatabase`, one at the same path too.
///
/// A test's own statements on `db` count as the program's do, so none belongs in the body: rows that the program is to find are
/// written before the call, and what it left is read after it. One that has to run in the middle of the program's work, as a look
/// at a row between two of its calls, runs on a second `SQLiteDatabase` that the test opens at the same path: its statements are
/// left out, and it reads what `db` has committed.
///
/// The plans are made after the body, by the schema that `db` has then, each on the connection that ran the statement first. SQLite
/// chooses by the statistics (`ANALYZE`) of that database, as each connection read them last: a second ANALYZE does not reach the
/// connections that are open, but the one that ran it, so a test that makes them opens the database after it. It may choose by a
/// value too, as by the pattern of a `LIKE` or a `GLOB`, or by one that the WHERE of a partial index names. The plan is by those
/// of the first run: where they decide, call this for each kind of value. README has a test of the plans, and says which lines
/// tell of a table that is read whole, under "Ask a statement's plan".
///
/// It keeps 1,000 texts, with the values of the first run of each, and throws `SQLiteTestingError` where more ran: a program that
/// writes values into its SQL (`\(sql:)`, `\(literal:)`, `SQL(trusted:)`) makes a new text of each.
///
/// Throws `SQLiteTestingError` where no statement ran on `db` in the body, also where the program rightly had nothing to do: a test
/// that was given another database than its program's sees none either, and would pass for good by having looked at nothing.
///
/// Throws what `body` does, and gives no statement then: a call that is to fail is caught inside it. Throws `SQLiteTestingError`
/// also where the body closed `db`, and, before the body runs, where another call of
/// this for `db` is under way, as each would be given the statements of both.
///
/// It has each connection of `db` by itself before the body and after it, so it waits for the calls of `db` under way, whether or
/// not the test is cancelled: a test that holds a read or a write open meanwhile waits here for good. A call of `db` that the body
/// began and did not await counts too. One that other code makes just before the body begins, or after it has ended, may count
/// or not.
nonisolated(nonsending) public func statementsWithPlans(
  runOn db: SQLiteDatabase, _ body: nonisolated(nonsending) () async throws -> Void
) async throws -> [StatementWithPlan] {
  guard try await db.beginNotingStatements() else {
    throw SQLiteTestingError(
      description:
        "statementsWithPlans(runOn:_:) was called for a database while another call of it for that one was under way, and each would be given the statements of both: give each test a database of its own, and call it once around all that the program does"
    )
  }
  let ended: Result<Void, any Error>
  do { ended = .success(try await body()) } catch { ended = .failure(error) }
  let noted: Result<NotedStatements, any Error>
  do { noted = .success(try await db.endNotingStatements()) } catch { noted = .failure(error) }
  try ended.get()
  let all: NotedStatements
  do { all = try noted.get() } catch SQLiteError.closed {
    throw SQLiteTestingError(
      description:
        "statementsWithPlans(runOn:_:) found the database closed after its body, and a closed one gives no plan: close it after the call has returned"
    )
  }
  switch all {
  case .all(let statements):
    guard !statements.isEmpty else {
      throw SQLiteTestingError(
        description:
          "statementsWithPlans(runOn:_:) saw no statement run on the database in its body: give it the very SQLiteDatabase that the program uses, not another one at the same path, and await the program's calls inside the body"
      )
    }
    return statements.map { StatementWithPlan(sql: $0.sql, answer: $0.plan) }
  case .tooMany(let limit, let onePastIt):
    throw SQLiteTestingError(
      description:
        "more than \(limit) statements with different texts ran in the body of statementsWithPlans(runOn:_:), which keeps no more; the next was `\(onePastIt)`. Where the texts differ by their values alone, write each value as \\(value), and not by \\(sql:), \\(literal:) or SQL(trusted:); else call it for each part of the program by itself"
    )
  }
}

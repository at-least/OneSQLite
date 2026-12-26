/// The statements of its caller's that a connection has run since OneSQLiteTesting's `statementsThatRan(on:_:)` began,
/// each text once, with the steps of all its runs. No connection has one but by that call.
///
/// A class, for the program that has none: whether there is one is then a look at one word. A struct with an `Instant`, whose size
/// the compiler does not know, was copied for that look at each statement, which could be measured.
final class StatementNotes {
  /// As many texts as the call gives, of all five connections together. Each holds one more, by which the call sees that there
  /// were too many, and which it was.
  static let limit = 1_000

  /// A class, so that a statement that gives many rows finds it at each with no look at its text.
  final class Run {
    let sql: String
    /// As its first run had it: SQLite may choose by a value, as by the pattern of a GLOB, and a RETURNING of `insert` is with it.
    let statement: SQL
    let began: ContinuousClock.Instant
    fileprivate(set) var count = 0
    fileprivate(set) var steps = 0

    fileprivate init(sql: String, statement: SQL) {
      self.sql = sql
      self.statement = statement
      began = .now
    }
  }

  private var runs: [ExactText: Run] = [:]

  /// The one statement that a call of SQLite's works on now, and where its steps count. Those that end inside that call are run by
  /// SQLite itself, for a full-text index or a `pragma_…` table, and count there too. Nil while the package runs one of its own.
  private var underWay: (statement: Statement, run: Run, isCommit: Bool)?
  /// Of the transaction, the last statement inside which SQLite ran one that writes: an index was written by it.
  private var lastToWriteInside: Run?
  /// For an index that keeps nothing but its words, whose write runs none until the commit.
  private var lastToWrite: Run?

  var inOrder: [Run] { runs.values.sorted { $0.began < $1.began } }

  /// Nil for a text past the limit, with which the call gives none.
  func note(_ sql: String, pieces: [String], binds: [(any SQLiteConvertible)?]) -> Run? {
    let exact = ExactText(sql)
    if let run = runs[exact] {
      run.count += 1
      return run
    }
    guard runs.count <= Self.limit else { return nil }
    let run = Run(sql: sql, statement: SQL(pieces: pieces, binds: binds))
    run.count = 1
    runs[exact] = run
    return run
  }

  func counting<T>(for run: Run, by statement: Statement, _ work: () -> T) -> T {
    underWay = (statement, run, isCommit: false)
    defer { underWay = nil }
    return work()
  }

  /// The steps of the COMMIT itself, by `statement`, are the package's own and count nowhere.
  func countingTheCommit<T>(by statement: Statement, _ work: () -> T) -> T {
    if let run = lastToWriteInside ?? lastToWrite { underWay = (statement, run, isCommit: true) }
    defer {
      underWay = nil
      transactionEnded()
    }
    return work()
  }

  func transactionEnded() {
    lastToWriteInside = nil
    lastToWrite = nil
  }

  /// `statement` ended, or was set back before its end. Its steps are taken from it also where they count nowhere: it can be a
  /// statement that is kept, of which only what it runs next may count.
  func count(_ statement: Statement) {
    let steps = statement.takeSteps()
    guard let underWay else { return }
    let isInside = !statement.isSame(as: underWay.statement)
    if underWay.isCommit && !isInside { return }
    underWay.run.steps += steps
    guard statement.writes else { return }
    if isInside { lastToWriteInside = underWay.run } else { lastToWrite = underWay.run }
  }
}

/// A statement that ran while OneSQLiteTesting had them noted, on whichever connection began it first.
package struct NotedStatement: Sendable {
  package let sql: String
  /// Asked of the connection that ran it, after the last statement was noted there.
  package let plan: Result<[String], SQLiteError>
  /// On all connections together, as `steps`.
  package internal(set) var runs: Int
  package internal(set) var steps: Int
  let began: ContinuousClock.Instant
}

package enum NotedStatements: Sendable {
  /// In the order in which each first began.
  case all([NotedStatement])
  /// More texts than `limit`, with the first that was one too many.
  case tooMany(limit: Int, onePastIt: String)
}

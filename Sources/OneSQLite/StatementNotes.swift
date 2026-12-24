/// The statements of its caller's that a connection has run since OneSQLiteTesting's `statementsWithPlans(runOn:_:)` began,
/// each text once. No connection has one but by that call.
///
/// A class, for the program that has none: whether there is one is then a look at one word. A struct with an `Instant`, whose size
/// the compiler does not know, was copied for that look at each statement, which could be measured.
final class StatementNotes {
  /// As many texts as the call gives, of all five connections together. Each holds one more, by which the call sees that there
  /// were too many, and which it was.
  static let limit = 1_000

  struct Run {
    let sql: String
    /// As its first run had it: SQLite may choose by a value, as by the pattern of a GLOB, and a RETURNING of `insert` is with it.
    let statement: SQL
    let began: ContinuousClock.Instant
  }

  private var runs: [ExactText: Run] = [:]

  var inOrder: [Run] { runs.values.sorted { $0.began < $1.began } }

  func note(_ sql: String, pieces: [String], binds: [(any SQLiteConvertible)?]) {
    let exact = ExactText(sql)
    guard runs.count <= Self.limit, runs[exact] == nil else { return }
    runs[exact] = Run(sql: sql, statement: SQL(pieces: pieces, binds: binds), began: .now)
  }
}

/// A statement that ran while OneSQLiteTesting had them noted, on whichever connection began it first.
package struct NotedStatement: Sendable {
  package let sql: String
  /// Asked of the connection that ran it, after the last statement was noted there.
  package let plan: Result<[String], SQLiteError>
  let began: ContinuousClock.Instant
}

package enum NotedStatements: Sendable {
  /// In the order in which each first began.
  case all([NotedStatement])
  /// More texts than `limit`, with the first that was one too many.
  case tooMany(limit: Int, onePastIt: String)
}

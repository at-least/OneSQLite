import Foundation
import OneSQLite
import TestSupport
import Testing

/// Numbers that a seed alone decides, by SplitMix64, whose steps are written here: what Swift's own `randomElement(using:)`
/// draws from the same numbers may change with Swift.
private struct Draws {
  private var state: UInt64
  init(seed: UInt64) { state = seed }

  mutating func number(below end: Int) -> Int {
    state &+= 0x9E37_79B9_7F4A_7C15
    var mixed = state
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
    return Int((mixed ^ (mixed >> 31)) % UInt64(end))
  }

  mutating func one<T>(of all: [T]) -> T { all[number(below: all.count)] }
}

/// Three tables of three rows whose foreign keys, types, defaults and triggers are drawn. Every column holds 1, 2 and 3
/// from its table's first row to its last, but `d` and `n`, which hold drawn ones of them: NULL where a key would not find
/// the row it refers to.
///
/// Not drawn: a DEFAULT on `id`, `u` or `v`, so none on what a key of one column refers to, and a row whose reference is
/// broken before the statement. Such are the cases of `ForeignKeyTests` alone.
private struct DrawnSchema {
  struct Key {
    let child: String
    let columns: [String]
    let parent: String
    let parentColumns: [String]
    let onUpdate: String
    let onDelete: String
    let isDeferred: Bool

    var name: String {
      "\(child) (\(columns.joined(separator: ", "))) to \(parent) (\(parentColumns.joined(separator: ", ")))"
    }

    /// `refusing`: as it was drawn. Otherwise it refuses no statement: a RESTRICT would at once, and any other key at the
    /// statement's end.
    func text(refusing: Bool) -> String {
      func action(_ name: String) -> String {
        !refusing && name == "RESTRICT" ? "NO ACTION" : name
      }
      return
        "FOREIGN KEY (\(columns.joined(separator: ", "))) REFERENCES \(parent) (\(parentColumns.joined(separator: ", "))) ON UPDATE \(action(onUpdate)) ON DELETE \(action(onDelete))"
        + (isDeferred || !refusing ? " DEFERRABLE INITIALLY DEFERRED" : "")
    }
  }

  private struct Table {
    var columns = ""
    var options = ""
    /// The numbers of its rows' `d` and `n`, nil for NULL.
    var d: [Int?] = []
    var n: [Int?] = []

    /// What a row, counted from 0, holds in a column.
    func value(of column: String, inRow row: Int) -> Int? {
      switch column {
      case "d": d[row]
      case "n": n[row]
      case "h": d[row] ?? 3
      default: row + 1
      }
    }
  }

  /// The keys drawn first, beside which any others stand.
  private enum Shape { case chain, moving, none }

  static let names = ["a", "b", "c"]
  private var tables: [Table] = []
  let keys: [Key]
  private var triggers: [String] = []

  init(_ draws: inout Draws) {
    let shape = draws.one(of: [Shape.chain, .chain, .moving, .none])
    var keys =
      switch shape {
      case .chain: Self.chain(&draws)
      case .moving: Self.moving(&draws)
      case .none: [Key]()
      }
    let moved = shape == .moving ? keys[0].child : nil
    for _ in 0...draws.number(below: 4) { keys.append(Self.key(&draws)) }
    self.keys = keys
    for name in Self.names {
      var table = Self.table(&draws)
      if name == moved {
        table.d = Array(repeating: draws.one(of: [2, 3]), count: 3)
        table.n = [1, 1, 1]
      }
      tables.append(table)
    }
    emptyWhatRefersToNothing()
    for n in 0..<draws.number(below: 4) { triggers.append(trigger(n, &draws)) }
  }

  private static func table(_ draws: inout Draws) -> Table {
    var table = Table()
    let isStrict = draws.number(below: 2) == 0
    let types =
      draws.number(below: 2) == 0
      ? ["INTEGER"]
      : isStrict
        ? ["INTEGER", "INTEGER", "TEXT", "ANY", "REAL"]
        : ["INTEGER", "INTEGER", "TEXT", "ANY", "REAL", "NUMERIC", ""]
    let v = draws.one(of: types)
    let replacing = draws.number(below: 6) == 0 ? " ON CONFLICT REPLACE" : ""
    let defaults = ["", "", " DEFAULT 7", " DEFAULT 2", " DEFAULT NULL"]
    let id = draws.one(of: ["INTEGER", "INTEGER", "INTEGER", "TEXT"])
    table.columns = """
      id \(id) PRIMARY KEY, u \(draws.one(of: types)) UNIQUE\(replacing), v \(v) UNIQUE, \
      g \(v) AS (coalesce(v, 9)) STORED UNIQUE, d \(draws.one(of: types))\(draws.one(of: defaults)), \
      n \(draws.one(of: types))\(draws.one(of: defaults)), h \(draws.one(of: types)) AS (coalesce(d, 3)) STORED, \
      UNIQUE (u, v), UNIQUE (d, id), UNIQUE (u, n)
      """
    let options =
      (isStrict ? ["STRICT"] : []) + (draws.number(below: 5) == 0 ? ["WITHOUT ROWID"] : [])
    table.options = options.isEmpty ? "" : " " + options.joined(separator: ", ")
    for _ in 0..<3 {
      table.d.append(draws.one(of: [1, 1, 2, 3, nil]))
      table.n.append(draws.one(of: [1, 1, 2, 3, nil]))
    }
    return table
  }

  /// A key to a table that refers to another by the very column referred to, so that a change goes from key to key.
  private static func chain(_ draws: inout Draws) -> [Key] {
    let first = draws.number(below: 3)
    let names = (0..<3).map { Self.names[(first + $0) % 3] }
    let middle = draws.one(of: ["id", "u", "v", "v"])
    let updates = ["CASCADE", "CASCADE", "CASCADE", "SET NULL"]
    let deletes = ["CASCADE", "CASCADE", "SET NULL", "SET DEFAULT", "NO ACTION"]
    return [
      Key(
        child: names[0], columns: [draws.one(of: ["d", "n", "v", "id"])], parent: names[1],
        parentColumns: [middle], onUpdate: draws.one(of: updates), onDelete: draws.one(of: deletes),
        isDeferred: false),
      Key(
        child: names[1], columns: [middle], parent: names[2],
        parentColumns: [draws.one(of: ["id", "u", "v"])], onUpdate: draws.one(of: updates),
        onDelete: draws.one(of: deletes), isDeferred: false),
    ]
  }

  /// Two keys of one table, whose rows all refer to one by the first, and one of them to another by the second: as the
  /// first's action goes from row to row, the second's sets the `id` of one that is still to come.
  private static func moving(_ draws: inout Draws) -> [Key] {
    let child = draws.one(of: names)
    let actions = ["CASCADE", "CASCADE", "SET NULL"]
    return [
      Key(
        child: child, columns: ["d"], parent: draws.one(of: names),
        parentColumns: [draws.one(of: ["id", "u", "v"])], onUpdate: draws.one(of: actions),
        onDelete: draws.one(of: actions), isDeferred: false),
      Key(
        child: child, columns: ["id", "n"], parent: child, parentColumns: ["d", "id"],
        onUpdate: "CASCADE", onDelete: draws.one(of: actions), isDeferred: false),
    ]
  }

  private static func key(_ draws: inout Draws) -> Key {
    let isPair = draws.number(below: 4) == 0
    let columns =
      isPair
      ? draws.one(of: [["d", "n"], ["id", "n"], ["d", "id"], ["n", "v"]])
      : [draws.one(of: ["d", "d", "n", "n", "u", "v", "id", "h"])]
    let actions = [
      "NO ACTION", "RESTRICT", "CASCADE", "CASCADE", "CASCADE", "SET NULL", "SET NULL",
      "SET DEFAULT",
    ]
    // SQLite sets no generated column
    let isGenerated = columns == ["h"]
    return Key(
      child: draws.one(of: names), columns: columns, parent: draws.one(of: names),
      parentColumns: isPair
        ? draws.one(of: [["u", "v"], ["d", "id"], ["u", "n"]])
        : [draws.one(of: ["id", "u", "v", "g"])],
      onUpdate: isGenerated ? "NO ACTION" : draws.one(of: actions),
      onDelete: isGenerated ? draws.one(of: ["NO ACTION", "CASCADE"]) : draws.one(of: actions),
      isDeferred: draws.number(below: 10) == 0)
  }

  /// Until every key finds its row, as one emptied may be what another refers to.
  private mutating func emptyWhatRefersToNothing() {
    var isDone = false
    while !isDone {
      isDone = true
      for key in keys {
        guard let child = Self.names.firstIndex(of: key.child),
          let parent = Self.names.firstIndex(of: key.parent)
        else { continue }
        let held = (0..<3).map { row in
          key.parentColumns.map { tables[parent].value(of: $0, inRow: row) }
        }
        for row in 0..<3 {
          let values = key.columns.map { tables[child].value(of: $0, inRow: row) }
          guard !values.contains(nil), !held.contains(values) else { continue }
          isDone = false
          if key.columns.contains("n") {
            tables[child].n[row] = nil
          } else {
            tables[child].d[row] = nil
          }
        }
      }
    }
  }

  private func trigger(_ n: Int, _ draws: inout Draws) -> String {
    let event = draws.one(of: [
      "INSERT", "UPDATE", "UPDATE", "UPDATE OF d", "UPDATE OF v, id", "DELETE",
    ])
    let row = event == "INSERT" ? "NEW" : "OLD"
    let condition = draws.one(of: ["", "", "", " WHEN \(row).id < 3", " WHEN \(row).d IS NOT NULL"])
    let body = (0...draws.number(below: 2)).map { _ in
      (draws.number(below: 3) == 0
        ? change(&draws, inTriggerOf: row) : Self.write(&draws, inTriggerOf: row)) + "; "
    }.joined()
    let ignore = draws.number(below: 6) == 0 ? "SELECT RAISE(IGNORE); " : ""
    return
      "CREATE TRIGGER t\(n) \(draws.one(of: ["BEFORE", "AFTER"])) \(event) ON \(draws.one(of: Self.names))\(condition) BEGIN \(body)\(ignore)END"
  }

  /// A change of what a drawn key refers to.
  private func change(_ draws: inout Draws, inTriggerOf row: String? = nil) -> String {
    let key = draws.one(of: keys)
    let referredTo = draws.one(of: key.parentColumns)
    let column = referredTo == "g" ? "v" : referredTo
    let row = draws.one(of: ["", " WHERE id = \(row.map { "\($0).id" } ?? "1")"])
    return "UPDATE \(key.parent) SET \(column) = \(column) + \(draws.one(of: [4, 5, 100]))\(row)"
  }

  /// A write to any table, which a trigger may make too: `row` is then the trigger's word for the row it is for. A
  /// SELECT without a LIMIT may never end, where a trigger moves or adds rows ahead of it.
  private static func write(_ draws: inout Draws, inTriggerOf row: String? = nil) -> String {
    let table = draws.one(of: names)
    let other = draws.one(of: names)
    let one = row.map { "\($0).id" } ?? "1"
    return draws.one(of: [
      "UPDATE \(table) SET v = v + 4", "UPDATE \(table) SET u = u + 100",
      "UPDATE \(table) SET d = 2", "UPDATE \(table) SET d = NULL, n = 9",
      "UPDATE \(table) SET n = NULL WHERE id = \(one)",
      "UPDATE \(table) SET id = id + 5", "UPDATE \(table) SET id = id + 5 WHERE id = \(one)",
      "UPDATE \(table) SET rowid = rowid + 5",
      "UPDATE \(table) SET v = v + 5 WHERE id = \(one)", "DELETE FROM \(table) WHERE id = \(one)",
      "DELETE FROM \(table)", "INSERT OR REPLACE INTO \(table) (id, u, v) VALUES (2, 8, 8)",
      "UPDATE OR REPLACE \(table) SET u = 2 WHERE id = 1",
      "INSERT OR IGNORE INTO \(table) (id, u, v, d) SELECT id + 20, u + 20, v + 20, d FROM \(other) LIMIT 3",
    ])
  }

  func statement(_ draws: inout Draws) -> String {
    if draws.number(below: 3) == 0 { return change(&draws) }
    if draws.number(below: 4) == 0 { return Self.write(&draws) }
    let table = draws.one(of: Self.names)
    let other = draws.one(of: Self.names)
    return draws.one(of: [
      "UPDATE \(table) SET id = 9 WHERE id = 1", "UPDATE \(table) SET rowid = 9 WHERE id = 2",
      "UPDATE \(table) SET v = 9 WHERE id = 1", "UPDATE \(table) SET u = 9 WHERE id = 2",
      "UPDATE \(table) SET u = '007' WHERE id = 1", "UPDATE \(table) SET v = '007' WHERE id = 2",
      "UPDATE \(table) SET u = 9, v = 8 WHERE id = 3", "UPDATE \(table) SET v = v + 0.5",
      "UPDATE \(table) SET d = 9, n = 9", "UPDATE \(table) SET n = 3",
      "UPDATE \(table) SET id = id + 5, u = u + 5, v = v + 5",
      "UPDATE \(table) SET v = \(other).v + 7 FROM \(other) WHERE \(other).id = \(table).id",
      "DELETE FROM \(table) WHERE id = 2", "DELETE FROM \(table) WHERE id < 3",
      "DROP TABLE \(table)",
      "INSERT INTO \(table) (id, u, v, d, n) VALUES (8, 8, 8, 8, 8)",
      "INSERT INTO \(table) (id, u, v, d) VALUES (7, 7, 7, 1), (8, 8, 8, 2)",
      "INSERT INTO \(table) (id, u) VALUES (8, 2)",
      "REPLACE INTO \(table) (id, u, v, d, n) VALUES (1, 9, 2, 3, 9)",
      "REPLACE INTO \(table) (id, u, v) SELECT id, u + 1, v FROM \(other) LIMIT 3",
      "INSERT INTO \(table) (id, v, d) VALUES (1, 7, 7) ON CONFLICT DO UPDATE SET v = excluded.v, d = 1",
      "INSERT INTO \(table) (id) VALUES (2) ON CONFLICT DO UPDATE SET id = 9, u = 9",
    ])
  }

  /// `refusing`: the one key that is to refuse a statement; nil for every one, as they were drawn.
  func statements(refusing: Int?) -> [String] {
    let made = zip(Self.names, tables).map { name, table in
      let own = keys.indices.filter { keys[$0].child == name }.map {
        ", " + keys[$0].text(refusing: refusing == nil || refusing == $0)
      }.joined()
      return "CREATE TABLE \(name) (\(table.columns)\(own))\(table.options)"
    }
    func literal(_ value: Int?) -> String { value.map { "\($0)" } ?? "NULL" }
    let rows = zip(Self.names, tables).flatMap { name, table in
      (0..<3).map { row in
        "INSERT INTO \(name) (id, u, v, d, n) VALUES (\(row + 1), \(row + 1), \(row + 1), \(literal(table.d[row])), \(literal(table.n[row])))"
      }
    }
    return made + rows + triggers
  }
}

/// SQLite says only that a foreign key refused a statement. Which can have is found here by SQLite too: for each key, the
/// same statement runs on the same tables where that key alone may refuse one, its actions, the others' and the triggers as
/// they are. Each key that refuses there is to be named. What is broken after the statement would not tell them: SQLite
/// refuses by what it counted, and does not count each reference it leaves broken, as those to a table dropped whose rows a
/// trigger had moved.
///
/// It keeps one count for all keys, from which one may take what another added. So there are refusals that two keys make
/// together and neither alone, about one in 100,000: of these it is held that some key is named.
@Suite struct RandomSchemaTests {
  private struct Undone: Error {}

  /// What a seed's schemas gave. No refusal goes unjudged: each is counted here.
  struct Counts: Equatable, Sendable, CustomStringConvertible {
    /// Schemas that SQLite refuses to make, or whose rows it does.
    var schemasNotTaken = 0
    /// Statements that no foreign key refused: those that ran, and those that failed by another cause.
    var ran = 0
    var failedOtherwise = 0
    /// Statements that a foreign key refused, and those of them that no key refuses alone.
    var refused = 0
    var refusedByNoneAlone = 0
    /// Over all that were refused: the keys that refuse alone, and those that the errors named.
    var keysRefusing = 0
    var keysNamed = 0

    /// As the test's arguments have it.
    var description: String {
      "Counts(schemasNotTaken: \(schemasNotTaken), ran: \(ran), failedOtherwise: \(failedOtherwise), refused: \(refused), refusedByNoneAlone: \(refusedByNoneAlone), keysRefusing: \(keysRefusing), keysNamed: \(keysNamed))"
    }
  }

  /// False where SQLite takes no such schema, or not its rows.
  private func make(_ statements: [String], in db: SQLiteDatabase) async throws -> Bool {
    do {
      try await db.writeWithoutForeignKeys { tx in
        for table in DrawnSchema.names {
          try tx.execute("DROP TABLE IF EXISTS \(identifier: table)")
        }
        for statement in statements { try tx.execute(SQL(trusted: statement)) }
      }
      return true
    } catch is SQLiteError { return false }
  }

  /// What SQLite throws for the statement, whose write is rolled back in any case.
  private func run(_ statement: String, in db: SQLiteDatabase) async throws -> SQLiteError? {
    do {
      try await db.write { tx in
        try tx.execute(SQL(trusted: statement))
        throw Undone()
      }
    } catch let error as SQLiteError {
      return error
    } catch is Undone {}
    return nil
  }

  /// The failure where a foreign key refused.
  private func refusal(_ error: SQLiteError?) -> SQLiteFailure? {
    guard case .constraint(let failure) = error, failure.message == "FOREIGN KEY constraint failed"
    else { return nil }
    return failure
  }

  private func judge(schemasOf seed: UInt64) async throws -> (Counts, leftOut: [String]) {
    try await withScratch { folder in
      let drawn = try SQLiteDatabase(
        path: folder.appending(path: "drawn.db").path, file: .mustBeNew)
      let judging = try SQLiteDatabase(
        path: folder.appending(path: "judging.db").path, file: .mustBeNew)
      var draws = Draws(seed: seed)
      var counts = Counts()
      var leftOut: [String] = []
      for _ in 0..<300 {
        let schema = DrawnSchema(&draws)
        let statements = (0..<8).map { _ in schema.statement(&draws) }
        guard try await make(schema.statements(refusing: nil), in: drawn) else {
          counts.schemasNotTaken += 1
          continue
        }
        var refused: [(statement: String, named: [String], refusing: [String])] = []
        for statement in statements {
          let error = try await run(statement, in: drawn)
          guard let failure = refusal(error) else {
            if error == nil { counts.ran += 1 } else { counts.failedOtherwise += 1 }
            continue
          }
          let named = failure.foreignKeys.map {
            "\($0.table) (\($0.columns.joined(separator: ", "))) to \($0.parent) (\($0.parentColumns.joined(separator: ", ")))"
          }
          refused.append((statement, named, []))
        }
        guard !refused.isEmpty else { continue }
        for (n, key) in schema.keys.enumerated() {
          try #require(try await make(schema.statements(refusing: n), in: judging))
          for i in refused.indices
          where refusal(try await run(refused[i].statement, in: judging)) != nil {
            refused[i].refusing.append(key.name)
          }
        }
        for (statement, named, refusing) in refused {
          counts.refused += 1
          counts.keysRefusing += refusing.count
          counts.keysNamed += named.count
          if refusing.isEmpty { counts.refusedByNoneAlone += 1 }
          if named.isEmpty || !Set(refusing).isSubset(of: named) {
            leftOut.append(
              "\(statement)\nnamed \(named), where these can have refused: \(refusing), in\n\(schema.statements(refusing: nil).joined(separator: ";\n"))"
            )
          }
        }
      }
      try await drawn.closeWithEveryFileThere()
      try await judging.closeWithEveryFileThere()
      return (counts, leftOut)
    }
  }

  /// The rule names a key where it cannot show that the key holds, so a key that refused and is not named here is one that
  /// it wrongly shows to hold. `DeclaredKey.breakable` says in which places the fault can be, and the kind of schema is made a
  /// case of `ForeignKeyTests`.
  ///
  /// The counts are the same on every machine, as the numbers drawn and SQLite are. They hold that the run goes on judging
  /// as much, and that the rule names no more keys than it did.
  @Test(
    arguments: zip(
      1...8 as ClosedRange<UInt64>,
      [
        Counts(
          schemasNotTaken: 20, ran: 1062, failedOtherwise: 342, refused: 836, refusedByNoneAlone: 0,
          keysRefusing: 1080, keysNamed: 2317),
        Counts(
          schemasNotTaken: 17, ran: 1158, failedOtherwise: 336, refused: 770, refusedByNoneAlone: 0,
          keysRefusing: 1010, keysNamed: 2143),
        Counts(
          schemasNotTaken: 18, ran: 1121, failedOtherwise: 312, refused: 823, refusedByNoneAlone: 0,
          keysRefusing: 1056, keysNamed: 2203),
        Counts(
          schemasNotTaken: 28, ran: 1091, failedOtherwise: 383, refused: 702, refusedByNoneAlone: 0,
          keysRefusing: 924, keysNamed: 1934),
        Counts(
          schemasNotTaken: 28, ran: 1105, failedOtherwise: 317, refused: 754, refusedByNoneAlone: 0,
          keysRefusing: 947, keysNamed: 1961),
        Counts(
          schemasNotTaken: 16, ran: 1091, failedOtherwise: 381, refused: 800, refusedByNoneAlone: 0,
          keysRefusing: 1001, keysNamed: 2171),
        Counts(
          schemasNotTaken: 17, ran: 1090, failedOtherwise: 422, refused: 752, refusedByNoneAlone: 0,
          keysRefusing: 948, keysNamed: 1986),
        Counts(
          schemasNotTaken: 19, ran: 1121, failedOtherwise: 369, refused: 758, refusedByNoneAlone: 0,
          keysRefusing: 1002, keysNamed: 2027),
      ]))
  func theKeyThatRefusedIsAmongThoseNamedInEachSchemaDrawn(_ seed: UInt64, _ held: Counts)
    async throws
  {
    let (counts, leftOut) = try await judge(schemasOf: seed)
    #expect(leftOut.isEmpty, "left out:\n\(leftOut.prefix(3).joined(separator: "\n\n"))")
    #expect(
      counts == held,
      "seed \(seed) gives other counts than are held for it. Where what is drawn, SQLite or the rule was changed on purpose, look at what the change did to them, then write here what it gives: \(counts)"
    )
  }
}

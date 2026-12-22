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
/// from its table's first row to its last, or drawn ones of them, so that each key finds the row it refers to.
private struct DrawnSchema {
  struct Key {
    let child: String
    let columns: [String]
    let parent: String
    let parentColumns: [String]
    let onUpdate: String
    let onDelete: String

    var name: String {
      "\(child) (\(columns.joined(separator: ", "))) to \(parent) (\(parentColumns.joined(separator: ", ")))"
    }
    var restricts: Bool { [onUpdate, onDelete].contains("RESTRICT") }

    /// `judged`: broken references are left to the check, which a RESTRICT would refuse at once.
    func text(judged: Bool) -> String {
      func action(_ name: String) -> String { judged && name == "RESTRICT" ? "NO ACTION" : name }
      return
        "FOREIGN KEY (\(columns.joined(separator: ", "))) REFERENCES \(parent) (\(parentColumns.joined(separator: ", "))) ON UPDATE \(action(onUpdate)) ON DELETE \(action(onDelete))"
        + (judged ? " DEFERRABLE INITIALLY DEFERRED" : "")
    }
  }

  static let tables = ["a", "b", "c"]
  private var columns: [String: String] = [:]
  private var options: [String: String] = [:]
  let keys: [Key]
  private var rows: [String] = []
  private var triggers: [String] = []

  init(_ draws: inout Draws) {
    keys = (0...draws.number(below: 5)).map { _ in Self.key(&draws) }
    for table in Self.tables {
      let isStrict = draws.number(below: 2) == 0
      let types =
        draws.number(below: 2) == 0
        ? ["INTEGER"]
        : isStrict
          ? ["INTEGER", "TEXT", "ANY", "REAL"] : ["INTEGER", "TEXT", "ANY", "REAL", "NUMERIC", ""]
      let v = draws.one(of: types)
      let replacing = draws.number(below: 6) == 0 ? " ON CONFLICT REPLACE" : ""
      let defaults = ["", "", " DEFAULT 7", " DEFAULT 2", " DEFAULT NULL"]
      columns[table] = """
        id INTEGER PRIMARY KEY, u \(draws.one(of: types)) UNIQUE\(replacing), v \(v) UNIQUE, \
        g \(v) AS (v) STORED UNIQUE, d \(draws.one(of: types))\(draws.one(of: defaults)), \
        n \(draws.one(of: types))\(draws.one(of: defaults)), h \(draws.one(of: types)) AS (coalesce(d, 3)) STORED, \
        UNIQUE (u, v)
        """
      options[table] = isStrict ? " STRICT" : ""
      let values = ["1", "2", "3", "NULL"]
      for row in 1...3 {
        rows.append(
          "INSERT INTO \(table) (id, u, v, d, n) VALUES (\(row), \(row), \(row), \(draws.one(of: values)), \(draws.one(of: values)))"
        )
      }
    }
    for n in 0..<draws.number(below: 4) {
      let body = (0...draws.number(below: 2)).map { _ in Self.write(&draws) + "; " }.joined()
      triggers.append(
        "CREATE TRIGGER t\(n) \(draws.one(of: ["BEFORE", "AFTER"])) \(draws.one(of: ["INSERT", "UPDATE", "DELETE"])) ON \(draws.one(of: Self.tables)) BEGIN \(body)\(draws.number(below: 4) == 0 ? "SELECT RAISE(IGNORE); " : "")END"
      )
    }
  }

  private static func key(_ draws: inout Draws) -> Key {
    let isPair = draws.number(below: 5) == 0
    let columns = isPair ? ["d", "n"] : [draws.one(of: ["d", "d", "n", "n", "u", "v", "id", "h"])]
    let actions = ["NO ACTION", "RESTRICT", "CASCADE", "CASCADE", "SET NULL", "SET DEFAULT"]
    // SQLite sets no generated column
    let isGenerated = columns == ["h"]
    return Key(
      child: draws.one(of: tables), columns: columns, parent: draws.one(of: tables),
      parentColumns: isPair ? ["u", "v"] : [draws.one(of: ["id", "u", "v", "g"])],
      onUpdate: isGenerated ? "NO ACTION" : draws.one(of: actions),
      onDelete: isGenerated ? draws.one(of: ["NO ACTION", "CASCADE"]) : draws.one(of: actions))
  }

  /// A write to any table, which a trigger may make too.
  private static func write(_ draws: inout Draws) -> String {
    let table = draws.one(of: tables)
    return draws.one(of: [
      "UPDATE \(table) SET v = v + 4", "UPDATE \(table) SET u = u + 100",
      "UPDATE \(table) SET d = 2", "UPDATE \(table) SET d = NULL, n = 9",
      "UPDATE \(table) SET id = id + 5", "DELETE FROM \(table) WHERE id = 1",
      "DELETE FROM \(table)", "INSERT OR REPLACE INTO \(table) (id, u, v) VALUES (2, 8, 8)",
      "UPDATE OR REPLACE \(table) SET u = 2 WHERE id = 1",
    ])
  }

  static func statement(_ draws: inout Draws) -> String {
    if draws.number(below: 3) == 0 { return write(&draws) }
    let table = draws.one(of: tables)
    return draws.one(of: [
      "UPDATE \(table) SET id = 9 WHERE id = 1", "UPDATE \(table) SET rowid = 9 WHERE id = 2",
      "UPDATE \(table) SET u = '007' WHERE id = 1", "UPDATE \(table) SET v = '007' WHERE id = 2",
      "UPDATE \(table) SET u = 9, v = 8 WHERE id = 3", "UPDATE \(table) SET v = v + 0.5",
      "UPDATE \(table) SET d = 9, n = 9", "UPDATE \(table) SET n = 3",
      "UPDATE \(table) SET id = id + 5, u = u + 5, v = v + 5",
      "DELETE FROM \(table) WHERE id = 2",
      "INSERT INTO \(table) (id, u, v, d, n) VALUES (8, 8, 8, 8, 8)",
      "INSERT INTO \(table) (id, u) VALUES (8, 2)",
      "REPLACE INTO \(table) (id, u, v, d, n) VALUES (1, 9, 2, 3, 9)",
      "INSERT INTO \(table) (id, v, d) VALUES (1, 7, 7) ON CONFLICT DO UPDATE SET v = excluded.v, d = 1",
      "INSERT INTO \(table) (id) VALUES (2) ON CONFLICT DO UPDATE SET oid = 9, u = 9",
    ])
  }

  func statements(judged: Bool) -> [String] {
    Self.tables.map { table in
      let own = keys.filter { $0.child == table }.map { ", " + $0.text(judged: judged) }.joined()
      return
        "CREATE TABLE \(table) (\(columns[table] ?? "")\(own))\(options[table] ?? "")"
    } + rows + triggers
  }
}

/// SQLITE_CONSTRAINT_TRIGGER: SQLite's code for a key whose RESTRICT refused, and for no other key.
private let refusedByRESTRICT: Int32 = 19 | (7 << 8)

/// SQLite says only that a foreign key refused a statement. Which it was is found here by SQLite too: the same statement
/// runs on the same tables with every key DEFERRED, its actions and triggers as they are, and PRAGMA foreign_key_check
/// then names the keys it left broken. With foreign keys off no action would run, and a key that one mends would be broken.
/// That a RESTRICT refused SQLite's code tells, and which one where the schema has one alone: another is not judged.
@Suite struct RandomSchemaTests {
  private struct Undone: Error {}

  /// False where SQLite takes no such schema, or not its rows.
  private func make(_ schema: DrawnSchema, judged: Bool, in db: SQLiteDatabase) async throws -> Bool
  {
    do {
      try await db.writeWithoutForeignKeys { tx in
        for table in DrawnSchema.tables {
          try tx.execute("DROP TABLE IF EXISTS \(identifier: table)")
        }
        for statement in schema.statements(judged: judged) {
          try tx.execute(SQL(trusted: statement))
        }
      }
      return true
    } catch is SQLiteError { return false }
  }

  /// What SQLite throws for the statement, whose write is rolled back in any case, and the keys then broken.
  private func run(_ statement: String, in db: SQLiteDatabase) async throws -> (
    SQLiteError?, broken: [String]
  ) {
    let broken = Events()
    do {
      try await db.write { tx in
        try tx.execute(SQL(trusted: statement))
        let keys: [String] = try tx.values(
          """
          SELECT DISTINCT "broken"."table" || ' (' || (SELECT group_concat("from", ', ' ORDER BY "seq") \
          FROM pragma_foreign_key_list("broken"."table") WHERE "id" = "broken"."fkid") || ') to ' || "broken"."parent" \
          || ' (' || (SELECT group_concat("to", ', ' ORDER BY "seq") FROM pragma_foreign_key_list("broken"."table") \
          WHERE "id" = "broken"."fkid") || ')' FROM pragma_foreign_key_check AS "broken"
          """)
        for key in keys { broken.add(key) }
        throw Undone()
      }
    } catch let error as SQLiteError {
      return (error, [])
    } catch is Undone {}
    return (nil, broken.list)
  }

  /// With a key left out, an error can name another as the one. That not every key is named, the cases of
  /// `ForeignKeyTests` hold. A key left out here is a kind of schema for them, and for `DeclaredKey.breakable`.
  @Test(arguments: 1...8)
  func theKeyThatRefusedIsAmongThoseNamedWhateverTheSchema(_ seed: UInt64) async throws {
    try await withScratch { folder in
      let refusing = try SQLiteDatabase(
        path: folder.appending(path: "refusing.db").path, file: .mustBeNew)
      let judging = try SQLiteDatabase(
        path: folder.appending(path: "judging.db").path, file: .mustBeNew)
      var draws = Draws(seed: seed)
      var judged = 0
      var leftOut: [String] = []
      for _ in 0..<300 {
        let schema = DrawnSchema(&draws)
        let statements = (0..<8).map { _ in DrawnSchema.statement(&draws) }
        guard try await make(schema, judged: false, in: refusing),
          try await make(schema, judged: true, in: judging)
        else { continue }
        for statement in statements {
          guard case .constraint(let failure) = try await run(statement, in: refusing).0,
            failure.message == "FOREIGN KEY constraint failed"
          else { continue }
          let named = failure.foreignKeys.map {
            "\($0.table) (\($0.columns.joined(separator: ", "))) to \($0.parent) (\($0.parentColumns.joined(separator: ", ")))"
          }
          let (error, broken) = try await run(statement, in: judging)
          let isNamed: Bool
          let restricting = schema.keys.filter(\.restricts)
          if failure.extendedCode == refusedByRESTRICT, restricting.count == 1 {
            isNamed = named.contains(restricting[0].name)
          } else if failure.extendedCode != refusedByRESTRICT, error == nil, !broken.isEmpty {
            isNamed = Set(broken).isSubset(of: named)
          } else {
            continue
          }
          judged += 1
          if !isNamed {
            leftOut.append(
              "\(statement)\nnamed \(named), broke \(broken), in\n\(schema.statements(judged: false).joined(separator: ";\n"))"
            )
          }
        }
      }
      #expect(judged > 100, "seed \(seed) gave \(judged) refusals to judge, want more than 100")
      #expect(leftOut.isEmpty, "left out:\n\(leftOut.prefix(3).joined(separator: "\n\n"))")
      await refusing.close()
      await judging.close()
    }
  }
}

import CSQLite
import Foundation

enum ParseMode {
  case body
  case own
  case tail
}

enum ParseRefusal: Equatable {
  case transactionControl
  case connectionSetting

  /// Itself, for the report of a parse that had refused by `earlier`, or by nothing yet. SQLite ends a parse with its first
  /// refusal. Were a second of another kind to come, the caller would be told the wrong reason.
  func noted(after earlier: ParseRefusal?) -> ParseRefusal {
    guard earlier == nil || earlier == self else {
      fatalError(
        "a fault of OneSQLite: one parse of a statement was refused as \(earlier.map { "\($0)" } ?? "nothing") and then as \(self), wanted one kind of refusal; look at Authorizer.verdict, and at whether the SQLite carried goes on with a parse that was refused"
      )
    }
    return self
  }
}

enum Verdict: Equatable {
  case allow
  case allowMakingSchema
  case deny(ParseRefusal?)
}

/// An INSERT, UPDATE or DELETE that SQLite asked leave for while it parsed a statement: the statement's own, one of a
/// trigger it fires, or one a foreign key's CASCADE, SET NULL or SET DEFAULT makes.
private struct AuthorizedWrite: Hashable {
  let action: Int32
  /// The bytes of its name.
  let table: [UInt8]
  /// Those of the name of the column an UPDATE sets, each asked for apart; nil for an INSERT and a DELETE.
  let column: [UInt8]?
  let writer: Writer
}

private enum Writer: Hashable {
  case statement
  /// By the bytes of its name.
  case trigger([UInt8])
  /// A foreign key's, for which SQLite says no name: not which key's it is, nor what started it.
  case action
}

/// A name of the schema, or of a PRAGMA, as SQLite compares it: by its bytes, without the case of the letters of ASCII. Two
/// Strings are equal also where only the way an accent is written differs, and two that are not UTF-8 may be read as one,
/// while SQLite holds each such two apart.
private struct FoldedName: Hashable {
  private let bytes: [UInt8]
  init(_ name: some Sequence<UInt8>) {
    bytes = name.map { (65...90).contains($0) ? $0 | 0x20 : $0 }
  }
}

/// What a statement writes to one table, its triggers' writes and those of the foreign keys' actions included.
private struct TableWrites {
  var inserts = false
  /// Rows of the table may go: by a DELETE, or by a REPLACE.
  var deletes = false
  /// They may go by a REPLACE, for whose DELETE SQLite asks no leave.
  var replaces = false
  /// Those an UPDATE sets.
  var columns: Set<FoldedName> = []
  /// By a name of the rowid, also where the table has no INTEGER PRIMARY KEY.
  var setsRowid = false

  mutating func note(_ write: AuthorizedWrite) {
    if write.action == SQLITE_INSERT { inserts = true }
    if write.action == SQLITE_DELETE { deletes = true }
    guard let column = write.column else { return }
    if column == Self.wordForRowid, write.writer != .action {
      setsRowid = true
    } else {
      columns.insert(FoldedName(column))
    }
  }

  mutating func note(_ other: TableWrites) {
    inserts = inserts || other.inserts
    deletes = deletes || other.deletes
    replaces = replaces || other.replaces
    setsRowid = setsRowid || other.setsRowid
    columns.formUnion(other.columns)
  }

  /// SQLite's word for each name of the rowid (rowid, oid and _rowid_), and also the name of a column declared so in
  /// capitals: it does not say which of the two is set.
  static let wordForRowid = Array("ROWID".utf8)
  mutating func noteWhatRowidIs(in table: TableColumns) {
    guard setsRowid else { return }
    if let rowid = table.rowid { columns.insert(rowid) }
    if table.declaresROWID { columns.insert(FoldedName(Self.wordForRowid)) }
  }

  mutating func noteRowsReplaced() {
    deletes = true
    replaces = true
  }
}

/// What a statement writes, by table and by who writes it.
private struct Writes {
  private var tables: [FoldedName: [Writer: TableWrites]] = [:]
  /// How often what is written to a table was looked up, or held against a key: so many times for each key, whatever the
  /// count of the tables. A copy counts on by itself: what is looked up in one is said back by who made it.
  var looks = 0

  init(_ writes: Set<AuthorizedWrite>) {
    for write in writes {
      tables[FoldedName(write.table), default: [:]][write.writer, default: TableWrites()]
        .note(write)
    }
  }

  /// Nil for a table that is not written.
  subscript(_ table: FoldedName) -> TableWrites? {
    mutating get {
      looks += 1
      return tables[table].map { $0.values.reduce(into: TableWrites()) { $0.note($1) } }
    }
  }

  /// What the statement writes to a table, and each trigger, without the foreign keys' actions.
  mutating func byStatementAndTriggers(to table: FoldedName) -> [TableWrites] {
    looks += 1
    return (tables[table] ?? [:]).filter { $0.key != .action }.map(\.value)
  }

  /// By the statement itself, and not only by a trigger or a foreign key's action. A DROP TABLE writes to the table it drops.
  mutating func isWrittenByTheStatement(_ table: FoldedName) -> Bool {
    looks += 1
    return tables[table]?[.statement] != nil
  }

  var tablesOfRowidsSet: [FoldedName] {
    tables.filter { $0.value.values.contains(where: \.setsRowid) }.map(\.key)
  }

  /// By a REPLACE of any of the tables written.
  mutating func noteRowsReplaced() { for table in tables.keys { noteRowsReplaced(in: table) } }
  /// A foreign key's action replaces none: SQLite runs each as OR ABORT, whatever the table's own ON CONFLICT.
  mutating func noteRowsReplaced(in table: FoldedName) {
    change(table) { writer, writes in if writer != .action { writes.noteRowsReplaced() } }
  }
  mutating func noteWhatRowidIs(in table: FoldedName, with found: TableColumns) {
    change(table) { _, writes in writes.noteWhatRowidIs(in: found) }
  }

  private mutating func change(_ table: FoldedName, _ how: (Writer, inout TableWrites) -> Void) {
    for writer in (tables[table] ?? [:]).keys {
      how(writer, &tables[table, default: [:]][writer, default: TableWrites()])
    }
  }
}

/// A foreign key as the schema has it.
private struct DeclaredKey {
  /// One end of the key: the table that refers, or the one referred to.
  struct End {
    let table: FoldedName
    let columns: [FoldedName]
    let found: TableColumns

    /// One of its columns is computed from others of its row, for which SQLite asks no leave.
    var isGenerated: Bool { !found.generated.isDisjoint(with: columns) }

    func isSet(by writes: TableWrites) -> Bool {
      isGenerated && !writes.columns.isEmpty || !writes.columns.isDisjoint(with: columns)
    }
  }

  let declared: SQLiteForeignKey
  let child: End
  let parent: End
  let onUpdate: String
  let onDelete: String

  /// What the key does to the rows that refer, where a row referred to goes or changes: its ON DELETE, its ON UPDATE,
  /// both or neither.
  private func actions(on writes: TableWrites?, counting looks: inout Int) -> Set<Action> {
    looks += 1
    guard let writes else { return [] }
    var actions: Set<Action> = []
    if writes.deletes { actions.insert(Action(name: onDelete, isOnUpdate: false)) }
    if parent.isSet(by: writes) { actions.insert(Action(name: onUpdate, isOnUpdate: true)) }
    return actions
  }

  private struct Action: Hashable {
    let name: String
    let isOnUpdate: Bool
  }

  /// What a key's actions write to the rows that refer.
  private struct Effect {
    let key: Int
    var writes = TableWrites()
    /// Of the columns it sets, those that it may give a value: it empties the others.
    var given: Set<FoldedName> = []
  }

  private func effect(of actions: Set<Action>, at key: Int) -> Effect {
    var effect = Effect(key: key)
    for action in actions {
      switch action.name {
      case "CASCADE" where !action.isOnUpdate: effect.writes.deletes = true
      case "CASCADE":
        effect.writes.columns.formUnion(child.columns)
        effect.given.formUnion(child.columns)
      case "SET DEFAULT":
        effect.writes.columns.formUnion(child.columns)
        effect.given.formUnion(child.columns.filter { !child.found.withNullDefault.contains($0) })
      case "SET NULL": effect.writes.columns.formUnion(child.columns)
      default: break
      }
    }
    return effect
  }

  /// What the statement, its triggers and the keys' actions do to the rows that keys refer to, and from.
  private struct Changes {
    let keys: [DeclaredKey]
    var written: Writes
    let actions: [Set<Action>]
    /// Of the keys with an action, by the table that it writes to.
    private var effects: [FoldedName: [Effect]] = [:]
    /// Both ends of each key, by the table that each is at.
    private var ends: [FoldedName: [End]] = [:]
    /// The answers of `isChangedByOneAlone`, so that each key is asked for once, however many follow from it.
    private var byOneAlone: [Int: Bool] = [:]

    init(of keys: [DeclaredKey], by written: Writes) {
      self.keys = keys
      var written = written
      actions = keys.map { key in
        let ofItsParent = written[key.parent.table]
        return key.actions(on: ofItsParent, counting: &written.looks)
      }
      self.written = written
      for (n, key) in keys.enumerated() where !actions[n].isEmpty {
        effects[key.child.table, default: []].append(key.effect(of: actions[n], at: n))
      }
      for key in keys {
        for end in [key.child, key.parent] { ends[end.table, default: []].append(end) }
      }
    }

    /// Counted as so many looks, as each is held against what is written.
    mutating func ends(at table: FoldedName) -> [End] {
      let found = ends[table] ?? []
      written.looks += found.count
      return found
    }

    func effects(on table: FoldedName, butOf key: Int) -> [Effect] {
      (effects[table] ?? []).filter { $0.key != key }
    }

    /// What starts an action of the key: the writes of the statement and of each trigger, and the effects of the keys.
    private mutating func causes(of this: Int) -> (named: [TableWrites], effects: [Effect]) {
      let key = keys[this]
      let named = written.byStatementAndTriggers(to: key.parent.table)
      return (
        named.filter { !key.actions(on: $0, counting: &written.looks).isEmpty },
        (effects[key.parent.table] ?? []).filter {
          !key.actions(on: $0.writes, counting: &written.looks).isEmpty
        }
      )
    }

    /// Whether the rows that the key refers to only go, or have a column that it refers to emptied.
    mutating func onlyGoes(whatIsReferredToBy this: Int) -> Bool {
      let parent = keys[this].parent
      let (named, effects) = causes(of: this)
      return !named.contains(where: parent.isSet)
        // a column computed from one that is emptied may hold a value
        && !effects.contains {
          parent.isGenerated && parent.isSet(by: $0.writes)
            || !$0.given.isDisjoint(with: parent.columns)
        }
    }

    /// Whether what the key refers to is changed by one alone, which never starts again before it has ended: the statement,
    /// a trigger, as SQLite starts none inside itself, or the action of a key of which the same holds.
    mutating func isChangedByOneAlone(whatIsReferredToBy this: Int) -> Bool {
      if let known = byOneAlone[this] { return known }
      // the answer for a key met again on the way from itself, whose action then starts inside itself
      byOneAlone[this] = false
      let (named, effects) = causes(of: this)
      guard named.count + effects.count == 1 else { return false }
      let isAlone =
        effects.isEmpty || isChangedByOneAlone(whatIsReferredToBy: effects[0].key)
      byOneAlone[this] = isAlone
      return isAlone
    }
  }

  /// Whether the schema shows that its actions leave no row that refers to what is there no more. Where it does not, the
  /// key is named. The four conditions are what is known of SQLite, and one can be wrong or a fifth be missing. The other
  /// places where `breakable` can leave out the key that refused are named there.
  ///
  /// SQLite runs an action right after each change of a row referred to: it looks up the rows that refer to what was there,
  /// then writes one after the other. So it is enough that what it writes breaks nothing, that it writes every row it looked
  /// up, that nothing puts back what it took away, and that what it writes a reference to is there still.
  private static func isMended(
    _ this: Int, among changes: inout Changes, in schema: SchemaObjects
  ) -> Bool {
    let key = changes.keys[this]
    let child = key.child
    let writes = changes.written.byStatementAndTriggers(to: child.table)
    // What an action writes refers to nothing, as it holds a NULL, or to the row that was changed. RESTRICT and NO ACTION
    // write nothing.
    let writesWhatHolds = changes.actions[this].allSatisfy { action in
      switch action.name {
      case "SET NULL": true
      case "SET DEFAULT": !child.found.withNullDefault.isDisjoint(with: child.columns)
      case "CASCADE":
        // a column of another type may keep another value than its parent has
        !action.isOnUpdate
          || child.columns.map { child.found.types[$0] }
            == key.parent.columns.map { key.parent.found.types[$0] }
      default: false
      }
    }
    // It passes over a row that it looked up in two cases alone: a trigger of the row's table says RAISE(IGNORE), or the
    // row is no longer at its rowid or PRIMARY KEY. A row that the action itself moves is written by then.
    let primaryKey = Set(child.found.primaryKey.map { FoldedName($0) })
    let writesEachRow =
      !schema.ignoring.contains(child.table)
      && !writes.contains { $0.setsRowid || !$0.columns.isDisjoint(with: primaryKey) }
      && !changes.effects(on: child.table, butOf: this).contains {
        !$0.given.isDisjoint(with: primaryKey)
      }
    // An UPDATE writes its row whole, so it can put back what the action took away. SQLite reads the row again after the
    // BEFORE triggers, and between that and the write only the deletion of a row that it replaces starts anything.
    let isNotPutBack = !writes.contains { $0.replaces && !$0.columns.isEmpty }
    // Where what is referred to only goes, each value that goes has its own action look up every row that refers to it, and
    // no action writes a reference that a later one could break, whatever comes inside what. Else an action writes the new
    // value, which must not change again before the last row has it: so the one that changed it has to wait for the action,
    // and no other may change it.
    let isNotOvertaken =
      changes.onlyGoes(whatIsReferredToBy: this)
      || changes.isChangedByOneAlone(whatIsReferredToBy: this)
    return writesWhatHolds && writesEachRow && isNotPutBack && isNotOvertaken
  }

  /// Whether a row can be made to refer to another by what is written to the table that refers, but by the key's own
  /// actions.
  private static func isGivenAValue(_ this: Int, among changes: inout Changes) -> Bool {
    let child = changes.keys[this].child
    return changes.written.byStatementAndTriggers(to: child.table).contains {
      $0.inserts || child.isSet(by: $0)
    }
      || changes.effects(on: child.table, butOf: this).contains {
        !$0.given.isDisjoint(with: child.columns)
          // a column computed from one that is emptied may hold a value
          || child.isGenerated && !$0.writes.columns.isSubset(of: child.columns)
      }
  }

  /// Whether SQLite looks up again what rows refer to by a key of their table to itself, though no column of the key is
  /// set: it does on each UPDATE of the table that sets a column of any key from it or to it, and refuses a row whose
  /// reference was broken before. Of a key to another table it looks up a row again only where the key's own column is set.
  ///
  /// The key's own actions do not count: they write a row only as it refers to one that was there.
  private static func isLookedUpAgain(_ this: Int, among changes: inout Changes) -> Bool {
    let table = changes.keys[this].child.table
    guard table == changes.keys[this].parent.table else { return false }
    let ends = changes.ends(at: table)
    return changes.written.byStatementAndTriggers(to: table).contains { writes in
      ends.contains { $0.isSet(by: writes) }
    }
      // an action that updates sets the columns of its own key
      || changes.effects(on: table, butOf: this).contains { !$0.writes.columns.isEmpty }
  }

  /// Those of `keys` that a statement can break by what it writes to each table, by the schema alone. A key is named where
  /// it cannot be shown to hold: the reader of an error looks for the broken row by the keys it names.
  ///
  /// A key found missing from an error is a case for ForeignKeyTests, and the fault is in one of four places: the writes
  /// that `authorize` tells and who makes them, `isGivenAValue`, `isLookedUpAgain`, or a condition of `isMended`.
  static func breakable(
    among keys: [DeclaredKey], by written: inout Writes, in schema: SchemaObjects
  ) -> [DeclaredKey] {
    var changes = Changes(of: keys, by: written)
    defer { written.looks = changes.written.looks }
    return keys.indices.filter { this in
      isGivenAValue(this, among: &changes) || isLookedUpAgain(this, among: &changes)
        || !changes.actions[this].isEmpty && !isMended(this, among: &changes, in: schema)
    }.map { keys[$0] }
  }
}

/// What the schema holds beside its foreign keys that tells which of them a statement can break.
private struct SchemaObjects {
  /// The rowid in sqlite_schema of each table with a page of its own, which a view and a virtual table have not.
  var tables: [FoldedName: Int64] = [:]
  /// The tables with a trigger that holds the word IGNORE, as in RAISE(IGNORE).
  var ignoring: Set<FoldedName> = []
  var strict: Set<FoldedName> = []
}

/// What a foreign key's end needs to know of its table's columns.
private struct TableColumns {
  /// The names' bytes, in the key's order.
  var primaryKey: [Data] = []
  /// The INTEGER PRIMARY KEY.
  var rowid: FoldedName?
  /// A column is named ROWID, in capitals.
  var declaresROWID = false
  var generated: Set<FoldedName> = []
  /// With no DEFAULT, or with DEFAULT NULL.
  var withNullDefault: Set<FoldedName> = []
  var types: [FoldedName: ColumnType] = [:]
}

private struct ColumnType: Equatable {
  /// As declared.
  let name: FoldedName
  /// ANY keeps each value as it is given in a STRICT table, and makes a number of a text that reads as one in any other.
  let isStrictANY: Bool
}

/// A caller's statement as SQLite parsed it.
private struct Parsed {
  let statement: Statement
  let makesSchema: Bool
  let altersTable: Bool
  let analyzes: Bool
  /// It is a PRAGMA, of which SQLite makes the answer of some, as of foreign_key_check, as it prepares them, or an EXPLAIN,
  /// whose every answer it makes so.
  let isAnsweredAsPrepared: Bool
  let firstWrite: AuthorizedWrite?
  /// The bytes of the text up to the end of its statement, its `;` included.
  let length: Int
  /// It writes, and may return a column more once a table has one more: only a `*` that stands for the columns does that.
  let mayReturnAColumnMore: Bool

  /// It is an INSERT, an UPDATE or a DELETE: each asks leave for its own write first, and what changes the schema for one of
  /// the schema's own table. An ANALYZE of a table or an index asks first to delete from sqlite_stat1, where that is there: the
  /// caller's own DELETE from it asks for the same, and no leave to analyze. SQLite's counts do not tell them apart: it counts
  /// the rows that a DROP TABLE deletes where a foreign key refers to the table, and those that a full-text index writes into
  /// its own tables meanwhile, as when it is made.
  var writesRows: Bool {
    guard let firstWrite, !analyzes else { return false }
    return !Self.tablesOfTheSchema.contains(firstWrite.table)
  }
  fileprivate static let tablesOfTheSchema = [
    Array("sqlite_master".utf8), Array("sqlite_temp_master".utf8),
  ]

  /// SQLite gives an ALTER TABLE that checks the rows already there (ADD COLUMN … NOT NULL) a column, the check's own,
  /// and never a row.
  var returnsRows: Bool { !altersTable && statement.columnCount > 0 }
}

private struct ParseReport {
  var refusal: ParseRefusal?
  var makesSchema = false
  /// The bytes of the name of the table that an ALTER TABLE changes. Its first write is of sqlite_schema too, and a statement that
  /// reads the table may have another meaning after it, or none.
  var alteredTable: [UInt8]?
  var analyzes = false
  /// The statement's own.
  var firstWrite: AuthorizedWrite?
  /// The bytes of the name of the table that a DROP TABLE drops, a virtual one too, or of the view that a DROP VIEW drops. Its first
  /// write is of sqlite_schema.
  var droppedTableOrView: [UInt8]?
  /// With those of its triggers and of the foreign keys' actions, where the parse was to keep them.
  var writes: Set<AuthorizedWrite> = []
  /// The tables, and the views, that it reads anything of, by itself or through a view: where the parse was to keep them.
  var tablesRead: Set<FoldedName> = []
  /// It is a PRAGMA, for which SQLite names no table that it reads.
  var isPragma = false

  /// Of the tables that it changes, one that is told of: the one that the statement itself names, where `isMeant` is true of it,
  /// and else the first of the others by the bytes of its name, so that each run tells of the same one.
  func tableToName(where isMeant: ([UInt8]) -> Bool) -> [UInt8]? {
    // the first write of an ALTER TABLE, of a DROP TABLE and of a DROP VIEW is one of the schema's own table
    if let named = alteredTable ?? droppedTableOrView ?? firstWrite?.table, isMeant(named) {
      return named
    }
    return writes.map(\.table).filter(isMeant).min { $0.lexicographicallyPrecedes($1) }
  }

  mutating func note(_ verdict: Verdict) {
    switch verdict {
    case .allow, .deny(nil): break
    case .allowMakingSchema: makesSchema = true
    case .deny(let denied?): refusal = denied.noted(after: refusal)
    }
  }
}

final class Authorizer {
  /// `.body` between parses, for those SQLite starts inside a caller's step (a statement prepared again after a
  /// schema change, the PRAGMA behind `pragma_table_info`); `steppingOwn` sets `.own` inside the package's own.
  fileprivate var mode = ParseMode.body
  fileprivate var report = ParseReport()
  /// Only for the parse of a statement that a foreign key refused, and of those of a `forEachRow`: a statement's first parse
  /// asks for each of its writes and of the columns that it reads, and needs the first write alone.
  fileprivate var keepsWritesAndReads = false
  /// SQLite names the table of the schema by its former name for a write, and for a read that uses none of its columns by the
  /// name that the statement has.
  fileprivate static let namesAsWritten = [
    FoldedName("sqlite_schema".utf8): FoldedName("sqlite_master".utf8),
    FoldedName("sqlite_temp_schema".utf8): FoldedName("sqlite_temp_master".utf8),
  ]

  private static let temporarySchemaActions: Set<Int32> = [
    SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_TRIGGER,
    SQLITE_CREATE_TEMP_VIEW, SQLITE_DROP_TEMP_INDEX, SQLITE_DROP_TEMP_TABLE,
    SQLITE_DROP_TEMP_TRIGGER, SQLITE_DROP_TEMP_VIEW,
  ]

  private static let userVersion = FoldedName("user_version".utf8)
  private static let checkpoint = FoldedName("wal_checkpoint".utf8)
  private static let pragmasWithArgument: Set<FoldedName> = Set(
    [
      "user_version", "table_info", "table_xinfo", "table_list", "index_list",
      "index_info", "index_xinfo", "foreign_key_list", "foreign_key_check", "integrity_check",
      "quick_check", "optimize", "incremental_vacuum",
    ].map { FoldedName($0.utf8) })

  static func verdict(
    action: Int32, pragmaName: String?, pragmaArgument: String?, schema: String?, mode: ParseMode
  ) -> Verdict {
    if mode == .tail { return .deny(nil) }
    if action == SQLITE_CREATE_INDEX || action == SQLITE_CREATE_TABLE
      || action == SQLITE_CREATE_TRIGGER || action == SQLITE_CREATE_VIEW
      || action == SQLITE_CREATE_VTABLE
    {
      return .allowMakingSchema
    }
    let control = action == SQLITE_TRANSACTION || action == SQLITE_SAVEPOINT
    let setting =
      action == SQLITE_ATTACH || action == SQLITE_DETACH || temporarySchemaActions.contains(action)
    guard control || setting || action == SQLITE_PRAGMA, mode != .own else { return .allow }
    if control { return .deny(.transactionControl) }
    if !setting {
      guard let pragmaName else { return .allow }
      let pragma = FoldedName(pragmaName.utf8)
      // with no argument it copies the log, which no transaction can
      guard pragmaArgument != nil || pragma == checkpoint else { return .allow }
      // the temporary schema's version would stay on this connection alone
      if pragma == userVersion, schema == "temp" { return .deny(.connectionSetting) }
      if pragmasWithArgument.contains(pragma) { return .allow }
    }
    return .deny(.connectionSetting)
  }
}

/// Not a String: a name that another program gave may not be UTF-8.
private func bytes(of name: UnsafePointer<CChar>) -> [UInt8] {
  unsafe UnsafeBufferPointer(start: name, count: strlen(name)).map { UInt8(bitPattern: $0) }
}

private let authorize:
  @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
  ) -> Int32 = { box, action, name, argument, schema, trigger in
    guard let box = unsafe box else { return SQLITE_DENY }
    // the connection holds its authorizer, and SQLite calls this only inside the connection's own calls
    let authorizer = unsafe Unmanaged<Authorizer>.fromOpaque(box).takeUnretainedValue()
    // only a PRAGMA's strings are converted: every column read calls this
    let isPragma = action == SQLITE_PRAGMA
    let verdict = Authorizer.verdict(
      action: action,
      pragmaName: unsafe isPragma ? name.map { unsafe String(cString: $0) } : nil,
      pragmaArgument: unsafe isPragma ? argument.map { unsafe String(cString: $0) } : nil,
      schema: unsafe isPragma ? schema.map { unsafe String(cString: $0) } : nil,
      mode: authorizer.mode)
    authorizer.report.note(verdict)
    if isPragma { authorizer.report.isPragma = true }
    if action == SQLITE_ALTER_TABLE {
      authorizer.report.alteredTable = unsafe argument.map { unsafe bytes(of: $0) } ?? []
    }
    if action == SQLITE_ANALYZE { authorizer.report.analyzes = true }
    if action == SQLITE_DROP_TABLE || action == SQLITE_DROP_VTABLE || action == SQLITE_DROP_VIEW {
      authorizer.report.droppedTableOrView = unsafe name.map { unsafe bytes(of: $0) }
    }
    let writes = action == SQLITE_INSERT || action == SQLITE_UPDATE || action == SQLITE_DELETE
    if writes, authorizer.keepsWritesAndReads || authorizer.report.firstWrite == nil {
      let table = unsafe name.map { unsafe bytes(of: $0) } ?? []
      let first = authorizer.report.firstWrite
      // the statement's own go unnamed as a foreign key's action does: those of the first's kind, an upsert's UPDATE, and the
      // DELETE of its rows that a DROP TABLE makes
      let isLikeTheStatements =
        first.map {
          $0.table == table
            && ($0.action == action || $0.action == SQLITE_INSERT && action == SQLITE_UPDATE)
        } ?? true
        || action == SQLITE_DELETE && table == authorizer.report.droppedTableOrView
      let write = unsafe AuthorizedWrite(
        action: action, table: table,
        column: action == SQLITE_UPDATE ? argument.map { unsafe bytes(of: $0) } : nil,
        writer: trigger.map { unsafe .trigger(bytes(of: $0)) }
          ?? (isLikeTheStatements ? .statement : .action))
      if first == nil { authorizer.report.firstWrite = write }
      if authorizer.keepsWritesAndReads { authorizer.report.writes.insert(write) }
    }
    if action == SQLITE_READ, authorizer.keepsWritesAndReads, let name = unsafe name {
      let table = FoldedName(unsafe bytes(of: name))
      authorizer.report.tablesRead.insert(Authorizer.namesAsWritten[table] ?? table)
    }
    if case .deny = verdict { return SQLITE_DENY }
    return SQLITE_OK
  }

/// The wait for another connection's lock, each pause timed by a clock. SQLite's own busy timeout adds up the pauses it
/// asked for, and where the system stretches a process's timers (a launchd job, an app in the background) each pause
/// lasts two or three times its length: a wait of 10 seconds lasted more than 20, while its error said 10. Only the
/// pauses count, as in SQLite's own: not the work between two locks one call waits for, nor a time the device slept.
final class BusyWait {
  let timeout: Duration
  private var paused = Duration.zero
  /// Of the call that the connection does now, and nil once it was told of that call's first pause.
  private var listener: LockWaitListener?

  init(timeout: Duration) { self.timeout = timeout }

  /// SQLite's own pauses, in milliseconds, the last one again until the end: short at first, as most locks end soon.
  static let pauseMilliseconds: [Int64] = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100]

  /// The pause before the try after `tries` failed ones, having paused `paused` since the first; nil once that is the
  /// timeout. SQLite gives no negative `tries`: it calls no handler after one gave up.
  static func nextPause(afterTries tries: Int32, paused: Duration, timeout: Duration) -> Duration? {
    let left = timeout - paused
    guard left > .zero else { return nil }
    let step = pauseMilliseconds[min(Int(tries), pauseMilliseconds.count - 1)]
    return min(.milliseconds(step), left)
  }

  /// Pauses through `pausing` before the next try and says whether there is one. What counts is how long `pausing` took
  /// on the suspending clock, which stops while the device sleeps, as the connection that holds the lock does. SQLite
  /// counts the tries from 0 at each call that waits, where the time paused starts from nothing again; a call that
  /// waits for a second lock goes on counting.
  func pausesBeforeNextTry(afterTries tries: Int32, pausing: (Duration) -> Void) -> Bool {
    if tries == 0 { paused = .zero }
    guard let pause = Self.nextPause(afterTries: tries, paused: paused, timeout: timeout) else {
      return false
    }
    let clock = SuspendingClock()
    let began = clock.now
    pausing(pause)
    paused += clock.now - began
    return true
  }

  func tellsTheNextPause(to listener: LockWaitListener?) { self.listener = listener }

  func tellOfAPause() {
    guard let listener else { return }
    self.listener = nil
    listener.itWaits()
  }
}

private let waitForTheLock: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32 = {
  box, tries in
  guard let box = unsafe box else { return 0 }
  // the connection holds its BusyWait, and SQLite calls this only inside the connection's own calls
  let wait = unsafe Unmanaged<BusyWait>.fromOpaque(box).takeUnretainedValue()
  return wait.pausesBeforeNextTry(afterTries: tries) {
    wait.tellOfAPause()
    pause($0)
  } ? 1 : 0
}

/// SQLite calls it as a run of a statement ends, or is set back before its end, on the thread that has the connection: also for
/// each statement that a full-text index runs inside another. It must not run one itself.
private func noteSteps(
  _ event: UInt32, _ context: UnsafeMutableRawPointer?, _ statement: UnsafeMutableRawPointer?,
  _ nanoseconds: UnsafeMutableRawPointer?
) -> Int32 {
  guard let context = unsafe context, let statement = unsafe statement else { return 0 }
  unsafe Unmanaged<StatementNotes>.fromOpaque(context).takeUnretainedValue()
    .count(Statement(OpaquePointer(statement)))
  return 0
}

func pause(_ pause: Duration) {
  let parts = pause.components
  // rounded up: a part of a millisecond left would pause none and try again at once
  let milliseconds =
    parts.seconds * 1000 + (parts.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
  _ = sqlite3_sleep(Int32(clamping: milliseconds))
}

/// The one call SQLite takes from another thread than the connection's. `@safe`: a `Job` holds one only while its body runs,
/// the connection open, and calls it under its lock.
@safe struct Interrupter: Sendable {
  private nonisolated(unsafe) let handle: OpaquePointer
  fileprivate init(_ handle: OpaquePointer) { unsafe self.handle = unsafe handle }
  func interrupt() { unsafe sqlite3_interrupt(handle) }
}

struct ReadLimit: Sendable {
  let duration: Duration
  private let end: ContinuousClock.Instant

  init(_ duration: Duration) {
    self.duration = duration
    // a century at most: Task.sleep crashes on an instant its nanoseconds cannot hold
    end = .now + min(max(duration, .zero), .seconds(100 * 365 * 86_400))
  }

  var hasPassed: Bool { ContinuousClock.now >= end }
  var neverStartedError: SQLiteError { .timedOut(sql: nil, limit: duration) }

  func waitUntilPassed() async throws { try await Task.sleep(until: end, clock: .continuous) }
}

/// Used by one thread at a time, the opener's until its lane's thread takes it, but for its `interrupter`.
/// `@safe`: `handle` is open from `init` to `close()`, the last call; a kept statement is dropped from its dictionary
/// where it is finalized; a text SQLite lends (an error's, a column's) is copied before the next call.
@safe final class Connection {
  private let handle: OpaquePointer
  private let authorizer = Authorizer()
  private let busyWait: BusyWait
  /// Of a test alone: nil in every program, which pays for it with the look whether it is.
  private var statementNotes: StatementNotes?

  static let keptLimit = 128
  private var kept: [ExactText: (parsed: Parsed, lastUse: UInt64)] = [:]
  private var useCount: UInt64 = 0
  /// Apart from `kept`: prepared with transaction control allowed, which a body's `COMMIT` must never find.
  private var ownKept: [ExactText: Statement] = [:]
  var keptCount: Int { kept.count }
  var ownKeptCount: Int { ownKept.count }
  var busyTimeout: Duration { busyWait.timeout }
  func keeps(_ sql: String) -> Bool { kept[ExactText(sql)] != nil }
  func takeSteps(ofKept sql: String) -> Int? { kept[ExactText(sql)]?.parsed.statement.takeSteps() }

  private var limit: ReadLimit?
  private var timedOutError: SQLiteError?

  private static func refusedToOpen(
    _ path: String, log: String?, code: Int32 = SQLITE_MISUSE, saying words: Words,
    busyTimeout: Duration, lostLog: SQLiteLostLog? = nil, filesChangedDuringTheOpen: Bool = false
  ) -> SQLiteError {
    .cannotOpen(
      path: path, log: log,
      SQLiteFailure(
        code: code, extendedCode: code, message: words.text, sql: "", step: .openCheck,
        busyTimeout: busyTimeout, log: log, lostLog: lostLog,
        filesChangedDuringTheOpen: filesChangedDuringTheOpen, stepsOfTheMessage: words.steps))
  }

  private static let whatLimitsThreads: String = {
    #if os(Linux)
      " (ulimit -u and ulimit -v, which a systemd service has as LimitNPROC and LimitAS, and its TasksMax)"
    #else
      ""
    #endif
  }()

  static func refusedForWantOfAThread(
    _ path: String, reason: Int32, threads: Int, busyTimeout: Duration
  ) -> SQLiteError {
    refusedToOpen(
      path, log: log(ofDatabaseAt: path), code: SQLITE_CANTOPEN,
      saying:
        "the system did not start one of the \(threads) threads that an open database has: \(unsafe String(cString: strerror(reason))) (errno \(reason)): close the databases that are no longer used, end threads of this program, or raise what limits its threads or its address space\(whatLimitsThreads)",
      busyTimeout: busyTimeout)
  }

  convenience init(writing path: String, file: SQLiteFile, busyTimeout: Duration)
    throws(SQLiteError)
  {
    try Self.refuseNonFilePath(path, file: file, busyTimeout: busyTimeout)
    // before SQLite opens it: its open of a pipe that this process may only read waits until another program writes to it, of
    // another pipe it fails as at a broken disk, and a device opens as an empty file. By the path that SQLite makes of the
    // caller's first, as by the caller's the system may find nothing where SQLite opens something: SQLite drops a `/` at the end,
    // and takes a `..` off by the text, behind a missing folder or a file too. Then by the caller's own, where SQLite makes no
    // path of it, as of `/`, or one at which nothing is: `/dev/stdin` and `/dev/fd/<n>` are links on Linux whose text names no
    // file where a pipe is open there. As .mustBeNew the file is made by a call that refuses whatever is there
    var found = stat()
    let isFoundBySQLitesPath =
      FileLayer.resolved(path).map { unsafe stat($0, &found) == 0 } ?? false
    if file != .mustBeNew, unsafe isFoundBySQLitesPath || stat(path, &found) == 0 {
      try Self.refuseWhatIsNoFile(found, at: path, busyTimeout: busyTimeout)
    }
    try Self.refuseLogWithoutDatabase(at: path)
    try Self.refuseNameTooLongForANewFile(path, file: file, busyTimeout: busyTimeout)
    try Self.refuseWhatHindersAFileToBeMade(at: path, file: file, busyTimeout: busyTimeout)
    // never removed where the open then fails: another process may have opened it and written by then
    if file == .mustBeNew { try Self.makeFile(at: path, busyTimeout: busyTimeout) }
    try self.init(path: path, writer: true, file: file, busyTimeout: busyTimeout)
  }

  convenience init(reading path: String, busyTimeout: Duration) throws(SQLiteError) {
    try Self.refuseNonFilePath(path, file: .mustExist, busyTimeout: busyTimeout)
    try self.init(path: path, writer: false, file: .mustExist, busyTimeout: busyTimeout)
  }

  private static func refuseNonFilePath(_ path: String, file: SQLiteFile, busyTimeout: Duration)
    throws(SQLiteError)
  {
    if let words = wordsOfNoFile(path) {
      throw Self.refusedToOpen(path, log: nil, saying: Words(words), busyTimeout: busyTimeout)
    }
    if FileLayer.isRelativeToADeletedFolder(path) {
      throw Self.refusedToOpen(
        path, log: nil,
        saying: FileLayer.wordsOfAnOpenInADeletedFolder,
        busyTimeout: busyTimeout)
    }
    // before a file is made that no open would take
    if let words = FileLayer.wordsOfAPathTooLong(path) {
      if file == .mustBeNew { try refuseWhateverIsThere(at: path) }
      throw Self.refusedAsTooLong(path, log: nil, saying: words, busyTimeout: busyTimeout)
    }
  }

  /// As .mustBeNew, before what refuses a new file for its path: with anything there that is not what stands in the way of one.
  private static func refuseWhateverIsThere(at path: String) throws(SQLiteError) {
    var found = stat()
    guard unsafe lstat(path, &found) == 0 else { return }
    try refuseLogWithoutDatabase(at: path)
    throw .fileExists(path: path)
  }

  /// Before a file is made that no open would take. Where one with bytes is, the open goes on: it may have room for its log. So it
  /// does where a database must exist, which makes none: `SQLiteError.emptyFile` and `SQLiteError.noFile` say then that a program
  /// may have its rows still, which the length of the name does not.
  private static func refuseNameTooLongForANewFile(
    _ path: String, file: SQLiteFile, busyTimeout: Duration
  ) throws(SQLiteError) {
    guard file != .mustExist, let resolved = FileLayer.resolved(path),
      !FileLayer.holdsSomething(at: resolved),
      let words = FileLayer.wordsOfANameTooLong(path), let why = FileLayer.whyANameIsTooLong(path)
    else { return }
    if file == .mustBeNew { try refuseWhateverIsThere(at: path) }
    let log = FileLayer.text(of: FileLayer.path("-wal", beside: resolved))
    var found = stat()
    let isEmptyFileThere =
      unsafe stat(resolved, &found) == 0 && found.st_mode & S_IFMT == S_IFREG && found.st_size == 0
    guard isEmptyFileThere else {
      throw Self.refusedAsTooLong(path, log: log, saying: words, busyTimeout: busyTimeout)
    }
    throw Self.refusedToOpen(
      path, log: log,
      saying:
        "an empty file is at the path, and can be what is left of a database: if one was there, or if you do not know, a program may still have it open, and a wrong step now loses rows. Delete nothing, do not rename the file before the steps have been taken, let no program start that opens this path, end none that may still have that database open, and go by the steps of \(ReadmeSteps.anEmptyFileWithoutALog) in their order\(pathsOfTheSteps(log: log)). Once they are taken, or where no database ever was at this path, give a path whose last name is shorter, \(FileLayer.shorterNameThatIsEnough): no database can be made at this one, as \(why)",
      busyTimeout: busyTimeout)
  }

  /// Before a file is made beside which SQLite could not make a database: it would be left there, and the next open as .mustExist would
  /// say of it that it can be what is left of one. As .mustBeNew the call that makes the file says what is at the path, a link too.
  private static func refuseWhatHindersAFileToBeMade(
    at path: String, file: SQLiteFile, busyTimeout: Duration
  ) throws(SQLiteError) {
    var found = stat()
    guard file != .mustExist, let resolved = FileLayer.resolved(path),
      unsafe lstat(resolved, &found) != 0 && errno == ENOENT,
      unsafe file == .madeIfMissing || lstat(path, &found) != 0,
      let why = FileLayer.whatHindersTheFirstStatement(beside: resolved, holding: .noDatabaseYet)
    else { return }
    throw refusedForWhatIsBeside(
      path, log: FileLayer.text(of: FileLayer.path("-wal", beside: resolved)),
      saying:
        "no file is at the path, and none was made, as SQLite could then not open or make a file beside it. Put no file at the path",
      why: why, cause: nil, busyTimeout: busyTimeout)
  }

  private static func refusedAsTooLong(
    _ path: String, log: String?, saying words: String, busyTimeout: Duration
  ) -> SQLiteError {
    refusedToOpen(
      path, log: log,
      saying:
        "\(words). Where a database is there already, move or rename it by the steps of \(ReadmeSteps.beforeYouOpenADatabaseThatWasMoved)",
      busyTimeout: busyTimeout)
  }

  /// Nil for a path that SQLite takes for that of a file.
  private static func wordsOfNoFile(_ path: String) -> String? {
    // `:memory:` and the empty path would give each connection a database of its own
    if path.isEmpty || path == ":memory:" {
      return "the path names no file: give the path of a file on disk"
    }
    // C would end the path at a NUL, and open the file named by what stands before it
    return path.utf8.contains(0)
      ? "the path holds a NUL character: give the path of a file on disk" : nil
  }

  /// SQLite deletes the log (`-wal`) beside a missing or an empty file at its first statement, though it may hold the last
  /// writes of a database whose file was lost. No first start that was cut short leaves the two so: SQLite makes the log
  /// after page 1 is in the file and synced. The fsync of Apple's systems may not keep that order through a power loss: what
  /// that leaves is refused too, and kept.
  ///
  /// Before the open, which makes a missing file, and again where an open then finds none.
  private static func refuseLogWithoutDatabase(at path: String) throws(SQLiteError) {
    // where SQLite finds no file name in the path, its open says so
    guard let resolved = FileLayer.resolved(path) else { return }
    let log = FileLayer.path("-wal", beside: resolved)
    // another program may act between two of these. One that closes the database, which deletes the log, and then deletes the
    // file still has its file at the first look. One that makes the database has page 1 in the file before its log has a
    // byte, and one that puts the file back has it there: the last look finds either. Where the log alone is deleted after
    // its look, the error names a log that is gone, and nothing is lost by it
    guard !FileLayer.holdsSomething(at: resolved), unsafe Self.isFileWithBytes(log),
      !FileLayer.holdsSomething(at: resolved)
    else { return }
    throw .logWithoutDatabase(path: path, log: FileLayer.text(of: log))
  }

  /// The error of an open that must find a file, and found none. The file can have been deleted since the first look for a log
  /// without one.
  private static func refusedAsNoFile(_ path: String) -> SQLiteError {
    do throws(SQLiteError) { try refuseLogWithoutDatabase(at: path) } catch { return error }
    return .noFile(path: path, log: log(ofDatabaseAt: path))
  }

  /// The file that a connection has open.
  struct ItsFile: Sendable {
    /// As SQLite opened it, every link in the caller's path followed: its bytes and the 0 that ends them.
    let path: [CChar]
    /// False where it was moved or deleted since, or another file put in its place.
    let isStillThere: Bool
  }

  /// The file at its path right after SQLite had opened it: SQLite does not tell on which volume the file is that it has open.
  /// Nil where SQLite said before that look or after it that its file is not at the path: what is there then is another's, or
  /// nothing, and the number alone counts.
  private var itsFileOnceOpened: FileIdentity?

  private func noteItsFile() {
    guard !hasItsFileMoved else { return }
    let found = FileIdentity(at: pathOfItsFile)
    itsFileOnceOpened = hasItsFileMoved ? nil : found
  }

  /// By the number alone.
  private var hasItsFileMoved: Bool {
    var hasMoved: Int32 = 0
    let code = unsafe sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &hasMoved)
    guard code == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite did not say whether the file it has open is still at its path (code \(code)); look at what the SQLite carried answers to SQLITE_FCNTL_HAS_MOVED"
      )
    }
    return hasMoved != 0
  }

  /// SQLite asks the system by the path, and compares the inode alone. Two volumes can give one number to two files, as two disks
  /// that were made alike do, so the volume is asked for here, as it is for the log and the `-shm` file. Linux gives a volume its
  /// number as it is mounted, and keeps it for as long as a file there is open, also where the folder is mounted a second time.
  var itsFile: ItsFile {
    let hasMoved = hasItsFileMoved
    let path = pathOfItsFile
    let isOnItsVolume = itsFileOnceOpened == nil || itsFileOnceOpened == FileIdentity(at: path)
    return ItsFile(path: path, isStillThere: !hasMoved && isOnItsVolume)
  }

  /// Its bytes and the 0 that ends them, as in the two after it.
  private var pathOfItsFile: [CChar] {
    let path: UnsafePointer<CChar> = unsafe sqlite3_db_filename(handle, "main")
    return unsafe Array(UnsafeBufferPointer(start: path, count: strlen(path))) + [0]
  }

  /// SQLite opens the log (`-wal`) by its path, and does so at a connection's first read: one that had read nothing when the
  /// files were lost would open another log then, or none, and could give no row. So the open has each connection read once.
  func openLog() throws(SQLiteError) {
    _ = try pragma("PRAGMA schema_version", during: .open)
    noteWhatIsBesideIt()
  }

  /// Whether the log that this connection has open is not the one, or not all of it, that the `-shm` file tells of. SQLite looks at the
  /// log itself only for a page that is in it, and only at that page, so an open beside a log that was deleted under a running program
  /// goes well where its first read asks for none of those: the reads after it give older rows or fail, and a write goes behind pages that are
  /// not there, where no later open finds it.
  ///
  /// Asked of the memory and the file that SQLite has open, for less than a read costs. No lock: none that a program can have while others
  /// read holds back the one that empties the log. Told apart by a second look at the header instead:
  /// - A program that empties the log, or begins it anew, says so in the header before it touches the file, with other salts. So a file
  ///   that is short, or of other salts, while the header is still of the same salts and tells of pages, was never whole.
  /// - A program that is writing the header leaves its two copies different, as does one that died of it. SQLite waits for the one and
  ///   makes the header anew from the log for the other, in the read that is asked of it before the next look.
  ///
  /// It cannot tell where the header tells of no page, as after `emptyWriteAheadLog()`: every row is in the file at that time, and what
  /// the programs write later goes into two logs.
  private func lacksPagesOfItsLog() throws(SQLiteError) -> Bool {
    // as often as SQLite itself looks before it gives up (`WAL_RETRY_PROTOCOL_LIMIT`)
    for _ in 0..<100 {
      let first = try indexOfItsLog()
      guard first.is_whole != 0 else {
        _ = try pragma("PRAGMA schema_version", during: .open)
        continue
      }
      if first.frames == 0 { return false }
      if try holdsTheLog(of: first) { return false }
      let second = try indexOfItsLog()
      if second.is_whole != 0, Self.salts(of: second) == Self.salts(of: first),
        second.frames >= first.frames
      {
        return true
      }
    }
    throw refusalOfTheFile(SQLITE_PROTOCOL, during: .open)
  }

  private func indexOfItsLog() throws(SQLiteError) -> csqlite_log_index {
    var index = csqlite_log_index()
    let code = unsafe csqlite_read_log_index(handle, &index)
    guard code == SQLITE_OK else { throw refusalOfTheFile(code, during: .open) }
    return index
  }

  private static func salts(of index: csqlite_log_index) -> [UInt8] {
    withUnsafeBytes(of: index.salts) { unsafe Array($0) }
  }

  /// By the length of the file and its first bytes (https://sqlite.org/fileformat2.html, 4.1).
  private func holdsTheLog(of index: csqlite_log_index) throws(SQLiteError) -> Bool {
    let headerOfAFrame = 24
    guard let log = unsafe logThatIsOpen, let methods = unsafe log.pointee.pMethods else {
      return false
    }
    var size: Int64 = 0
    let answer = unsafe methods.pointee.xFileSize(log, &size)
    guard answer == SQLITE_OK else { throw refusalOfTheFile(answer, during: .open) }
    let wanted = Int64(Self.headerOfALog) + Int64(index.frames) * Int64(headerOfAFrame + Int(index.page_size))
    guard size >= wanted else { return false }
    var bytes = [UInt8](repeating: 0, count: Self.headerOfALog)
    let read = unsafe methods.pointee.xRead(log, &bytes, Int32(bytes.count), 0)
    // cut since it was measured
    if read == Self.shortRead { return false }
    guard read == SQLITE_OK else { throw refusalOfTheFile(read, during: .open) }
    return Array(bytes[16..<24]) == Self.salts(of: index)
  }

  private var pathOfItsLog: [CChar] {
    let path: UnsafePointer<CChar> = unsafe sqlite3_filename_wal(
      sqlite3_db_filename(handle, "main"))
    return unsafe Array(UnsafeBufferPointer(start: path, count: strlen(path))) + [0]
  }

  /// The `-shm` file, by which the programs that have the database open share what is in the log.
  private var pathOfItsSharedMemory: [CChar] { FileLayer.path("-shm", beside: pathOfItsFile) }

  /// The log at its path right after the statement by which this connection opened it: SQLite does not tell which file it has
  /// open as its log. Nil where none was there any more, and before. Another put there between the two is taken for its own.
  private(set) var itsLog: FileIdentity?
  private var hasNotedWhatIsBesideIt = false

  /// Once, right after the statement by which SQLite opened both, and not again where nothing was there: what is at a path later is
  /// not the file that this connection has.
  private func noteWhatIsBesideIt() {
    guard !hasNotedWhatIsBesideIt, unsafe logThatIsOpen != nil else { return }
    hasNotedWhatIsBesideIt = true
    itsLog = FileIdentity(at: pathOfItsLog)
    itsSharedMemory = FileIdentity(at: pathOfItsSharedMemory)
  }

  /// Where this connection has a log open that is gone from its path, or another is there. One that has none open lost none, as
  /// before its first read of a database, or of a file that is not in WAL.
  var hasLostItsLog: Bool {
    unsafe logThatIsOpen != nil && (itsLog == nil || itsLog != FileIdentity(at: pathOfItsLog))
  }

  /// SQLite's file of the log. In a journal mode that keeps no log it answers with the journal's, which is open in a
  /// transaction alone.
  private var logThatIsOpen: UnsafeMutablePointer<sqlite3_file>? {
    var log: UnsafeMutablePointer<sqlite3_file>?
    let code = unsafe sqlite3_file_control(handle, "main", SQLITE_FCNTL_JOURNAL_POINTER, &log)
    guard code == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite did not say which log it has open (code \(code)); look at what the SQLite carried answers to SQLITE_FCNTL_JOURNAL_POINTER"
      )
    }
    return unsafe log?.pointee.pMethods == nil ? nil : log
  }

  /// As `itsLog`. SQLite deletes the file as the last connection of all closes, and so none that this one has open.
  private(set) var itsSharedMemory: FileIdentity?

  /// What of the files beside the database's own is not one for all connections of an open, or was gone before the writer had noted
  /// which it is.
  enum LostBeside { case log, sharedMemory }

  /// Asks the system alone, and takes no lock.
  func lostFiles() throws(SQLiteError) -> [SQLiteLostFile] {
    var lost: [SQLiteLostFile] = []
    let its = itsFile
    if !its.isStillThere {
      lost.append(
        SQLiteLostFile(
          path: FileLayer.text(of: its.path),
          loss: FileIdentity(at: its.path) == nil ? .missing : .replaced))
    } else if try sizeOfItsFile(during: .lostFiles) == 0 {
      lost.append(SQLiteLostFile(path: FileLayer.text(of: its.path), loss: .emptied))
    }
    for (path, opened) in [(pathOfItsLog, itsLog), (pathOfItsSharedMemory, itsSharedMemory)] {
      let found = FileIdentity(at: path)
      if found == nil || found != opened && !(path == pathOfItsLog && holdsWhatItsLogHolds(path)) {
        lost.append(
          SQLiteLostFile(path: FileLayer.text(of: path), loss: found == nil ? .missing : .replaced))
      }
    }
    return lost
  }

  /// Of a log at `path` that has another number than the one that was noted. On macOS a FAT or exFAT volume gives a file of no bytes, which a
  /// log is at first, another number than it has with its first byte. So one that begins as the log that is open here does, with the same salts,
  /// and is as long, is that one, or a copy of it that has every page: what is written next makes the two differ.
  ///
  /// It is opened and closed here, unlike the database's own file: SQLite has no lock on a log, which the close would drop.
  private func holdsWhatItsLogHolds(_ path: [CChar]) -> Bool {
    guard let log = unsafe logThatIsOpen, let methods = unsafe log.pointee.pMethods else {
      return false
    }
    // its length before and after the look at the path, as another connection can add to it meanwhile
    func size() -> Int64? {
      var size: Int64 = 0
      return unsafe methods.pointee.xFileSize(log, &size) == SQLITE_OK ? size : nil
    }
    var (own, there) = (
      [UInt8](repeating: 0, count: Self.headerOfALog), [UInt8](repeating: 0, count: Self.headerOfALog)
    )
    guard let before = size(), before >= Self.headerOfALog,
      unsafe methods.pointee.xRead(log, &own, Int32(own.count), 0) == SQLITE_OK
    else { return false }
    let file = unsafe open(path, O_RDONLY | O_CLOEXEC)
    guard file >= 0 else { return false }
    defer { _ = Foundation.close(file) }
    var found = stat()
    guard unsafe fstat(file, &found) == 0, unsafe pread(file, &there, there.count, 0) == there.count,
      let after = size()
    else { return false }
    return own == there && (before...max(before, after)).contains(Int64(found.st_size))
  }

  /// Bytes (https://sqlite.org/fileformat2.html, 4.1).
  private static let headerOfALog = 32

  /// For the writer of an open that is refused as its connections do not all have the file at `path`, or have it and not all one
  /// `lost`, or found none. The words say what was met, by one more look at the path, and what is safe whatever that was; the steps are
  /// README's alone. `other`: what refused the open beside that, whose code and step the refusal has then, and whose words come last.
  func refusalAsItsFileWasReplaced(
    _ path: String, orWhatIsBeside lost: LostBeside?, log: LogAtTheEnd,
    besides other: SQLiteFailure? = nil
  ) -> SQLiteError {
    let resolved = FileLayer.resolved(path)
    var found = stat()
    let isSomethingThere = unsafe stat(path, &found) == 0
    let noFile = isSomethingThere ? FileLayer.whatIsNoFile(found)?.there : nil
    let there = isSomethingThere ? noFile ?? "another file" : nil
    // asked again, and after that look: a file that was away as the connections were asked can be back by now
    let its = itsFile
    let lostLog: SQLiteLostLog? =
      switch log {
      case .isThere: nil
      case .isLost(let lostLog): lostLog
      // where the file is away still its log may have gone with it, which nothing tells
      case .isLostAndTheFileWasAway: its.isStillThere ? lostLogCopiedNowhere : nil
      }
    // SQLite's own path of the file has no link in it, so the caller's led to it by one where it leads elsewhere now, or to no
    // name of a file while that file is at its own path still. Asked first: the file can be whole, and none where the link leads
    let isALinkChanged = resolved.map { $0 != its.path } ?? its.isStillThere
    let first = isALinkChanged ? "the file that the link led to before" : "the file"
    let met: String? =
      if isALinkChanged {
        "a link in the path was pointed to \(there ?? "a path where none is")"
      } else if there == nil {
        "the file was moved or deleted, and none is at the path"
        // SQLite can have opened what is no file itself, as a device that came after the look before the open
      } else if let there, !its.isStillThere || noFile != nil {
        "\(there) was put at the path"
      } else if lost == .log {
        lostLog != nil
          ? nil
          : "another log or none was beside the file for a time, and the one from before is there again"
      } else if lost == .sharedMemory {
        "the -shm file beside the file was deleted, or another was put in its place: it holds no row, but by two of them two programs write over each other's rows"
      } else {
        "another file or none was at the path for a time, and the one from before is there again"
      }
    // where a link was changed, README's `F` is the file that it leads to now, and the one that had the log is named by the
    // words. By a path that names no file any more `F` is the one that was there
    let log = FileLayer.text(of: FileLayer.path("-wal", beside: resolved ?? its.path))
    let words = SQLiteLostLog.words(
      ofWhatWasMet: [met, lostLog.map { _ in SQLiteLostLog.met(beside: first) }]
        .compactMap(\.self).joined(separator: "; "),
      log: log,
      then: [
        isALinkChanged ? "The link led to `\(FileLayer.text(of: its.path))` before" : nil,
        lostLog?.whatBecameOfTheWrites(of: first),
      ].compactMap(\.self))
    if let other {
      return .cannotOpen(
        path: path, log: log, other.ofAnOpenWhoseFilesChanged(saying: words, lostLog: lostLog))
    }
    return Self.refusedToOpen(
      path, log: log, saying: words, busyTimeout: busyTimeout, lostLog: lostLog,
      filesChangedDuringTheOpen: true)
  }

  /// The refusal of an open that `error` ended, for its writer: `error` itself, but where the open saw its files change. The words
  /// begin with that then, as `error`'s own can have a way out by which rows are lost, as to end a program.
  func refusal(_ path: String, by error: SQLiteError, log: LogAtTheEnd) -> SQLiteError {
    guard case .cannotOpen(_, _, let failure) = error else {
      // a reader met no file or an empty one, and the one from before is there
      if case .isLost = log {
        return refusalAsItsFileWasReplaced(path, orWhatIsBeside: nil, log: log)
      }
      return error
    }
    // told so alone already, and once more here for what became of the log
    if failure.filesChangedDuringTheOpen {
      return refusalAsItsFileWasReplaced(path, orWhatIsBeside: nil, log: log)
    }
    switch log {
    case .isLost:
      return refusalAsItsFileWasReplaced(path, orWhatIsBeside: .log, log: log, besides: failure)
    case .isThere where itsFile.isStillThere && failure.extendedCode != Self.fileWasMoved:
      return error
    case .isThere, .isLostAndTheFileWasAway:
      return refusalAsItsFileWasReplaced(path, orWhatIsBeside: nil, log: log, besides: failure)
    }
  }

  /// SQLITE_READONLY_DBMOVED, a macro Swift is not given: SQLite found its file away from the path as it was to write a journal.
  private static let fileWasMoved = SQLITE_READONLY | (4 << 8)

  /// The writer's log at the one look of an open that is refused.
  enum LogAtTheEnd {
    case isThere
    /// The file was at its path. What became of the writes is said there.
    case isLost(SQLiteLostLog)
    /// Nothing was copied. The file can be back by the time the words are chosen.
    case isLostAndTheFileWasAway
  }

  /// Copies the log that this connection has open, and that is gone from its path, into the file, and says what came of it: this
  /// connection may be the last to have it, and its writes would go with a close that copies none. But nothing is written into a
  /// file that this connection has read with that log and `foundWrong`, damaged or no database: the two may not go together, and
  /// the file may be a sound one, with rows that are in no other.
  func saveItsLostLog(unless foundWrong: SQLiteFailure?) -> LogAtTheEnd {
    guard itsFile.isStillThere else { return .isLostAndTheFileWasAway }
    if let foundWrong {
      return .isLost(
        SQLiteLostLog(
          path: FileLayer.text(of: pathOfItsLog),
          writes: .notCopied(code: foundWrong.extendedCode, message: foundWrong.message)))
    }
    // SQLite would copy what stands in the log at the places of pages that this one never had
    if (try? lacksPagesOfItsLog()) != false {
      return .isLost(
        SQLiteLostLog(
          path: FileLayer.text(of: pathOfItsLog),
          writes: .notCopied(
            code: Self.shortRead, message: unsafe String(cString: sqlite3_errstr(Self.shortRead)))))
    }
    var (pages, copied) = (Int32(0), Int32(0))
    let code = unsafe sqlite3_wal_checkpoint_v2(
      handle, "main", SQLITE_CHECKPOINT_PASSIVE, &pages, &copied)
    let writes: SQLiteLostLog.Writes =
      if code != SQLITE_OK {
        .notCopied(code: code, message: unsafe String(cString: sqlite3_errmsg(handle)))
      } else if copied != pages {
        // SQLite answers SQLITE_OK also where a read that began before the last writes holds them back
        .copiedInPart(pages: Int(pages), copied: Int(copied))
      } else {
        .copied
      }
    return .isLost(SQLiteLostLog(path: FileLayer.text(of: pathOfItsLog), writes: writes))
  }

  /// Of `isLostAndTheFileWasAway`, where the file is back.
  private var lostLogCopiedNowhere: SQLiteLostLog {
    SQLiteLostLog(
      path: FileLayer.text(of: pathOfItsLog),
      writes: .notCopied(
        code: Self.fileWasMoved,
        message: "the file was away from its path at that moment, and nothing was copied"))
  }

  /// Before SQLite has the file open, which then tells it by `ownLog`. Nil where SQLite makes the name of no file of `path`.
  private static func log(ofDatabaseAt path: String) -> String? {
    FileLayer.resolved(path).map { FileLayer.text(of: FileLayer.path("-wal", beside: $0)) }
  }

  /// The path of the log as SQLite has it: by the caller's path the system may find nothing, and beside a link nothing stands.
  private var ownLog: String {
    unsafe String(cString: sqlite3_filename_wal(sqlite3_db_filename(handle, "main")))
  }

  /// Whether a log that may hold writes is at `path`: a folder there is none, and a checkpoint may leave one of no bytes.
  private static func isFileWithBytes(_ path: UnsafePointer<CChar>) -> Bool {
    var found = stat()
    return unsafe stat(path, &found) == 0 && found.st_mode & S_IFMT == S_IFREG && found.st_size > 0
  }

  /// Those SQLite gives a file it makes, of which the process's umask takes away.
  static let permissionsOfANewFile: mode_t = 0o644

  /// Made here and opened after: sqlite3_open_v2 takes no flag that refuses a file already there.
  ///
  /// The close can cost another connection of this process its locks, where it opened the new file in the microseconds since
  /// the open here: a process gives up every lock it holds on a file as it closes any descriptor of it
  /// (https://sqlite.org/howtocorrupt.html, 2.2), and another process may then write beside that connection. SQLite's own
  /// layer would keep them, but gives no reason of the system's where it cannot make the file.
  private static func makeFile(at path: String, busyTimeout: Duration) throws(SQLiteError) {
    let made = unsafe open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, permissionsOfANewFile)
    let reason = errno
    guard made >= 0 else {
      if reason == EEXIST { throw .fileExists(path: path) }
      throw Self.refusedBySystem(
        path, log: Self.log(ofDatabaseAt: path), errno: reason, busyTimeout: busyTimeout)
    }
    _ = Foundation.close(made)
  }

  private static func refusedBySystem(
    _ path: String, log: String?, errno reason: Int32, busyTimeout: Duration
  ) -> SQLiteError {
    .cannotOpen(
      path: path, log: log,
      SQLiteFailure(
        code: SQLITE_CANTOPEN, extendedCode: SQLITE_CANTOPEN,
        message: unsafe String(cString: strerror(reason)), sql: "", step: .open,
        busyTimeout: busyTimeout, log: log))
  }

  private static func isOfNoFile(_ errno: Int32) -> Bool { errno == ENOENT || errno == ENOTDIR }

  /// `found`: what the system says of the file at `path`.
  private static func refuseWhatIsNoFile(
    _ found: stat, at path: String, busyTimeout: Duration
  ) throws(SQLiteError) {
    if let (there, _) = FileLayer.whatIsNoFile(found) {
      throw Self.refusedToOpen(
        path, log: Self.log(ofDatabaseAt: path),
        saying: "\(there) is there, which holds no database: give the path of a file on disk",
        busyTimeout: busyTimeout)
    }
  }

  /// SQLite takes an empty file for a database with nothing in it. A page that the log
  /// (`-wal`) holds it reads there and never in the file, so beside such a log a file of another kind could open; and by the
  /// journal (`-journal`) of a first start it cuts any file to no bytes. So all three refusals are the package's own, each with
  /// an error of its own: a caller may treat an empty file otherwise than a file of another kind. All come before any
  /// statement, but for the file of a first start cut short, which SQLite takes back to empty at the first one.
  private func refuseNonDatabase(at path: String, file: SQLiteFile) throws(SQLiteError) {
    // the names SQLite made of the caller's path: by that path the system may find nothing, and beside a link nothing stands
    let ownName: UnsafePointer<CChar> = unsafe sqlite3_db_filename(handle, "main")
    let log: UnsafePointer<CChar> = unsafe sqlite3_filename_wal(ownName)
    // before the file is looked at: another process making the database now writes page 1 before its log has a byte. A
    // missing log counts as one of no bytes
    let logHasBytes = unsafe Self.isFileWithBytes(log)
    var found = stat()
    // where it fails the size stays 0
    let answer = unsafe stat(ownName, &found)
    let reason = errno
    let isEmpty =
      found.st_size == 1
      ? try firstBytes(1) == [Self.byteOfAnEmptyFile] : found.st_size == 0
    // the file has that one byte, or was deleted or emptied since `refuseLogWithoutDatabase` looked
    if isEmpty, logHasBytes {
      throw .logWithoutDatabase(path: path, log: ownLog)
    }
    if file == .mustExist {
      guard answer == 0 else {
        // deleted since SQLite opened it, and the readers would find none
        if Self.isOfNoFile(reason) { throw Self.refusedAsNoFile(path) }
        throw Self.refusedBySystem(
          path, log: ownLog, errno: reason, busyTimeout: busyWait.timeout)
      }
    }
    // put there since the look before the open
    if file != .mustBeNew, answer == 0, FileLayer.whatIsNoFile(found) != nil {
      throw refusalAsItsFileWasReplaced(path, orWhatIsBeside: nil, log: .isThere)
    }
    // before any statement: at its first, SQLite deletes the log (`-wal`) and the journal beside a file with no pages
    if file == .mustExist, isEmpty { throw .emptyFile(path: path, log: ownLog) }
    let notADatabase = Self.refusedToOpen(
      path, log: ownLog, code: SQLITE_NOTADB,
      saying:
        "file is not a database: if one was ever at this path, or if you do not know, a wrong step now can lose rows. Delete nothing, put nothing at the path, let no program start that opens it, end none that may still have that database open, and look at it with no other tool (sqlite3 can write a journal beside it into the file). Then go by the steps of \(ReadmeSteps.aFileThatIsNoDatabase) in their order\(pathsOfTheSteps(log: ownLog)), and the journal's is `\(unsafe String(cString: sqlite3_filename_journal(ownName)))`. If no database was ever at this path, give the path the database is at, by the steps of \(ReadmeSteps.beforeYouOpenADatabaseThatWasMoved) where it was moved or renamed, or open a path where nothing is as .madeIfMissing to make one there",
      busyTimeout: busyWait.timeout)
    // SQLite takes a file of any one byte for one with no pages
    if found.st_size == 1, !isEmpty { throw notADatabase }
    if found.st_size > 1 {
      let start = try firstBytes(Self.startOfADatabase.count)
      // a power loss while a first start writes page 1 can leave zeros in its place, beside the journal by which SQLite takes
      // the file back to empty. The log is made after page 1 is synced, so zeros beside its bytes are no such file's. The fsync
      // of Apple's systems may not keep that order through a power loss: such a file is refused too, and kept
      let mayBeAFirstStart = !logHasBytes && start.allSatisfy { $0 == 0 }
      // the last of the 16 is a 0, as is what `firstBytes` gives for a byte that a shorter file has not
      let isADatabase = found.st_size >= start.count && start == Self.startOfADatabase
      guard isADatabase || mayBeAFirstStart else { throw notADatabase }
    }
    // SQLite opens a file it may not write for reading alone, and says so only at the first write. Asked before it makes a log or a
    // `-shm` file beside it: they get the permissions of the file, and would refuse the next open once this one was mended
    guard unsafe sqlite3_db_readonly(handle, "main") == 0 else {
      // by now nothing may hinder it any more
      let why =
        FileLayer.hindrance(atTheDatabase: pathOfItsFile)
        ?? "this process could read the file and not write it as SQLite opened it: open it again"
      throw Self.refusedToOpen(
        path, log: ownLog, saying: Words(why),
        busyTimeout: busyWait.timeout)
    }
    // before SQLite opens the log and the `-shm` file, or puts the database into WAL, which it does in the next statements
    let holding = try whatItsFileHolds
    let hindered = [
      FileLayer.whatHindersTheFirstStatement(beside: pathOfItsFile, holding: holding),
      holding == .databaseInWAL
        ? nil : FileLayer.whatHindersAChangeIntoWAL(inTheFolderOf: pathOfItsFile),
    ].compactMap(\.self)
    guard hindered.isEmpty else {
      throw refusedForWhatIsBeside(path, why: hindered.joined(separator: "; "))
    }
    // no pages in a file that had bytes: a first start was cut short, and SQLite has taken the file back to empty by its journal
    let pages = try pragma("PRAGMA page_count", during: .open)
    // SQLite has the log open from this statement on, where the file is in WAL
    noteWhatIsBesideIt()
    if pages == "0", file == .mustExist {
      throw .emptyFile(path: path, log: ownLog)
    }
  }

  /// https://sqlite.org/fileformat.html, 1.3.1: the same in every database, whatever is written to it later.
  private static let startOfADatabase = Array("SQLite format 3\0".utf8)

  /// By the byte at 18 of the file, the version that a program needs to write it, which is 2 of a database in WAL
  /// (https://sqlite.org/fileformat.html, 1.3.3).
  private var whatItsFileHolds: FileLayer.Holding {
    get throws(SQLiteError) {
      let start = try firstBytes(19)
      guard start.prefix(Self.startOfADatabase.count) == Self.startOfADatabase[...] else {
        return .noDatabaseYet
      }
      return start[18] == 2 ? .databaseInWAL : .databaseNotInWAL
    }
  }

  /// On a FAT or exFAT volume on an Apple system SQLite writes this byte into an empty file as it opens it (`findInodeInfo`),
  /// and on every system it takes a file of one byte for an empty one (`unixFileSize`).
  private static let byteOfAnEmptyFile = UInt8(ascii: "S")

  /// Read through the file SQLite has open: a descriptor of the package's own would, as it closes, take from every other
  /// connection of this process its locks on the file (https://sqlite.org/howtocorrupt.html, 2.2). For each that a
  /// shorter file has not a zero is given, which only the file's size tells from one of the file's own.
  private func firstBytes(_ count: Int) throws(SQLiteError) -> [UInt8] {
    let (file, methods) = unsafe openFile
    var bytes = [UInt8](repeating: 0, count: count)
    let answer = unsafe methods.pointee.xRead(file, &bytes, Int32(count), 0)
    guard answer == SQLITE_OK || answer == Self.shortRead else {
      throw refusalOfTheFile(answer, during: .open)
    }
    return bytes
  }

  /// Of the file that SQLite has open, whatever is at its path. SQLite says 0 of a file of one byte too.
  private func sizeOfItsFile(during step: SQLiteStep) throws(SQLiteError) -> Int64 {
    let (file, methods) = unsafe openFile
    var size: Int64 = 0
    let answer = unsafe methods.pointee.xFileSize(file, &size)
    guard answer == SQLITE_OK else { throw refusalOfTheFile(answer, during: step) }
    return size
  }

  private var openFile: (UnsafeMutablePointer<sqlite3_file>, UnsafePointer<sqlite3_io_methods>) {
    var file: UnsafeMutablePointer<sqlite3_file>?
    let code = unsafe sqlite3_file_control(handle, "main", SQLITE_FCNTL_FILE_POINTER, &file)
    guard code == SQLITE_OK, let file = unsafe file, let methods = unsafe file.pointee.pMethods
    else {
      fatalError(
        "a fault of OneSQLite: SQLite opened a database file and then gave no open file of it to read (code \(code)); look at what the SQLite carried answers to SQLITE_FCNTL_FILE_POINTER"
      )
    }
    return unsafe (file, methods)
  }

  /// `code` as a method of the open file gave it.
  private func refusalOfTheFile(_ code: Int32, during step: SQLiteStep) -> SQLiteError {
    .failed(
      SQLiteFailure(
        code: code & 0xff, extendedCode: code,
        message: unsafe String(cString: sqlite3_errstr(code)), sql: "", step: step,
        busyTimeout: busyWait.timeout, log: ownLog))
  }

  /// Whether SQLite, as the last connection closes, copies the log into the file and deletes it: it does so also where
  /// its first statement found that the file is no database.
  func setCopiesLogOnClose(_ copies: Bool) {
    let code = unsafe csqlite_set_checkpoint_on_close(handle, copies ? 1 : 0)
    guard code == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite answered sqlite3_db_config with code \(code), wanted SQLITE_OK (0); look at whether the SQLite carried still has SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, which Sources/CSQLite/checkpoint_on_close.c sets"
      )
    }
  }

  private init(path: String, writer: Bool, file: SQLiteFile, busyTimeout: Duration)
    throws(SQLiteError)
  {
    busyWait = BusyWait(timeout: busyTimeout)
    var opened: OpaquePointer?
    let flags =
      SQLITE_OPEN_READWRITE | (file == .madeIfMissing ? SQLITE_OPEN_CREATE : 0)
      | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE
    // sqlite3_system_errno gives the last one set, by whichever call: where SQLite refuses a path itself, one from before
    errno = 0
    let code = unsafe sqlite3_open_v2(path, &opened, flags, nil)
    guard code == SQLITE_OK, let opened = unsafe opened else {
      let message =
        unsafe opened.map { unsafe String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      let reason = unsafe opened.map { unsafe sqlite3_system_errno($0) } ?? 0
      unsafe sqlite3_close_v2(opened)
      // where SQLite takes the path itself for none, as by a link to itself, ENOENT is of a folder on the way there
      let isMissing =
        file != .madeIfMissing && Self.isOfNoFile(reason)
        && (reason == ENOTDIR || FileLayer.resolved(path) != nil)
      if isMissing { throw Self.refusedAsNoFile(path) }
      let log = Self.log(ofDatabaseAt: path)
      let failure = SQLiteFailure(
        code: code & 0xff, extendedCode: code, message: message, sql: "", step: .open,
        busyTimeout: busyTimeout, log: log)
      if reason == EACCES || reason == EPERM,
        let why = FileLayer.resolved(path).flatMap(FileLayer.hindrance(atTheDatabase:))
      {
        throw .cannotOpen(
          path: path, log: log, failure.adding(": \(why)").withWordsThatSayWhatToDo())
      }
      throw .cannotOpen(path: path, log: log, failure)
    }
    unsafe handle = unsafe opened
    noteItsFile()
    let box = unsafe Unmanaged.passUnretained(authorizer).toOpaque()
    unsafe sqlite3_set_authorizer(handle, authorize, box)
    waitForLocks()
    // until every check has passed: a refused file and the log beside it stay as they are
    setCopiesLogOnClose(false)
    do throws(SQLiteError) {
      if writer {
        try refuseNonDatabase(at: path, file: file)
        let mode = try pragma("PRAGMA journal_mode = WAL", during: .open)
        guard mode == "wal" else {
          throw Self.refusedToOpen(
            path, log: ownLog,
            saying:
              "the file stays in journal mode \(mode) after asking for WAL: give a writable file on a local disk",
            busyTimeout: busyTimeout)
        }
        try openLog()
        // SQLite has held no lock since its answer above, and another program can have changed the mode in that moment. From its
        // first read on the writer holds the lock on the file that a change of the mode needs for itself alone, so it cannot
        // change for a reader. No reader asks: this PRAGMA alone would have it read the schema, by which SQLite answers others
        let modeOnceRead = try pragma("PRAGMA journal_mode", during: .open)
        guard modeOnceRead == "wal" else {
          throw Self.refusedToOpen(
            path, log: ownLog,
            saying:
              "another program put the file into journal mode \(modeOnceRead) while this open was under way, after it had put it into WAL: have every program that uses the file leave it in WAL, and open it again",
            busyTimeout: busyTimeout)
        }
        try refuseWhereNothingCanBeWritten(to: path)
        // of a -shm file that it may only read SQLite may keep a copy of its own, and that open is refused by now
        if try lacksPagesOfItsLog() { throw refusalOfTheFile(Self.shortRead, during: .open) }
      }
      if !writer { try control("PRAGMA query_only = ON", during: .open) }
    } catch {
      // of a statement that failed once SQLite had opened the log by it
      noteWhatIsBesideIt()
      // a reader has read nothing yet, and so has no log that it could have lost
      throw SQLiteDatabase.refusal(
        path, for: .byTheOwnChecks(refusalToOpen(path, for: error)), closing: self, and: [])
    }
    setCopiesLogOnClose(true)
  }

  /// SQLite opens a log and a `-shm` file that it may only read as if all were well, and refuses each write then. What it says of the
  /// connection (`sqlite3_db_readonly`) is of the database's own file alone, and the system's word for the two by their paths is not
  /// of the files that SQLite has open: a process shares one `-shm` file, opened as it could be then. So SQLite itself is asked, by a
  /// transaction that is begun as a write begins and is rolled back: it writes no byte, and holds the write lock meanwhile alone.
  ///
  /// SQLite looks whether it may write before it asks for that lock. So where another program holds the lock the answer is there
  /// already: the open goes on, and waits for none.
  private func refuseWhereNothingCanBeWritten(to path: String) throws(SQLiteError) {
    unsafe sqlite3_busy_handler(handle, nil, nil)
    defer { waitForLocks() }
    do throws(SQLiteError) {
      try control("BEGIN IMMEDIATE", during: .open)
    } catch .busy {
      return
    } catch .failed(let cause) where cause.code == SQLITE_READONLY {
      throw Self.refusedToOpen(
        path, log: ownLog,
        saying:
          "this process may read the database and can write nothing to it. No row was changed, in the database's own file or in its log. Do not delete the -wal for this, as it can have rows that are in no other file: \(FileLayer.whyNoneIsWritten(beside: pathOfItsFile))",
        busyTimeout: busyTimeout)
    }
    rollbackIfOpen()
  }

  /// By a handler of the package's own: PRAGMA busy_timeout reads 0 with one.
  private func waitForLocks() {
    unsafe sqlite3_busy_handler(
      handle, waitForTheLock, unsafe Unmanaged.passUnretained(busyWait).toOpaque())
  }

  /// The refusal of an open that has the database's own file open and sound, and not what SQLite needs beside it. `cause` is SQLite's,
  /// where it was asked.
  private func refusedForWhatIsBeside(_ path: String, why: String, cause: SQLiteFailure? = nil)
    -> SQLiteError
  {
    Self.refusedForWhatIsBeside(
      path, log: ownLog,
      saying:
        "SQLite has the database's own file open, and could not open or make a file beside it. Put no other file at the path",
      why: why, cause: cause, busyTimeout: busyTimeout)
  }

  private static func refusedForWhatIsBeside(
    _ path: String, log: String, saying words: String, why: String, cause: SQLiteFailure?,
    busyTimeout: Duration
  ) -> SQLiteError {
    let cause =
      cause
      ?? SQLiteFailure(
        code: SQLITE_CANTOPEN, extendedCode: SQLITE_CANTOPEN,
        message: unsafe String(cString: sqlite3_errstr(SQLITE_CANTOPEN)), sql: "", step: .open,
        busyTimeout: busyTimeout, log: log)
    // what is not to be done stands before the paths, whose length nothing bounds: a log can cut the end off
    return .cannotOpen(
      path: path, log: log,
      cause.adding(
        ": \(words), and delete none beside it: the -wal can have rows that are in no other file, and the -journal what a database that is not in WAL needs to be whole again. What hinders it: \(why)"
      ).withWordsThatSayWhatToDo())
  }

  /// SQLite reads the file at its first statement: what that finds (no database, no permission) is the file's. SQLite has the
  /// database's own file open by then, so a file that it could not open is one beside it: the log, the `-shm` file or a journal. Its
  /// own words do not say so, nor why. Where the database's own file is not at the path any more, that alone is told.
  func refusalToOpen(_ path: String, for error: SQLiteError) -> SQLiteError {
    switch error {
    // the second where the folder may not be written: SQLITE_READONLY_DIRECTORY, a macro Swift is not given
    case .failed(let cause)
    where cause.code == SQLITE_CANTOPEN || cause.extendedCode == SQLITE_READONLY | (6 << 8):
      let reason = unsafe sqlite3_system_errno(handle)
      // what hinders the file beside it is of no use to a person then, and a start by it would cost rows
      guard itsFile.isStillThere else {
        return refusalAsItsFileWasReplaced(path, orWhatIsBeside: nil, log: .isThere)
      }
      if reason == ENAMETOOLONG, let words = FileLayer.wordsOfANameTooLong(path) {
        return Self.refusedAsTooLong(path, log: ownLog, saying: words, busyTimeout: busyTimeout)
      }
      return refusedForWhatIsBeside(
        path, why: FileLayer.whyNoneIsOpened(beside: pathOfItsFile, reason: reason), cause: cause)
    case .failed(let cause), .busy(let cause):
      return .cannotOpen(path: path, log: ownLog, cause)
    default: return error
    }
  }

  /// For the call that begins on this connection, whose first pause for another connection's lock `listener` is told of: nil in
  /// every program, and for each call that no test listens to, which so takes the listener of the call before it away.
  func beginsACall(toldTo listener: LockWaitListener?) {
    busyWait.tellsTheNextPause(to: listener)
  }

  /// False where they are noted already.
  func beginNotingStatements() -> Bool {
    guard statementNotes == nil else { return false }
    // what each statement that is kept ran before, those that a full-text index keeps for itself too
    var next = unsafe sqlite3_next_stmt(handle, nil)
    while let statement = unsafe next {
      _ = unsafe Statement(statement).takeSteps()
      unsafe next = sqlite3_next_stmt(handle, statement)
    }
    let notes = StatementNotes()
    statementNotes = notes
    unsafe trace(
      events: UInt32(SQLITE_TRACE_PROFILE), callback: noteSteps,
      context: Unmanaged.passUnretained(notes).toOpaque())
    return true
  }

  /// What was noted, and no more is from here on. Nil where nothing is noted.
  func endNotingStatements() -> StatementNotes? {
    guard let notes = statementNotes else { return nil }
    unsafe trace(events: 0, callback: nil, context: nil)
    statementNotes = nil
    return notes
  }

  private func trace(
    events: UInt32,
    callback: (
      @convention(c) (
        UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
      ) -> Int32
    )?, context: UnsafeMutableRawPointer?
  ) {
    let code = unsafe sqlite3_trace_v2(handle, events, callback, context)
    guard code == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite answered sqlite3_trace_v2 with code \(code), wanted SQLITE_OK (0); look at whether the SQLite carried is built with SQLITE_OMIT_TRACE"
      )
    }
  }

  /// A step or the reset of a caller's statement, whose steps count for `run`. Nil in every program, and for an EXPLAIN.
  private func noting<T>(_ run: StatementNotes.Run?, of statement: Statement, _ work: () -> T) -> T
  {
    guard let run, let statementNotes else { return work() }
    return statementNotes.counting(for: run, by: statement, work)
  }

  /// Of the transaction that a call began. A full-text index writes what it kept in memory only now.
  func commit() throws(SQLiteError) {
    guard let statementNotes else { return try control("COMMIT", during: .commit) }
    let statement: Statement
    do throws(SQLiteError) { statement = try ownStatement(for: "COMMIT") } catch {
      throw Self.naming(.commit, in: error)
    }
    let ended = statementNotes.countingTheCommit(by: statement) {
      Result { () throws(SQLiteError) in try control("COMMIT", during: .commit) }
    }
    try ended.get()
  }

  func plan(of statement: SQL) throws(SQLiteError) -> [String] {
    let explaining: SQL = "EXPLAIN QUERY PLAN \(sql: statement)"
    return try rows(
      explaining.text, binding: explaining.binds, pieces: explaining.pieces, readOnly: true,
      atMostOne: false, oneColumn: false
    ).map { row throws(SQLiteError) in try row["detail"] }
  }

  /// SQLite, for the last connection of all, copies the log into the file and deletes the log by its path. It looks only whether another file is
  /// at the database's path, by the number alone. So all that `lostFiles()` tells is looked at here, and for a lost file neither is done:
  /// what is at the path can be the log of another program, or a file that one has changed. The log stays then beside its file, where it is, and the next
  /// open there reads both. Every connection looks, as any can be the last. What is lost in the moment between this look and
  /// SQLite's own work is not seen.
  func close() {
    if (try? lostFiles())?.isEmpty != true { setCopiesLogOnClose(false) }
    for entry in kept.values { unsafe entry.parsed.statement.finalize() }
    kept = [:]
    for statement in ownKept.values { unsafe statement.finalize() }
    ownKept = [:]
    unsafe sqlite3_close_v2(handle)
  }

  /// What stops a read past its limit: sqlite3_interrupt, not a progress handler, which SQLite never asks during the one
  /// step of a `SELECT count(*)`.
  var interrupter: Interrupter { unsafe Interrupter(handle) }

  /// `body` holds no statement of the package's own that ends the transaction, for which `Lane.Frame` has a place that no limit
  /// reaches.
  func limited<T>(to limit: ReadLimit, _ body: () throws -> T) throws -> T {
    self.limit = limit
    defer {
      self.limit = nil
      timedOutError = nil
    }
    let value = try body()
    if let timedOutError { throw timedOutError }
    return value
  }

  /// Before each statement of a body, and before each further row that `forEachRow` gives it. SQLite forgets an interrupt
  /// between two statements, so a body of many short ones is stopped here; and by itself it goes on giving rows after it rolled
  /// the transaction back.
  func refuseAfterTheLimitOrARollback(_ sql: String) throws(SQLiteError) {
    if let timedOutError { throw timedOutError }
    if let limit, limit.hasPassed { throw stop(limit, at: sql) }
    guard isInTransaction else { throw .rolledBack(sql: sql) }
  }

  private func stop(_ limit: ReadLimit, at sql: String) -> SQLiteError {
    let error = SQLiteError.timedOut(sql: sql, limit: limit.duration)
    timedOutError = error
    return error
  }

  private func keptStatement(for sql: String, pieces: [String]) throws(SQLiteError) -> Parsed {
    useCount += 1
    let exact = ExactText(sql)
    if let found = kept[exact], !found.parsed.isAnsweredAsPrepared {
      kept[exact] = (found.parsed, useCount)
      return found.parsed
    }
    var parsed = try makeStatement(sql, pieces: pieces)
    // the answer is by the schema that this connection read last, and a step does not find out that it changed since: a
    // PRAGMA would give no row of what is new, and an EXPLAIN the plan from before an index
    if parsed.isAnsweredAsPrepared {
      unsafe parsed.statement.finalize()
      try readSchemaAsItStands(inCallOf: sql)
      parsed = try makeStatement(sql, pieces: pieces)
      if let old = kept.removeValue(forKey: exact) { unsafe old.parsed.statement.finalize() }
    }
    keep(parsed, for: exact)
    return parsed
  }

  private func keep(_ parsed: Parsed, for exact: ExactText) {
    if kept.count >= Self.keptLimit,
      let oldest = kept.min(by: { $0.value.lastUse < $1.value.lastUse })
    {
      unsafe oldest.value.parsed.statement.finalize()
      kept[oldest.key] = nil
    }
    kept[exact] = (parsed, useCount)
  }

  /// `found`, a kept statement, for a call that reads one column, refused where it has another count. SQLite counts the
  /// columns of a kept statement as they were when it last prepared it, and prepares it again only at its step. So where the
  /// count is not one, or one that writes may return a column more, it is prepared anew before it is counted: one
  /// that writes is refused before a row is written. A read that gained one is told after its first step, by `rowsLeft`,
  /// which costs the calls that are right nothing.
  private func ofOneColumn(_ found: Parsed, sql: String, pieces: [String]) throws(SQLiteError)
    -> Parsed
  {
    if found.statement.columnCount == 1, !found.mayReturnAColumnMore { return found }
    try readSchemaAsItStands(inCallOf: sql)
    kept[ExactText(sql)] = nil
    unsafe found.statement.finalize()
    let anew = try keptStatement(for: sql, pieces: pieces)
    guard anew.statement.columnCount == 1 else {
      throw .notOneColumn(sql: sql, columns: anew.statement.columnNames)
    }
    return anew
  }

  /// SQLite prepares a statement by the schema that this connection read last, and sees only at a step that another
  /// connection changed it since. This is such a step: what is prepared after it in the same transaction is by the schema
  /// as it stands.
  private func readSchemaAsItStands(inCallOf sql: String) throws(SQLiteError) {
    do throws(SQLiteError) {
      try runOwn("SELECT 1 FROM \"sqlite_schema\" LIMIT 0")
    } catch {
      // not told, and not kept for the end of the read, as stopped at the statement of the package's own
      if let limit, case .timedOut = error { throw stop(limit, at: sql) }
      throw Self.naming(.statement, sql: sql, in: error)
    }
  }

  /// The caller finalizes the statement.
  private func makeStatement(_ sql: String, pieces: [String]) throws(SQLiteError) -> Parsed {
    let parsed = try prepare(sql, as: .body)
    let made = parsed.statement
    do throws(SQLiteError) {
      if try writesAValuesParameterByHand(pieces, in: made, sql: sql) {
        throw .handParameter(sql: sql)
      }
      try checkParameters(of: made, sql: sql, valueCount: pieces.count - 1)
      // after the parameters: a value inside quotes or a comment is told that
      if pieces.count > 1 {
        let tokens = SQL.tokens(of: pieces)
        if let valueNumber = SQL.orderingValueNumber(in: tokens) {
          throw .valueOrdersNothing(sql: sql, valueNumber: valueNumber)
        }
        if let valueNumber = SQL.numberOfAListTakenForOneValue(in: tokens) {
          throw .listTakenForOneValue(sql: sql, valueNumber: valueNumber)
        }
      }
    } catch {
      unsafe made.finalize()
      throw error
    }
    return parsed
  }

  /// By the pieces, not the text: a value and a parameter written by hand in its place make one text. With the
  /// schema's version, as what the table is decides what is refused. None outlives a rollback: see `rollbackIfOpen`.
  private var insertions: [[ExactText]: (made: [String], schemaVersion: String)] = [:]

  /// The pieces `insert` runs for a statement it was given: a RETURNING of the rowid where the statement ends, its `;`
  /// left out. That it is an INSERT and where it ends SQLite says, so a comment or a WITH before it changes nothing.
  func insertion(of sql: String, pieces: [String]) throws(SQLiteError) -> [String] {
    let schemaVersion = try answerOfOwn("PRAGMA schema_version", inCallOf: sql)[0]
    let exact = pieces.map(ExactText.init)
    if let found = insertions[exact], found.schemaVersion == schemaVersion { return found.made }
    let parsed = try makeStatement(sql, pieces: pieces)
    defer { unsafe parsed.statement.finalize() }
    guard let write = parsed.firstWrite, write.action == SQLITE_INSERT,
      !parsed.returnsRows
    else { throw .notAnInsert(sql: sql) }
    let rowid = try rowidName(of: String(decoding: write.table, as: UTF8.self), sql: sql)
    let utf8 = Array(sql.utf8)
    let end =
      parsed.length > 0 && utf8[parsed.length - 1] == UInt8(ascii: ";")
      ? parsed.length - 1 : parsed.length
    // what follows a value is the last piece's, and a `;` follows every value of the one statement
    let last = Array(pieces[pieces.count - 1].utf8)
    let lastPieceEnd = end - (utf8.count - last.count)
    guard lastPieceEnd >= 0 else {
      fatalError(
        "a fault of OneSQLite: tx.insert found the end that SQLite gives `\(sql)` before its last interpolated value, where a value past the end is refused earlier; look at Connection.insertion(of:pieces:)"
      )
    }
    var made = pieces
    made[made.count - 1] =
      String(decoding: last.prefix(lastPieceEnd), as: UTF8.self)
      + "\nRETURNING \(rowid) AS \"rowid\""
    // the caller's statement prepared, so a refusal of this one is the RETURNING's: kept for the call
    do throws(SQLiteError) {
      _ = try keptStatement(for: SQL.text(of: made), pieces: made)
    } catch .failed(let failure) where failure.code == SQLITE_ERROR {
      // a CREATE TABLE writes sqlite_schema first, and takes no RETURNING
      throw .notAnInsert(sql: sql)
    } catch {
      throw Self.naming(.statement, sql: sql, in: error)
    }
    if insertions.count >= Self.keptLimit { insertions = [:] }
    insertions[exact] = (made, schemaVersion)
    return made
  }

  private static let rowidNames = ["rowid", "_rowid_", "oid"]

  /// The first of SQLite's names for the rowid that no column of `table` takes; refused where the rowid is none
  /// `insert` can give back: a view's, a virtual table's, a WITHOUT ROWID table's, or one every name hides.
  private func rowidName(of table: String, sql: String) throws(SQLiteError) -> String {
    let names = Self.rowidNames.map { "'\($0)'" }.joined(separator: ", ")
    // an aggregate, so a row comes for a table pragma_table_list does not list under main: sqlite_master, which a
    // CREATE TABLE writes first, and a table made in temp
    let answer = try answerOfOwn(
      """
      SELECT coalesce(max("type"), ''), coalesce(max("wr"), 0), coalesce((SELECT group_concat(lower("name"), ' ') \
      FROM pragma_table_xinfo(?1) WHERE lower("name") IN (\(names))), '') \
      FROM pragma_table_list WHERE "schema" = 'main' AND "name" = ?1
      """, binding: .text(table), inCallOf: sql)
    if answer[0] == "view" { throw .insertWithoutRowid(sql: sql, table: .view) }
    if answer[0] == "virtual" { throw .insertWithoutRowid(sql: sql, table: .virtual) }
    if answer[1] == "1" { throw .insertWithoutRowid(sql: sql, table: .withoutRowid) }
    let taken = answer[2].split(separator: " ")
    guard let free = Self.rowidNames.first(where: { !taken.contains(Substring($0)) })
    else {
      throw .insertWithoutRowid(sql: sql, table: .rowidNamesTaken)
    }
    return free
  }

  /// A hand-written `?1`, or a value's own name written again, is that value's parameter: `made` hides both, so the
  /// text is parsed again with its values apart.
  private func writesAValuesParameterByHand(
    _ pieces: [String], in made: Statement, sql: String
  ) throws(SQLiteError) -> Bool {
    guard let apart = SQL.valuesApart(in: pieces) else { return false }
    // `made`'s own text but for its parameters: its verdicts were reported by the first parse
    let (code, statement) = apart.text.withCString { text in
      let (code, statement, _, _) = unsafe parse(text, as: .body)
      return (code, statement)
    }
    defer { unsafe statement?.finalize() }
    // not a text SQLite refused, which the check below would take it for
    if code & 0xff == SQLITE_INTERRUPT { throw failure(code, for: sql) }
    return SQL.writesAValuesParameterByHand(
      valueCount: pieces.count - 1, names: made.parameterNames,
      namesApart: code == SQLITE_OK ? statement?.parameterNames ?? [] : nil,
      apartAsParameters: apart.asParameters)
  }

  private func ownStatement(for sql: String) throws(SQLiteError) -> Statement {
    let exact = ExactText(sql)
    if let found = ownKept[exact] { return found }
    let made = try prepare(sql, as: .own).statement
    ownKept[exact] = made
    return made
  }

  var isInTransaction: Bool { unsafe sqlite3_get_autocommit(handle) == 0 }

  /// `value` is the statement's `?1`. Each statement of the package's own is kept until the connection closes, so what
  /// changes from call to call, a table's name too, is bound and never written into its text.
  private func steppingOwn<T>(
    _ sql: String, binding value: SQLiteValue? = nil,
    _ steps: (Statement) throws(SQLiteError) -> T
  ) throws(SQLiteError) -> T {
    let statement = try ownStatement(for: sql)
    authorizer.mode = .own
    defer { authorizer.mode = .body }
    defer { statement.resetAndClearBindings() }
    if let value {
      let code = statement.bind(value, at: 1)
      guard code == SQLITE_OK else { throw failure(code, for: sql) }
    }
    return try steps(statement)
  }

  /// The error of a statement of the package's own as its caller is told it: by `step`, and by `sql`, the caller's
  /// statement, where the step is one.
  private static func naming(_ step: SQLiteStep, sql: String = "", in error: SQLiteError)
    -> SQLiteError
  {
    switch error {
    case .busy(let cause): .busy(cause.told(as: step, sql: sql))
    case .constraint(let cause): .constraint(cause.told(as: step, sql: sql))
    case .failed(let cause): .failed(cause.told(as: step, sql: sql))
    default: error
    }
  }

  func control(_ sql: String, during step: SQLiteStep) throws(SQLiteError) {
    do throws(SQLiteError) {
      try runOwn(sql)
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  func pragma(_ sql: String, during step: SQLiteStep) throws(SQLiteError) -> String {
    do throws(SQLiteError) {
      return try answerOfOwn(sql)[0]
    } catch {
      throw Self.naming(step, in: error)
    }
  }

  var pagesWritten: Int64 {
    var pages: Int64 = 0
    var highest: Int64 = 0
    let code = unsafe sqlite3_db_status64(handle, SQLITE_DBSTATUS_CACHE_WRITE, &pages, &highest, 0)
    guard code == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite answered db.pagesWritten() with code \(code) and no count, wanted SQLITE_OK (0); look at whether the SQLite carried still has SQLITE_DBSTATUS_CACHE_WRITE"
      )
    }
    return pages
  }

  func vacuum() throws(SQLiteError) -> Bool {
    do throws(SQLiteError) {
      try runOwn("VACUUM")
    } catch {
      throw Self.naming(.vacuum, in: error)
    }
    do throws(SQLiteError) {
      // PASSIVE: any other kind waits, with every write queued behind it, for a read under way
      let answer = try answerOfOwn("PRAGMA wal_checkpoint(PASSIVE)")
      return answer[0] == "0" && answer[1] == answer[2]
    } catch {
      throw Self.naming(.vacuumCheckpoint, in: error)
    }
  }

  /// By VACUUM INTO, which reads the database in one transaction and writes to `path` alone. It attaches `path` by its text:
  /// URI filenames are off in the SQLite carried, so a path that begins with `file:` is a path.
  func writeCopy(to path: String) throws(SQLiteError) {
    func refused(_ refusal: NewCopy.Refusal) -> SQLiteFailure {
      SQLiteFailure(
        code: refusal.code & 0xff, extendedCode: refusal.code, message: refusal.words, sql: "",
        step: .writeCopy, busyTimeout: busyWait.timeout, log: ownLog)
    }
    if let words = Self.wordsOfNoFile(path) {
      throw .cannotWriteCopy(path: path, refused(NewCopy.Refusal(words)))
    }
    let copy: NewCopy
    do throws(NewCopy.Refusal) { copy = try NewCopy.make(at: path) } catch {
      throw .cannotWriteCopy(path: path, refused(error))
    }
    if let failure = vacuum(into: path) {
      throw .cannotWriteCopy(path: path, failure.adding(copy.remove() ?? ""))
    }
    // this program may be the last to have the rows: from here on the copy is whole, and stays
    do throws(NewCopy.Refusal) { try copy.syncFolder() } catch {
      throw .cannotWriteCopy(path: path, refused(error))
    }
  }

  /// SQLite refuses the statement under `query_only`, which this connection has where it is a reader's. No statement of a
  /// caller's runs meanwhile, and one that writes is refused in a read by the package itself.
  private func vacuum(into path: String) -> SQLiteFailure? {
    let reads = UnsafeMutablePointer<csqlite_short_reads>.allocate(capacity: 1)
    unsafe reads.initialize(to: csqlite_short_reads())
    defer { unsafe reads.deallocate() }
    let pagesAreGone = SQLiteFailure(
      code: SQLITE_IOERR, extendedCode: Self.shortRead,
      message:
        "the database's file was emptied or cut short, and pages that are gone from it are in no log: a copy would lack them",
      sql: "", step: .writeCopy, busyTimeout: busyWait.timeout, log: ownLog)
    // before the memory is let go: this connection can be the last to have a row in it, and no copy comes of such a file
    do throws(SQLiteError) {
      if try lacksPagesForACopy() { return pagesAreGone }
    } catch {
      return Self.failure(of: error).told(as: .writeCopy, sql: "")
    }
    // a page of zeros that a read before this one met in place of one that is gone would be taken from memory, uncounted
    _ = unsafe sqlite3_db_release_memory(handle)
    let started = unsafe csqlite_start_counting_short_reads(handle, reads)
    guard started == SQLITE_OK else {
      fatalError(
        "a fault of OneSQLite: SQLite gave no open file of the database for db.writeCopy(to:) (code \(started)), wanted it to count the reads past its end; look at what the SQLite carried answers to SQLITE_FCNTL_FILE_POINTER"
      )
    }
    var failure: SQLiteFailure?
    var lacksPages = false
    do throws(SQLiteError) {
      try runOwn("PRAGMA query_only = OFF")
      // Where the file has fewer pages than the database, and the log none to say how many that are, SQLite goes by the file's
      // size here, writes a copy of what is left, of no table at all where the file is empty, and answers SQLITE_OK. Asked
      // before too, above, as a write that is committed meanwhile says it in the log, and here for a file that is cut meanwhile
      _ = try rowsOfOwn("VACUUM INTO ?1", binding: .text(path))
      lacksPages = try pagesOfTheDatabase() == nil
    } catch {
      failure = Self.failure(of: error).told(as: .writeCopy, sql: "")
    }
    unsafe csqlite_stop_counting_short_reads(reads)
    // whether or not there is a copy. No crash where SQLite does not: this program may be the last to have the rows, and the
    // package refuses a statement that writes in a read by itself too
    do throws(SQLiteError) {
      try runOwn("PRAGMA query_only = ON")
      let state = try answerOfOwn("PRAGMA query_only")[0]
      if state != "1", failure == nil {
        failure = SQLiteFailure(
          code: SQLITE_INTERNAL, extendedCode: SQLITE_INTERNAL,
          message: "PRAGMA query_only answers \(state) after it was set ON, wanted 1", sql: "",
          step: .writeCopy, busyTimeout: busyWait.timeout, log: ownLog)
      }
    } catch {
      failure = failure ?? Self.failure(of: error).told(as: .writeCopy, sql: "")
    }
    return unsafe lacksPages || reads.pointee.count > 0 ? pagesAreGone : failure
  }

  /// Nil where the file is empty, or shorter than its own first page says, as far as SQLite tells it where the log has no write:
  /// of an empty file it finds no page, and it refuses a shorter one as corrupt. Where the log has a write, it says how many
  /// pages there are, and SQLite does not look at the file, but for its first page: where that is in no log and this connection
  /// does not have it, SQLite reads zeros and says that they are no database's. A first page that tells of more pages than such a
  /// log is damaged, and that is thrown. Where the log had no write since it was made, one so damaged cannot be told from that of a
  /// file that was cut. Where it had and was emptied, SQLite still goes by the count of its last write, and finds a file that was
  /// cut no shorter: what it refuses then is a damaged first page, and is told as a cut here all the same, as nothing says that the
  /// log had a write.
  private func pagesOfTheDatabase() throws(SQLiteError) -> Int64? {
    // before the count: a write that another connection commits after it says nothing of the file that was counted without it
    let log = framesReadInTheLog
    let (code, pages) = pagesAsSQLiteCountsThem()
    switch code {
    case SQLITE_OK: return pages == 0 ? nil : Int64(pages)
    case let code where code & 0xff == SQLITE_CORRUPT:
      if let log, log.upperBound > 0 { break }
      return nil
    case SQLITE_NOTADB where try sizeOfItsFile(during: .writeCopy) < Self.bytesOfAHeader:
      return nil
    default: break
    }
    throw refusalOfTheFile(code, during: .writeCopy)
  }

  /// What `PRAGMA page_count` answers, without the read of the schema that SQLite makes for it: by that a damaged schema is told as
  /// SQLITE_CORRUPT too, and a file of its whole length would be taken for one that was cut. SQLite counts them so as a backup
  /// begins, here into memory and of no page.
  private func pagesAsSQLiteCountsThem() -> (code: Int32, pages: Int32) {
    var memory: OpaquePointer?
    let opened = unsafe sqlite3_open_v2(
      ":memory:", &memory, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_EXRESCODE, nil)
    defer { unsafe sqlite3_close_v2(memory) }
    guard opened == SQLITE_OK else { return (opened, 0) }
    guard let backup = unsafe sqlite3_backup_init(memory, "main", handle, "main") else {
      return (unsafe sqlite3_extended_errcode(memory), 0)
    }
    let code = unsafe sqlite3_backup_step(backup, 0)
    let pages = unsafe sqlite3_backup_pagecount(backup)
    unsafe sqlite3_backup_finish(backup)
    // SQLITE_DONE of a database with no page, of which nothing is left to copy
    return (code == SQLITE_DONE ? SQLITE_OK : code, pages)
  }

  /// Of a database's file, at the beginning of its first page (https://sqlite.org/fileformat.html, 1.3).
  private static let bytesOfAHeader = 100

  /// Whether pages are gone that a copy needs, as the file was emptied or cut and the log does not hold them. It reads the
  /// database's first page and no other, so what this connection has in its memory stays there, and takes the size of the file
  /// from the system. True only where it is sure: where the pages that are gone may all be free ones, which a copy does not need,
  /// where the database has `auto_vacuum`, or where the log or the file changed meanwhile, the copy itself shows it.
  private func lacksPagesForACopy() throws(SQLiteError) -> Bool {
    let log = framesReadInTheLog
    let read: Int64?
    do throws(SQLiteError) { read = try pagesOfTheDatabase() } catch {
      // the first page in this connection's memory can be zeros, of a moment in which the file was empty, and the file whole again.
      // It can read no row by such a page, and so loses none as it lets go of it for the copy
      guard Self.failure(of: error).isNotADatabase else { throw error }
      return false
    }
    // where the log has no write a first page from before a shorter database was written over the file is told so too: its pages
    // are gone from this database, whatever the file is now
    guard let pages = read else { return true }
    let pageSize = try wholeNumber("PRAGMA page_size")
    let size = try sizeOfItsFile(during: .writeCopy)
    // SQLite puts nothing on the page with the byte at 1 GB, by which it locks the file, and reads none of it
    let ofTheLocks = 0x4000_0000 / pageSize + 1
    let whole = size / pageSize
    guard whole < pages, let log else { return false }
    let gone = whole + 1...pages
    let needed = Int64(gone.count) - (gone.contains(ofTheLocks) ? 1 : 0)
    let free = try wholeNumber("PRAGMA freelist_count")
    // the first alone tells it of a large database whose log is short
    guard
      needed - Int64(log.count) > free
        || needed - pagesOfTheLog(log, among: gone, ofBytes: pageSize) > free
    else { return false }
    // one that another program made so has pages, among the free ones too, that say where the others belong: a copy does not need
    // them, and no count of free ones has them
    do throws(SQLiteError) {
      guard try wholeNumber("PRAGMA auto_vacuum") == 0 else { return false }
    } catch {
      // for this one SQLite reads the schema, which can be on the pages that are gone
      guard Self.failure(of: error).code == SQLITE_CORRUPT else { throw error }
    }
    let sizeAfter = try sizeOfItsFile(during: .writeCopy)
    return framesReadInTheLog == log && sizeAfter == size
  }

  /// The frames of the log, counted from 0, out of which SQLite reads: those that it has not copied into the file yet. A page
  /// that it has copied it takes from the file, also where that was emptied since. Nil where SQLite does not say.
  private var framesReadInTheLog: Range<Int64>? {
    var (frames, copied) = (Int32(-1), Int32(-1))
    // of all its kinds the one that copies nothing
    let code = unsafe sqlite3_wal_checkpoint_v2(
      handle, "main", SQLITE_CHECKPOINT_NOOP, &frames, &copied)
    guard code == SQLITE_OK, copied >= 0, copied <= frames else { return nil }
    return Int64(copied)..<Int64(frames)
  }

  /// How many pages that are looked for in one read of the log: a byte of memory each.
  private static let pagesLookedForAtOnce = 1 << 20

  /// How many of the pages `wanted` are in `frames`, by the number at the beginning of each
  /// (https://sqlite.org/fileformat.html, 4.1). The log is read once for each `pagesLookedForAtOnce` of them.
  private func pagesOfTheLog(
    _ frames: Range<Int64>, among wanted: ClosedRange<Int64>, ofBytes pageSize: Int64
  ) -> Int64 {
    guard let log = unsafe logThatIsOpen, let methods = unsafe log.pointee.pMethods else {
      return 0
    }
    let (bytesOfTheLogsHeader, bytesOfAFramesHeader) = (Int64(32), Int64(24))
    var number = [UInt8](repeating: 0, count: 4)
    var count: Int64 = 0
    for first in stride(
      from: wanted.lowerBound, through: wanted.upperBound, by: Self.pagesLookedForAtOnce)
    {
      let left = wanted.upperBound - first + 1
      var isFound = [Bool](repeating: false, count: min(Int(left), Self.pagesLookedForAtOnce))
      for frame in frames {
        let place = bytesOfTheLogsHeader + frame * (bytesOfAFramesHeader + pageSize)
        // a frame that is gone from a log that was cut holds no page
        guard unsafe methods.pointee.xRead(log, &number, 4, place) == SQLITE_OK else { continue }
        let page = number.reduce(Int64(0)) { $0 << 8 | Int64($1) }
        guard isFound.indices.contains(Int(page - first)), !isFound[Int(page - first)] else {
          continue
        }
        isFound[Int(page - first)] = true
        count += 1
      }
    }
    return count
  }

  /// The answer of a PRAGMA of the package's own that is always one.
  private func wholeNumber(_ sql: String) throws(SQLiteError) -> Int64 {
    let answer = try answerOfOwn(sql)[0]
    guard let number = Int64(answer) else {
      fatalError(
        "a fault of OneSQLite: its own statement `\(sql)` answered \(answer), wanted a whole number; look at what the SQLite carried answers to it"
      )
    }
    return number
  }

  /// SQLITE_IOERR_SHORT_READ, a macro Swift is not given.
  private static let shortRead = SQLITE_IOERR | (2 << 8)

  /// Of an error that a statement of the package's own, with no more than a text bound, can throw.
  private static func failure(of error: SQLiteError) -> SQLiteFailure {
    switch error {
    case .busy(let cause), .constraint(let cause), .failed(let cause): return cause
    default:
      fatalError(
        "a fault of OneSQLite: a statement of its own threw what none of SQLite's failures is: \(error); look at Connection.vacuum(into:)"
      )
    }
  }

  /// SQLite's TRUNCATE holds the write lock while it waits, through the busy handler, for the reads under way: no write
  /// adds to the log meanwhile, and a read that starts once the log is copied reads the file alone, so the wait ends
  /// with the reads that were there. Through the C call, as its PRAGMA tells a log held back in a row, with no error.
  func emptyWriteAheadLog() throws(SQLiteError) {
    let lost = try lostFiles()
    guard lost.isEmpty else { throw .filesAreLost(lost, log: ownLog) }
    func notEmptied(_ code: Int32, _ message: String) -> SQLiteFailure {
      SQLiteFailure(
        code: code & 0xff, extendedCode: code, message: message, sql: "", step: .emptyWriteAheadLog,
        busyTimeout: busyWait.timeout, log: ownLog)
    }
    let wait = "for the whole wait of \(busyWait.timeout)"
    var frames: Int32 = 0
    let code = unsafe sqlite3_wal_checkpoint_v2(
      handle, "main", SQLITE_CHECKPOINT_TRUNCATE, &frames, nil)
    if code & 0xff == SQLITE_BUSY {
      // -1 where the lock of a checkpoint itself was taken, the one lock SQLite does not wait for
      let holder =
        frames < 0
        ? "another connection was copying the log into the file, or recovering the log after a crash, which SQLite does not wait for"
        : "a read under way, of this database or of another connection, or another connection's write held the log \(wait)"
      throw .busy(notEmptied(code, holder))
    }
    guard code == SQLITE_OK else {
      throw Self.naming(.emptyWriteAheadLog, in: failure(code, for: ""))
    }
    // -1 where this connection has no log open, in which case SQLite copies nothing and answers SQLITE_OK
    guard frames == 0 else {
      fatalError(
        "a fault of OneSQLite: db.emptyWriteAheadLog() found \(frames) as the frames left in the log, wanted 0: the open refuses a file that is not in WAL once its writer has read, which holds the lock from then on that keeps the mode; look in Connection.init at what the SQLite carried does with that lock"
      )
    }
    let synced = syncLog()
    guard synced == SQLITE_OK else {
      throw .failed(notEmptied(synced, unsafe String(cString: sqlite3_errstr(synced))))
    }
  }

  /// SQLite leaves the cut of the log to the sync of a later write: a power cut before that would bring the old log back.
  private func syncLog() -> Int32 {
    guard let log = unsafe logThatIsOpen, let sync = unsafe log.pointee.pMethods.pointee.xSync
    else {
      fatalError(
        "a fault of OneSQLite: db.emptyWriteAheadLog() cut the write-ahead log, and SQLite then gave no open file of it to sync; look at what the SQLite carried answers to SQLITE_FCNTL_JOURNAL_POINTER"
      )
    }
    // the kind of sync a commit has
    return unsafe sync(log, SQLITE_SYNC_NORMAL)
  }

  /// Its failure holds `sql`, for a crash's words; one that reaches a caller loses it in `naming`.
  private func runOwn(_ sql: String) throws(SQLiteError) {
    try steppingOwn(sql) { statement throws(SQLiteError) in
      var code = statement.step()
      while code == SQLITE_ROW { code = statement.step() }
      guard code == SQLITE_DONE else { throw failure(code, for: sql) }
    }
  }

  /// The answer of `own`, a statement of the package's run inside the call of `sql`, a caller's: a failure names `sql`.
  func answerOfOwn(_ own: String, binding value: SQLiteValue? = nil, inCallOf sql: String)
    throws(SQLiteError) -> [String]
  {
    do throws(SQLiteError) {
      return try answerOfOwn(own, binding: value)
    } catch {
      throw Self.naming(.statement, sql: sql, in: error)
    }
  }

  private func answerOfOwn(_ sql: String, binding value: SQLiteValue? = nil)
    throws(SQLiteError) -> [String]
  {
    try steppingOwn(sql, binding: value) { statement throws(SQLiteError) in
      let code = statement.step()
      // a PRAGMA that answers nothing is the package's mistake, not SQLite's failure
      guard code == SQLITE_ROW || code == SQLITE_DONE else { throw failure(code, for: sql) }
      guard code == SQLITE_ROW else {
        fatalError(
          "a fault of OneSQLite: its own statement `\(sql)` ended with no row, wanted one; look at what the SQLite carried answers to it"
        )
      }
      return try (0..<statement.columnCount).map { column throws(SQLiteError) in
        guard !statement.isNull(at: column) else {
          fatalError(
            "a fault of OneSQLite: its own statement `\(sql)` answered NULL in column \(column), wanted a value; look at what the SQLite carried answers to it"
          )
        }
        guard let text = statement.text(at: column) else {
          throw failure(SQLITE_NOMEM, for: sql)
        }
        return text
      }
    }
  }

  /// The rows of `sql`, a statement of the package's own. A name of the schema is read as bytes, CAST(… AS BLOB): a file
  /// that another program wrote may hold one that is not UTF-8.
  private func rowsOfOwn(_ sql: String, binding value: SQLiteValue? = nil)
    throws(SQLiteError) -> [SQLiteRow]
  {
    try steppingOwn(sql, binding: value) { statement throws(SQLiteError) in
      try rowsLeft(in: statement, sql: sql, atMostOne: false)
    }
  }

  func rollbackIfOpen() {
    // also where SQLite has rolled back by itself: the schema's version went back too, and the next change of the schema
    // gives the same number to another one
    insertions = [:]
    statementNotes?.transactionEnded()
    guard isInTransaction else { return }
    // a ROLLBACK's own failure still ends the transaction; one that did not would hand the next call an open one
    var refusal = ""
    do { try runOwn("ROLLBACK") } catch { refusal = ", which failed: \(error)" }
    guard !isInTransaction else {
      fatalError(
        "SQLite kept a transaction open after OneSQLite's ROLLBACK\(refusal.isEmpty ? ", which it answered with no error" : refusal): stopped here, as the next call on this connection would run inside that transaction; nothing of it is committed"
      )
    }
  }

  /// Before the transaction of a `writeWithoutForeignKeys`. Inside one SQLite leaves the keys enforced and says nothing
  /// (https://sqlite.org/pragma.html#pragma_foreign_keys), and the DROP of a table in the body would delete the rows that
  /// refer to it by CASCADE, in silence: so it is read back, and crashes where they are enforced still. No call of this package
  /// leaves a transaction open on its connection, so that is a fault of the package's own.
  func stopEnforcingForeignKeys() throws(SQLiteError) {
    try control("PRAGMA foreign_keys = OFF", during: .beginWrite)
    let state = try pragma("PRAGMA foreign_keys", during: .beginWrite)
    guard state == "0" else {
      fatalError(
        "a fault of OneSQLite: SQLite left foreign keys enforced for db.writeWithoutForeignKeys: PRAGMA foreign_keys answers \(state) after it was set OFF, wanted 0: stopped here, before its body ran, as a DROP in it would delete the rows that refer to the table; look at what left a transaction open on the writer's connection, inside which SQLite does not change it"
      )
    }
  }

  /// Crashes where SQLite does not turn enforcement back on: the connection would take every later broken reference
  /// in silence.
  func enforceForeignKeys() {
    let state: String
    do {
      try runOwn("PRAGMA foreign_keys = ON")
      state = try answerOfOwn("PRAGMA foreign_keys")[0]
    } catch {
      fatalError(
        "SQLite did not turn foreign keys back on after db.writeWithoutForeignKeys: \(error): stopped here, as every later write would take a broken reference in silence; no write is left open: it was committed, was rolled back whole or never began"
      )
    }
    guard state == "1" else {
      fatalError(
        "SQLite left foreign keys off after db.writeWithoutForeignKeys: PRAGMA foreign_keys answers \(state) after it was set ON, wanted 1: stopped here, as every later write would take a broken reference in silence; no write is left open: it was committed, was rolled back whole or never began"
      )
    }
  }

  func foreignKeyViolations() throws(SQLiteError) -> [SQLiteForeignKeyViolation] {
    // ordered: SQLite checks the tables in the order its hash of their names gives; as bytes, so that a name that is
    // not UTF-8, which another program gave, is told with its broken characters replaced and not refused
    let sql =
      "SELECT CAST(\"table\" AS BLOB) AS \"table\", \"rowid\", CAST(\"parent\" AS BLOB) AS \"parent\" FROM pragma_foreign_key_check ORDER BY \"table\", \"rowid\" LIMIT \(SQLiteForeignKeyViolation.listLimit)"
    do throws(SQLiteError) {
      return try rowsOfOwn(sql).map { row throws(SQLiteError) in
        SQLiteForeignKeyViolation(
          table: name(try row["table"]), rowID: try row["rowid"], parent: name(try row["parent"]))
      }
    } catch {
      throw Self.naming(.foreignKeyCheck, in: error)
    }
  }

  enum Executed: Equatable {
    case changed(Int)
    case madeTemporary
  }

  func execute(_ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String])
    throws(SQLiteError) -> Executed
  {
    let before = unsafe sqlite3_total_changes64(handle)
    let parsed = try keptStatement(for: sql, pieces: pieces)
    let statement = parsed.statement
    var noted: StatementNotes.Run?
    defer { noting(noted, of: statement) { statement.resetAndClearBindings() } }
    guard !parsed.returnsRows else {
      throw .wrongCall(sql: sql, returnsRows: true)
    }
    try refuseAWriteOfWhatIsRead(by: parsed, of: sql, named: sql)
    noted = try bind(binds, of: pieces, to: statement, sql: sql)
    let code = noting(noted, of: statement) { statement.step() }
    guard code == SQLITE_DONE else { throw failureReadingForeignKeys(code, for: sql) }
    // written `temp.name` with no TEMP, a table, a view or a trigger is made temporary and the authorizer is told
    // of an ordinary one: what the statement left in the temporary schema shows it
    if parsed.makesSchema {
      let found = try answerOfOwn("SELECT count(*) FROM sqlite_temp_schema", inCallOf: sql)
      if found[0] != "0" { return .madeTemporary }
    }
    guard parsed.writesRows else { return .changed(0) }
    // SQLite's count stays an earlier statement's after one that changed nothing: such a one leaves the total as it was
    return unsafe .changed(
      sqlite3_total_changes64(handle) == before ? 0 : Int(sqlite3_changes64(handle)))
  }

  /// `named`: the statement its errors name, `insert`'s caller's where `sql` has the RETURNING it added.
  func rows(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String],
    named: String? = nil,
    readOnly: Bool,
    atMostOne: Bool,
    oneColumn: Bool
  ) throws(SQLiteError) -> [SQLiteRow] {
    var parsed = try statementOfRows(sql, pieces: pieces, named: named ?? sql, readOnly: readOnly)
    if oneColumn { parsed = try ofOneColumn(parsed, sql: sql, pieces: pieces) }
    let statement = parsed.statement
    var noted: StatementNotes.Run?
    defer { noting(noted, of: statement) { statement.resetAndClearBindings() } }
    noted = try bind(binds, of: pieces, to: statement, sql: named ?? sql)
    return try rowsLeft(
      in: statement, sql: named ?? sql, noted: noted, atMostOne: atMostOne, oneColumn: oneColumn)
  }

  /// Gives `body` one row after the other and keeps none. `body` may run other statements on this connection meanwhile.
  func forEachRow(
    _ sql: String, binding binds: [(any SQLiteConvertible)?], pieces: [String], readOnly: Bool,
    _ body: (SQLiteRow) throws -> Void
  ) throws {
    let parsed = try statementOfRows(sql, pieces: pieces, named: sql, readOnly: readOnly)
    let statement = parsed.statement
    // no longer among the kept ones while it gives rows: a call of the same text in `body` prepares one of its own, and none
    // that `body` runs drops this one as the one used longest ago
    let exact = ExactText(sql)
    kept[exact] = nil
    var noted: StatementNotes.Run?
    defer {
      noting(noted, of: statement) { statement.resetAndClearBindings() }
      if kept[exact] == nil { keep(parsed, for: exact) } else { unsafe statement.finalize() }
    }
    noted = try bind(binds, of: pieces, to: statement, sql: sql)
    // SQLite has made every change of a statement that writes before it gives the first row, and keeps the rows apart
    let readsAsItGoes = !statement.writes
    if readsAsItGoes { readsUnderWay.append(ReadUnderWay(sql: sql)) }
    defer { if readsAsItGoes { readsUnderWay.removeLast() } }
    var giving = GivingRows(
      statement: statement, sql: sql, noted: noted, atMostOne: false, oneColumn: false)
    while let row = try nextRow(&giving) {
      try body(row)
      try refuseAfterTheLimitOrARollback(sql)
    }
  }

  /// A `forEachRow` whose statement reads the tables as it gives their rows.
  private struct ReadUnderWay {
    let sql: String
    /// What its statement reads by its parse. Nil until its closure writes, and again once it changed the schema.
    var parsed: ParseReport?
    /// The writes of its closure that were found to change no table that it reads, so that one in a loop is parsed for it once.
    var writesElsewhere: Set<ExactText> = []
  }
  private var readsUnderWay: [ReadUnderWay] = []

  /// Whether SQLite gives a row that was written to a table while it reads the table is undefined (https://sqlite.org/isolation.html),
  /// and rows inserted at its end can come for ever. By the tables alone, the writes of triggers and of foreign keys' actions
  /// included. Every write where a PRAGMA gives the rows: `PRAGMA foreign_key_check` reads the tables as it goes, and SQLite
  /// names none of them.
  private func refuseAWriteOfWhatIsRead(by parsed: Parsed, of sql: String, named: String)
    throws(SQLiteError)
  {
    guard !readsUnderWay.isEmpty, let firstWrite = parsed.firstWrite, !parsed.statement.isExplain
    else { return }
    let exact = ExactText(sql)
    for n in readsUnderWay.indices where !readsUnderWay[n].writesElsewhere.contains(exact) {
      let reading = readsUnderWay[n]
      let reads: ParseReport
      if let known = reading.parsed { reads = known } else { reads = try touched(by: reading.sql) }
      let report = try touched(by: sql)
      if let table = report.tableToName(where: {
        reads.isPragma || reads.tablesRead.contains(FoldedName($0))
      }) {
        throw .writeOfWhatIsRead(
          sql: named, table: reads.isPragma ? nil : String(decoding: table, as: UTF8.self),
          readBy: reading.sql)
      }
      readsUnderWay[n].parsed = reads
      if readsUnderWay[n].writesElsewhere.count >= Self.keptLimit {
        readsUnderWay[n].writesElsewhere = []
      }
      readsUnderWay[n].writesElsewhere.insert(exact)
    }
    guard Parsed.tablesOfTheSchema.contains(firstWrite.table) else { return }
    // it may give a view other tables, or a table a trigger
    for n in readsUnderWay.indices {
      readsUnderWay[n].parsed = nil
      readsUnderWay[n].writesElsewhere = []
    }
  }

  private func touched(by sql: String) throws(SQLiteError) -> ParseReport {
    let (code, parsed, _, report) = sql.withCString {
      unsafe parse($0, as: .body, keepingWritesAndReads: true)
    }
    guard code == SQLITE_OK else { throw failure(code, for: sql) }
    unsafe parsed?.finalize()
    return report
  }

  /// The kept statement of a call that reads rows, with each refusal of one that comes before its values are bound.
  private func statementOfRows(
    _ sql: String, pieces: [String], named: String, readOnly: Bool
  ) throws(SQLiteError) -> Parsed {
    let parsed: Parsed
    do throws(SQLiteError) {
      parsed = try keptStatement(for: sql, pieces: pieces)
    } catch {
      throw Self.naming(.statement, sql: named, in: error)
    }
    // SQLite calls the EXPLAIN of a write a write, though it runs nothing of it
    if readOnly && parsed.statement.writes && !parsed.statement.isExplain {
      throw .writeInRead(sql: named)
    }
    guard parsed.returnsRows else {
      throw .wrongCall(sql: named, returnsRows: false)
    }
    try refuseAWriteOfWhatIsRead(by: parsed, of: sql, named: named)
    return parsed
  }

  private func rowsLeft(
    in statement: Statement, sql: String, noted: StatementNotes.Run? = nil, atMostOne: Bool,
    oneColumn: Bool = false
  ) throws(SQLiteError) -> [SQLiteRow] {
    var giving = GivingRows(
      statement: statement, sql: sql, noted: noted, atMostOne: atMostOne, oneColumn: oneColumn)
    var rows: [SQLiteRow] = []
    while let row = try nextRow(&giving) { rows.append(row) }
    return rows
  }

  /// A statement whose values are bound, and what its call wants of its rows.
  private struct GivingRows {
    let statement: Statement
    let sql: String
    /// Where its steps count, for a test that asks: nil of a statement of the package's own.
    let noted: StatementNotes.Run?
    let atMostOne: Bool
    let oneColumn: Bool
    /// Nil until the first row came.
    var columns: Columns?
  }

  /// The next row, or nil after the last: every call that reads rows takes them here.
  private func nextRow(_ giving: inout GivingRows) throws(SQLiteError) -> SQLiteRow? {
    let (statement, sql) = (giving.statement, giving.sql)
    let code = noting(giving.noted, of: statement) { statement.step() }
    // with no row too: the step has prepared a kept statement again where the schema changed since
    if giving.oneColumn, giving.columns == nil, code == SQLITE_DONE || code == SQLITE_ROW,
      statement.columnCount != 1
    {
      throw .notOneColumn(sql: sql, columns: statement.columnNames)
    }
    if code == SQLITE_DONE { return nil }
    guard code == SQLITE_ROW else { throw failureReadingForeignKeys(code, for: sql) }
    if giving.atMostOne && giving.columns != nil { throw .severalRows(sql: sql) }
    // read once the statement has run: SQLite prepares a kept statement again when the schema changed since, and
    // a `SELECT *` then has the table's columns of now
    let columns = giving.columns ?? Columns(sql: sql, names: statement.columnNames)
    giving.columns = columns
    var values: [SQLiteValue] = []
    for (i, name) in columns.names.enumerated() {
      switch statement.value(at: Int32(i)) {
      case .value(let value): values.append(value)
      case .notUTF8: throw .notUTF8(column: name, sql: sql)
      case .outOfMemory: throw failure(SQLITE_NOMEM, for: sql)
      }
    }
    return SQLiteRow(columns: columns, values: values)
  }

  private func prepare(_ sql: String, as mode: ParseMode) throws(SQLiteError) -> Parsed {
    guard !sql.utf8.contains(0) else { throw .nulInSQL(sql: sql) }
    let prepared: Result<Parsed, SQLiteError> =
      sql.withCString { text in
        let (code, made, end, report) = unsafe parse(text, as: mode)
        guard code == SQLITE_OK else {
          switch report.refusal {
          case .transactionControl: return .failure(.transactionControl(sql: sql))
          case .connectionSetting: return .failure(.connectionSetting(sql: sql))
          case nil: return .failure(failure(code, for: sql))
          }
        }
        guard let statement = made else { return .failure(.noStatement(sql: sql)) }
        // `end` points into `text`, whose last byte is the NUL that ends it: past the statement's `;`, else at the NUL
        let length = unsafe end.map { unsafe $0 - text } ?? sql.utf8.count
        if let end = unsafe end, unsafe end.pointee != 0 {
          let (code, second, _, _) = unsafe parse(end, as: .tail)
          if code != SQLITE_OK || second != nil {
            unsafe second?.finalize()
            unsafe statement.finalize()
            return .failure(.severalStatements(sql: sql))
          }
        }
        return .success(
          Parsed(
            statement: statement, makesSchema: report.makesSchema,
            altersTable: report.alteredTable != nil,
            analyzes: report.analyzes,
            isAnsweredAsPrepared: report.isPragma || statement.isExplain,
            firstWrite: report.firstWrite,
            length: length,
            // the text is looked through only where the statement returns columns: a long INSERT returns none. Not only where it
            // returns one: a statement of two can come down to one, and gain one again
            mayReturnAColumnMore: statement.writes && statement.columnCount > 0
              && SQL.mayReturnTheColumnsOfATable(sql)))
      }
    return try prepared.get()
  }

  private func parse(
    _ text: UnsafePointer<CChar>, as mode: ParseMode, keepingWritesAndReads: Bool = false
  ) -> (code: Int32, statement: Statement?, tail: UnsafePointer<CChar>?, report: ParseReport) {
    authorizer.mode = mode
    authorizer.report = ParseReport()
    authorizer.keepsWritesAndReads = keepingWritesAndReads
    defer {
      authorizer.mode = .body
      authorizer.keepsWritesAndReads = false
    }
    var statement: OpaquePointer?
    var tail: UnsafePointer<CChar>?
    let code = unsafe sqlite3_prepare_v3(handle, text, -1, 0, &statement, &tail)
    return unsafe (code, statement.map { unsafe Statement($0) }, unsafe tail, authorizer.report)
  }

  /// The names of the result's columns.
  func check(_ sql: String, pieces: [String]) throws(SQLiteError) -> [String] {
    // never a kept statement: SQLite parses one of those again only when it is stepped, so a column renamed since
    // would pass
    try readSchemaAsItStands(inCallOf: sql)
    let parsed = try makeStatement(sql, pieces: pieces)
    defer { unsafe parsed.statement.finalize() }
    return parsed.returnsRows ? parsed.statement.columnNames : []
  }

  private func checkParameters(of statement: Statement, sql: String, valueCount: Int)
    throws(SQLiteError)
  {
    switch SQL.parameterFault(names: statement.parameterNames, valueCount: valueCount) {
    case nil: break
    case .valueNotAParameter(let valueNumber):
      throw .valueNotAParameter(sql: sql, valueNumber: valueNumber)
    case .handParameter: throw .handParameter(sql: sql)
    }
  }

  /// The last thing before the first step of each statement of a caller's, and of none of the package's own: so it is noted
  /// here for a test that asks, and what it was noted as is returned. An EXPLAIN runs nothing of its statement.
  private func bind(
    _ binds: [(any SQLiteConvertible)?], of pieces: [String], to statement: Statement, sql: String
  )
    throws(SQLiteError) -> StatementNotes.Run?
  {
    try checkParameters(of: statement, sql: sql, valueCount: binds.count)
    for (i, bind) in binds.enumerated() {
      let value: SQLiteValue
      do throws(DateOutOfRange) {
        value = try bind?.sqliteValue ?? .null
      } catch {
        throw .dateOutOfRange(error.date, sql: sql, valueNumber: i + 1)
      }
      if case .real(let number) = value, number.isNaN {
        throw .notANumber(sql: sql, valueNumber: i + 1)
      }
      let code = statement.bind(value, at: Int32(i + 1))
      guard code == SQLITE_OK else { throw failure(code, for: sql) }
    }
    guard let statementNotes, !statement.isExplain else { return nil }
    return statementNotes.note(sql, pieces: pieces, binds: binds)
  }

  /// The failure of a caller's statement as it ran. One of a foreign key, which SQLite names no further, is given the keys
  /// that the statement can break: it is parsed again, and the schema is read.
  private func failureReadingForeignKeys(_ code: Int32, for sql: String) -> SQLiteError {
    let error = failure(code, for: sql)
    guard case .constraint(let cause) = error, cause.isForeignKeyRefusal else { return error }
    return .constraint(namingForeignKeys(in: cause, of: sql).named)
  }

  /// `cause`, by which a foreign key refused `sql`, with the keys that `sql` can break, or why they are not known. `looks`:
  /// how often what `sql` writes to a table was looked at for it, 0 where they are not known, which says of its cost what no
  /// time does.
  func namingForeignKeys(in cause: SQLiteFailure, of sql: String) -> (
    named: SQLiteFailure, looks: Int
  ) {
    // parsed again: a kept statement's writes are of the schema and the foreign_keys it was first parsed with, and SQLite
    // prepares it again by itself
    let (parsing, parsed, _, report) = sql.withCString {
      unsafe parse($0, as: .body, keepingWritesAndReads: true)
    }
    guard parsing == SQLITE_OK else {
      return (
        cause.namingNoForeignKey(
          because: .statementNotParsed(sqliteFailure(parsing, for: sql).words)), 0
      )
    }
    unsafe parsed?.finalize()
    do throws(SQLiteError) {
      return try naming(foreignKeysBreakableBy: Writes(report.writes), of: sql, in: cause)
    } catch {
      // the caller is told why its statement was refused, and beside it that the keys could not be read
      return (cause.namingNoForeignKey(because: ForeignKeysUnread(readingSchema: error)), 0)
    }
  }

  /// `cause` with the foreign keys that the statement can break: those from or to the table that it writes itself, and apart
  /// from them the rest, each part in the order of the names of the tables that refer.
  private func naming(
    foreignKeysBreakableBy written: Writes, of statement: String, in cause: SQLiteFailure
  ) throws(SQLiteError) -> (named: SQLiteFailure, looks: Int) {
    var written = written
    let schema = try schemaObjects(notingRowsReplacedBy: statement, in: &written)
    var read: [FoldedName: TableColumns] = [:]
    for table in written.tablesOfRowidsSet {
      written.noteWhatRowidIs(in: table, with: try columns(of: table, in: schema, keptIn: &read))
    }
    let keys = try declaredKeys(ofOrTo: &written, in: schema, columnsKeptIn: &read)
    var ofItsTable: [SQLiteForeignKey] = []
    var reached: [SQLiteForeignKey] = []
    for key in DeclaredKey.breakable(among: keys, by: &written, in: schema) {
      if written.isWrittenByTheStatement(key.child.table)
        || written.isWrittenByTheStatement(key.parent.table)
      {
        ofItsTable.append(key.declared)
      } else {
        reached.append(key.declared)
      }
    }
    return (cause.naming(ofTheStatementsTable: ofItsTable, reached: reached), written.looks)
  }

  /// Of the last statement parsed, for a test: whether its first write is known, and how many writes are kept beside.
  struct WritesOfAParse: Equatable {
    let hasFirst: Bool
    let kept: Int
  }
  var writesOfLastParse: WritesOfAParse {
    WritesOfAParse(
      hasFirst: authorizer.report.firstWrite != nil, kept: authorizer.report.writes.count)
  }

  /// How often the statements of the package's own that are kept have run, for a test of what a refusal costs.
  var ownRuns: Int { ownKept.values.reduce(0) { $0 + $1.runs } }

  /// The foreign keys of the tables `written`, and those that refer to one.
  private func declaredKeys(
    ofOrTo written: inout Writes, in schema: SchemaObjects,
    columnsKeptIn read: inout [FoldedName: TableColumns]
  ) throws(SQLiteError) -> [DeclaredKey] {
    let sql = """
      SELECT CAST("child"."name" AS BLOB) AS "table", "list"."seq", CAST("list"."from" AS BLOB) AS "column", \
      CAST("list"."table" AS BLOB) AS "parent", CAST("list"."to" AS BLOB) AS "parentColumn", \
      "list"."on_update" AS "onUpdate", "list"."on_delete" AS "onDelete" \
      FROM "sqlite_schema" AS "child", pragma_foreign_key_list("child"."name") AS "list" WHERE "child"."type" = 'table' \
      ORDER BY "child"."name", "list"."id", "list"."seq"
      """
    // a row for each column of a key, its first with seq 0
    var rowsOfKeys: [[SQLiteRow]] = []
    for row in try rowsOfOwn(sql) {
      if try row["seq"] == 0 { rowsOfKeys.append([]) }
      rowsOfKeys[rowsOfKeys.count - 1].append(row)
    }
    var keys: [DeclaredKey] = []
    for rows in rowsOfKeys {
      let child: Data = try rows[0]["table"]
      let parent: Data = try rows[0]["parent"]
      guard written[FoldedName(child)] != nil || written[FoldedName(parent)] != nil else {
        continue
      }
      let inChild = try columns(of: FoldedName(child), in: schema, keptIn: &read)
      let inParent = try columns(of: FoldedName(parent), in: schema, keptIn: &read)
      let from = try rows.map { row throws(SQLiteError) -> Data in try row["column"] }
      // a key that names no column of its parent refers to the PRIMARY KEY
      let named = try rows.map { row throws(SQLiteError) -> Data? in try row["parentColumn"] }
        .compactMap { $0 }
      let to = named.isEmpty ? inParent.primaryKey : named
      keys.append(
        DeclaredKey(
          declared: SQLiteForeignKey(
            table: name(child), columns: from.map(name), parent: name(parent),
            parentColumns: to.map(name)),
          child: .init(
            table: FoldedName(child), columns: from.map { FoldedName($0) }, found: inChild),
          parent: .init(
            table: FoldedName(parent), columns: to.map { FoldedName($0) }, found: inParent),
          onUpdate: try rows[0]["onUpdate"], onDelete: try rows[0]["onDelete"]))
    }
    return keys
  }

  private func name(_ bytes: Data) -> String { String(decoding: bytes, as: UTF8.self) }

  /// None for a parent that is not there, which SQLite lets a key refer to, and none for a view or a virtual table, as no
  /// key can: SQLite fails to tell the columns of one that is broken, or whose module it does not have. Each table is read
  /// once: many keys may refer to one.
  private func columns(
    of table: FoldedName, in schema: SchemaObjects, keptIn read: inout [FoldedName: TableColumns]
  ) throws(SQLiteError) -> TableColumns {
    if let found = read[table] { return found }
    var found = TableColumns()
    if let rowid = schema.tables[table] {
      found = try columnsOfTable(rowid, isStrict: schema.strict.contains(table))
    }
    read[table] = found
    return found
  }

  private func columnsOfTable(_ rowid: Int64, isStrict: Bool) throws(SQLiteError) -> TableColumns {
    // `hidden` is 2 or 3 for a generated column
    let sql = """
      SELECT CAST("column"."name" AS BLOB) AS "name", CAST("column"."type" AS BLOB) AS "type", "column"."pk", \
      "column"."hidden" >= 2 AS "isGenerated", \
      coalesce("column"."dflt_value", 'NULL') = 'NULL' COLLATE NOCASE AS "isNullLeftOut" \
      FROM "sqlite_schema" AS "made", pragma_table_xinfo("made"."name") AS "column" WHERE "made"."rowid" = ?1 \
      ORDER BY "column"."pk"
      """
    var columns = TableColumns()
    for row in try rowsOfOwn(sql, binding: .integer(rowid)) {
      let told: Data = try row["name"]
      let column = FoldedName(told)
      let declared: Data = try row["type"]
      let type = FoldedName(declared)
      columns.types[column] = ColumnType(
        name: type, isStrictANY: isStrict && type == FoldedName("any".utf8))
      if told.elementsEqual(TableWrites.wordForRowid) { columns.declaresROWID = true }
      if try row["isGenerated"] { columns.generated.insert(column) }
      if try row["isNullLeftOut"] { columns.withNullDefault.insert(column) }
      if try row["pk"] as Int > 0 { columns.primaryKey.append(told) }
    }
    if columns.primaryKey.count == 1 {
      let key = FoldedName(columns.primaryKey[0])
      if columns.types[key]?.name == FoldedName("integer".utf8) { columns.rowid = key }
    }
    return columns
  }

  /// Notes in `written` too the tables whose rows in the way a write to them may delete, for which SQLite asks no leave.
  /// The word REPLACE says so, where it is not the function `replace(…)`. In the statement, or in a trigger of a table
  /// written, it may stand for a write to any of them; in a table's own text for one to that table alone.
  private func schemaObjects(notingRowsReplacedBy statement: String, in written: inout Writes)
    throws(SQLiteError) -> SchemaObjects
  {
    let replace = #/\breplace\b(?!\s*\()/#.ignoresCase().wordBoundaryKind(.simple)
      .matchingSemantics(.unicodeScalar)
    let ignore = #/\bignore\b/#.ignoresCase().wordBoundaryKind(.simple)
      .matchingSemantics(.unicodeScalar)
    let sql = """
      SELECT "rowid", "type" = 'trigger' AS "isTrigger", "rootpage" > 0 AS "rootpage", \
      CAST("tbl_name" AS BLOB) AS "tbl_name", CASE WHEN "sql" LIKE '%replace%' OR "sql" LIKE '%ignore%' \
      THEN CAST("sql" AS BLOB) END AS "sayingReplaceOrIgnore" \
      FROM "sqlite_schema" WHERE "type" IN ('table', 'trigger')
      """
    var schema = SchemaObjects()
    var replacesAnywhere = statement.contains(replace)
    for row in try rowsOfOwn(sql) {
      let named: Data = try row["tbl_name"]
      let table = FoldedName(named)
      let isTrigger: Bool = try row["isTrigger"]
      let text = (try row["sayingReplaceOrIgnore"] as Data?).map(name) ?? ""
      if isTrigger {
        if text.contains(ignore) { schema.ignoring.insert(table) }
      } else if try row["rootpage"] {
        schema.tables[table] = try row["rowid"]
      }
      guard text.contains(replace), written[table] != nil else { continue }
      if isTrigger { replacesAnywhere = true } else { written.noteRowsReplaced(in: table) }
    }
    if replacesAnywhere { written.noteRowsReplaced() }
    let strict =
      "SELECT CAST(\"name\" AS BLOB) AS \"name\" FROM pragma_table_list WHERE \"schema\" = 'main' AND \"strict\""
    for row in try rowsOfOwn(strict) {
      let named: Data = try row["name"]
      schema.strict.insert(FoldedName(named))
    }
    return schema
  }

  private func failure(_ code: Int32, for sql: String) -> SQLiteError {
    if code & 0xff == SQLITE_INTERRUPT, let limit { return stop(limit, at: sql) }
    let failure = sqliteFailure(code, for: sql)
    switch code & 0xff {
    case SQLITE_BUSY: return .busy(failure)
    case SQLITE_CONSTRAINT: return .constraint(failure)
    default: return .failed(failure)
    }
  }

  /// `code` as the call that failed gave it: an extended one, by SQLITE_OPEN_EXRESCODE.
  private func sqliteFailure(_ code: Int32, for sql: String) -> SQLiteFailure {
    SQLiteFailure(
      code: code & 0xff, extendedCode: code,
      message: unsafe String(cString: sqlite3_errmsg(handle)), sql: sql, step: .statement,
      busyTimeout: busyWait.timeout, log: ownLog)
  }
}

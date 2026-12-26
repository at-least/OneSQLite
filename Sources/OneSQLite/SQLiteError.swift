import CSQLite
public import Foundation

public enum SQLiteStep: Hashable, Sendable {
  case statement
  case beginWrite
  case beginRead
  case commit
  case foreignKeyCheck
  case vacuum
  /// The copy of the rebuilt file from the log after `vacuum()`'s VACUUM, which was committed.
  case vacuumCheckpoint
  /// Inside `SQLiteError.busy`, `SQLiteFailure.message` is the package's own words for what held the log.
  case emptyWriteAheadLog
  /// Inside `SQLiteError.cannotWriteCopy`. `SQLiteFailure.message` is SQLite's words, or the package's own with the code
  /// SQLITE_MISUSE (21) for a path that is not taken, SQLITE_CANTOPEN (14) where the system refused the file or its folder, and
  /// SQLITE_IOERR (10): extended 522 where the database's file was emptied or cut and pages are gone, and 1290 where the copy is
  /// whole and stays, and its folder could not be synced.
  case writeCopy
  /// The system did not say how large the database's file is.
  case lostFiles
  case open
  /// The package's own refusal to open: its words in `SQLiteFailure.message`, the code SQLITE_NOTADB (26) where the
  /// file does not begin as a database does, SQLITE_CANTOPEN (14) where the system started no thread for a connection, and
  /// SQLITE_MISUSE (21) otherwise.
  case openCheck

  fileprivate func place(_ sql: String) -> String {
    switch self {
    case .statement: "for \(quoted(sql))"
    case .beginWrite: "while starting the write"
    case .beginRead: "while starting the read"
    case .commit: "at the commit"
    case .foreignKeyCheck: "in the check of every foreign key before the commit"
    case .vacuum: "in vacuum()"
    case .vacuumCheckpoint:
      "in vacuum()'s copy of the rebuilt file from the log, after the rebuild was committed: a later write copies it"
    case .emptyWriteAheadLog:
      "in emptyWriteAheadLog(): the log and the file may still hold what writes removed"
    case .writeCopy: "in writeCopy(to:)"
    case .lostFiles: "in lostFiles()"
    case .open, .openCheck: "while opening the file"
    }
  }
}

public struct SQLiteFailure: Hashable, Sendable {
  public let code: Int32
  public let extendedCode: Int32
  public private(set) var message: String
  /// Empty for every step but `statement`: the package's own statements are not the caller's.
  public private(set) var sql: String
  public private(set) var step: SQLiteStep
  /// Where another connection held a lock (SQLITE_BUSY), the wait of the connection that met it, as its open set it. It
  /// stands here also for the one lock SQLite does not wait for: that of another connection's copy of the log, met by
  /// `emptyWriteAheadLog()`. Nil in any other failure.
  public let busyTimeout: Duration?
  /// Of an open that is refused (`SQLiteError.cannotOpen`): that the log beside the file was deleted meanwhile, or another put in
  /// its place, and what became of the writes in it, which may be in no other place. The words of the failure tell it too, so
  /// only a program with words of its own for a refused open looks here, and says this one's `description` with them.
  ///
  /// A failure with `isNotADatabase` or `isCorrupt` has none, so a program with words of its own for one of these needs none for a
  /// lost log beside it. A reader of the open that reads without the log misses the pages that were in it, so what it says at its
  /// first read says nothing of the file, whatever it is: such an open is refused for the lost log alone, with the code
  /// SQLITE_MISUSE (21). Where the open itself had read the file with that log, and found it damaged or no database, the `writes`
  /// of this say so by `notCopied`. Where the open is refused for a reason that comes from no such read, as that the system did
  /// not open the database's file for a reader or started no thread, the failure has that reason, and this beside it.
  ///
  /// Nil in any other failure, and also where the database's file itself was moved, deleted or replaced during the open, so
  /// it does not say that no log was lost: that file's log may be gone with it, or was moved with it, which the open cannot
  /// tell. Nothing was copied then. The words of the failure say what became of the file, and `filesChangedDuringTheOpen` is true.
  /// Where the file was away only for the moment in which the log was to be copied, this stands here and says by
  /// `SQLiteLostLog.Writes.notCopied` that nothing was copied.
  public private(set) var lostLog: SQLiteLostLog?
  /// Of an open that is refused (`SQLiteError.cannotOpen`): that it saw the database's files change under it. The file, its log
  /// (`-wal`) or its `-shm` file was moved or deleted meanwhile, or another was put in its place, if only for a time, or a link in
  /// the path was pointed elsewhere. It is true wherever `lostLog` is not nil, and also where the file itself was taken, of which
  /// `lostLog` says nothing, and beside every other reason for the refusal. The words of the failure begin with the change, with what is
  /// not to be done now and with the link to the steps, whatever else refused the open: that comes last, for once the steps are taken,
  /// and the `code` is of that. `SQLiteError.addressOfTheSteps` gives the address of these steps.
  ///
  /// **A program that meets true opens nothing at that path again by itself**, neither at once nor when it is started the next
  /// time, and puts no file there: the next open can succeed, by another file or without the last writes, and what is written
  /// then can cost rows that could still be saved. It tells a person, who takes the steps of README's "A file that was replaced
  /// during the open". Those begin with what a program that runs on may have open.
  ///
  /// False does not say that nothing changed, but that the open did not see it:
  /// - An open looks at certain moments, and at its end for the database's file and its log alone. So it does not see what went
  ///   and came back between two looks, and where another reason refused it first it did not look at a link or at the `-shm` file.
  /// - One that is refused before SQLite has the file open for its writer, as for a wrong path, compares no file with another. So
  ///   it says nothing of a file that its first look had found at the path, and that was gone, or had a folder in its place, when
  ///   SQLite came to open it.
  /// - What was written into a file in its place, as by `cp`, is no change that it looks for. Nor is another journal mode, in
  ///   which another program put the file meanwhile: no row is lost by that.
  /// - What was lost before the open began it cannot see. By the `extendedCode` 522 an open can tell of such a loss:
  ///   `SQLiteError.cannotOpen` says of which.
  ///
  /// It is false in every failure that is not of an open. Four errors of an open have no failure, and so say nothing of this,
  /// also where the file went during the open. `SQLiteError.noFile`, `emptyFile` and `logWithoutDatabase` each ask a program to
  /// stop and to tell a person by themselves. `fileExists`, of an open as `.mustBeNew`, has met a file and opened none.
  public private(set) var filesChangedDuringTheOpen: Bool
  /// Where a foreign key refused a statement, those that can have: SQLite does not say which it was. They are told from
  /// the schema alone, by what the statement, its triggers and the keys' own actions can write, so the one that refused
  /// can be missing, and one that no row broke may stand among them. Often one is named. README says how to learn which
  /// row it was, under "SQLite does not say which foreign key refused a statement". These are named:
  /// - a key whose columns are set, or whose table is inserted into, also where the INSERT leaves the key's column out;
  /// - a key that is DEFERRABLE INITIALLY DEFERRED, which only a commit is refused for unless its action is RESTRICT;
  /// - a key to rows that go, or whose columns referred to are set, with NO ACTION or RESTRICT;
  /// - such a key with CASCADE, SET NULL or SET DEFAULT too, unless the schema shows that the action mends every row
  ///   that refers, which it does where all of these hold:
  ///   - the action deletes the rows, leaves a NULL in the key, or by ON UPDATE CASCADE sets columns declared with the
  ///     types of those referred to, ANY being one type in STRICT tables and another in the rest,
  ///   - no trigger of the table that refers holds the word IGNORE,
  ///   - neither the statement nor a trigger sets the PRIMARY KEY or the rowid of that table, and no other key's action
  ///     gives a value to it,
  ///   - neither the statement nor a trigger updates that table where a REPLACE may delete rows of it,
  ///   - what is referred to only goes, by a DELETE, a DROP TABLE, a REPLACE or an action that sets NULL, or it is
  ///     changed by one alone: by the statement, by one trigger, or by the action of one key of which the same holds;
  /// - a key of a table to itself, where anything but its own action updates that table and sets a column of any key from
  ///   it or to it: SQLite then looks the key up again, and refuses a row whose reference was broken before.
  ///
  /// Four things are taken for more than they may be, as neither SQLite nor the package tells them apart:
  /// - the word REPLACE, in the statement, in a trigger of a table written or in the table's own text, is taken to
  ///   delete rows of each table that the statement and its triggers write, or of that table, though it is a name or a
  ///   value there or belongs to another write;
  /// - an UPDATE of any column of a table is taken to set each generated one, where a key holds it or refers to it;
  /// - a column that an action sets in the very table that the statement updates or inserts into is taken for one that
  ///   the statement sets too, so that the key of that action is named, and a key to that column, as changed by two;
  /// - where a table has an INTEGER PRIMARY KEY and a column named ROWID, in capitals, an UPDATE that sets that column,
  ///   or the rowid by its name oid or _rowid_, is taken to set both.
  ///
  /// First stand the keys from or to the table that the statement itself writes, which for a DROP TABLE is the table
  /// dropped; then the others, each from or to a table that only its triggers or the keys' actions write. Within each part
  /// they stand by the names of the tables that refer. The first is not said to be the one that refused: any of them can be.
  ///
  /// Empty for any other failure; for a commit refused for a key that is DEFERRABLE INITIALLY DEFERRED, whose words say
  /// how to see the rows; where the schema shows none that the statement can break; and where they could not be told. In
  /// the last two the error's words say so, with what to do or why.
  ///
  /// - Complexity: O(n) in the keys.
  public var foreignKeys: [SQLiteForeignKey] {
    foreignKeysOfTheStatementsTable + foreignKeysReached
  }
  private var foreignKeysOfTheStatementsTable: [SQLiteForeignKey] = []
  private var foreignKeysReached: [SQLiteForeignKey] = []
  /// Why `foreignKeys` could not be told; nil where they were, or had not to be.
  private(set) var foreignKeysUnread: ForeignKeysUnread?

  /// The path of the log of the database, for the words of `SQLiteError.failed` and of `cannotWriteCopy`, which hold no path of
  /// it. Nil where SQLite makes the name of no file of the path that was to be opened.
  private let log: String?

  /// The steps that `message` leads to where it is the package's own words, and nil where it is SQLite's or the system's.
  private var stepsOfTheMessage: ReadmeSteps?
  fileprivate var ownWords: Words { Words(message, steps: stepsOfTheMessage) }

  /// Whether the words of an open that was refused say what to do by themselves, so that none is added by the code.
  fileprivate private(set) var sayWhatToDo = false

  /// `busyTimeout` is the connection's wait, whatever the code, so that none of the code SQLITE_BUSY is made without it.
  init(
    code: Int32, extendedCode: Int32, message: String, sql: String, step: SQLiteStep,
    busyTimeout: Duration, log: String?, lostLog: SQLiteLostLog? = nil,
    filesChangedDuringTheOpen: Bool = false, stepsOfTheMessage: ReadmeSteps? = nil
  ) {
    self.code = code
    self.extendedCode = extendedCode
    self.message = message
    self.sql = sql
    self.step = step
    self.busyTimeout = code == SQLITE_BUSY ? busyTimeout : nil
    self.log = log
    self.stepsOfTheMessage = stepsOfTheMessage
    self.lostLog = lostLog
    self.filesChangedDuringTheOpen = filesChangedDuringTheOpen || lostLog != nil
  }

  /// How long the lock was held at least, to stand after what held it.
  fileprivate var throughTheWait: String {
    if let busyTimeout { return " for the whole wait of \(busyTimeout)" }
    // the package makes none, but any code can put another error's failure in `SQLiteError.busy`
    return " for a wait it does not hold, as its code is \(code) and not SQLITE_BUSY (5)"
  }

  /// A failure of a statement of the package's own, as its caller is told it.
  func told(as step: SQLiteStep, sql: String) -> SQLiteFailure {
    var told = self
    told.step = step
    told.sql = sql
    return told
  }

  /// As the failure of an open that saw its files change, beside what this one says. `words`, of the change, come first, with what is
  /// not to be done now and the steps, and this failure's own come last: they can be long, and a log can cut the words, and what they
  /// say to do is not for now. Of a file that is no database they would lead to other steps, for the file that was there before.
  func ofAnOpenWhoseFilesChanged(saying words: Words, lostLog: SQLiteLostLog?) -> SQLiteFailure {
    let own: Words = isNotADatabase ? "the file that it had opened holds no database" : ownWords
    let words: Words =
      "\(words). What else refused the open, to be seen to once the steps are taken: \(own)"
    var told = self
    told.message = words.text
    told.stepsOfTheMessage = words.steps
    told.lostLog = lostLog
    told.filesChangedDuringTheOpen = true
    return told
  }

  func adding(_ lostLog: SQLiteLostLog) -> SQLiteFailure {
    ofAnOpenWhoseFilesChanged(saying: lostLog.words, lostLog: lostLog)
  }

  func withWordsThatSayWhatToDo() -> SQLiteFailure {
    var told = self
    told.sayWhatToDo = true
    return told
  }

  func adding(_ words: String) -> SQLiteFailure {
    var told = self
    told.message += words
    return told
  }

  func naming(
    ofTheStatementsTable: [SQLiteForeignKey], reached: [SQLiteForeignKey]
  ) -> SQLiteFailure {
    var named = self
    named.foreignKeysOfTheStatementsTable = ofTheStatementsTable
    named.foreignKeysReached = reached
    return named
  }

  func namingNoForeignKey(because unread: ForeignKeysUnread) -> SQLiteFailure {
    var unnamed = self
    unnamed.foreignKeysUnread = unread
    return unnamed
  }

  /// The file is of another kind (SQLITE_NOTADB): found by the open, inside `SQLiteError.cannotOpen`, or inside `failed`
  /// where the file was overwritten since. False of an empty file: `.mustExist` refuses one by `SQLiteError.emptyFile`.
  /// False also of a folder, a pipe and a device, which `.mustExist` and `.madeIfMissing` refuse by `cannotOpen` with the code 21.
  public var isNotADatabase: Bool { code == SQLITE_NOTADB }
  /// The file is a database whose pages contradict each other (SQLITE_CORRUPT): found by the open or by any later
  /// statement that reads them, so inside `cannotOpen` or `failed`, or inside `cannotWriteCopy` where a copy met them. True also
  /// where a full-text index does not fit the table that has its texts, with the `extendedCode` 267: the file may be whole then,
  /// and the error's words say how to find out.
  public var isCorrupt: Bool { code == SQLITE_CORRUPT }
  /// A foreign key refused a statement, or a commit: that of a key that is deferred, whose failure has the step `commit`. It
  /// is inside `SQLiteError.constraint`. The code does not say so in every case: where a key with RESTRICT refuses the change
  /// of the row referred to, SQLite gives 1811, a trigger's. To every other refusal by a key it gives 787, also to that of a row
  /// which refers to nothing under the same key. It goes by SQLite's words, so a trigger that raises those very words, `FOREIGN KEY
  /// constraint failed`, is taken for a key. The rows that `writeWithoutForeignKeys` finds at its end are no failure of
  /// SQLite's, but `SQLiteError.foreignKeyViolations`.
  public var isForeignKeyRefusal: Bool { message == "FOREIGN KEY constraint failed" }
}

/// A foreign key the schema declares: `columns` of `table` refer to `parentColumns` of `parent`.
public struct SQLiteForeignKey: Hashable, Sendable {
  public let table: String
  public let columns: [String]
  public let parent: String
  public let parentColumns: [String]
}

public struct SQLiteForeignKeyViolation: Hashable, Sendable {
  public let table: String
  /// Nil in a WITHOUT ROWID table.
  public let rowID: Int64?
  public let parent: String

  static let listLimit = 100
}

/// Where an INSERT went whose rowid `insert` cannot give back.
public enum SQLiteInsertTarget: Hashable, Sendable {
  case withoutRowid
  /// The row a view's trigger makes is not the statement's own.
  case view
  /// A virtual table's RETURNING gives -1 for a rowid SQLite chose.
  case virtual
  /// Columns named rowid, _rowid_ and oid, which hide the rowid from a RETURNING.
  case rowidNamesTaken
}

/// A body's own errors pass through `read` and `write` as they are.
///
/// It is a `LocalizedError` for a program's log, and not for a screen: without that `localizedDescription` gives a number, by which
/// nobody who reads the log can tell what happened. `errorDescription` says for whom the words are.
public enum SQLiteError: Error, Hashable, Sendable, CustomStringConvertible, LocalizedError {
  case busy(SQLiteFailure)
  case constraint(SQLiteFailure)
  case failed(SQLiteFailure)
  case noStatement(sql: String)
  case severalStatements(sql: String)
  case transactionControl(sql: String)
  case connectionSetting(sql: String)
  case nulInSQL(sql: String)
  case notANumber(sql: String, valueNumber: Int)
  case handParameter(sql: String)
  case valueNotAParameter(sql: String, valueNumber: Int)
  case valueOrdersNothing(sql: String, valueNumber: Int)
  /// A list in parentheses beside an operator that takes one value there, where SQLite would use its first element alone and
  /// an empty list as NULL:
  /// - right after `=`, `==`, `<>`, `!=`, `<`, `>`, `<=`, `>=`, `IS`, `IS NOT`, `IS DISTINCT FROM`, `IS NOT DISTINCT FROM`,
  ///   `LIKE`, `GLOB`, `MATCH`, `ESCAPE`, `BETWEEN` or `AND`, whatever else stands after the list: `= (\(ids)) + 1` too;
  /// - right before one of these but `ESCAPE` and `AND`, or before `IN`, or the `NOT` of one, as `(\(ids)) = "x"`, whatever other operator
  ///   stands before the list: `1 + (\(ids)) = "x"` too.
  ///
  /// The fix is the same for both: the list to the right of an `IN`, as `"x" IN (\(ids))`.
  ///
  /// `(\(ids)) IS NULL`, and each other test for NULL, asks whether the list is empty, and is taken, after an `AND` too. The NULL
  /// may stand in parentheses, with nothing else in them: `(\(ids)) IS (NULL OR 1)` compares with 1, and is refused. Taken is also a
  /// list that what stands before it takes whole, as an `IN`, an `EXISTS`, a `FROM` or the name of a function, also where a
  /// comparison follows it: `"x" IN (\(ids)) = 1`. And so is one beside no other operator than `+`, `||`, `OR`, `->` or another
  /// that is not named here. Refused is also the SELECT that a list is written as, where the caller wrote it by hand:
  /// `= (SELECT "value" FROM json_each(\(json)))`. One that means the first element ends it with `LIMIT 1`, which is taken.
  case listTakenForOneValue(sql: String, valueNumber: Int)
  case wrongCall(sql: String, returnsRows: Bool)
  case writeInRead(sql: String)
  case severalRows(sql: String)
  /// From `tx.oneValue` alone: `tx.value` gives nil there.
  case noRow(sql: String)
  /// A NULL in the one row, as `max()` and `sum()` give over no rows. From `tx.oneValue` alone: `tx.value` gives nil there.
  case noValue(column: String, sql: String, wanted: String)
  /// A write inside the closure of `tx.forEachRow` to a table that the closure's rows come from, by the statement itself, a
  /// trigger or a foreign key's action. Also an ALTER TABLE of it, and the DROP of a view among them. Nothing of it ran.
  ///
  /// Where the statement writes several tables that are read, `table` is the one that it names itself if that is one of them, and
  /// else the first by the bytes of its name. `table` is nil where a PRAGMA gives the rows, as `PRAGMA foreign_key_check` does:
  /// every write is refused then, as SQLite does not say which tables a PRAGMA reads.
  case writeOfWhatIsRead(sql: String, table: String?, readBy: String)
  case notOneColumn(sql: String, columns: [String])
  case nothingInserted(sql: String)
  case notAnInsert(sql: String)
  case insertWithoutRowid(sql: String, table: SQLiteInsertTarget)
  case notUTF8(column: String, sql: String)
  case noSuchColumn(column: String, sql: String, columns: [String])
  case ambiguousColumn(column: String, sql: String)
  case mismatch(column: String, sql: String, wanted: String, found: SQLiteValue)
  case dateOutOfRange(Date, sql: String, valueNumber: Int)
  case transactionEnded
  case closed
  /// `sql` is nil when the body never ran: the whole limit went by waiting for a reader, or for another program's lock on
  /// the file as the read started.
  case timedOut(sql: String?, limit: Duration)
  /// `sql` is nil when the body returned and there was nothing left to commit.
  case rolledBack(sql: String?)
  case foreignKeyViolations([SQLiteForeignKeyViolation])
  /// No file is at `path`, opened as `.mustExist`, or `path` is a link whose target is missing. A database that was there may
  /// be open in a program still: a program that catches this stops and tells its user, and makes a new one by itself only
  /// where it is sure that no database it needs was at that path. The steps stand in README alone, under "An empty file without
  /// a log", which the error's words link to.
  ///
  /// Before a program is given the new path of a database that was moved or renamed, the steps of README's "Before you open a
  /// database that was moved" are taken.
  ///
  /// `log` is where the log of the database would stand, worked out as that of `logWithoutDatabase`: beside the target where
  /// `path` is a link. It is what README's steps call `L`, and without its `-wal` it is the path that they call `F`. The open
  /// looked there once it had found no file, and saw no log with bytes, which is refused as `logWithoutDatabase`. A program that
  /// has the database open can write one at any moment since, with rows that are in no other file: a log at `log` is never
  /// deleted unread. Nil where SQLite makes the name of no file of `path`: here that is a path which leads through a file,
  /// where a folder has to be.
  case noFile(path: String, log: String?)
  /// A file with no bytes, opened as `.mustExist`, or with the one byte `S`, which SQLite writes into an empty file on a FAT
  /// or exFAT volume on an Apple system, and takes for none; as `.mustBeNew`, a file of that byte is `fileExists`, beside a
  /// log too. What it can be README lists under "An empty file without a log", and nothing tells which it is. One whose first
  /// start was cut short, beside the journal (`-journal`) of that, has bytes until the open itself takes it back to none.
  ///
  /// So a program that catches this stops and tells its user, and tries the open again only once the steps are taken: the
  /// refusal can end by itself, with rows lost, as README says above the steps. It does not delete the file, which can be
  /// the one that another process is making its database in now. It opens the file as `.madeIfMissing` by itself only where it
  /// is sure that no database it needs was at that path: that open makes a new, empty database there and deletes a journal
  /// beside it. This refusal leaves the journal as it is where the file had no bytes; where it took the file back to none,
  /// SQLite has deleted it, and a log that stood there.
  ///
  /// The journal beside a file with no bytes holds no row of a database written in WAL alone, as each of this package's is: only
  /// the making of the file and its change to WAL are journaled. Of one that another program writes in another journal mode it
  /// holds rows where that program was stopped in a transaction: those of the pages that the transaction changed, as they were
  /// before it, which may stand in no other file.
  ///
  /// The steps by which a database that was there is brought back stand in README alone, under "An empty file without a log",
  /// which the error's words link to.
  ///
  /// An empty file beside a log with bytes is refused as `logWithoutDatabase`.
  ///
  /// `log` is where the log of the database stands or would stand, worked out as that of `logWithoutDatabase`, and is what
  /// README's steps call `L`. It does not say that a log is there. One with bytes can be there since, as beside no file
  /// (`noFile`).
  case emptyFile(path: String, log: String)
  /// The file at `path` is missing or empty, and beside it stands a log (`-wal`) that is not empty. Every kind of open is
  /// refused so (`.mustExist`, `.mustBeNew` and `.madeIfMissing`), and leaves the log as it was. A database was there: none
  /// that is being made, or whose making was cut short, has a log before its file has bytes, but that a power loss may leave
  /// one so on an Apple system. The log may hold its last writes, which are in no other file, and SQLite would delete it as it
  /// makes a database there.
  ///
  /// `log` is the whole path of the log as SQLite opens it, so a program can move or delete that very file. The database's
  /// file belongs at that path without its `-wal`: where a link is at `path`, that is the link's target, and a file moved to
  /// `path` would replace the link, and be opened without the log and its writes. Where the path is not UTF-8, by a
  /// link or by the working folder, `log` cannot name the file, as a String cannot.
  ///
  /// A program that catches this stops and tells its user. This refusal can end by itself too, as README says above the
  /// steps of "An empty file without a log", also by an open as `.madeIfMissing` that then makes a new database without a
  /// table. The steps by which the rows are brought back, each with its reason, stand in README alone, under "A log without
  /// its database", which the error's words link to. By itself, only a program whose database can be made anew from
  /// elsewhere, a cache, deletes the file at `log` and opens again, and only where no other program and no second run of it
  /// opens that path: one that has opened it since has its live log there.
  ///
  /// A log of no bytes holds nothing and is no reason to refuse, nor is a journal, nor a folder at the log's path.
  ///
  /// Where another program deletes the file during the open itself, the log is kept: the open throws this or `cannotOpen`,
  /// or `noFile` where the log had no bytes yet as it was looked at, and as `.madeIfMissing` or `.mustBeNew` it may leave an
  /// empty file. The same holds of a file that is emptied before the open's last look at it. But where, in the moment
  /// between that look and SQLite's first statement, another program empties the file, or moves a database with its log to a
  /// path where nothing was, SQLite takes the file it has opened for a new database, and deletes the log.
  case logWithoutDatabase(path: String, log: String)
  case fileExists(path: String)
  /// An open that is refused for what the file holds (the failure's `isNotADatabase` or `isCorrupt` is true) changes
  /// neither the file nor the log (`-wal`) beside it, but for a file beside a journal as the last paragraph has it. The
  /// log may hold the last writes of a database whose file this one was put over by mistake, and a program that has that
  /// database open may have its rows. The steps for a file that is no database, with a log beside it or without, stand in
  /// README alone, under "A file that is no database", which the error's words link to. The package's words for what is no
  /// database name the log and the journal, which stand beside the target where a link is at `path`.
  ///
  /// Of each open that is refused and leads to steps, here and by `noFile`, `emptyFile` and `logWithoutDatabase`, the words begin
  /// with what was found, what is not to be done now and the link to the steps, as a log can cut a long message: README says under
  /// "Show an error to a person" within how many bytes, and what a program does whose log does so.
  ///
  /// A database that this process may read and can write nothing to is refused too, as each write of it would fail: where its own
  /// file may not be written, and where the log or the `-shm` file beside it may only be read, or what is at the path of one is no
  /// file. So is one with something at the path of its journal (`-journal`) that is no file. A database that is not in WAL is refused
  /// also with a journal there that this process may not read and write, as that can be the journal of a write that did not end, without
  /// which the database is not whole, and in a folder in which this process may make no file, whichever files are there. The words name
  /// which file it is, whose it is and its permissions, or what stands there. Where another connection holds the write lock at that
  /// moment, the open does not wait for it and goes on. Otherwise the open itself holds that lock for a moment, as it asks: a
  /// connection of another program that waits for no lock can meet "database is locked" then. The failure has no value for this: a program can do nothing else about it than
  /// about every open that the system refuses.
  ///
  /// No row is changed by such an open and nothing is deleted, and of a database that is not in WAL no byte of the file is changed: all of
  /// this is asked before the open puts it into WAL. What refuses an open after that leaves the database in WAL, with every row, which the
  /// programs that have it open meet too. It is so where the disk has no room for the log or the `-shm` file, where this process may
  /// open no more files or start no more threads, where a right was taken away or something put beside the file since it was asked, and
  /// where another program changed the files or the journal mode while the open was under way.
  ///
  /// Three causes are not in the file, and the failure's step is `openCheck` for each. The system gave one of the five connections
  /// no thread (the code SQLITE_CANTOPEN): the words have the system's reason, and nothing stays open. Or another program put
  /// another file at the path while the open was under way, moved or deleted the one that was there, or pointed a link in the
  /// path path elsewhere, or deleted the log or the `-shm` file or put another in its place: the failure's `filesChangedDuringTheOpen`
  /// is true then, by which a program tells this refusal from every other, the words say which it was, and what is done then README
  /// says under "A file that was replaced during the open". For these two, the close of the refused open copies no log into a file
  /// and deletes none. Where the log was lost and the file is at the path, the open has copied the writes of the one from before
  /// into the file, as they may be in no other place any more, and the words say so, as the failure's `lostLog` does, also where
  /// a read of another connection held some back, or where nothing was copied, as the file was away for that moment. It does so
  /// on every way out once the writer is open, also where the words tell another reason after the lost log. But where the open had read the
  /// file with that log and found it damaged or no database, it writes nothing into it, as a sound backup that was put beside the
  /// log of another gives that word too: the writes of such a log are gone with the open, also where they did belong to the
  /// file, unless another program has it open. The failure that the words end with then is never one with
  /// `isNotADatabase` or `isCorrupt`, which has no `lostLog`: the open is refused for the lost log.
  /// Where the file had been written over in its place before, as by a backup that `cp` put there, it is a mix of the two after
  /// that, as after any open by the log of another database: the backup is then copied there again.
  ///
  /// The third is that another program took the file out of WAL in the moment after the open had put it there:
  /// the words name the journal mode, no row is lost, and the file can be opened again once that program leaves the mode alone.
  ///
  /// With the extended code 522 the log is not the one, or not all of the one, that the `-shm` file tells of, which a running program
  /// keeps: something deleted, moved, cut or replaced the log or the files of that program, which may have the rows still. It is so
  /// whichever pages the log had, and also where all of them were copied into the file: what that program writes later goes into a log that
  /// is at no path. Not told is a log that was lost while it had no page, as after `emptyWriteAheadLog()`: every row was in the file
  /// at that time, the open succeeds, and from the next write on the programs have two logs. SQLite makes a missing log as it looks,
  /// and page 1 in a file that it made, before the open finds that out. The refused open leaves the two, as another program can have
  /// opened them by then: a log of no bytes, and as `.mustBeNew` or `.madeIfMissing` a file without a table. What is done then
  /// README says under "Watch the files of an open database", which the error's words link to.
  ///
  /// By a journal that is not its own, SQLite writes over the file put there, or cuts it to no bytes and deletes the log. A
  /// `-shm` file may stay beside them, which SQLite makes for its own use and which holds no rows, and an empty log where
  /// none was. The next open must be allowed to write both.
  ///
  /// The open tells a database by the 16 bytes it begins with, and so does not tell what else begins with them: a copy of the
  /// database that was cut short, an older copy, another sound database, or one with garbage after those bytes. Beside a log
  /// with a committed write such a file may open, as SQLite takes from the log the pages it holds and the count of them all.
  /// A read then gives rows of the two mixed, or fails with `isCorrupt`, and SQLite may write the log into the file and
  /// delete it, at `close()` at the latest.
  ///
  /// Beside a journal of a write that did not end, SQLite writes the journal's pages into such a file before it reads it, and
  /// into a file of zeros with no log beside it, and deletes the journal, also where the open is then refused.
  ///
  /// `log` is where the log of the database stands or would stand, worked out as that of `logWithoutDatabase`, and is what
  /// README's steps call `L`. It does not say that a log is there. It is never nil where the failure's `isNotADatabase` or
  /// `isCorrupt` is true, as SQLite had a file open then. Nil where SQLite makes the name of no file of `path`: an empty
  /// path, `:memory:`, a path that holds a NUL or is too long, a relative path where the folder that the process runs in was
  /// deleted, a link that leads back to itself, and a path of which the system refuses to look at a part, as it leads
  /// through a file or through a folder that this process may not search.
  case cannotOpen(path: String, log: String?, SQLiteFailure)

  /// `db.writeCopy(to:)` wrote no copy that a program may count on, and the database goes on as before. What was at the path
  /// before is as it was: the call refuses a path where anything is.
  ///
  /// Where the `extendedCode` is 1290 **a whole copy is at `path`, and stays**: the system could not sync its folder, so a power
  /// cut may take the file away. The program may be the last to have the rows, so the package does not delete it.
  /// Everywhere else nothing of the copy is left at `path`, unless the words name what the system did not let the package
  /// delete, or say that another file was put there meanwhile, which is left as it is.
  case cannotWriteCopy(path: String, SQLiteFailure)

  /// `db.emptyWriteAheadLog()` copied nothing and cut nothing, as these files of the open database are lost, which is what `db.lostFiles()` says. The
  /// database's own file can be another program's by now, or have been changed by one that did not know of this program. This program may be the last to have the rows, so it
  /// does not end: README's "Watch the files of an open database" says what it does. `log` is what the steps there call `L`.
  case filesAreLost([SQLiteLostFile], log: String)

  /// - Complexity: O(n) in the columns, the foreign keys or the violations the error holds.
  public var description: String { words.text }

  /// The address of README's steps that the words of this error lead its reader to, which are for whoever runs the program, or nil
  /// where the words lead to none: `https://github.com/at-least/one-sqlite#` and the heading. The words are made with this very
  /// address, and a heading that a version leads to stays in README. So a program with words of its own, as a command has for the
  /// person who started it, tells this address in them: README's "Show an error to a person" says what else they say.
  ///
  /// Where the words lead to several steps this is the first, which is where a database that was there can be saved: for a damaged
  /// file the steps for a program that has it open still, which send their reader on. Of an open that is refused as its path or
  /// its file's name is too long, they are the steps by which a database is moved.
  ///
  /// **An address does not say that the steps are what to do first.** Of a call on an open database the words can say before the link
  /// what to find out or to mend, and the steps are only for where the files turn out to be lost or damaged:
  /// - of `failed` with the `extendedCode` 267, a full-text index that does not fit its table: whether the file is whole, and then how
  ///   the index alone is written anew;
  /// - of `cannotWriteCopy` with the code SQLITE_ERROR (1), a table or an index that SQLite cannot make again as it is defined: which
  ///   definition to drop or to mend.
  ///
  /// So a program shows the error's own words for these, and not the address alone.
  public var addressOfTheSteps: String? { words.steps?.address }

  private var words: Words {
    switch self {
    case .busy(let failure):
      switch failure.step {
      case .beginWrite:
        "the write could not start (\(failure.extendedCode)): \(failure.message); another connection, of this process or another, held this file's write lock\(failure.throughTheWait): call again, or end that connection's transaction"
      case .emptyWriteAheadLog:
        "the write-ahead log was not emptied (\(failure.extendedCode)): \(failure.message); what writes removed may still be read in the log and in the file, and no committed write is lost: call db.emptyWriteAheadLog() again once that has ended, and give a read that may last as long as that wait a shorter limit with db.read(within:)"
      default:
        "SQLite is busy (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql)); another connection held the lock\(failure.throughTheWait): call again, or end that connection's transaction"
      }
    case .constraint(let failure):
      failure.step == .commit
        ? "SQLite refused the commit of this write by a constraint (\(failure.extendedCode)): \(failure.message); a row is left referring to a row that is not there, and nothing was committed: insert the row referred to, or delete the row that refers, before the body returns; to see the rows, read tx.rows(\"PRAGMA foreign_key_check\") at the end of the body"
        : "SQLite refused by a constraint (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
          + failure.constraintAdvice
    case .failed(let failure):
      "SQLite failed (\(failure.extendedCode)): \(failure.message), \(failure.step.place(failure.sql))"
        + failure.advice
    case .noStatement(let sql):
      "no statement in \(quoted(sql)): give the call one SQL statement"
    case .severalStatements(let sql):
      "more than one statement in one call: \(quoted(sql)); call tx.execute once per statement"
    case .transactionControl(let sql):
      "a body may not begin, commit, roll back or make a savepoint: \(quoted(sql)); the transaction ends with the body, and a throw rolls it back"
    case .connectionSetting(let sql):
      "this statement would change a setting the package fixes, copy the write-ahead log, or keep data outside the file: \(quoted(sql)); a body sets only PRAGMA user_version, and keeps its data in the file's own tables (no ATTACH, nothing temporary); to rebuild a table others refer to with foreign keys off, call db.writeWithoutForeignKeys; to empty the write-ahead log, call db.emptyWriteAheadLog() outside any body"
    case .nulInSQL(let sql):
      "the SQL holds a NUL character, where SQLite would stop reading: \(quoted(sql)); the NUL came in the literal, in SQL(trusted:) or in \\(identifier:): a text that may hold one is interpolated as \\(value)"
    case .notANumber(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is a Double that is NaN, which SQLite stores as NULL: interpolate nil, or a number"
    case .handParameter(let sql):
      "\(quoted(sql)) has a parameter written by hand: write each value where it goes as \\(value), never ?, ?1 or :name"
    case .valueNotAParameter(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) stands inside quotes or a comment, where it is text and no parameter: join it in SQL, as in LIKE '%' || \\(value) || '%'"
    case .valueOrdersNothing(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) stands where ORDER BY, GROUP BY or PARTITION BY takes a column, and a value there is a constant that orders nothing: write a column's name as \\(identifier:), and a direction or an expression in the SQL itself"
    case .listTakenForOneValue(let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is a list, or the JSON of one, beside an operator that takes one value there: right after =, <>, <, IS, LIKE, BETWEEN, AND or another, or right before =, <>, <, IS, LIKE, BETWEEN, IN or another; SQLite would use the list's first element alone: write \"x\" IN (\\(ids)), the list on the right, for what is equal to any of its elements, \"x\" NOT IN (\\(ids)) for what is equal to none, or interpolate the one value that is meant in place of the list; to compare with the first element of a SELECT FROM json_each that you wrote, end it with LIMIT 1"
    case .wrongCall(let sql, let returnsRows):
      returnsRows
        ? "\(quoted(sql)) returns rows: read them with tx.rows or tx.row (one column with tx.values, tx.value or tx.oneValue), not tx.execute"
        : "\(quoted(sql)) returns no rows: run it with tx.execute inside db.write, not tx.rows or tx.row"
    case .writeInRead(let sql): "\(quoted(sql)) writes: run it inside db.write, not db.read"
    case .writeOfWhatIsRead(let sql, nil, let reading):
      "\(quoted(sql)) writes while tx.forEachRow gives the rows of \(quoted(reading)), a PRAGMA, for which SQLite does not say what tables it reads, nor whether a row so written comes too: take its rows with tx.rows, and write then"
    case .writeOfWhatIsRead(let sql, let table?, let reading):
      "\(quoted(sql)) changes \(quoted(table)), itself or by a trigger or a foreign key, while tx.forEachRow reads it for \(quoted(reading)), where SQLite does not say whether a row so written comes too: write once tx.forEachRow has returned, or read the rows in parts by a key with tx.rows (WHERE \"id\" > \\(last) ORDER BY \"id\" LIMIT 1000) and write between two parts"
    case .notUTF8(let column, let sql):
      "column \(quoted(column)) of \(quoted(sql)) holds TEXT that is not UTF-8, which a String would hold changed: select its bytes with CAST(… AS BLOB) and read them as Data"
        + ofRowsWritten(by: sql)
    case .severalRows(let sql):
      "\(quoted(sql)) returned more than one row where one is read (tx.row, tx.value, tx.oneValue, tx.insert): make it give one (a key, or ORDER BY … LIMIT 1), or read tx.rows or tx.values"
        + ofRowsWritten(by: sql)
    case .noRow(let sql):
      "\(quoted(sql)) returned no row, where tx.oneValue reads one: where none may come, read it with tx.value, which gives nil then; where one must come, look at what left it out (the WHERE, a LIMIT, the rows that the tables hold)"
        + (SQL.changesRows(sql) ? ofRowsOfATrigger : "")
    case .noValue(let column, let sql, let wanted):
      "column \(quoted(column)) of \(quoted(sql)) is NULL, where tx.oneValue reads a value: where a NULL may come, as max() and sum() give over no rows, read it with tx.value as \(wanted)?, which is nil then, or give the SQL what stands for it (COALESCE(sum(…), 0))"
        + ofRowsWritten(by: sql)
    case .notOneColumn(let sql, let columns):
      "\(quoted(sql)) returns \(columns.count) columns (\(columns.map(quoted).joined(separator: ", "))) to tx.value, tx.oneValue or tx.values, which read one: select the one column, or read the rows with tx.row or tx.rows"
    case .nothingInserted(let sql):
      "\(quoted(sql)) inserted no row, so tx.insert has no id to return: where inserting none is expected (OR IGNORE, ON CONFLICT DO NOTHING, INSERT … SELECT), end the statement with a RETURNING of the row's id (RETURNING \"id\", or RETURNING rowid) and read it with tx.value as an Int64?, which gives nil where no row was inserted"
        + ofRowsOfATrigger
    case .notAnInsert(let sql):
      "tx.insert runs an INSERT or a REPLACE with no RETURNING of its own, which \(quoted(sql)) is not: run it with tx.execute, or with tx.row or tx.rows when it has a RETURNING"
    case .insertWithoutRowid(let sql, let table):
      switch table {
      case .withoutRowid:
        "\(quoted(sql)) inserts into a WITHOUT ROWID table, which has no rowid for tx.insert to give back: end the INSERT with a RETURNING of the table's key and read it with tx.row"
      case .view:
        "\(quoted(sql)) inserts into a view, whose INSTEAD OF trigger makes the row, and tx.insert gives back only a row its own statement made: insert into the table the view shows"
      case .virtual:
        "\(quoted(sql)) inserts into a virtual table, which gives tx.insert -1 for the rowid SQLite chose: run it with tx.execute and read SELECT last_insert_rowid()"
      case .rowidNamesTaken:
        "\(quoted(sql)) inserts into a table with columns named rowid, _rowid_ and oid, which hide its rowid from tx.insert's RETURNING: rename one of those columns"
      }
    case .noSuchColumn(let column, let sql, let columns):
      "no column \(quoted(column)) in the rows of \(quoted(sql)); its columns are \(columns.map(quoted).joined(separator: ", ")): "
        + (columns.contains { $0.hasPrefix(SQL.parameterPrefix) }
          ? "a value stands where a column's name is wanted, so write the name as \\(identifier:)"
          // as Strings, which take two encodings of the same letters as equal: the two names look the same in these words
          : columns.contains(column)
            ? "SQLite compares names by their bytes, and one of these columns differs from the name asked for only in how the same letters are encoded (an é is \\u{e9}, or e and \\u{301}): write the name as the table or the AS has it"
            : "name it with AS")
        + ofRowsWritten(by: sql, isReadInTheBody: false)
    case .ambiguousColumn(let column, let sql):
      "column \(quoted(column)) appears more than once in the rows of \(quoted(sql)): give each its own name with AS"
        + ofRowsWritten(by: sql, isReadInTheBody: false)
    case .mismatch(let column, let sql, let wanted, let found):
      (found == .null
        ? "column \(quoted(column)) of \(quoted(sql)) is NULL: read it as \(wanted)?"
        : "column \(quoted(column)) of \(quoted(sql)) holds \(found.kind), which does not read as \(wanted)\(wanted.hasPrefix("Date") ? " (TEXT YYYY-MM-DD HH:MM:SS.SSS, UTC)" : ""): read it as the type it holds, or convert it in the SQL (the value is in this error's `found`)")
        + ofRowsWritten(by: sql, isReadInTheBody: false)
    case .dateOutOfRange(let date, let sql, let valueNumber):
      "interpolated value \(valueNumber) (shown as \(SQL.parameter(valueNumber))) of \(quoted(sql)) is the Date \(date.timeIntervalSinceReferenceDate) s since 2001, outside years 1601 to 9999, the stored form's range: interpolate a Date inside them, or nil"
    case .closed:
      "the database was closed before this call, or a close was under way: call close() after the last call, or open the file again with SQLiteDatabase(path:file:)"
    case .timedOut(let sql, let limit):
      sql.map {
        "this read reached its limit of \(limit) and was stopped at \(quoted($0)): make it read less (a narrower WHERE, an index that serves it), or give db.read(within:) a longer limit"
      }
        ?? (limit <= .zero
          ? "this read was given a limit of \(limit), so its body never ran: give db.read(within:) a limit above zero"
          : "this read waited its whole limit of \(limit) for a free reader, or for another program's lock on the file, so its body never ran: call again; give the long reads that hold the readers a limit with db.read(within:), and where another program keeps the file locked, end its transaction or the program")
    case .transactionEnded:
      "this transaction value was used after its body returned: use it only inside the body it was given to"
    case .rolledBack(let sql):
      sql.map {
        "SQLite rolled this transaction back after an earlier error, so \(quoted($0)) was not run, or not to its end: do not catch that error inside the body, or throw it again"
      }
        ?? "SQLite rolled this transaction back after an error the body caught, so nothing was committed: do not catch that error inside the body, or throw it again"
    case .foreignKeyViolations(let violations):
      "rows refer to rows that are not there, so nothing was committed: "
        + Words(
          violations.map {
            "\(quoted($0.table)) rowid \($0.rowID.map(String.init) ?? "none") refers to \(quoted($0.parent))"
          }.joined(separator: "; "))
        + (violations.count == SQLiteForeignKeyViolation.listLimit
          ? "; the list stops at \(SQLiteForeignKeyViolation.listLimit) rows, and more may refer so"
          : "")
        + "; copy every row the others refer to into the rebuilt table, or delete or repoint those that refer"
    case .noFile(let path, let log):
      "no file is at \(quoted(path)), which was opened as .mustExist. If a database was at this path, or if you do not know, a program may still have it open, and a wrong step now loses rows: make no file there, let no program start that opens this path, end none that may still have that database open, and go by the steps of \(ReadmeSteps.anEmptyFileWithoutALog) in their order, which hold where no file is too\(log.map(pathsOfTheSteps) ?? "; no path is what they call L, as this one leads through a file where a folder has to be"). If the path is a link, no file is at the link's target, and all of this is said of that target. If no database was ever at this path, give the path the database is at, by the steps of \(ReadmeSteps.beforeYouOpenADatabaseThatWasMoved) where it was moved or renamed, or \(log == nil ? "another path for a new one, in a folder that is there, and open that one as .mustBeNew: none can be made at this path while it leads through a file" : "make one, in a folder that is there, with SQLiteDatabase(path: \(path.debugDescription), file: .mustBeNew), which takes the path of the target where this one is a link")"
    case .emptyFile(let path, let log):
      // as for the next: what is safe at once whatever happened, and the steps in README alone. What only holds where no database
      // ever was comes last, as a log that cuts the words is to cut that
      "an empty file is at \(quoted(path)), which was opened as .mustExist. It can be what is left of a database, and nothing tells whether it is. If one was at this path, or if you do not know, a wrong step now loses rows. Delete nothing, let no program start that opens this path, end none that may still have that database open, and look at it with no other tool (sqlite3 would delete a journal beside it). Then go by the steps of \(ReadmeSteps.anEmptyFileWithoutALog) in their order\(pathsOfTheSteps(log: log)). What else an empty file can be is listed above those steps. If no database ever was at this path, give the path the database is at, by the steps of \(ReadmeSteps.beforeYouOpenADatabaseThatWasMoved) where it was moved or renamed, or make one here with SQLiteDatabase(path: \(path.debugDescription), file: .madeIfMissing)"
    case .logWithoutDatabase(let path, let log):
      // what is safe at once whatever happened, and no step more: the steps stand in README alone
      "no database is at \(quoted(path)): the file is missing or empty, and the log (-wal) beside it, or beside the target where a link is there, may hold the last writes of the one that was there, so the open left the log as it was. A wrong step now loses rows. Delete nothing, let no program start that opens this path, end none that may still have that database open, look at it with no other tool (sqlite3 would delete the log), and copy the log, whose path is the last here, to a new folder. Then go by the steps of \(ReadmeSteps.aLogWithoutItsDatabase) in their order\(pathsOfTheSteps(log: log))"
    case .fileExists(let path):
      "something is at \(quoted(path)) already, where .mustBeNew makes a file: give a path where nothing is, or open the database there with SQLiteDatabase(path: \(path.debugDescription), file: .mustExist); a link counts as something, and where no file is at its target, give the path of the target"
    case .cannotOpen(let path, _, let failure):
      if failure.sayWhatToDo {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.ownWords)"
      } else if failure.step == .openCheck {
        "cannot open \(quoted(path)): \(failure.ownWords)"
      } else if failure.filesChangedDuringTheOpen {
        // the message begins with what is safe for the rows, which the code's own way out, as to end a program, can lose, and ends in
        // what else refused the open
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.ownWords)\(failure.reasonBesideChangedFiles)"
      } else if failure.code == SQLITE_BUSY {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); another connection held its lock\(failure.throughTheWait): end the program that has the file open, or open again"
      } else if let steps = failure.stepsOnOpening {
        // SQLite's words can have a name of any length out of the file, so they come after the steps
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(steps). SQLite's own words: \(failure.message)"
      } else {
        "SQLite cannot open \(quoted(path)) (\(failure.extendedCode)): \(failure.message); \(failure.adviceOnOpening)"
      }
    case .cannotWriteCopy(let path, let failure)
    where failure.extendedCode == SQLiteFailure.folderNotSynced:
      "a whole copy of the database is at \(quoted(path)), and may be gone after a power cut (\(failure.extendedCode)): \(failure.message); look at the disk of that folder, and write another copy to another disk before you count on this one"
    case .cannotWriteCopy(let path, let failure):
      "no copy of the database was written to \(quoted(path)) (\(failure.extendedCode)): \(failure.message)\(failure.adviceOnCopying)"
    case .filesAreLost(let lost, let log):
      // what is safe comes before the paths, whose length nothing bounds: a log can cut the words
      "the write-ahead log was not emptied, and nothing was copied, as a file of this open database is lost. This program may be the last to have the rows: do not end it, delete nothing, put nothing at the path, let no program start that opens it, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase) in their order\(pathsOfTheSteps(log: log)). What is lost: \(lost.map(\.description).joined(separator: "; "))"
    }
  }
}

extension SQLiteError {
  /// The words of `description`, which are for whoever runs or mends the program, and go whole into its log. An app shows them to
  /// no person who only uses it. `localizedDescription` gives these same words, so an app shows that to no such person either: it
  /// says words of its own by the kind of the trouble, as README's "Show an error to a person" tells the kinds apart.
  ///
  /// - Complexity: O(n) in the columns, the foreign keys or the violations the error holds.
  public var errorDescription: String? { description }
}

extension SQLiteFailure {
  /// What to do about a failure, each way that its words point to, as `; …`.
  fileprivate var advice: Words {
    var ways: [Words] = []
    if message.hasPrefix("near \"\(SQL.parameterPrefix)") {
      ways.append(
        "if a value stands there where SQLite takes no parameter, write a table's or column's name as \\(identifier:), a part of the statement as \\(sql:), an integer as \\(literal:)"
      )
    }
    if message.hasSuffix("cannot use variables")
      || message == "parameters are not allowed in views"
    {
      ways.append(
        "the body of a trigger or a view takes no value: write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    if message.hasPrefix("parameters prohibited in") {
      ways.append(
        "an expression the schema keeps (a CHECK, a generated column, an index) takes no value: write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    // SQLite's words do not say what in the DEFAULT is not constant
    if message.hasPrefix("default value of column"), sql.contains(SQL.parameterPrefix) {
      ways.append(
        "if a value stands in that DEFAULT, which the schema keeps and which takes none, write an integer there as \\(literal:), any other in the SQL itself"
      )
    }
    if message.hasPrefix("near \"SELECT\""), sql.contains(SQL.listOpening) {
      ways.append("if a list stands there, write it inside parentheses, as in IN (\\(ids))")
    }
    if message.hasPrefix("cannot VACUUM") { ways.append("call db.vacuum() outside any write") }
    if message.hasPrefix("foreign key mismatch") {
      ways.append(
        "a foreign key refers to columns that are not its table's PRIMARY KEY and have no UNIQUE index: refer to the key, or make a UNIQUE index of those columns first"
      )
    }
    if let way = wayOutsideTheStatement { ways.append(way) }
    // a vacuum's checkpoint says in its place that a later write does what it did not
    if ways.isEmpty, step != .vacuumCheckpoint {
      ways.append(
        "SQLite's words above are all that is known: check "
          + (step == .statement
            ? "the statement, its values, and the tables and columns it names"
            : "the file and what else has it open") + " against them")
    }
    return ways.reduce("") { "\($0); \($1)" }
  }

  /// For a result that comes from the file, its disk or the memory, whatever the statement.
  private var wayOutsideTheStatement: Words? {
    switch code {
    case SQLITE_NOMEM:
      "read many rows with tx.forEachRow, which keeps none, in place of tx.rows or tx.values, or read fewer or smaller ones at a time, or give this process more memory"
    case SQLITE_LOCKED:
      "a tx.forEachRow of this transaction still reads: run this statement once it has returned"
    case SQLITE_FULL:
      "free space on the disk the file is on, and on that of the temporary folder, where a VACUUM or the sort of a large result writes"
    case SQLITE_READONLY: "make the file and its folder writable for this process"
    // SQLITE_CORRUPT_VTAB: an index out of step with its table or with its own tables gives it, and so does one whose file is
    // damaged, into which a rebuild would write over other tables' pages. The check asks each FTS5 index too, by the words here
    case SQLITE_CORRUPT where extendedCode == SQLITE_CORRUPT | 1 << 8:
      "a virtual table, as a full-text index is, does not fit the tables that it reads, and the file may be whole or damaged: write nothing to it before you know which. Read PRAGMA integrity_check with tx.values as [String] in db.read. Where each line that it gives is ok, or begins with \"malformed inverted index for FTS5 table\" or with \"fts5: \", the file is whole, and an index alone is wrong: write an FTS5 index anew in db.write with INSERT INTO \"index\" (\"index\") VALUES ('rebuild'), its own name in both places. One with a content= table fits it from then on where triggers on that table pass every INSERT, UPDATE and DELETE on to the index, as https://sqlite.org/fts5.html#external_content_tables shows. One made with content='' keeps no texts and refuses 'rebuild': run INSERT INTO \"index\" (\"index\") VALUES ('delete-all') first, without which the old words are found still, and then write every text into it again, each with the rowid that it had. Where the check gives any other line, or fails, the file is damaged, and a rebuild would write over rows of other tables: write nothing to it. Then, if something emptied, cut or wrote over the file or its -wal while it was open here, or if you do not know, this program may have the rows still: do not end it, put no copy at the path, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase); if nothing did, the file is damaged on its disk: once no program has it open, go by the steps of \(ReadmeSteps.readTheRowsOutOfADamagedFile), and make the index again in the file that they end with\(pathsOfTheSteps)"
    // the last alone with the code SQLITE_IOERR_SHORT_READ: of a log that was cut
    case SQLITE_CORRUPT, SQLITE_NOTADB,
      SQLITE_IOERR where extendedCode == SQLITE_IOERR | (2 << 8) && step != .vacuumCheckpoint:
      "if something emptied, cut or wrote over the file or its -wal while it was open here, or if you do not know, this program may have the rows still: do not end it, put no copy at the path, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase); if nothing did, the file is damaged on its disk: once no program has it open, go by the steps of \(ReadmeSteps.readTheRowsOutOfADamagedFile)\(pathsOfTheSteps)"
    // SQLite's own tries for a lock of its shared memory, which no busyTimeout shortens or lengthens
    case SQLITE_PROTOCOL:
      "\(Self.whatHeldTheIndex): let a process that was stopped while it changed the index run on, or end it; end a program that writes the files without SQLite's locks; then call again"
    case SQLITE_IOERR where step != .vacuumCheckpoint:
      "look at the disk the file is on, and whether something moved or deleted the file or its -wal while it was open: this program may then have the rows still, so do not end it, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase)\(pathsOfTheSteps)"
    default: nil
    }
  }

  private static let whatHeldTheIndex =
    "another process held the log's index (the file's -shm), or kept changing it, through SQLite's own tries of some ten seconds, longer where the system stretches a process's timers"

  /// Of an open that also saw its files change: what the code tells beyond SQLite's words, as `, as …`, and not what to do about it.
  fileprivate var reasonBesideChangedFiles: String {
    switch code {
    case SQLITE_BUSY: ", as another connection held its lock\(throughTheWait)"
    case SQLITE_PROTOCOL: ", as \(Self.whatHeldTheIndex)"
    default: ""
    }
  }

  /// What was found, what is not to be done now, and README's steps: nil where the code leads to none.
  fileprivate var stepsOnOpening: Words? {
    switch code {
    case SQLITE_NOTADB:
      "the file at the path is no SQLite database; if one was there, or if you do not know, a wrong step now can lose rows: delete nothing, put nothing at the path, end no program that may still have that database open, and go by the steps of \(ReadmeSteps.aFileThatIsNoDatabase)\(pathsOfTheSteps)"
    case SQLITE_CORRUPT:
      "the file is damaged: if another program has it open, that one may have the rows still, so do not end it, put no copy at the path, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase); if none has, go by the steps of \(ReadmeSteps.readTheRowsOutOfADamagedFile)\(pathsOfTheSteps)"
    // SQLITE_IOERR_SHORT_READ: the `-shm` file, which a running program keeps, tells of more in the log than is in it
    case SQLITE_IOERR where extendedCode == SQLITE_IOERR | (2 << 8):
      "if a running program has the database open, its file or its log (-wal) was deleted, moved, cut or written over, and it may have the rows still: do not end it, delete nothing, put nothing at the path, let no program start that opens it, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase) in their order\(pathsOfTheSteps). They say too what is done with a log of no bytes and a new file without a table, which this open can have left there. If no program has the database open, look at the disk the file is on"
    default: nil
    }
  }

  fileprivate var adviceOnOpening: Words {
    if [SQLITE_NOMEM, SQLITE_FULL, SQLITE_PROTOCOL].contains(code),
      let way = wayOutsideTheStatement
    {
      return way
    }
    return switch code {
    case SQLITE_IOERR:
      "look at the disk the file is on, and at what stands at its path with -wal, with -shm and with -journal after it: SQLite has a file at each, so no folder may be there, and this process must be allowed to read and write them. Delete none of them: the -wal can have rows that are in no other file, and the -journal what a database that is not in WAL needs to be whole again"
    default:
      "its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
    }
  }

  /// SQLITE_IOERR_DIR_FSYNC, a macro Swift is not given.
  static let folderNotSynced = SQLITE_IOERR | (5 << 8)

  fileprivate var adviceOnCopying: Words {
    switch code {
    // the package's own words, which say what to do
    case SQLITE_MISUSE: ""
    case SQLITE_BUSY:
      "; another connection held the database's lock\(throughTheWait): call again, or end that connection's transaction"
    case SQLITE_FULL:
      "; free space on the disk of the copy's folder, or give a path on another disk: a copy can be as large as the database"
    case SQLITE_CANTOPEN:
      "; the folder must exist, and this process must be allowed to read it and to make files there"
    case SQLITE_ERROR:
      "; SQLite can read this database and not make its tables and indexes again as they are defined, so no copy can be made: drop or mend the definition that its words name, or, where the database's files are lost, do not end this program and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase)\(pathsOfTheSteps)"
    // the last alone with the code SQLITE_IOERR_SHORT_READ: of the file, or of a log that was cut
    case SQLITE_CORRUPT, SQLITE_NOTADB,
      SQLITE_IOERR where extendedCode == SQLITE_IOERR | (2 << 8):
      "; if the database's file or its -wal was emptied, cut or written over, this program alone still has what is left of its rows: do not end it, and go by the steps of \(ReadmeSteps.watchTheFilesOfAnOpenDatabase)\(pathsOfTheSteps); else look at the disks of the database and of the copy"
    default:
      "; look at the disks of the database and of the copy, and call again"
    }
  }

  private var pathsOfTheSteps: String { log.map(OneSQLite.pathsOfTheSteps) ?? "" }

  /// SQLite's own words, for a failure told inside the words of another.
  var words: String { "\(message) (\(extendedCode))" }

  /// Which key, as far as the schema shows it.
  private var byWhichKey: String {
    if let foreignKeysUnread {
      return ", by a foreign key that is not known, as \(foreignKeysUnread.words)"
    }
    func columns(_ names: [String]) -> String { names.map(quoted).joined(separator: ", ") }
    let keys = foreignKeys.map {
      "\(quoted($0.table)) (\(columns($0.columns))) to \(quoted($0.parent)) (\(columns($0.parentColumns)))"
    }
    let order =
      foreignKeysOfTheStatementsTable.isEmpty || foreignKeysReached.isEmpty
      ? "" : ", first those from or to the table that the statement itself writes"
    return switch keys.count {
    case 0:
      ", by a foreign key that is not known, as the schema shows none that the statement can break (tx.rows(\"PRAGMA foreign_key_check\") shows the rows that refer to nothing already)"
    case 1: ", by the foreign key of \(keys[0]) (told from the schema, so it can be another)"
    default:
      ", by one of these foreign keys, or another, as they are told from the schema\(order): \(keys.joined(separator: "; "))"
    }
  }

  fileprivate var constraintAdvice: Words {
    if isForeignKeyRefusal {
      return
        "; a row would refer to a row that is not there\(byWhichKey): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
    }
    if extendedCode == Self.refusedByATrigger {
      return
        "; a trigger refused it, and the words are the trigger's: look at the triggers of the table written to"
    }
    return
      "; change the values, or the rows already there that conflict, to meet the constraint named"
  }

  /// SQLITE_CONSTRAINT_TRIGGER, a macro Swift does not import.
  private static let refusedByATrigger = SQLITE_CONSTRAINT | (7 << 8)
}

private func quoted(_ text: String) -> String { "`\(text)`" }

/// Which two files the steps of README mean by `F` and by `L`, right after the link to them: of a database whose log is at
/// `log`, which SQLite names by the file's path and `-wal`. One that a caller made of another path has no `F`.
func pathsOfTheSteps(log: String) -> String {
  let end = "-wal"
  let file =
    log.utf8.suffix(end.utf8.count).elementsEqual(end.utf8)
    ? "the path they call F is \(quoted(String(Substring(log.utf8.dropLast(end.utf8.count))))), and "
    : ""
  return "; \(file)the path they call L is \(quoted(log))"
}

/// What the words of a refusal that comes after the statement ran end in where it changes rows. Told by its text, as the error
/// holds no more of it. `isReadInTheBody` is false of an error that the read of a row's column throws: the body can have returned
/// the row, and its transaction be committed by then.
private func ofRowsWritten(by sql: String, isReadInTheBody: Bool = true) -> Words {
  SQL.changesRows(sql)
    ? "; the statement has changed its rows by now: \(isReadInTheBody ? "" : "where the body that ran it has not returned yet, ")\(rollThemBack)"
    : ""
}

/// The same of a statement that changes rows and gave none. One that a BEFORE trigger has skipped keeps what that trigger wrote.
private let ofRowsOfATrigger: Words =
  "; the statement itself wrote no row, but a trigger of its table can have written some by now: \(rollThemBack)"

private let rollThemBack =
  "let this error leave the body, which rolls them back, as a body that catches it and goes on commits them"

/// Why the keys that a refused statement can break are not known.
enum ForeignKeysUnread: Hashable {
  /// With SQLite's words.
  case statementNotParsed(String)
  /// With SQLite's words.
  case schemaNotRead(String)
  /// A column of sqlite_schema where another program wrote what SQLite writes in none.
  case schemaHolds(SQLiteValue, inColumn: String)

  init(readingSchema error: SQLiteError) {
    switch error {
    case .busy(let cause), .constraint(let cause), .failed(let cause):
      self = .schemaNotRead(cause.words)
    case .mismatch(let column, _, _, let found): self = .schemaHolds(found, inColumn: column)
    case .noStatement, .severalStatements, .transactionControl, .connectionSetting, .nulInSQL,
      .notANumber, .handParameter, .valueNotAParameter, .valueOrdersNothing,
      .listTakenForOneValue, .wrongCall, .writeInRead, .writeOfWhatIsRead, .severalRows, .noRow,
      .noValue, .notOneColumn, .nothingInserted, .notAnInsert,
      .insertWithoutRowid, .notUTF8, .noSuchColumn, .ambiguousColumn, .dateOutOfRange,
      .transactionEnded, .closed, .timedOut, .rolledBack, .foreignKeyViolations, .noFile,
      .emptyFile, .logWithoutDatabase, .fileExists, .cannotOpen, .cannotWriteCopy, .filesAreLost:
      fatalError(
        "a fault of OneSQLite: its own read of the schema, for the foreign keys of a refused statement, threw what no read of SQLite's rows can: \(error); look at Connection.naming(foreignKeysBreakableBy:of:in:)"
      )
    }
  }

  fileprivate var words: String {
    switch self {
    case .statementNotParsed(let words):
      "SQLite could not parse the statement again to tell what it writes: \(words)"
    case .schemaNotRead(let words): "SQLite could not read the schema again: \(words)"
    case .schemaHolds(let found, let column):
      "a row of the schema holds \(found.kind) as its \(quoted(column)), which SQLite writes in none and another program did (SELECT * FROM sqlite_schema shows it)"
    }
  }
}

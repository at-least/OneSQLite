public import Foundation

/// What the caller expects at the path it opens. Never left unsaid: a path written wrong would be an empty database.
///
/// Each of the three throws `SQLiteError.logWithoutDatabase` where the file is missing or empty and a log (`-wal`) that is
/// not empty stands beside it, and leaves the log as it was: it may hold the last writes of a database that was there.
public enum SQLiteFile: Hashable, Sendable {
  /// No file there: `SQLiteError.noFile`, and none is made. An empty one: `SQLiteError.emptyFile`, and no database is
  /// made in it. The same for a first start that was cut short, whose file and journal do not stay: see `SQLiteError.emptyFile`.
  /// What is no file on disk (a folder, a pipe, a device), or what SQLite cannot open: `SQLiteError.cannotOpen`.
  case mustExist
  /// Anything there: `SQLiteError.fileExists`, and it is not touched; but a file of no bytes beside a log that is not empty is
  /// `SQLiteError.logWithoutDatabase`, as above. Of two processes making one, the second is refused. By a path that ends in `/`
  /// what is there is not touched either, and the error is what the system answers to such a path, which can be another: Linux
  /// says of each that it is a directory, and that is `SQLiteError.cannotOpen` with the code 14, also where nothing is there.
  /// Where the file is made, a journal (`-journal`) left at the path is deleted. None is made where SQLite could not use what is beside
  /// the path, as a folder at its path with `-wal` after it: `SQLiteError.cannotOpen`, whose words name that.
  case mustBeNew
  /// A database there is opened. Where no file is, or an empty one, a new database is made, and a journal (`-journal`) left
  /// beside it is deleted. An empty file may be a database's that was emptied: see `SQLiteError.emptyFile`.
  /// What is no file on disk (a folder, a pipe, a device), or what SQLite cannot open: `SQLiteError.cannotOpen`.
  case madeIfMissing
}

/// Which of the calls that wait for the one writer a `write` goes before. It never stops or interrupts the one under way, and one
/// that waits for another program's lock is under way.
public enum SQLiteWriteTurn: Hashable, Sendable {
  /// After every call that waits for the writer already. `writeWithoutForeignKeys`, `vacuum()`, `emptyWriteAheadLog()` and
  /// `pagesWritten()` always wait so.
  case ordinary
  /// Before every `ordinary` one that waits, also one that was called long before, and after those of this same turn that wait
  /// already.
  ///
  /// It is for a write that a person waits for, as at the press of a button, where a program has many others under way. **The
  /// ordinary ones wait without end where writes of this turn come without a pause**: nothing takes one of them out of its turn
  /// for having waited long. So work that comes by itself, as from a queue or a timer, is `ordinary`.
  ///
  /// **It does not see what the writes that it goes before will write.** One that deletes a row which a waiting write inserts
  /// changes 0 rows, with no error, and the row is there afterwards. Where it depends on one of them, await that one first.
  case beforeOrdinaryWritesThatWait
}

public final class SQLiteDatabase: Sendable {
  private let writer: Lane
  private let readers: Lane
  /// The longest that the open and each later call wait for a lock that another connection holds: the `busyTimeout` given
  /// to the open, kept as given where it is zero or less, or the package's own `busyTimeoutLeftOut` where none was given: this
  /// property reads the wait there is.
  ///
  /// `PRAGMA busy_timeout` does not tell it: it reads 0 in every body, as SQLite knows that number only of its own way to
  /// wait, and each connection here waits by a handler of the package's.
  public let busyTimeout: Duration

  /// How many reads run side by side: a further `read`, `writeCopy(to:)` or `lostFiles()` waits until one of them ends. Each open
  /// has the same number, and none can be given another. For a test that has every reader busy, and for a program that asks each
  /// of them.
  public var readerCount: Int { readers.threadCount }

  /// Blocks the caller while it opens the file. One that throws after `.mustBeNew` or `.madeIfMissing` made the file
  /// leaves it there, empty or as a database with no table. What stands beside the path is looked at before the file is made.
  ///
  /// The database has a thread for each of its five connections, each with a stack of 8 MB of address space, until it is
  /// closed. Where the system gives one of them no thread, the open throws `SQLiteError.cannotOpen` with its reason.
  ///
  /// `busyTimeout` is how long this open, and each later call, waits for a lock that another connection holds:
  /// the package's own `busyTimeoutLeftOut` where it is left out, which `busyTimeout` of the open database then reads, and
  /// zero or less waits for none. Past it the open throws `SQLiteError.cannotOpen` with a failure of the code SQLITE_BUSY
  /// (5), and a call `SQLiteError.busy`; the words of both name the wait. For `emptyWriteAheadLog()` a read of this database
  /// holds a lock too. SQLite's own tries for the log's index, some ten seconds, heed no `busyTimeout` (README, "Use").
  public convenience init(
    path: String, file: SQLiteFile, busyTimeout: Duration = SQLiteDatabase.busyTimeoutLeftOut
  ) throws(SQLiteError) {
    try self.init(
      path: path, file: file, readers: Self.readersOfEachOpen, busyTimeout: busyTimeout)
  }

  static let readersOfEachOpen = 4

  /// The wait of an open that names none, and of the package's own connections.
  @usableFromInline static let busyTimeoutLeftOut: Duration = .seconds(10)

  init(path: String, file: SQLiteFile, readers readerCount: Int, busyTimeout: Duration)
    throws(SQLiteError)
  {
    let writing = try Connection(writing: path, file: file, busyTimeout: busyTimeout)
    // as the connection has it, not as it was given here, so that what is read is what is waited
    self.busyTimeout = writing.busyTimeout
    // apart from here to the lanes, and in no call together: the compiler then sees that each lane is given what no other has
    var reading: [Connection] = []
    do throws(Refused) {
      do throws(SQLiteError) {
        for _ in 0..<readerCount {
          reading.append(try Connection(reading: path, busyTimeout: busyTimeout))
        }
      } catch {
        throw .by(error)
      }
      // each opened the file by the path, one after the other. Asked of all once the last has: a file put there meanwhile, and
      // one that was there for a time only, is then another than some connection's
      let files = [writing.itsFile] + reading.map(\.itsFile)
      // no reader reads before that: beside another file SQLite could write a journal into it, or its log
      guard files.allSatisfy({ $0.isStillThere && $0.path == files[0].path }) else {
        throw .asItWasReplaced(orWhatIsBeside: nil)
      }
      for reader in reading {
        do throws(SQLiteError) { try reader.openLog() } catch {
          throw .byAFirstRead(reader.refusalToOpen(path, for: error))
        }
      }
      // the file is in WAL by here, so the writer has both open, whatever journal the file had before. One that it did not find at
      // its path was gone before the look, and the `-shm` file, one for all connections of the process, was then found by none
      guard let log = writing.itsLog, reading.allSatisfy({ $0.itsLog == log }) else {
        throw .asItWasReplaced(orWhatIsBeside: .log)
      }
      guard let sharedMemory = writing.itsSharedMemory,
        reading.allSatisfy({ $0.itsSharedMemory == sharedMemory })
      else {
        throw .asItWasReplaced(orWhatIsBeside: .sharedMemory)
      }
    } catch {
      throw Self.refusal(path, for: error, closing: writing, and: reading)
    }
    let lanes = (writer: Lane([writing]), readers: Lane(reading))
    do throws(ThreadRefused) {
      try lanes.writer.start(named: "sqlite writer")
      try lanes.readers.start(named: "sqlite reader")
    } catch {
      let refused = Connection.refusedForWantOfAThread(
        path, reason: error.reason, threads: 1 + readerCount, busyTimeout: busyTimeout)
      throw Self.refusal(
        path, for: .by(refused), closing: lanes.writer.takeBack()[0], and: lanes.readers.takeBack())
    }
    (writer, readers) = lanes
  }

  /// Why an open goes no further. Its words wait for what became of the writer's log, which is asked once, at its end.
  enum Refused: Error {
    /// Whatever became of the log: a reason that is not in what the file holds, as a connection reads that at its first read alone.
    case by(SQLiteError)
    /// What a reader said at its first read, or the writer of a file that is empty. It counts only where the writer's log is at
    /// its path. A reader without that log misses each page that was in it, so its word that the file is no database or is damaged
    /// may be of the loss alone, and the writer has rows of which it says nothing.
    case byAFirstRead(SQLiteError)
    /// What the writer's own checks found with its log open: that the file is damaged or no database. The error is told where that
    /// log is at its path, and SQLite's failure in it, which says so, forbids a copy of a log that is lost.
    case byTheWritersFirstRead(SQLiteError, SQLiteFailure)
    /// Not all connections have the file at the path, or have it and not all one of what is beside it, or the writer did not find
    /// at its path what it has open there.
    case asItWasReplaced(orWhatIsBeside: Connection.LostBeside?)

    /// What a connection's own checks found, before any other is asked.
    static func byTheOwnChecks(_ error: SQLiteError) -> Refused {
      guard case .cannotOpen(_, _, let failure) = error else { return .byAFirstRead(error) }
      return failure.isNotADatabase || failure.isCorrupt
        ? .byTheWritersFirstRead(error, failure) : .by(error)
    }
  }

  /// Closes all that the open had opened, which is the writer alone where its own checks refuse it. Returns the error of the open,
  /// which says what became of a writer's log that was lost.
  static func refusal(
    _ path: String, for refused: Refused, closing writer: Connection, and readers: [Connection]
  ) -> SQLiteError {
    // the one look by which all that follows goes: by two of them a log that goes in between would be there for the first and
    // lost for the second, and the refusal would tell of both. On every way out: the writer may be the last to have a log that is
    // gone from its path, and its close copies none
    let foundWrong: SQLiteFailure? =
      if case .byTheWritersFirstRead(_, let failure) = refused { failure } else { nil }
    let log: Connection.LogAtTheEnd =
      writer.hasLostItsLog ? writer.saveItsLostLog(unless: foundWrong) : .isThere
    // its close would copy its log into the file and delete the log by its path, and what is there by now can be the log
    // of another file, with the only copy of its last writes. The readers close before it, and only the last one to close
    // does either
    writer.setCopiesLogOnClose(false)
    let refusal =
      switch refused {
      case .by(let error): writer.refusal(path, by: error, log: log)
      case .byAFirstRead(let error), .byTheWritersFirstRead(let error, _):
        if case .isThere = log {
          writer.refusal(path, by: error, log: log)
        } else {
          writer.refusalAsItsFileWasReplaced(path, orWhatIsBeside: .log, log: log)
        }
      case .asItWasReplaced(let lost):
        writer.refusalAsItsFileWasReplaced(path, orWhatIsBeside: lost, log: log)
      }
    for reader in readers { reader.close() }
    writer.close()
    return refusal
  }

  deinit {
    writer.close()
    readers.close()
  }

  /// Closes the database where none of its files is lost, and says so by `SQLiteClose.closed`. The calls already made run first, later ones throw
  /// `SQLiteError.closed`, and the file is no longer open here once this returns.
  ///
  /// **Where a file is lost it closes nothing.** SQLite would copy the log that it has open into the database's file and delete by its path what
  /// is there, a log of another program too, and this program may be the last to have the rows. So once the calls made before have run it
  /// looks, on the writer's thread, as `db.lostFiles()` does, and returns `SQLiteClose.stillOpen(lostFiles:)`, with the database open as
  /// before and nothing copied or deleted. What `db.lostFiles()` does not tell, as a file that was written over in its place by `cp`, this does not
  /// tell either: see there. A call that is made while it waits and looks throws `SQLiteError.closed` also where the database then stays
  /// open.
  ///
  /// The writer closes last, and SQLite then copies the log (the `-wal` file) into the database file and removes it, so that
  /// the file alone is the whole database. It does so only where nothing else has the file open, neither another program nor
  /// another `SQLiteDatabase` of this one, and where the copy can be made. Otherwise, as on a full disk, the log stays and may
  /// hold the last committed writes, and nothing tells the caller; none is lost, as the next open reads both. Before a copy of the
  /// file alone, call `emptyWriteAheadLog()`, which throws where it cannot copy the log, and then this, with no write of any program from
  /// the first until the copy is made: one may be in the log alone again.
  ///
  /// Each connection looks once more right before SQLite closes it, and SQLite copies and deletes nothing for one that finds a file lost. What
  /// stays is this:
  /// - a file that is lost in the microseconds between a connection's look and SQLite's own work is not seen: SQLite can then copy the log
  ///   into the file, or delete a log that was put at the path in that moment;
  /// - one that is lost after the first look and before the last connection closes keeps nothing open: `closed` is returned, and the rows
  ///   of a log that was deleted in that moment are gone.
  public func close() async -> SQLiteClose {
    writer.stopTakingCalls()
    readers.stopTakingCalls()
    await readers.callsHaveEnded()
    let looked = await writer.afterTheCalls { connection in
      Result { () throws(SQLiteError) in try connection.lostFiles() }
    }
    let stillOpen: SQLiteClose
    switch looked {
    // nil where another close has ended it meanwhile
    case nil, .success([]):
      await closeEachConnection()
      return .closed
    case .success(let lost): stillOpen = .stillOpen(lostFiles: lost)
    case .failure(let error): stillOpen = .stillOpenAsTheLookFailed(error)
    }
    writer.takeCallsAgain()
    readers.takeCallsAgain()
    return stillOpen
  }

  /// Closes the database also where a file of it is lost, and copies and deletes nothing then: what is at its paths stays as it is, a log beside
  /// its file too, which the next open reads with it. **What only this program had is gone**: the rows in a file or a log that was
  /// deleted, and those in its memory alone. So it is for a database whose rows were saved, by the steps that `SQLiteClose.stillOpen` names, or are not
  /// wanted, as in a test. Where no file is lost it is what `close()` is.
  ///
  /// The calls already made run first, and later ones throw `SQLiteError.closed`.
  public func closeGivingUpLostFiles() async {
    writer.stopTakingCalls()
    await closeEachConnection()
  }

  /// The writer last, as the last to close copies the log.
  private func closeEachConnection() async {
    await readers.closeAndWait()
    await writer.closeAndWait()
  }

  /// One IMMEDIATE transaction, rolled back when `body` throws. Writes run one at a time: in the order called, but that one
  /// with the turn `.beforeOrdinaryWritesThatWait` goes before those that wait and were called without it. That is for a write
  /// that a person waits for: where such writes come without a pause, the ordinary ones wait without end. The priority
  /// of the caller's task changes nothing.
  ///
  /// Synchronous, so nothing is awaited while the write lock is held. Cancelled before `body` starts, also while the write
  /// waits for another program's lock: `CancellationError` at once, and `body` never runs. Once started, it runs to its end.
  ///
  /// A write that waits for another program's lock is under way: until that wait is over, by the lock or by the end of the
  /// `busyTimeout`, every other write waits behind it, whatever its turn. It is so too where its caller was cancelled and has gone
  /// on.
  ///
  /// `body` runs on the writer's thread, outside the caller's task: a `@TaskLocal` has its default value there and
  /// `Task.isCancelled` is false. Read either before the call, into a constant `body` captures.
  @discardableResult
  public func write<T: Sendable>(
    turn: SQLiteWriteTurn = .ordinary, _ body: @Sendable (SQLiteWriteTx) throws -> T
  ) async throws -> T {
    try await writer.perform(turn: turn, in: Self.writing) { connection in
      try Self.write(on: connection, checkingForeignKeys: false, body)
    }
  }

  private static let writing = Lane.Frame(
    begin: { try $0.control("BEGIN IMMEDIATE", during: .beginWrite) },
    commit: committing, undo: { $0.rollbackIfOpen() }, end: { _ in })

  /// One that fails (a deferred foreign key) leaves the transaction open, which the frame then rolls back.
  private static let committing: @Sendable (Connection) throws -> Void = {
    try $0.commit()
  }

  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func write<T: Sendable>(
    turn: SQLiteWriteTurn = .ordinary, _ body: @Sendable (SQLiteWriteTx) async throws -> T
  ) async throws -> T {
    fatalError("unavailable")
  }

  /// For a migration that rebuilds a table others reference: foreign keys are not enforced while `body` runs, so a
  /// DROP deletes no child row; every reference is checked before the commit. Otherwise as a `write` of the turn
  /// `.ordinary`: one of the other turn goes before it while it waits.
  @discardableResult
  public func writeWithoutForeignKeys<T: Sendable>(
    _ body: @Sendable (SQLiteWriteTx) throws -> T
  ) async throws -> T {
    try await writer.perform(in: Self.writingWithoutForeignKeys) { connection in
      try Self.write(on: connection, checkingForeignKeys: true, body)
    }
  }

  private static let writingWithoutForeignKeys = Lane.Frame(
    begin: {
      try $0.stopEnforcingForeignKeys()
      try writing.begin($0)
    },
    commit: committing, undo: writing.undo, end: { $0.enforceForeignKeys() })

  /// Rebuilds the file to the size its rows need, with SQLite's VACUUM. Returns whether the file has its new size
  /// already: not while a read under way still needs the log, and then a later write brings it. Needs free disk
  /// space of about the file's size; the `-wal` file keeps its size until `emptyWriteAheadLog()` cuts it or `close()` removes it.
  ///
  /// The rowids of a table without an INTEGER PRIMARY KEY may change. A full-text index whose `content=` is such a table then
  /// gives other rows than were found: give the table an INTEGER PRIMARY KEY, or rebuild the index.
  ///
  /// It waits among the ordinary writes, so a `write` with the turn `.beforeOrdinaryWritesThatWait` goes before it while it
  /// waits. Cancelled until its turn comes, it throws `CancellationError` and rebuilds nothing. After that it runs to its
  /// end, its wait for another program's lock included, and its caller waits for that: SQLite waits and rebuilds in one call.
  @discardableResult
  public func vacuum() async throws -> Bool {
    try await writer.perform { connection in try connection.vacuum() }
  }

  /// Writes a copy of the whole database into a new file at `path`, by a connection that is open already. So it can also be
  /// called where the database's own file was deleted, moved, replaced by another or emptied, and no other program can open it
  /// any more: the copy has the rows written after the loss too. The copy of a file that was deleted or moved has every row, but
  /// where one of the six things is so that are listed below.
  ///
  /// The copy is one file with no log beside it, and opens as `.mustExist`, with the `PRAGMA user_version` and the full-text
  /// indexes of the database. It has every write that returned before this call, and none that begins once the copy is under
  /// way: it is made by one of the four readers, so writes go on meanwhile, and the log is not emptied, as under a long read.
  /// The rowids of a table without an INTEGER PRIMARY KEY may change, as by `vacuum()`.
  ///
  /// Nothing may be at `path`, no empty file and no link either, nor at it with `-journal`, `-wal` or `-shm` after it, and its
  /// folder has to be there. It is a path as it stands, also where it begins with `file:` or has a `?` in it. The file is
  /// readable and writable for its owner alone, whatever the database's own file is.
  ///
  /// It returns once the copy and its entry in the folder are synced, as a commit is. **A file at `path` is a whole copy only
  /// once the call has returned**: a program killed meanwhile leaves a part of one there, which may open. Where the call throws
  /// `SQLiteError.cannotWriteCopy` it has taken away what it made, but for a copy that is whole and whose folder the system
  /// could not sync: that one stays, and the words say so. Some file systems, as of a network folder, sync no folder at all:
  /// the call returns there, and when the entry is safe is the file system's own affair.
  ///
  /// Where the file was emptied, or cut short, and the log does not hold every page that is gone, there is no whole copy to
  /// make, and the call throws. It looks for that first, and rows that this program has in its memory alone can still be read
  /// after it. It throws so too where a shorter database was written over the file in its place, by `cp`, and the reader that is to
  /// write the copy has the first page from before in its memory, by which its reads fail with `isCorrupt`.
  ///
  /// In every other case the reader that writes the copy lets go of what it has in its memory: a row of a file that was written
  /// over in its place, and has its length, can be gone by it. It is so too where a file is cut while the copy is written, and
  /// where so few pages are gone that they may all be free ones, which no copy needs, or where a part of the file is gone and the
  /// database was made by another program with `auto_vacuum`.
  ///
  /// It throws too where SQLite cannot make a table or an index again by its definition, as of one that another program made with
  /// less strict settings: `db.read` still gives the rows.
  ///
  /// Six things it does not know, and the
  /// copy can then lack rows, or hold wrong ones, or zeros in the place of a part of a long value, with no error and with an
  /// `ok` of `PRAGMA integrity_check`. README says how these are found, in step 2 of "Write copied rows into a backup":
  /// - the file, or the log, was written over in its place by something else than SQLite, or the log was cut: `cp` over a file
  ///   does both;
  /// - the file was emptied or cut short, and since then a write, `vacuum()`, `emptyWriteAheadLog()` or another program has
  ///   copied the log into it, so that it has its length again;
  /// - the open met the log or the `-shm` file of another database beside the file;
  /// - another file was put at the path while the log was beside it, which `lostFiles()` tells for as long as that file is there,
  ///   and another program opened that one: it can have written the log into it and have marked the log as written, so that the
  ///   rows which were in the log alone are read here from a file that never got them;
  /// - the log or the `-shm` file was deleted while the database was open here, which `lostFiles()` tells, and another program
  ///   has opened the path since: what it wrote may be missing, and each of the two may have written over the other's, or have
  ///   changed or deleted rows in the file. It stays so where the file is gone from the path later, which no later answer of
  ///   `lostFiles()` may show: a program remembers that the log or the `-shm` file was lost while the file was there.
  ///   A row of its own that a copy then lacks can still be read inside a `write`, whose connection has it in its memory;
  /// - the file was moved or renamed, and another program opened it under the name or in the folder that it has now: it can have
  ///   changed or deleted rows in the file, which are in this program's memory alone then. No answer of `lostFiles()` tells it.
  ///
  /// Cancelled before a reader is free for it, it throws `CancellationError` and makes nothing. After that it runs to its end,
  /// and its caller waits for that: the copy is then there.
  public func writeCopy(to path: String) async throws {
    try await readers.perform { connection in try connection.writeCopy(to: path) }
  }

  /// Whether the files at the path are still those that are open here: each of the database's file, its log (`-wal`) and its
  /// `-shm` file that is not, in this order, and none where all is well.
  ///
  /// The `-shm` file holds no row, and is named as two programs with a different one each do not know of each other: a program
  /// that opens the path after it was deleted makes another, and each of the two can write over the other's commits.
  ///
  /// It is for a program that watches its own database, as another program can delete, move, replace or empty the files at any
  /// time, and this one's reads and writes go on without an error; of an emptied file they can fail with `isCorrupt`. A
  /// program that opens the path then does not get this database, and what is written here can be gone with the end of this
  /// program: it takes no more work, and calls `writeCopy(to:)`. README has such a program, and what a person does then, under
  /// "Watch the files of an open database".
  ///
  /// It asks the system about the files, reads no row and waits for no write and no lock, so it can be called each second. It
  /// waits where all four readers have a read under way: `tx.lostFiles()`, which is asked inside a body, waits for none, and
  /// is for a program that looks before it confirms a write. Nothing is looked at by itself, between two calls or before the
  /// first.
  ///
  /// The files are told by their numbers and by the number of the volume that they are on. So one that was moved and put back is
  /// not lost, and one is where another disk was mounted over its own. One whose disk was away and is back is lost or not by the
  /// number that the volume has then: a folder that is mounted again can have the one from before, and a disk that was pulled out
  /// and put in again can have another, and each of its files is told as replaced then, though they are the same ones. The log and
  /// the `-shm` file cannot be missing by a close of another program, which leaves both while this one has the database open. These
  /// are not told:
  /// - a file, or a log, that was written over in its place, as by `cp`, or that was cut and has bytes left;
  /// - a file that was emptied or cut short, where a write, `vacuum()`, `emptyWriteAheadLog()` or another program has copied the
  ///   log into it since: it has bytes again, or its length, and pages may be missing;
  /// - a log that was cut to no bytes by something else than SQLite, as `emptyWriteAheadLog()` leaves one so too;
  /// - a log or a `-shm` file that was put in the other's place in the moment between SQLite's open of it and the look at its
  ///   number, both while the database was opened: it is taken for its own. The database's file has such a moment for a file
  ///   of the same number alone, on another volume that is mounted in it. Where another file was at the path for that moment
  ///   and the right one came back, the volume is not looked at from then on, and the number alone tells;
  /// - what was lost before this open. So it is too with a `-shm` file that another database of the same process has open:
  ///   SQLite takes one such file for all connections of a process, and that one tells the loss;
  /// - a link in the path given to the open that was pointed elsewhere since: the paths are those of the files themselves.
  ///
  /// On macOS a FAT or exFAT volume gives a log of no bytes another number than it has with its first one. So a log is not told as replaced
  /// where one with another number has the same first bytes and the same length as the one that is open here. A log that held a page as the database was opened and
  /// was emptied since is told as replaced on such a volume when it is not, until the next write.
  ///
  /// Cancelled before a reader is free for it, it throws `CancellationError`.
  public func lostFiles() async throws -> [SQLiteLostFile] {
    try await readers.perform { connection in try connection.lostFiles() }
  }

  /// Copies the write-ahead log (the `-wal` file) into the database file and cuts the log to no bytes: neither file
  /// holds after it what the writes called before it deleted or replaced (a full-text index apart). It returns once
  /// that is done and synced, and throws where it is not.
  ///
  /// It waits among the ordinary writes, so a `write` with the turn `.beforeOrdinaryWritesThatWait` goes before it until its
  /// turn comes. Then it waits for the reads under way, and every write waits behind it, those of other connections too;
  /// reads go on. A read, or another connection's write, that lasts past the `busyTimeout` of the open ends it
  /// with `SQLiteError.busy`: call again. Cancelled until its turn comes, it throws `CancellationError` and empties
  /// nothing. After that it goes on to its end, its waits included, and its caller waits for that: SQLite waits and copies in
  /// one call.
  ///
  /// Where a file of the database is lost it copies nothing, cuts nothing and throws `SQLiteError.filesAreLost`: it looks as `db.lostFiles()`
  /// does, on the writer's thread once its turn has come, right before SQLite is asked. One that is lost while SQLite waits for the reads
  /// under way is not seen by that look.
  public func emptyWriteAheadLog() async throws {
    try await writer.perform { connection in try connection.emptyWriteAheadLog() }
  }

  /// The pages this database's writes put into the log since it was opened, those of the writes called before this
  /// included: what one write cost is the difference of two. It waits among the ordinary writes, so those of a `write` with the
  /// turn `.beforeOrdinaryWritesThatWait` that is called while it waits are included too.
  ///
  /// It returns once every write called before it has ended, one that threw or was cancelled too, whose caller can be told
  /// before that: a write that is cancelled while it waits for another program's lock tells its caller at once, and still has
  /// the connection until that wait ends. So a program that stops its work calls it last, to know that no write is under way.
  /// It waits for no read. Cancelled until its turn comes, it throws `CancellationError` at once, and says nothing of the writes.
  public func pagesWritten() async throws -> Int64 {
    try await writer.perform { connection in connection.pagesWritten }
  }

  /// In the transaction that `writing` began, up to its commit.
  private static func write<T>(
    on connection: Connection, checkingForeignKeys: Bool, _ body: (SQLiteWriteTx) throws -> T
  ) throws -> T {
    let tx = SQLiteWriteTx(connection)
    let value = try run(body, with: tx)
    guard connection.isInTransaction else { throw SQLiteError.rolledBack(sql: nil) }
    if let sql = tx.madeTemporary { throw SQLiteError.connectionSetting(sql: sql) }
    if checkingForeignKeys {
      let violations = try connection.foreignKeyViolations()
      guard violations.isEmpty else { throw SQLiteError.foreignKeyViolations(violations) }
    }
    return value
  }

  /// `tx` ends before its transaction does, so a value that escaped its body never meets a later call's.
  private static func run<Tx: SQLiteReadTx, T>(_ body: (Tx) throws -> T, with tx: Tx) throws -> T {
    defer { tx.end() }
    return try body(tx)
  }

  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func writeWithoutForeignKeys<T: Sendable>(
    _ body: @Sendable (SQLiteWriteTx) async throws -> T
  ) async throws -> T {
    fatalError("unavailable")
  }

  /// One snapshot, taken when `body` starts; reads run side by side. Cancellation, and a `@TaskLocal` in
  /// `body`, as `write`'s.
  ///
  /// Past `limit`, counted from the call, a body still waiting for a reader, or for another program's lock on the file,
  /// never runs, and one that started has its running statement stopped and its later ones refused:
  /// `SQLiteError.timedOut`. A body that asks SQLite for nothing more returns its value, however late.
  public func read<T: Sendable>(
    within limit: Duration? = nil, _ body: @Sendable (SQLiteReadTx) throws -> T
  ) async throws -> T {
    let limit = limit.map(ReadLimit.init)
    return try await readers.perform(within: limit, in: Self.reading) { connection in
      if let limit, limit.hasPassed { throw limit.neverStartedError }
      let tx = SQLiteReadTx(connection, readOnly: true)
      guard let limit else { return try Self.run(body, with: tx) }
      return try connection.limited(to: limit) { try Self.run(body, with: tx) }
    }
  }

  private static let reading = Lane.Frame(
    begin: {
      try $0.control("BEGIN DEFERRED", during: .beginRead)
      // a deferred BEGIN takes no snapshot until the first read: read now, so the snapshot is the body's start
      _ = try $0.pragma("PRAGMA schema_version", during: .beginRead)
    },
    commit: committing, undo: { $0.rollbackIfOpen() }, end: { _ in })

  @available(
    *, unavailable,
    message:
      "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
  )
  public func read<T: Sendable>(
    within limit: Duration? = nil, _ body: @Sendable (SQLiteReadTx) async throws -> T
  ) async throws -> T {
    fatalError("unavailable")
  }
}

extension SQLiteDatabase {
  /// OneSQLiteTesting's `executeWithoutSecureDelete`, which needs a connection this package gives to nobody: on one of its
  /// own, opened for the one statement.
  package static func execute(_ sql: SQL, withoutSecureDeleteOnDatabaseAt path: String)
    throws(SQLiteError) -> Int
  {
    let connection = try Connection(
      writing: path, file: .mustExist, busyTimeout: SQLiteDatabase.busyTimeoutLeftOut)
    defer { connection.close() }
    try connection.control("PRAGMA secure_delete = OFF", during: .open)
    switch try connection.execute(sql.text, binding: sql.binds, pieces: sql.pieces) {
    case .changed(let rows): return rows
    case .madeTemporary: throw .connectionSetting(sql: sql.text)
    }
  }
}

extension SQLiteDatabase {
  /// What `work` gives on each connection of `lane`, once each was free for it: after the calls made before. `work` gives nil on a
  /// connection where it was done before.
  private func onEachConnection<T: Sendable>(
    of lane: Lane, _ work: @escaping @Sendable (Connection) -> T?
  ) async throws -> [T] {
    var given: [T] = []
    while given.count < lane.threadCount {
      given += try await withThrowingTaskGroup(of: T?.self) { group in
        for _ in 0..<lane.threadCount {
          group.addTask {
            try await lane.perform { connection in
              if let given = work(connection) { return given }
              // holds the thread, so that one that has another connection takes the next call
              pause(.milliseconds(1))
              return nil
            }
          }
        }
        return try await group.reduce(into: []) { given, one in if let one { given.append(one) } }
      }
    }
    return given
  }

  /// OneSQLiteTesting's `statementsThatRan(on:_:)`, called by nothing else, with one `endNotingStatements()` after each that
  /// returned true. False, and nothing is begun, where another has begun and not ended.
  ///
  /// In a task of its own, as the other too: a cancelled one would leave some connections noting, for good.
  package func beginNotingStatements() async throws -> Bool {
    try await Task {
      // the writer first here, and last at the end: who gets it finds no reader that notes for another
      guard try await writer.perform({ $0.beginNotingStatements() }) else { return false }
      _ = try await onEachConnection(of: readers) { $0.beginNotingStatements() ? () : nil }
      return true
    }.value
  }

  /// The statements of every call made before this one, but of those that ended before `beginNotingStatements()`. Throws
  /// `SQLiteError.closed` where the database was closed.
  package func endNotingStatements() async throws -> NotedStatements {
    let noted = try await Task {
      let ofReaders = try await onEachConnection(of: readers, Self.statementsNoted)
      return try await ofReaders + onEachConnection(of: writer, Self.statementsNoted)
    }.value
    var places: [ExactText: Int] = [:]
    var statements: [NotedStatement] = []
    for statement in noted.joined().sorted(by: { $0.began < $1.began }) {
      if let place = places[ExactText(statement.sql)] {
        statements[place].runs += statement.runs
        statements[place].steps += statement.steps
      } else {
        places[ExactText(statement.sql)] = statements.count
        statements.append(statement)
      }
    }
    let limit = StatementNotes.limit
    guard statements.count <= limit else {
      return .tooMany(limit: limit, onePastIt: statements[limit].sql)
    }
    return .all(statements)
  }

  /// Each plan by the connection that ran the statement: two can have read other statistics, of which SQLite tells none that
  /// they changed.
  @Sendable private static func statementsNoted(on connection: Connection) -> [NotedStatement]? {
    guard let notes = connection.endNotingStatements() else { return nil }
    defer { reading.undo(connection) }
    let began = Result { () throws(SQLiteError) in
      try connection.control("BEGIN DEFERRED", during: .beginRead)
    }
    return notes.inOrder.map { run in
      NotedStatement(
        sql: run.sql,
        plan: began.flatMap { _ in
          Result { () throws(SQLiteError) in try connection.plan(of: run.statement) }
        }, runs: run.count, steps: run.steps, began: run.began)
    }
  }
}

public class SQLiteReadTx: ~Sendable {
  private var connection: Connection?
  private let isReadOnly: Bool

  fileprivate init(_ connection: Connection, readOnly: Bool) {
    self.connection = connection
    isReadOnly = readOnly
  }

  fileprivate func end() { connection = nil }

  fileprivate func connection(for sql: String) throws(SQLiteError) -> Connection {
    guard let connection else { throw .transactionEnded }
    try connection.refuseAfterTheLimitOrARollback(sql)
    return connection
  }

  /// Every row at once, in memory: where nothing bounds their count, `forEachRow` keeps none.
  public func rows(_ sql: SQL) throws(SQLiteError) -> [SQLiteRow] {
    try rows(sql, atMostOne: false, oneColumn: false)
  }

  /// Gives `body` each row in turn and keeps none, so that memory does not grow with their count. The rows of a RETURNING too:
  /// SQLite has then made every change before the first row comes, and keeps the rows in a temporary file where they are many.
  ///
  /// What `body` throws leaves the call, and no further row is read; the transaction goes on where that error is caught.
  /// `body` may call the transaction: another statement, the same one again, and a `forEachRow` inside.
  ///
  /// It may write to any table but one that this statement reads (`SQLiteError.writeOfWhatIsRead`), itself or by a trigger or
  /// a foreign key's action, as SQLite does not say whether a row so written comes. Refused so are also:
  /// - an ALTER TABLE of a table that is read;
  /// - a write through a view that this statement reads, whatever table its trigger writes to;
  /// - a write to a table whose name this statement gives to a CTE that is `MATERIALIZED` and of which it uses no column, as in
  ///   `SELECT count(*)`, though it reads the CTE alone: give the CTE another name;
  /// - every write where this statement is a PRAGMA, as `PRAGMA foreign_key_check` is: SQLite does not say which tables it reads.
  ///   Take its rows with `rows`, and write then.
  ///
  /// A statement that writes and returns rows has read all that it reads by its first row, so `body` may then write to every
  /// table, also to the one that it changed. But until this call has returned SQLite itself refuses the DROP of any table,
  /// index or column as locked, whichever statement gives the rows.
  ///
  /// Not known, and so not refused, is what a statement reads or changes with no word of SQLite's. Rows so inserted may come,
  /// without an end where each brings one more:
  /// - what a virtual table reads of its own: a write to the `content=` table of an FTS5 index that is read, to a table that
  ///   the index keeps for itself, or to one that `pragma_foreign_key_check` and its like read in a SELECT;
  /// - `sqlite_sequence`, which an INSERT into a table with AUTOINCREMENT changes.
  ///
  /// Where the limit of `read(within:)` passes between two rows, no further one comes: `SQLiteError.timedOut`.
  public func forEachRow(_ sql: SQL, _ body: (SQLiteRow) throws -> Void) throws {
    try connection(for: sql.text).forEachRow(
      sql.text, binding: sql.binds, pieces: sql.pieces, readOnly: isReadOnly, body)
  }

  public func row(_ sql: SQL) throws(SQLiteError) -> SQLiteRow? {
    try rows(sql, atMostOne: true, oneColumn: false).first
  }

  /// Nil for no row and for NULL: where the two differ, `row` is nil for no row alone, and `oneValue` reads what is always
  /// there, as a count is, into no Optional.
  public func value(_ sql: SQL) throws(SQLiteError) -> Int64? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Int? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Double? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Bool? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> String? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Data? { try one(sql) }
  public func value(_ sql: SQL) throws(SQLiteError) -> Date? { try one(sql) }

  /// The value of a statement that always gives one row, as `SELECT count(*)`, `PRAGMA user_version` and the RETURNING of an
  /// INSERT of one row do: no row is `SQLiteError.noRow`, and a NULL is `SQLiteError.noValue`. Where either may come, `value`
  /// gives nil for it: `max()`, `min()`, `avg()` and `sum()` give their one row over no rows too, with a NULL. A second row and a second column are refused as `value` refuses them.
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Int64 { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Int { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Double { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Bool { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> String { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Data { try certain(sql) }
  public func oneValue(_ sql: SQL) throws(SQLiteError) -> Date { try certain(sql) }

  public func values(_ sql: SQL) throws(SQLiteError) -> [Int64] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Double] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Bool] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [String] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Data] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Date] { try column(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int64?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Int?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Double?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Bool?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [String?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Data?] { try optionalColumn(sql) }
  public func values(_ sql: SQL) throws(SQLiteError) -> [Date?] { try optionalColumn(sql) }

  @available(
    *, unavailable,
    message:
      "a value is read as Int64, Int, Double, Bool, String, Data or Date: read it into an Optional of one of them and convert (an enum's or an id's init(rawValue:)); a column of unknown type is read through tx.row as SQLiteValue"
  )
  public func value<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "a value is read as Int64, Int, Double, Bool, String, Data or Date: read it into one of them and convert (an enum's or an id's init(rawValue:)); a column of unknown type is read through tx.row as SQLiteValue"
  )
  public func oneValue<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "values are read as an array of Int64, Int, Double, Bool, String, Data or Date, or of an Optional of one: read them into one of those and convert (an enum's or an id's init(rawValue:))"
  )
  public func values<T>(_ sql: SQL) throws(SQLiteError) -> T { fatalError("unavailable") }

  /// What `db.lostFiles()` says, asked of the connection that the body has, so that it waits for no reader and for nothing
  /// else. The documentation of `db.lostFiles()` has what it tells and what it does not.
  ///
  /// For a program that confirms no write into a file that is gone: it asks this last in the body of each `write`, and throws
  /// where a file is lost, which writes nothing. It says what is so as it is asked, so a loss between it and the commit is not
  /// told, and neither is one after the commit: such a program asks `db.lostFiles()` each second beside it, as any that runs
  /// for long. What the body itself has read or written before makes no difference to the answer.
  public func lostFiles() throws(SQLiteError) -> [SQLiteLostFile] {
    guard let connection else { throw .transactionEnded }
    return try connection.lostFiles()
  }

  fileprivate func rows(_ sql: SQL, named: String? = nil, atMostOne: Bool, oneColumn: Bool)
    throws(SQLiteError) -> [SQLiteRow]
  {
    try connection(for: sql.text).rows(
      sql.text, binding: sql.binds, pieces: sql.pieces, named: named ?? sql.text,
      readOnly: isReadOnly,
      atMostOne: atMostOne, oneColumn: oneColumn)
  }

  private func one<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> T? {
    try rows(sql, atMostOne: true, oneColumn: true).first?.onlyOptionalValue()
  }

  private func certain<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> T {
    guard let row = try rows(sql, atMostOne: true, oneColumn: true).first else {
      throw .noRow(sql: sql.text)
    }
    guard row.values[0] != .null else {
      throw .noValue(column: row.columns.names[0], sql: sql.text, wanted: T.sqliteTypeName)
    }
    return try row.onlyValue()
  }

  private func column<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T] {
    try rows(sql, atMostOne: false, oneColumn: true).map { row throws(SQLiteError) in
      try row.onlyValue()
    }
  }

  private func optionalColumn<T: SQLiteConvertible>(_ sql: SQL) throws(SQLiteError) -> [T?] {
    try rows(sql, atMostOne: false, oneColumn: true).map { row throws(SQLiteError) in
      try row.onlyOptionalValue()
    }
  }

  /// Runs nothing, and makes every refusal a call makes before running but those its values alone show (a NaN, a
  /// Date outside its years) and those of the call (`execute` for rows, a write in a read). The names of the result's
  /// columns, which it returns, tell the call: none for `execute`, one for `value`, `oneValue` and `values`.
  @discardableResult
  public func prepare(_ sql: SQL) throws(SQLiteError) -> [String] {
    try connection(for: sql.text).check(sql.text, pieces: sql.pieces)
  }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func rows(_ sql: String) throws(SQLiteError) -> [SQLiteRow] { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func forEachRow(_ sql: String, _ body: (SQLiteRow) throws -> Void) throws {
    fatalError("unavailable")
  }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func row(_ sql: String) throws(SQLiteError) -> SQLiteRow? { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  @_disfavoredOverload
  public func value<T>(_ sql: String) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  @_disfavoredOverload
  public func oneValue<T>(_ sql: String) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  @_disfavoredOverload
  public func values<T>(_ sql: String) throws(SQLiteError) -> T { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func prepare(_ sql: String) throws(SQLiteError) -> [String] { fatalError("unavailable") }
}

public final class SQLiteWriteTx: SQLiteReadTx, ~Sendable {
  /// The commit refuses it too: a body that caught `execute`'s refusal keeps nothing outside the file.
  fileprivate var madeTemporary: String?

  fileprivate init(_ connection: Connection) {
    super.init(connection, readOnly: false)
  }

  /// The rows it changed itself: a trigger's and a cascade's not counted. 0 for what is no INSERT, UPDATE or DELETE (a change
  /// of the schema, a REINDEX, an ANALYZE), whatever rows SQLite writes and counts meanwhile.
  @discardableResult
  public func execute(_ sql: SQL) throws(SQLiteError) -> Int {
    let executed = try connection(for: sql.text).execute(
      sql.text, binding: sql.binds, pieces: sql.pieces)
    switch executed {
    case .changed(let rows): return rows
    case .madeTemporary:
      if madeTemporary == nil { madeTemporary = sql.text }
      throw .connectionSetting(sql: sql.text)
    }
  }

  /// The id of the one row inserted, read with an added RETURNING of the rowid: the statement's own, never a trigger's. Where an
  /// `ON CONFLICT … DO UPDATE` updated a row in place of the insert, it is the id of the row updated, and nothing tells the two
  /// apart. One whose own WHERE left the row as it was gives none: `SQLiteError.nothingInserted`.
  @discardableResult
  public func insert(_ sql: SQL) throws(SQLiteError) -> Int64 {
    let pieces = try connection(for: sql.text).insertion(of: sql.text, pieces: sql.pieces)
    let returning = SQL(pieces: pieces, binds: sql.binds)
    // of one column by the RETURNING that the package wrote
    let inserted = try rows(returning, named: sql.text, atMostOne: true, oneColumn: false)
    guard let row = inserted.first else { throw .nothingInserted(sql: sql.text) }
    return try row.onlyValue()
  }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func execute(_ sql: String) throws(SQLiteError) -> Int { fatalError("unavailable") }

  @available(
    *, unavailable,
    message:
      "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
  )
  public func insert(_ sql: String) throws(SQLiteError) -> Int64 { fatalError("unavailable") }
}

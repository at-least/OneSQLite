import CSQLite
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import OneSQLite

/// What stands at a database's path in place of its file.
enum WrongFile: String, CaseIterable {
  case text = "6000 bytes of text"
  case zeros = "4096 zero bytes"
  case startOfTheDatabase = "the first 511 bytes of the database's own file"
  /// Not the one SQLite writes itself, "S". SQLite takes any one byte for an empty file, and deletes the log beside an empty file at its first statement.
  case oneByte = "one byte"
  /// Fewer bytes than the 16 a database begins with, which SQLite answers as a read cut short.
  case word = "the 5 bytes `hello`"
  case startOfTheFirstBytes = "the 6 bytes `SQLite`"
  case fewZeros = "5 zero bytes"
  /// All but the last of the 16, which is a 0, as is every byte that a read cut short does not give.
  case allButTheLastOfTheFirstBytes = "the 15 bytes `SQLite format 3`"

  func bytes(inPlaceOf database: Data) -> Data {
    switch self {
    case .text: Data(repeating: UInt8(ascii: "a"), count: 6000)
    case .zeros: Data(repeating: 0, count: 4096)
    case .startOfTheDatabase: database.prefix(511)
    case .oneByte: Data("\n".utf8)
    case .word: Data("hello".utf8)
    case .startOfTheFirstBytes: Data("SQLite".utf8)
    case .fewZeros: Data(repeating: 0, count: 5)
    case .allButTheLastOfTheFirstBytes: Data("SQLite format 3".utf8)
    }
  }
}

/// The log that stands beside a wrong file, by what the last session of the database wrote.
enum LogBeside: String {
  case none = "no log"
  case ofARow = "the log of a row"
  /// SQLite reads that page from the log, not from the file.
  case withTheFirstPage = "a log that holds the first page"
}

struct WrongFileCase: CustomTestStringConvertible {
  let wrong: WrongFile
  let log: LogBeside
  let besideAJournal: Bool
  var testDescription: String {
    "\(wrong.rawValue) beside \(log.rawValue)\(besideAJournal ? " and the journal of a first start" : "")"
  }

  static let all: [WrongFileCase] =
    [WrongFile.text, .zeros, .oneByte].flatMap { wrong in
      [LogBeside.ofARow, .withTheFirstPage].flatMap { log in
        [false, true].map { WrongFileCase(wrong: wrong, log: log, besideAJournal: $0) }
      }
    }
    + [WrongFile.word, .startOfTheFirstBytes, .fewZeros, .allButTheLastOfTheFirstBytes].flatMap {
      wrong in
      [LogBeside.none, .ofARow, .withTheFirstPage].map {
        WrongFileCase(wrong: wrong, log: $0, besideAJournal: false)
      }
    } + [
      WrongFileCase(wrong: .startOfTheDatabase, log: .ofARow, besideAJournal: false),
      WrongFileCase(wrong: .text, log: .none, besideAJournal: true),
    ]
}

/// What an open that is refused for what the file holds leaves at the path.
@Suite struct RefusedFileTests {
  /// The file may have been put over a database's by mistake, and the log then holds the database's last writes, which are
  /// in no other file. By the journal of a first start SQLite would cut the file to no bytes, and then delete the log.
  @Test(arguments: WrongFileCase.all, [SQLiteFile.mustExist, .madeIfMissing])
  func aFileRefusedForWhatItHoldsIsKeptAsItIsWithTheLogBesideIt(
    _ given: WrongFileCase, _ file: SQLiteFile
  ) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder, readers: 1)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      try await made.closeWithEveryFileThere()
      let own = folder.appending(path: "test.db")
      let db = try SQLiteDatabase(path: own.path, file: .mustExist)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        if given.log == .withTheFirstPage { try tx.execute("PRAGMA user_version = 7") }
      }
      let right = try Data(contentsOf: own)
      let written = try Data(contentsOf: URL(filePath: own.path + "-wal"))
      try await db.closeWithEveryFileThere()

      let path = folder.appending(path: "replaced.db").path
      let bytes = given.wrong.bytes(inPlaceOf: right)
      let log = given.log == .none ? nil : written
      let journal = given.besideAJournal ? try await firstStartCutShort(folder).journal : nil
      try bytes.write(to: URL(filePath: path))
      try log?.write(to: URL(filePath: path + "-wal"))
      try journal?.write(to: URL(filePath: path + "-journal"))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, _, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: \(file)) of \(given.testDescription) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(
        failure.code == (given.wrong == .startOfTheDatabase ? SQLITE_CORRUPT : SQLITE_NOTADB))
      for (suffix, before) in [("", bytes), ("-wal", log), ("-journal", journal)] {
        let after = FileManager.default.contents(atPath: path + suffix)
        #expect(
          after == before,
          "the refusal left \(after.map { "\($0.count) bytes" } ?? "no file") at replaced.db\(suffix), want \(before.map { "the \($0.count) bytes that were there" } ?? "no file")"
        )
      }

      // by the journal of a first start SQLite would take the right file back to no bytes too
      if given.besideAJournal { try FileManager.default.removeItem(atPath: path + "-journal") }
      try right.write(to: URL(filePath: path))
      let putBack = try SQLiteDatabase(path: path, file: .mustExist)
      let rows: [Int64] = try await putBack.read { tx in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(
        rows == (given.log == .none ? [1] : [1, 2]), "1 was in the file and 2 in the log alone")
      let version: Int64 = try await putBack.read { tx in try tx.oneValue("PRAGMA user_version") }
      #expect(version == (given.log == .withTheFirstPage ? 7 : 0))
      try await putBack.closeWithEveryFileThere()
    }
  }

  /// What stands at the path as the second of two programs that start at one moment looks at it.
  enum FoundByTheSecond: CaseIterable {
    case anEmptyFile
    /// With the journal of a first start that a power loss ended, by which the other program takes the file back to empty.
    case zerosBesideAJournal
  }

  /// The log's size is asked before the file is looked at: asked after, it is the other program's, beside bytes that were
  /// read before that program wrote page 1.
  @Test(arguments: FoundByTheSecond.allCases)
  func aDatabaseThatAnotherProgramMakesAsThisOneLooksAtTheFileIsOpenedWithItsRow(
    _ found: FoundByTheSecond
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsFirstLock).path
      switch found {
      case .anEmptyFile: try Data().write(to: URL(filePath: path))
      case .zerosBesideAJournal:
        let start = try await firstStartCutShort(folder)
        try Data(repeating: 0, count: start.file.count).write(to: URL(filePath: path))
        try start.journal.write(to: URL(filePath: path + "-journal"))
      }
      let other = Mutex<Handover<Connection>?>(nil)
      defer { other.withLock { $0 }?.take()?.close() }
      VFSByFileName.once(in: folder) {
        #expect(throws: Never.self) {
          let making = try Connection(
            writing: path, file: .madeIfMissing, busyTimeout: .seconds(1))
          try making.control(
            "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", during: .statement)
          try making.control("INSERT INTO \"t\" (\"x\") VALUES (41)", during: .statement)
          let made = Handover(making)
          other.withLock { $0 = made }
        }
        return SQLITE_OK
      }
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      #expect(
        other.withLock { $0 != nil },
        "the other program made its database before the first statement"
      )
      #expect((FileManager.default.contents(atPath: path + "-wal")?.count ?? 0) > 0)
      let rows: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
      #expect(rows == [41])
      try await db.closeWithEveryFileThere()
    }
  }

  /// A path beside which the log of a lost database stands and the journal of a first start that was cut short, and that
  /// database's file, which has the row 1. The row 2 is in the log alone.
  private func lostBesideAFirstStartsJournal(_ folder: URL) async throws -> (
    path: String, file: Data
  ) {
    let made = try await freshDatabase(folder, readers: 1)
    try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    try await made.closeWithEveryFileThere()
    let own = folder.appending(path: "test.db").path
    let db = try SQLiteDatabase(path: own, file: .mustExist)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    let file = try Data(contentsOf: URL(filePath: own))
    let log = try Data(contentsOf: URL(filePath: own + "-wal"))
    try await db.closeWithEveryFileThere()
    let path = folder.appending(path: "lost.db").path
    try log.write(to: URL(filePath: path + "-wal"))
    try await firstStartCutShort(folder).journal.write(to: URL(filePath: path + "-journal"))
    return (path, file)
  }

  private func moveAway(_ path: String, in folder: URL) throws {
    try FileManager.default.moveItem(
      atPath: path, toPath: folder.appending(path: "moved" + path.suffix(4)).path)
  }

  /// As README's steps say, under "A log without its database".
  @Test func theVeryFilePutBackOnceAFirstStartsJournalIsMovedAwayHasEveryRow() async throws {
    try await withScratch { folder in
      let (path, file) = try await lostBesideAFirstStartsJournal(folder)
      try moveAway(path + "-journal", in: folder)
      try file.write(to: URL(filePath: path))
      #expect(try await rows(ofDatabaseAt: path) == [1, 2])
    }
  }

  /// What README's steps keep off, under "A log without its database", for the reason they give. The open does not tell it
  /// by the log, which no first start has beside its journal.
  @Test func theVeryFilePutBackBesideAFirstStartsJournalIsCutToNoBytesAndItsLogDeleted()
    async throws
  {
    try await withScratch { folder in
      let (path, file) = try await lostBesideAFirstStartsJournal(folder)
      try file.write(to: URL(filePath: path))
      #expect(throws: SQLiteError.emptyFile(path: path, log: try logPath(besideFileAt: path))) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      #expect(!FileManager.default.fileExists(atPath: path + "-wal"))
      #expect(!FileManager.default.fileExists(atPath: path + "-journal"))
    }
  }

  /// As README's steps say, under "A log without its database", for the reasons they give: the log would be mixed into the
  /// copy, and the journal cut it to no bytes.
  @Test func anOlderCopyPutThereOnceTheLogAndTheJournalAreMovedAwayHasItsRows() async throws {
    try await withScratch { folder in
      let (path, file) = try await lostBesideAFirstStartsJournal(folder)
      try moveAway(path + "-wal", in: folder)
      try moveAway(path + "-journal", in: folder)
      try file.write(to: URL(filePath: path))
      #expect(try await rows(ofDatabaseAt: path) == [1])
    }
  }

  /// README's order of a deletion: the file, and then the log. The program's end could not copy the log into the file, as on a
  /// full disk or where the program is killed, so the row 2 is in the log alone.
  @Test(arguments: [false, true])
  func aDeletionStoppedAfterTheFileIsRefusedAndOneAfterTheLogOpensWithoutTheLastWrite(
    _ deletesTheLogFirst: Bool
  ) async throws {
    try await withScratch { folder in
      let (lost, file) = try await lostBesideAFirstStartsJournal(folder)
      try moveAway(lost + "-journal", in: folder)
      let path = folder.appending(path: VFSByFileName.refusesTheCopyOfItsLog).path
      try file.write(to: URL(filePath: path))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      try await db.closeWithEveryFileThere()
      try #require((FileManager.default.contents(atPath: path + "-wal")?.count ?? 0) > 0)
      try FileManager.default.removeItem(atPath: deletesTheLogFirst ? path + "-wal" : path)
      if deletesTheLogFirst {
        #expect(try await rows(ofDatabaseAt: path) == [1])
      } else {
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
        }
        guard case .logWithoutDatabase(path, _) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: .madeIfMissing), whose file was deleted and whose log was not, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.logWithoutDatabase with that path"
          )
          return
        }
      }
    }
  }

  /// The order the refusal of a log without its database rests on. A SQLite that wrote the log before page 1 would leave, cut
  /// short, what that refusal takes for a lost database.
  @Test func noMomentOfAFirstStartHasALogWithBytesBesideAMissingOrAnEmptyFile() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let db = try SQLiteDatabase(
        path: folder.appending(path: VFSByFileName.watchedStart).path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      try await db.closeWithEveryFileThere()
      let moments = VFSByFileName.momentsOfTheWatchedStart
      let wrong = moments.filter { ($0.log ?? 0) > 0 && ($0.file ?? 0) == 0 }
      #expect(
        wrong.isEmpty,
        "a log with bytes beside a missing or an empty file \(wrong), of a first start's moments \(moments): see in Sources/CSQLite/sqlite3.c what the SQLite carried writes first, and whether Connection.refuseLogWithoutDatabase(at:) may still refuse"
      )
      #expect(
        moments.contains { $0.file == 0 && $0.log == nil },
        "no moment has the file SQLite made, empty: \(moments)")
      #expect(moments.contains { ($0.log ?? 0) > 0 }, "no moment has a log with bytes: \(moments)")
    }
  }

  /// Two programs start on a path where nothing is, and the other makes its database between this one's first look at the
  /// file and its look at the log. With the file not looked at again, this one would have found no file and then a log.
  @Test(arguments: [SQLiteFile.madeIfMissing, .mustBeNew])
  func aDatabaseThatAnotherProgramMakesAfterTheFirstLookIsNotTakenForALostOne(_ file: SQLiteFile)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.actedOnAfterTheFirstLookAtTheFile).path
      let other = Mutex<Handover<Connection>?>(nil)
      defer { other.withLock { $0 }?.take()?.close() }
      VFSByFileName.once(in: folder) {
        #expect(throws: Never.self) {
          let making = try Connection(
            writing: path, file: .madeIfMissing, busyTimeout: .seconds(1))
          try making.control(
            "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", during: .statement)
          try making.control("INSERT INTO \"t\" (\"x\") VALUES (41)", during: .statement)
          let made = Handover(making)
          other.withLock { $0 = made }
        }
        return SQLITE_OK
      }
      let opened: SQLiteDatabase?
      if file == .mustBeNew {
        opened = nil
        #expect(throws: SQLiteError.fileExists(path: path)) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
      } else {
        opened = try SQLiteDatabase(path: path, file: file)
      }
      try #require(
        other.withLock { $0 != nil }, "the other program made its database after the first look")
      let db = try opened ?? SQLiteDatabase(path: path, file: .mustExist)
      #expect((FileManager.default.contents(atPath: path + "-wal")?.count ?? 0) > 0)
      let rows: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
      #expect(rows == [41])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The file is put back as this one has found none and is about to look at the log: a sound database, which is opened.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aFilePutBackBetweenTheLooksIsOpenedWithItsLog(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let (lost, bytes) = try await lostBesideAFirstStartsJournal(folder)
      let path = folder.appending(path: VFSByFileName.actedOnAfterTheFirstLookAtTheFile).path
      try FileManager.default.moveItem(atPath: lost + "-wal", toPath: path + "-wal")
      let putBack = Mutex(false)
      VFSByFileName.once(in: folder) {
        #expect(throws: Never.self) { try bytes.write(to: URL(filePath: path)) }
        putBack.withLock { $0 = true }
        return SQLITE_OK
      }
      let db = try SQLiteDatabase(path: path, file: file)
      let rows: [Int64] = try await db.read { tx in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rows == [1, 2])
      #expect(putBack.withLock { $0 }, "the file was put back after the first look at it")
      try await db.closeWithEveryFileThere()
    }
  }

  /// Another program closes the database, which deletes the log, and then deletes the file, right before this one's first
  /// look at the file. With the log looked at before the file, this one would name a log that is not there.
  @Test(arguments: [SQLiteFile.mustExist, .mustBeNew, .madeIfMissing])
  func aDatabaseThatAnotherProgramClosesAndDeletesBeforeTheFirstLookHasNoLogToRefuseFor(
    _ file: SQLiteFile
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.actedOnBeforeTheFirstLookAtTheFile).path
      let making = try Connection(writing: path, file: .mustBeNew, busyTimeout: .seconds(1))
      try making.control("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT", during: .statement)
      try #require((FileManager.default.contents(atPath: path + "-wal")?.count ?? 0) > 0)
      let other = Mutex<Handover<Connection>?>(Handover(making))
      defer { other.withLock { $0 }?.take()?.close() }
      VFSByFileName.once(in: folder) {
        other.withLock { $0 }?.take()?.close()
        #expect(!FileManager.default.fileExists(atPath: path + "-wal"))
        #expect(throws: Never.self) { try FileManager.default.removeItem(atPath: path) }
        return SQLITE_OK
      }
      if file == .mustExist {
        let log =
          try realPath(folder) + "/" + VFSByFileName.actedOnBeforeTheFirstLookAtTheFile + "-wal"
        #expect(throws: SQLiteError.noFile(path: path, log: log)) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
      } else {
        let db = try SQLiteDatabase(path: path, file: file)
        let tables: Int64 = try await db.read { tx in
          try tx.oneValue("SELECT count(*) FROM sqlite_schema")
        }
        #expect(tables == 0)
        try await db.closeWithEveryFileThere()
      }
      try #require(
        other.withLock { $0 }?.take() == nil, "the other program closed it before the first look")
    }
  }

  /// SQLite takes the byte for none, and any other file of one byte is refused as no database.
  @Test(arguments: [
    (SQLiteFile.madeIfMissing, false), (.madeIfMissing, true), (.mustBeNew, false),
  ])
  func aDatabaseIsMadeOnAVolumeWhereSQLiteWritesAByteIntoAnEmptyFile(
    _ file: SQLiteFile, besideAnEmptyFile: Bool
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.onFAT).path
      if besideAnEmptyFile { try Data().write(to: URL(filePath: path)) }
      let db = try SQLiteDatabase(path: path, file: file)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (41)")
      }
      try await db.closeWithEveryFileThere()
      let again = try SQLiteDatabase(path: path, file: .mustExist)
      let rows: [Int64] = try await again.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
      #expect(rows == [41])
      try await again.closeWithEveryFileThere()
    }
  }

  @Test func aDiskThatFailsAsTheFirstBytesAreReadIsToldAsTheDisks() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsFirstLock).path
      let bytes = Data(repeating: UInt8(ascii: "a"), count: 6000)
      try bytes.write(to: URL(filePath: path))
      VFSByFileName.once(in: folder) { SQLITE_IOERR | (1 << 8) }
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (266): disk I/O error; look at the disk the file is on, and at what stands at its path with -wal, with -shm and with -journal after it: SQLite has a file at each, so no folder may be there, and this process must be allowed to read and write them. Delete none of them: the -wal can have rows that are in no other file, and the -journal what a database that is not in WAL needs to be whole again"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == bytes)
    }
  }

  /// SQLite takes the file back to no bytes by the journal, at its first statement.
  @Test(arguments: [false, true])
  func aFirstStartCutShortIsAnEmptyFileToTheNextOpen(_ pageOneIsZeros: Bool) async throws {
    try await withScratch { folder in
      let start = try await firstStartCutShort(folder)
      try #require(start.file.count == 4096)
      try #require(start.file.starts(with: Data("SQLite format 3\0".utf8)))
      try #require(start.journal.count == 512)
      let file = pageOneIsZeros ? Data(repeating: 0, count: start.file.count) : start.file
      func leave(at path: String) throws {
        try file.write(to: URL(filePath: path))
        try start.journal.write(to: URL(filePath: path + "-journal"))
      }
      let expected = folder.appending(path: "expected.db").path
      try leave(at: expected)
      #expect(
        throws: SQLiteError.emptyFile(path: expected, log: try logPath(besideFileAt: expected))
      ) {
        _ = try SQLiteDatabase(path: expected, file: .mustExist)
      }
      #expect(try Data(contentsOf: URL(filePath: expected)) == Data())
      #expect(!FileManager.default.fileExists(atPath: expected + "-journal"))

      let path = folder.appending(path: "started-again.db").path
      try leave(at: path)
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      #expect(try await rowCountOfT(in: db) == 0)
      try await db.closeWithEveryFileThere()
    }
  }

  /// A program that keeps its database in the journal mode DELETE is stopped in a transaction that changes every row, once its
  /// journal is synced, and the file is then emptied: every row as it was before stands in the journal, and in no other file.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aJournalThatHoldsRowsIsLeftBesideAnEmptyFileByMustExistAndDeletedByMadeIfMissing(
    _ file: SQLiteFile
  ) async throws {
    try await withScratch { folder in
      let count = 1000
      let running = folder.appending(path: "running.db").path
      // with a cache of 10 pages SQLite syncs the journal and writes changed pages to the file before the commit
      let program = try unsafe otherConnection(
        running, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        running: """
          PRAGMA journal_mode = DELETE;
          PRAGMA cache_size = 10;
          CREATE TABLE "t" ("x" INTEGER NOT NULL, "text" TEXT NOT NULL) STRICT;
          WITH RECURSIVE "n" ("i") AS (SELECT 1 UNION ALL SELECT "i" + 1 FROM "n" WHERE "i" < \(count))
            INSERT INTO "t" SELECT "i", 'before-' || "i" || '-' || hex(zeroblob(50)) FROM "n";
          BEGIN;
          UPDATE "t" SET "text" = 'after-' || "x" || '-' || hex(zeroblob(50))
          """)
      let stopped = try Data(contentsOf: URL(filePath: running))
      let journal = try Data(contentsOf: URL(filePath: running + "-journal"))
      unsafe sqlite3_close_v2(program)
      func rowsAsBefore(in bytes: Data) -> Int {
        (1...count).count { bytes.range(of: Data("before-\($0)-".utf8)) != nil }
      }
      try #require(rowsAsBefore(in: stopped) < count, "the transaction has written to the file")
      #expect(rowsAsBefore(in: journal) == count)

      let emptied = folder.appending(path: "emptied.db").path
      try Data().write(to: URL(filePath: emptied))
      try journal.write(to: URL(filePath: emptied + "-journal"))
      let journalLeft: Data?
      if file == .mustExist {
        #expect(
          throws: SQLiteError.emptyFile(path: emptied, log: try logPath(besideFileAt: emptied))
        ) {
          _ = try SQLiteDatabase(path: emptied, file: file)
        }
        journalLeft = journal
      } else {
        let db = try SQLiteDatabase(path: emptied, file: file)
        let tables: Int = try await db.read { tx in
          try tx.oneValue("SELECT count(*) FROM sqlite_schema")
        }
        #expect(tables == 0)
        try await db.closeWithEveryFileThere()
        journalLeft = nil
      }
      let after = FileManager.default.contents(atPath: emptied + "-journal")
      #expect(
        after == journalLeft,
        "the open as \(file) left \(after.map { "\($0.count) bytes" } ?? "no file") at emptied.db-journal, want \(journalLeft.map { "the \($0.count) bytes that were there" } ?? "no file")"
      )

      // the journal is a sound one: beside the file as the stop left it, SQLite takes every row back by it
      let back = folder.appending(path: "back.db").path
      try stopped.write(to: URL(filePath: back))
      try journal.write(to: URL(filePath: back + "-journal"))
      let db = try SQLiteDatabase(path: back, file: .mustExist)
      let rows: Int = try await db.read { tx in
        try tx.oneValue("SELECT count(*) FROM \"t\" WHERE \"text\" LIKE 'before-%'")
      }
      #expect(rows == count)
      try await db.closeWithEveryFileThere()
    }
  }
}

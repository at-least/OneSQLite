import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The writer opens the file, and then each reader does, all by the path: another program may put another file there in between.
@Suite struct ReplacedFileTests {
  /// A database of one row, `x`, closed again.
  private func made(_ name: String, holding x: Int, in folder: URL) async throws -> String {
    let path = folder.appending(path: name).path
    let db = try SQLiteDatabase(path: path, file: .mustBeNew)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))")
    }
    try await db.closeWithEveryFileThere()
    return path
  }

  /// As `killedDatabase(_:holding:in:)`, with the rows of `more` committed after that one, and the file's first page in the log with
  /// them, as where the program had made the file longer or changed its schema or its `user_version`.
  private func killedWithItsFirstPageInTheLog(
    _ name: String, holding x: Int, andThen more: [Int], in folder: URL
  ) async throws -> String {
    let path = folder.appending(path: name).path
    let db = try SQLiteDatabase(path: path + ".open", file: .mustBeNew)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))")
    }
    try await db.emptyWriteAheadLog()
    for x in more {
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))")
        try tx.execute("PRAGMA user_version = \(literal: x)")
      }
    }
    for end in ["", "-wal"] {
      try FileManager.default.copyItem(atPath: path + ".open" + end, toPath: path + end)
    }
    try await db.closeWithEveryFileThere()
    return path
  }

  /// The package's words for the open it refused: nil where it opened. With one reader an act around the second open is the
  /// last before the look at the files.
  private func refusal(of path: String, readers: Int = 4) throws -> String? {
    try refusalAndLostLog(of: path, readers: readers).words
  }

  /// Nil where it opened, or was refused by another error than `cannotOpen`. `sawAChange`: what its `filesChangedDuringTheOpen` has
  /// to be, as in the one below.
  private func failure(ofTheOpenOf path: String, sawAChange: Bool = true) throws -> SQLiteFailure? {
    do throws(SQLiteError) {
      _ = try SQLiteDatabase(path: path, file: .mustExist)
      return nil
    } catch {
      guard case .cannotOpen(path, _, let failure) = error else { return nil }
      try #require(failure.filesChangedDuringTheOpen == sawAChange, "it says: \(failure.message)")
      return failure
    }
  }

  private func refusalAndLostLog(of path: String, readers: Int = 4, sawAChange: Bool = true) throws
    -> (words: String?, lostLog: SQLiteLostLog?)
  {
    do throws(SQLiteError) {
      _ = try SQLiteDatabase(
        path: path, file: .mustExist, readers: readers,
        busyTimeout: SQLiteDatabase.busyTimeoutLeftOut)
      return (nil, nil)
    } catch {
      guard case .cannotOpen(path, _, let failure) = error else { return ("\(error)", nil) }
      try #require(failure.filesChangedDuringTheOpen == sawAChange, "it says: \(failure.message)")
      return (failure.message, failure.lostLog)
    }
  }

  private func lost(_ path: String, _ writes: SQLiteLostLog.Writes) throws -> SQLiteLostLog {
    SQLiteLostLog(path: try realPath(URL(filePath: path)) + "-wal", writes: writes)
  }

  /// What was met, what is safe whatever that was, where README has the steps, and which files these mean: no step stands in the
  /// error. A link can lead to the folder of `path`, and none stands at `path` itself.
  /// `then` comes last, as it can be long.
  private func words(_ met: String, at path: String, then: String = "") throws -> String {
    let path = URL(filePath: path)
    let file = try realPath(path.deletingLastPathComponent()) + "/" + path.lastPathComponent
    return
      "while this open was under way \(met). A wrong step now can lose rows: until the steps say so, let no program open the path, end none that has the database open, and move nothing there. Go by the steps of https://github.com/at-least/one-sqlite#a-file-that-was-replaced-during-the-open in their order; the path they call F is `\(file)`, and the path they call L is `\(file)-wal`\(then)"
  }
  private static let another = "another file was put at the path"
  private static let isBack =
    "another file or none was at the path for a time, and the one from before is there again"

  private func rows(at path: String) async throws -> [Int64] {
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    let found: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
    try await db.closeWithEveryFileThere()
    return found
  }

  @Test func anOpenWhoseFileIsReplacedBeforeItsReadersOpenItIsRefusedAndTheNewFileStaysWhole()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await made("new.db", holding: 2, in: folder)
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsSecondOpen).path
      try FileManager.default.moveItem(
        atPath: try await made("old.db", holding: 1, in: folder), toPath: path)
      VFSByFileName.once(in: folder) { unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(try refusal(of: path) == words(Self.another, at: path))
      #expect(
        try openPaths().filter { $0.contains(folder.lastPathComponent) } == [],
        "what the refused open had opened is closed again")
      #expect(try await rows(at: path) == [2])
    }
  }

  /// The old file's last writes are in its log, as where the program that had it open was killed. So README has a copy of the
  /// file alone looked at: with the log left there the next open writes it into the new file, whose row is then gone.
  @Test func theNewFileAloneHasItsRowsWhereTheOldOnesLogIsLeft() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await made("new.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) { unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(try refusal(of: path) == words(Self.another, at: path))
      let away = folder.appending(path: "away").path
      try FileManager.default.createDirectory(atPath: away, withIntermediateDirectories: false)
      try FileManager.default.moveItem(atPath: path + "-wal", toPath: away + "/old-wal")
      #expect(try await rows(at: path) == [2])
    }
  }

  /// Its last writes are in the log that came with it. So README has a copy of the two together looked at as well.
  @Test func theNewFileHasItsRowsWithTheLogThatWasPutThereWithIt() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) {
        let areMoved = unsafe rename(new + "-wal", path + "-wal") == 0 && rename(new, path) == 0
        return areMoved ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path)
      #expect(try refused.words == words(Self.another, at: path))
      // the log of the old file is gone too, and the documentation of `lostLog` says that it does not tell so here
      #expect(refused.lostLog == nil)
      #expect(try await rows(at: path) == [2])
    }
  }

  /// A program that has the old file open can end by itself while the new one is at the path already.
  @Test func theEndOfAProgramWithTheOldFileOpenChangesNeitherTheNewFileNorItsLog() async throws {
    try await withScratch { folder in
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      let old = try SQLiteDatabase(path: path, file: .mustExist)
      try await old.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      let bytes = { (end: String) in try Data(contentsOf: URL(filePath: path + end)) }
      let ofTheNew = [
        try Data(contentsOf: URL(filePath: new)), try Data(contentsOf: URL(filePath: new + "-wal")),
      ]
      for end in ["-wal", ""] { try #require(unsafe rename(new + end, path + end) == 0) }
      await old.closeGivingUpLostFiles()
      #expect(try [bytes(""), bytes("-wal")] == ofTheNew)
      #expect(try await rows(at: path) == [2])
    }
  }

  @Test func anOpenWhoseFileIsMovedAwayIsRefusedAndTheNextNamesTheLogThatIsLeft() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnAroundItsSecondOpen, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        return unsafe acts.now == 1 || rename(path, away) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(of: path, readers: 1)
          == words("the file was moved or deleted, and none is at the path", at: path))
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        try SQLiteDatabase(path: path, file: .mustExist)
      }
      // by the steps that its words name: the very file goes back beside its log
      try FileManager.default.moveItem(atPath: away, toPath: path)
      #expect(try await rows(at: path) == [1])
    }
  }

  /// The reader finds no file, after the writer had looked for a log without one and found the file there.
  @Test func anOpenWhoseFileIsDeletedBeforeItsReadersOpenItNamesTheLogThatHasTheLastWrites()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      let file = try Data(contentsOf: URL(filePath: path))
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      VFSByFileName.once(in: folder) { unsafe unlink(path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log, "the log is as it was")
      try file.write(to: URL(filePath: path))
      #expect(try await rows(at: path) == [1])
    }
  }

  @Test func anOpenThatMetAnotherFileForATimeIsRefusedAndTheOneFromBeforeKeepsItsLog()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await made("other.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnAroundItsSecondOpen, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let areMoved =
          unsafe acts.now == 1
          ? rename(path, away) == 0 && rename(other, path) == 0
          : rename(path, other) == 0 && rename(away, path) == 0
        return areMoved ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(of: path, readers: 1)
          == words(Self.isBack, at: path))
      #expect(try await rows(at: path) == [1])
    }
  }

  /// SQLite has the right file open, and the system tells of the other as the package looks which one that is. Were it taken for
  /// the open's own, a sound open would be refused, and a log that is lost in it neither saved nor told.
  @Test(arguments: [false, true])
  func aFileThatStoodAtThePathAsTheWriterHadOpenedItsOwnIsNotTakenForThat(_ isTheLogLost: Bool)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await made("other.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnOnceOpenedAndAtEachPragma, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let isDone =
          switch acts.now {
          case 1: unsafe rename(path, away) == 0 && rename(other, path) == 0
          // the writer's first PRAGMA, by which SQLite opens the log
          case 2: unsafe rename(path, other) == 0 && rename(away, path) == 0
          case 3 where isTheLogLost: unsafe unlink(path + "-wal") == 0
          default: true
          }
        return isDone ? SQLITE_OK : SQLITE_IOERR
      }
      if isTheLogLost {
        let refused = try refusalAndLostLog(of: path)
        #expect(try refused.words == words(Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
        #expect(try refused.lostLog == lost(path, .copied))
      } else {
        let db = try SQLiteDatabase(path: path, file: .mustExist)
        #expect(try await db.lostFiles() == [])
        try await db.closeWithEveryFileThere()
        #expect(!FileManager.default.fileExists(atPath: path + "-wal"), "the close copied the log")
      }
      #expect(try await rows(at: path) == [1])
    }
  }

  /// Away as each connection is asked for its file, and back before the words are chosen: it is no other file.
  @Test func aFileThatIsBackBeforeTheRefusalIsNotCalledAnotherAndKeepsItsLog() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnAroundTheQuestionsWhetherItMoved, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let isMoved = unsafe acts.now == 1 ? rename(path, away) == 0 : rename(away, path) == 0
        return isMoved ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path, readers: 1)
      #expect(try refused.words == words(Self.isBack, at: path))
      #expect(refused.lostLog == nil)
      #expect(acts.now == 2)
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log)
      #expect(try await rows(at: path) == [1])
    }
  }

  /// SQLite deletes the log by its path as the last connection to a file closes, whoever's is there by then: here that of the
  /// file that was at the path for a time, with the only copy of its last writes.
  @Test func theOtherFilesLogIsAtThePathStillWhenTheRefusedOpenHasClosed() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await killedDatabase("other.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnAroundTheQuestionsWhetherItMoved, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let log = try Data(contentsOf: URL(filePath: other + "-wal"))
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let areMoved =
          unsafe acts.now == 1
          ? rename(path, away) == 0
          : rename(other + "-wal", path + "-wal") == 0 && rename(away, path) == 0
        return areMoved ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(of: path, readers: 1)
          == words(Self.isBack + "; " + Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
      #expect(acts.now == 2)
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log)
    }
  }

  /// The writer has its log open by then, and each reader opens what is there: a reader would give rows by another log, or
  /// fail at each read. The writer may be the last to have the log from before, whose row is in no other place.
  @Test(arguments: [false, true])
  func anOpenWhoseLogIsLostBeforeItsReadersOpenItIsRefused(_ isReplaced: Bool) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await killedDatabase("other.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      let log = try Data(contentsOf: URL(filePath: other + "-wal"))
      VFSByFileName.once(in: folder) {
        let isLost =
          unsafe isReplaced
          ? rename(other + "-wal", path + "-wal") == 0 : unlink(path + "-wal") == 0
        return isLost ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path)
      #expect(try refused.words == words(Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
      #expect(try refused.lostLog == lost(path, .copied))
      #expect(refused.lostLog?.description == refused.words)
      if isReplaced {
        #expect(
          try Data(contentsOf: URL(filePath: path + "-wal")) == log,
          "the other's log is left as it was")
        try FileManager.default.removeItem(atPath: path + "-wal")
      }
      #expect(try await rows(at: path) == [1])
    }
  }

  /// The reader's first read fails there, by a log that begins with no page of the file.
  @Test(arguments: [false, true])
  func theRowsOfALogThatIsLostUnderAnOpenAreInTheFileAlsoWhereItsReadersCannotRead(
    _ isReplaced: Bool
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await killedDatabase("other.db", holding: 2, in: folder)
      let path = try await killedWithItsFirstPageInTheLog(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, andThen: [100, 101, 102], in: folder)
      VFSByFileName.once(in: folder) {
        let isLost =
          unsafe isReplaced
          ? rename(other + "-wal", path + "-wal") == 0 : unlink(path + "-wal") == 0
        return isLost ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(of: path)
          == words(
            Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
      if isReplaced { try FileManager.default.removeItem(atPath: path + "-wal") }
      #expect(try await rows(at: path) == [1, 100, 101, 102])
    }
  }

  /// The failure of an open whose log or `-shm` file, by the `end` of its name, goes right before its PRAGMA of that number,
  /// with the path that it opened, and how many it came to. As where another program opened the database then, a new file is
  /// put in its place if `isReplaced`.
  private func openDatabase(
    losing end: String, beforePragma number: Int?, isReplaced: Bool = false, in folder: URL
  ) async throws
    -> (path: String, failure: SQLiteFailure?, pragmas: Int)
  {
    // by its last name alone the acts of `VFSByFileName` tell a folder, and the tests run side by side
    let own = folder.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: false)
    let path = try await killedDatabase(VFSByFileName.actedOnAtEachPragma, holding: 1, in: own)
    let pragmas = Counter()
    VFSByFileName.once(in: own) {
      pragmas.add()
      guard pragmas.now == number else { return SQLITE_OK }
      guard unsafe unlink(path + end) == 0 else { return SQLITE_IOERR }
      let isThere = !isReplaced || FileManager.default.createFile(atPath: path + end, contents: nil)
      return isThere ? SQLITE_OK : SQLITE_IOERR
    }
    return (path, try failure(ofTheOpenOf: path), pragmas.now)
  }

  /// The first PRAGMA runs before the writer has the log open, and the last is the last reader's. So
  /// `losing(_:duringTheOpenOf:)` of OneSQLiteTesting has one moment alone.
  @Test(arguments: [false, true])
  func aLogThatGoesAtAnyMomentOfAnOpenRefusesItWithTheSameError(_ isReplaced: Bool) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let whole = try await openDatabase(losing: "-wal", beforePragma: nil, in: folder)
      #expect(whole.failure == nil)
      try #require(whole.pragmas > 5, "want one of the writer and one of each of four readers")
      for number in 2...whole.pragmas {
        let open = try await openDatabase(
          losing: "-wal", beforePragma: number, isReplaced: isReplaced, in: folder)
        #expect(
          try open.failure?.message
            == words(Self.logIsLost, at: open.path, then: Self.itsLogIsInTheFile),
          "lost before PRAGMA \(number) of \(whole.pragmas)")
        #expect(try open.failure?.lostLog == lost(open.path, .copied))
        #expect(open.failure?.code == SQLITE_MISUSE)
      }
    }
  }

  /// The writer has the `-shm` file open from its first PRAGMA on, and each connection of the process shares it: an open that took
  /// the one that is at the path later for its own would write beside another program, neither knowing of the other.
  @Test(arguments: [false, true])
  func aSharedMemoryThatGoesAtAnyMomentOfAnOpenRefusesItWithTheSameError(_ isReplaced: Bool)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let whole = try await openDatabase(losing: "-shm", beforePragma: nil, in: folder)
      #expect(whole.failure == nil)
      try #require(whole.pragmas > 5, "want one of the writer and one of each of four readers")
      for number in 2...whole.pragmas {
        let open = try await openDatabase(
          losing: "-shm", beforePragma: number, isReplaced: isReplaced, in: folder)
        #expect(
          try open.failure?.message == words(Self.sharedMemoryIsLost, at: open.path),
          "lost before PRAGMA \(number) of \(whole.pragmas)")
        #expect(open.failure?.lostLog == nil)
        #expect(open.failure?.code == SQLITE_MISUSE)
        #expect(try await rows(at: open.path) == [1])
      }
    }
  }

  /// The writer notes which log and which `-shm` file it has by a look at their paths, and finds none there. The `-shm` file is one
  /// for all connections of the process, so each reader finds none either. Without a reader nothing is held against what the writer
  /// found.
  @Test(arguments: ["-wal", "-shm"], [0, 4])
  func anOpenIsRefusedWhereAFileBesideItsOwnGoesBeforeTheWriterHasNotedWhichItIs(
    _ end: String, _ readers: Int
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnOnceItsSharedMemoryIsOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) {
        unsafe unlink(path + end) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path, readers: readers)
      let isTheLog = end == "-wal"
      #expect(
        try refused.words
          == words(
            isTheLog ? Self.logIsLost : Self.sharedMemoryIsLost, at: path,
            then: isTheLog ? Self.itsLogIsInTheFile : ""))
      #expect(try refused.lostLog == (isTheLog ? lost(path, .copied) : nil))
      #expect(try await rows(at: path) == [1])
    }
  }

  @Test(arguments: [0, 4])
  func anOpenThatFindsTheFilesBesideItsOwnIsTakenWhateverJournalTheFileHadBefore(_ readers: Int)
    async throws
  {
    try await withScratch { folder in
      let wait = SQLiteDatabase.busyTimeoutLeftOut
      let new = folder.appending(path: "new.db").path
      for file in [SQLiteFile.mustBeNew, .mustExist, .madeIfMissing] {
        try await SQLiteDatabase(path: new, file: file, readers: readers, busyTimeout: wait)
          .closeWithEveryFileThere()
      }
      let killed = try await killedDatabase("killed.db", holding: 1, in: folder)
      let inDelete = folder.appending(path: "delete.db").path
      unsafe sqlite3_close_v2(
        try otherConnection(
          inDelete, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
          running: "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT"))
      for path in [killed, inDelete] {
        try await SQLiteDatabase(
          path: path, file: .mustExist, readers: readers, busyTimeout: wait
        ).closeWithEveryFileThere()
      }
    }
  }

  /// What the file and the log at the path were when a reader's first read met a file that is no database.
  enum LogAtThatRead: String, CaseIterable, CustomTestStringConvertible {
    case isThere = "the log is at its path"
    case isGone = "the log was deleted"
    var testDescription: String { rawValue }
  }

  /// The file is written over in its place once the writer is open, as by `cp`. With the log gone too a reader misses the pages
  /// that were in it, so what it says of the file is not told, and no program meets the two together.
  @Test(arguments: LogAtThatRead.allCases)
  func anOpenIsRefusedForWhatTheFileHoldsOrForItsLostLogAndNeverForBoth(_ log: LogAtThatRead)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) {
        guard Self.isWrittenOver(path) else { return SQLITE_IOERR }
        return unsafe log == .isThere || unlink(path + "-wal") == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let failure = try #require(try failure(ofTheOpenOf: path, sawAChange: log == .isGone))
      switch log {
      case .isThere:
        #expect(failure.isNotADatabase, "the code is \(failure.code)")
        #expect(failure.lostLog == nil)
      case .isGone:
        #expect(failure.code == SQLITE_MISUSE)
        #expect(
          try failure.message == words(Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
        #expect(try failure.lostLog == lost(path, .copied))
      }
    }
  }

  /// The log goes after a reader has read and before the open looks for it, a moment in which the open calls nothing of
  /// SQLite's that a test could act on: so the parts of the open are run here one by one. Where the file goes with it nothing is
  /// copied, and the words are of the file.
  @Test(arguments: [false, true])
  func aLogThatGoesOnceAReaderHasFoundNoDatabaseIsAllThatTheOpenIsRefusedFor(
    _ isTheFileGoneToo: Bool
  ) async throws {
    try await withScratch { folder in
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      let wait = SQLiteDatabase.busyTimeoutLeftOut
      let writer = try Connection(writing: path, file: .mustExist, busyTimeout: wait)
      let reader = try Connection(reading: path, busyTimeout: wait)
      try #require(Self.isWrittenOver(path))
      let read = try #require(throws: SQLiteError.self) { try reader.openLog() }
      let refusal = reader.refusalToOpen(path, for: read)
      guard case .cannotOpen(_, _, let found) = refusal, found.isNotADatabase else {
        Issue.record("the reader's first read threw \(refusal), want one with isNotADatabase")
        return
      }
      try #require(!writer.hasLostItsLog)
      for end in isTheFileGoneToo ? ["-wal", ""] : ["-wal"] {
        try #require(unsafe unlink(path + end) == 0)
      }
      let refused = SQLiteDatabase.refusal(
        path, for: .byAFirstRead(refusal), closing: writer, and: [reader])
      guard case .cannotOpen(path, _, let failure) = refused else {
        Issue.record("the open was refused with \(refused), want SQLiteError.cannotOpen")
        return
      }
      #expect(failure.code == SQLITE_MISUSE)
      #expect(failure.filesChangedDuringTheOpen)
      if isTheFileGoneToo {
        #expect(
          try failure.message
            == words("the file was moved or deleted, and none is at the path", at: path))
        #expect(failure.lostLog == nil)
      } else {
        #expect(
          try failure.message == words(Self.logIsLost, at: path, then: Self.itsLogIsInTheFile))
        #expect(try failure.lostLog == lost(path, .copied))
      }
    }
  }

  /// What a refused open found of the files, but for a loss of the log at its one look.
  enum Met: String, CaseIterable, CustomTestStringConvertible {
    case fileForATime = "another file for a time"
    case log = "not one log for all connections"
    case sharedMemory = "not one -shm file for all connections"
    var testDescription: String { rawValue }

    var refused: SQLiteDatabase.Refused {
      switch self {
      case .fileForATime: .asItWasReplaced(orWhatIsBeside: nil)
      case .log: .asItWasReplaced(orWhatIsBeside: .log)
      case .sharedMemory: .asItWasReplaced(orWhatIsBeside: .sharedMemory)
      }
    }

    /// The words where the file is at the path, and nil where the loss of the log is all there is to say.
    func words(whereTheLogIsLost isLost: Bool) -> String? {
      switch self {
      case .fileForATime: ReplacedFileTests.isBack
      case .log:
        isLost
          ? nil
          : "another log or none was beside the file for a time, and the one from before is there again"
      case .sharedMemory: ReplacedFileTests.sharedMemoryIsLost
      }
    }
  }

  /// The parts of a refused open, from its one look at the log on, for a database whose row is in its log alone.
  private func refusal(
    ofTheOpenOf path: String, for refused: SQLiteDatabase.Refused, once act: () throws -> Void
  ) throws -> SQLiteFailure {
    let wait = SQLiteDatabase.busyTimeoutLeftOut
    let writer = try Connection(writing: path, file: .mustExist, busyTimeout: wait)
    let reader = try Connection(reading: path, busyTimeout: wait)
    try reader.openLog()
    try act()
    let refusal = SQLiteDatabase.refusal(path, for: refused, closing: writer, and: [reader])
    guard case .cannotOpen(path, _, let failure) = refusal else { throw refusal }
    try #require(failure.filesChangedDuringTheOpen)
    return failure
  }

  @Test(arguments: Met.allCases)
  func theOneFromBeforeIsSaidToBeThereWhereItsLogIsAtItsPath(_ met: Met) async throws {
    try await withScratch { folder in
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      let failure = try refusal(ofTheOpenOf: path, for: met.refused) {}
      #expect(
        try failure.message == words(try #require(met.words(whereTheLogIsLost: false)), at: path))
      #expect(failure.lostLog == nil)
      #expect(try await rows(at: path) == [1])
    }
  }

  /// The file is away as the lost log is to be copied into it, and back as the words are chosen: the row is in no file then.
  @Test(arguments: Met.allCases)
  func aLogThatIsLostWhileTheFileIsAwayForAMomentIsSaidToBeCopiedNowhere(_ met: Met) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnAroundTheFirstQuestionWhetherItMoved, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let isMoved = unsafe acts.now == 1 ? rename(path, away) == 0 : rename(away, path) == 0
        return isMoved ? SQLITE_OK : SQLITE_IOERR
      }
      let failure = try refusal(ofTheOpenOf: path, for: met.refused) {
        try #require(unsafe unlink(path + "-wal") == 0)
      }
      #expect(acts.now == 2)
      let became =
        ". What became of the lost log: the writes of the log from before were not copied into the file: \(Self.fileWasAway) (1032); they are lost where no other program has that log open"
      #expect(
        try failure.message
          == words(
            [met.words(whereTheLogIsLost: true), Self.logIsLost].compactMap(\.self)
              .joined(separator: "; "), at: path, then: became))
      #expect(
        try failure.lostLog
          == lost(path, .notCopied(code: 1032, message: Self.fileWasAway)))
      #expect(try await rows(at: path) == [])
    }
  }

  /// In its place, with bytes that begin as no database does. False where the system refused it.
  private static func isWrittenOver(_ path: String) -> Bool {
    let bytes = [UInt8](repeating: UInt8(ascii: "!"), count: 4096)
    let file = unsafe open(path, O_WRONLY | O_CLOEXEC)
    guard file >= 0 else { return false }
    defer { close(file) }
    return unsafe write(file, bytes, bytes.count) == bytes.count
  }

  private static let fileWasAway =
    "the file was away from its path at that moment, and nothing was copied"
  private static let sharedMemoryIsLost =
    "the -shm file beside the file was deleted, or another was put in its place: it holds no row, but by two of them two programs write over each other's rows"
  private static let logIsLost =
    "the log beside the file was deleted, or another was put in its place"
  private static let itsLogIsInTheFile =
    ". What became of the lost log: this open has copied the writes of the log from before into the file, which is a mix of two databases now where another had been written over it"

  /// The ways out of an open that say first what else ended it. The writer has the log open on each, and is the last to.
  enum OtherWayOut: String, CaseIterable, CustomTestStringConvertible {
    case fileWasAwayAsItWasAskedFor = "the file was away as each connection was asked for it"
    case aReaderIsRefused = "the system refused a reader the file"
    var testDescription: String { rawValue }

    var name: String {
      switch self {
      case .fileWasAwayAsItWasAskedFor: VFSByFileName.actedOnAroundTheQuestionsWhetherItMoved
      case .aReaderIsRefused: VFSByFileName.actedOnBeforeItsSecondOpen
      }
    }
  }

  @Test(arguments: OtherWayOut.allCases)
  func theRowsOfALogThatIsLostUnderAnOpenAreInTheFileWhateverElseEndedIt(_ way: OtherWayOut)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedWithItsFirstPageInTheLog(
        way.name, holding: 1, andThen: [100, 101], in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        if acts.now == 2 { return unsafe rename(away, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
        guard unsafe unlink(path + "-wal") == 0 else { return SQLITE_IOERR }
        // as where this process may open no more files
        if way == .aReaderIsRefused { return SQLITE_CANTOPEN }
        return unsafe rename(path, away) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path, readers: 1)
      #expect(
        try refused.words
          == (way == .aReaderIsRefused
            ? words(Self.logIsLost, at: path, then: Self.itsLogIsInTheFile)
              + Self.whatElse + "unable to open database file"
            : words(
              Self.isBack + "; " + Self.logIsLost, at: path, then: Self.itsLogIsInTheFile)))
      #expect(try refused.lostLog == lost(path, .copied))
      #expect(acts.now == (way == .aReaderIsRefused ? 1 : 2))
      #expect(try await rows(at: path) == [1, 100, 101])
    }
  }

  private static let isGone = "the file was moved or deleted, and none is at the path"
  private static let whatElse =
    ". What else refused the open, to be seen to once the steps are taken: "

  /// The error of an open of `path` that is refused though its files changed: its words and its address.
  private func refusal(ofTheOpenOf path: String) throws -> (
    error: SQLiteError, failure: SQLiteFailure
  ) {
    let error = try #require(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: .mustExist)
    }
    guard case .cannotOpen(path, _, let failure) = error else { throw error }
    try #require(failure.filesChangedDuringTheOpen, "it says: \(error)")
    let steps = ReadmeSteps.aFileThatWasReplacedDuringTheOpen
    try #require(error.addressOfTheSteps == steps.address, "it says: \(error)")
    return (error, failure)
  }

  /// The code's own way out, as to end the program that has the file open, can lose rows then.
  @Test(
    arguments: [
      (SQLITE_CANTOPEN, "unable to open database file"),
      (
        SQLITE_BUSY,
        "database is locked, as another connection held its lock for the whole wait of 10.0 seconds"
      ), (SQLITE_IOERR, "disk I/O error"), (SQLITE_NOMEM, "out of memory"),
    ], [false, true])
  func anOpenThatAnotherReasonRefusedTooBeginsWithWhatIsNotToBeDoneWhereItsFileWasMoved(
    _ other: (code: Int32, words: String), _ isTheLogMoved: Bool
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let code = other.code
      VFSByFileName.once(in: folder) {
        guard unsafe rename(path, away) == 0,
          unsafe !isTheLogMoved || rename(path + "-wal", away + "-wal") == 0
        else { return SQLITE_IOERR }
        // as where this process may open no more files
        errno = EMFILE
        return code
      }
      let (error, failure) = try refusal(ofTheOpenOf: path)
      #expect(
        try error.description
          == "SQLite cannot open `\(path)` (\(code)): "
          + words(Self.isGone, at: path, then: Self.whatElse + other.words))
      #expect(failure.code == code)
      #expect(failure.lostLog == nil)
      if !isTheLogMoved { try #require(unsafe rename(path + "-wal", away + "-wal") == 0) }
      #expect(try await rows(at: away) == [1])
    }
  }

  /// SQLite has the file open, and the package looks at what is at its path after that.
  @Test func anOpenWhoseFileIsReplacedByAFolderSaysSo() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnOnceOpenedAndAtEachPragma, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        guard acts.now == 1 else { return SQLITE_OK }
        return unsafe rename(path, away) == 0 && mkdir(path, 0o700) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(ofTheOpenOf: path).error.description
          == "cannot open `\(path)`: " + words("a folder was put at the path", at: path))
      try #require(unsafe rmdir(path) == 0)
      try #require(unsafe rename(away, path) == 0)
      #expect(try await rows(at: path) == [1])
    }
  }

  /// The steps for a file that is no database would be the wrong ones: the file at the path is another now.
  @Test func aFileThatIsNoDatabaseAndWasReplacedDuringTheOpenLeadsToTheStepsOfTheLatter()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let path = folder.appending(path: VFSByFileName.actedOnOnceOpenedAndAtEachPragma).path
      try Data("a page of text".utf8).write(to: URL(filePath: path))
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        guard acts.now == 1 else { return SQLITE_OK }
        return unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let (error, failure) = try refusal(ofTheOpenOf: path)
      #expect(
        try error.description
          == "cannot open `\(path)`: "
          + words(
            Self.another, at: path,
            then: Self.whatElse + "the file that it had opened holds no database"))
      #expect(failure.isNotADatabase)
    }
  }

  /// SQLite puts a database into WAL only while its file is at the path, and says so where it was not (SQLITE_READONLY_DBMOVED).
  @Test func aFileThatSQLiteFoundAwayAndThatIsBackIsToldAsOneThatWasAway() async throws {
    try await withScratch { folder in
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      let log = try logPath(besideFileAt: path)
      let failure = try refusal(
        ofTheOpenOf: path,
        for: .by(
          .cannotOpen(
            path: path, log: log,
            SQLiteFailure(
              code: SQLITE_READONLY, extendedCode: 1032,
              message: "attempt to write a readonly database", sql: "", step: .open,
              busyTimeout: .seconds(10), log: log)))
      ) {}
      #expect(
        try failure.message
          == words(
            Self.isBack, at: path, then: Self.whatElse + "attempt to write a readonly database"))
      #expect(try await rows(at: path) == [1])
    }
  }

  /// The log is at its path still, with its rows, and no other program knows of an open that has the old `-shm` file.
  @Test(arguments: [false, true])
  func anOpenWhoseSharedMemoryIsLostBeforeItsReadersOpenItIsRefused(_ isReplaced: Bool) async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      VFSByFileName.once(in: folder) {
        guard unsafe unlink(path + "-shm") == 0 else { return SQLITE_IOERR }
        let isThere =
          !isReplaced || FileManager.default.createFile(atPath: path + "-shm", contents: nil)
        return isThere ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path)
      #expect(refused.lostLog == nil)
      #expect(
        try refused.words
          == words(Self.sharedMemoryIsLost, at: path))
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log, "the log is as it was")
      #expect(try await rows(at: path) == [1])
    }
  }

  /// SQLite answers SQLITE_OK to that copy. The words would send a person to end the program that has the row alone.
  @Test func anOpenWhoseLogWasDeletedSaysThatAReadElsewhereHeldItsLastWritesBack() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let first = try await killedDatabase("first.db", holding: 1, in: folder)
      let db = try SQLiteDatabase(
        path: first, file: .mustExist, readers: 1, busyTimeout: .seconds(5))
      let latch = Latch()
      let read = Task {
        try await db.read { tx in
          let _: Int64 = try tx.oneValue("SELECT count(*) FROM \"t\"")
          try latch.hold()
        }
      }
      defer { latch.release() }
      try await latch.waitEntered()
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      // its opens are not among those that the name counts
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsSecondOpen).path
      for end in ["", "-wal", "-shm"] {
        try FileManager.default.moveItem(atPath: first + end, toPath: path + end)
      }
      VFSByFileName.once(in: folder) {
        unsafe unlink(path + "-wal") == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let (refused, lostLog) = try refusalAndLostLog(of: path)
      let found = try #require(
        refused?.firstMatch(of: #/of the ([0-9]+) pages .* could copy ([0-9]+) into/#),
        "the words name no pages held back: \(refused ?? "the open was not refused")")
      let (pages, copied) = (try #require(Int(found.1)), try #require(Int(found.2)))
      #expect(copied < pages)
      #expect(try lostLog == lost(path, .copiedInPart(pages: pages, copied: copied)))
      #expect(
        try refused
          == words(
            Self.logIsLost, at: path,
            then:
              ". What became of the lost log: of the \(pages) pages in the log from before this open could copy \(copied) into the file, as a read under way elsewhere holds the rest back: only the programs that have that log open have those still"
          ))
      latch.release()
      try await read.value
      #expect(try await rowCountOfT(in: db) == 2)
      await db.closeGivingUpLostFiles()
    }
  }

  @Test func anOpenThatCannotSaveTheLogThatWasDeletedMeanwhileSaysThatItsWritesAreLost()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnBeforeItsSecondOpenAndRefusesTheCopyOfItsLog, holding: 1, in: folder)
      VFSByFileName.once(in: folder) {
        unsafe unlink(path + "-wal") == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let refused = try refusalAndLostLog(of: path)
      #expect(
        try refused.lostLog
          == lost(path, .notCopied(code: 13, message: "database or disk is full")))
      #expect(
        try refused.words
          == words(
            Self.logIsLost, at: path,
            then:
              ". What became of the lost log: the writes of the log from before were not copied into the file: database or disk is full (13); they are lost where no other program has that log open"
          ))
    }
  }

  /// A reader finds no file where the file is away at its open, and not at the look at the files: the refusal has other words.
  @Test func anOpenThatIsRefusedForAReaderLeavesTheLogAsItWas() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.refusedFromItsFourthOpen, holding: 1, in: folder)
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      let refused = try refusalAndLostLog(of: path, sawAChange: false)
      #expect(refused.words == "unable to open database file")
      #expect(VFSByFileName.opensOfTheRefused(in: folder) == 4)
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log)
    }
  }

  /// Each file is at its own path still, and the path leads to another.
  @Test func anOpenByALinkThatIsPointedElsewhereBeforeItsReadersOpenItIsRefused() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      // the name that SQLite opens is the target's: one in each of two folders
      let name = VFSByFileName.actedOnBeforeItsSecondOpen
      func home(_ which: String, holding x: Int) async throws -> URL {
        let home = folder.appending(path: which)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.moveItem(
          atPath: try await killedDatabase("\(which).db", holding: x, in: folder),
          toPath: home.appending(path: name).path)
        try FileManager.default.moveItem(
          atPath: folder.appending(path: "\(which).db-wal").path,
          toPath: home.appending(path: name + "-wal").path)
        return home
      }
      let old = try await home("old", holding: 1)
      _ = try await home("new", holding: 2)
      let link = folder.appending(path: "current").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "old")
      let path = link + "/" + name
      let first = try realPath(old) + "/" + name
      VFSByFileName.once(in: old) {
        // SQLite follows the link before it opens the file: this open is the old file's, and the next is the new one's
        let isMoved = unsafe unlink(link) == 0 && symlink("new", link) == 0
        return isMoved ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        try refusal(of: path)
          == words(
            "a link in the path was pointed to another file", at: path,
            then: ". The link led to `\(first)` before"))
      #expect(try await rows(at: path) == [2])
    }
  }

  /// Where the link leads to as the open is refused.
  enum Target: String, CaseIterable, CustomTestStringConvertible {
    case anotherFile = "to another file"
    case missing = "to a path where none is"
    case itself = "back to itself, which names no file"
    var testDescription: String { rawValue }
  }

  /// The writer copies the log into the file that it has open, which is at no path that the steps' `F` names. With a new target
  /// that is missing the first file was neither moved nor deleted.
  @Test(arguments: Target.allCases)
  func whereALinkWasPointedElsewhereAndTheLogLostTheWordsNameTheFirstFileThatHasItsWrites(
    _ target: Target
  ) async throws {
    try await withScratch { folder in
      let (own, link) = (try realPath(folder), folder.appending(path: "link.db").path)
      _ = try await killedDatabase("app.db", holding: 1, in: folder)
      _ = try await killedDatabase("new.db", holding: 2, in: folder)
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "app.db")
      let failure = try refusal(ofTheOpenOf: link, for: .asItWasReplaced(orWhatIsBeside: .log)) {
        try FileManager.default.removeItem(atPath: own + "/app.db-wal")
        try FileManager.default.removeItem(atPath: link)
        let name =
          switch target {
          case .anotherFile: "new.db"
          case .missing: "missing.db"
          case .itself: "link.db"
          }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: name)
      }
      let first = "`\(own)/app.db`"
      let (isAnother, f) = (
        target == .anotherFile,
        target == .itself ? "app.db" : target == .missing ? "missing.db" : "new.db"
      )
      #expect(
        try failure.message
          == words(
            "a link in the path was pointed to \(isAnother ? "another file" : "a path where none is"); the log beside the file that the link led to before was deleted, or another was put in its place",
            at: own + "/" + f,
            then:
              ". The link led to \(first) before. What became of the lost log: this open has copied the writes of the log from before into the file that the link led to before, which is a mix of two databases now where another had been written over it"
          ))
      #expect(try failure.lostLog == lost(own + "/app.db", .copied))
      #expect(try await rows(at: own + "/app.db") == [1])
    }
  }
}

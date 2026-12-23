import Foundation
import OneSQLite
import TestSupport
import Testing

/// What is at the path in place of a database's file.
enum Lost: String, CaseIterable, CustomTestStringConvertible {
  case missing = "a missing file"
  case empty = "an empty file"
  /// SQLite writes that byte as it opens the file, and takes it for none.
  case emptyOnFAT =
    "a file with the one byte of an empty one on a FAT or exFAT volume on an Apple system"
  var testDescription: String { rawValue }

  func leave(at path: String) throws {
    switch self {
    case .missing: break
    case .empty: try Data().write(to: URL(filePath: path))
    case .emptyOnFAT: try Data("S".utf8).write(to: URL(filePath: path))
    }
  }
}

/// What stands beside it and holds no write that was committed.
enum HoldingNothing: String, CaseIterable, CustomTestStringConvertible {
  case emptyLog = "a log of no bytes"
  case journal = "a journal"
  case both = "a log of no bytes and a journal"
  var testDescription: String { rawValue }

  static let journalLeft = Data("a journal".utf8)

  func leave(beside path: String) throws {
    if self != .journal { try Data().write(to: URL(filePath: path + "-wal")) }
    if self != .emptyLog { try Self.journalLeft.write(to: URL(filePath: path + "-journal")) }
  }
}

private let everyKind = [SQLiteFile.mustExist, .mustBeNew, .madeIfMissing]
/// All but a file of one byte that must be new: it is a file that is there.
private let refusedForTheLog = everyKind.flatMap { file in
  Lost.allCases.map { (file, $0) }.filter { $0 != (.mustBeNew, .emptyOnFAT) }
}

/// The log may hold the last writes of a database whose file was lost, and SQLite deletes it as it makes a database there.
@Suite struct LogWithoutDatabaseTests {
  /// A database that has the row 1 in its file and the row 2 in its log alone, as the two were while it was open.
  private func fileAndLog(_ folder: URL) async throws -> (file: Data, log: Data) {
    let made = try await freshDatabase(folder)
    try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    await made.close()
    let path = folder.appending(path: "test.db").path
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    let file = try Data(contentsOf: URL(filePath: path))
    let log = try Data(contentsOf: URL(filePath: path + "-wal"))
    await db.close()
    try #require(!log.isEmpty)
    return (file, log)
  }

  /// The path of `lost.db` in a new folder of `folder`, as SQLite has it: with no link in it.
  private func newPath(_ folder: URL) throws -> String {
    let home = folder.appending(path: "home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    return try realPath(home) + "/lost.db"
  }

  private func filesBeside(_ path: String) throws -> [String: Data] {
    let folder = URL(filePath: path).deletingLastPathComponent()
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    return try Dictionary(
      uniqueKeysWithValues: names.map {
        ($0, try Data(contentsOf: folder.appending(path: $0)))
      })
  }

  private func rows(ofDatabaseAt path: String, _ file: SQLiteFile) async throws -> [Int64] {
    let db = try SQLiteDatabase(path: path, file: file)
    let rows: [Int64] = try await db.read { tx in
      try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
    }
    await db.close()
    return rows
  }

  @Test(arguments: refusedForTheLog)
  func everyOpenIsRefusedWithTheLogsPathAndLeavesEveryFileAsItWas(_ file: SQLiteFile, _ lost: Lost)
    async throws
  {
    try await withScratch { folder in
      let log = try await fileAndLog(folder).log
      let path = try newPath(folder)
      try lost.leave(at: path)
      try log.write(to: URL(filePath: path + "-wal"))
      for besideAJournal in [false, true] {
        if besideAJournal { try HoldingNothing.journal.leave(beside: path) }
        let before = try filesBeside(path)
        let refused = #expect(
          throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")
        ) { _ = try SQLiteDatabase(path: path, file: file) }
        #expect(
          refused?.description
            == "no database is at `\(path)`: the file is missing or empty, and its log at `\(path)-wal` may hold the last writes of the one that was there, so the open left the log as it was. Go by these steps in their order, delete nothing, and make a new folder for each thing you copy or move away. (1) Programs may still have that database open: `lsof \(path)-wal`, run as root, names them, and lsof of the database's own path may not. End none of these before step 2 says so. Until step 4 or 5 says to open the database, let nothing else open it, by this path or by another path or link that leads there: start no program that does, let nothing start one again by itself, end each running one that lsof does not name but that may try again, as the one that printed this may, and do not look into it with sqlite3 or another tool, which would delete the log. Copy `\(path)-wal` to a new folder. (2) If lsof named programs, have each of them, while it still runs, copy every row out itself, inside a write, to a file elsewhere, and only then end it. Where one cannot do that, or fails at it, read the documentation named below before you end it. Once all are ended, move a file with bytes that their end left at `\(path)` to a new folder, as it was made of the log alone. (3) If a journal is at `\(path)-journal`, move it to a new folder. (4) Only if you have the very file this log was written beside: that is the one which the last program to write to that database had open, and which, since it stood at `\(path)`, was at most renamed, moved within its volume, or moved while no program had it open, and was written to by no program that opened it under another name; to have read it there does no harm. A copy of it counts as it only if you know that no program wrote to that database after the copy was begun. Copy it to `\(path)`, leave `\(path)-wal` where it is, and open again: you are done, and step 5 is not for you. Only if `\(path)-wal` is gone by then, and no program wrote to that database after step 1, copy the log of step 1 there before you open. (5) This log would damage any other file: a backup, or a copy that was begun before the last write, a recent one too. So if you have such a file, or none, or need no database there: move what is at `\(path)` and at `\(path)-wal` to a new folder. If you have such a file, copy it to `\(path)`, and the log and the journal that were kept together with that file, if there are any, to `\(path)-wal` and `\(path)-journal`, but never the log of step 1. Then open again, without a file as .madeIfMissing, which makes a new database, and bring it up to date with the rows of step 2, if there are any. The reasons are in the documentation of SQLiteError.logWithoutDatabase, in Sources/OneSQLite/SQLiteError.swift of github.com/at-least/one-sqlite"
        )
        let after = try filesBeside(path)
        #expect(
          after == before,
          "the refusal left \(after.mapValues(\.count)), want the files and the bytes that were there, \(before.mapValues(\.count))"
        )
      }
    }
  }

  @Test(arguments: Lost.allCases)
  func theVeryFilePutBackHasTheRowsOfTheFileAndOfTheLog(_ lost: Lost) async throws {
    try await withScratch { folder in
      let (file, log) = try await fileAndLog(folder)
      let path = try newPath(folder)
      try lost.leave(at: path)
      try log.write(to: URL(filePath: path + "-wal"))
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      try file.write(to: URL(filePath: path))
      #expect(
        try await rows(ofDatabaseAt: path, .mustExist) == [1, 2],
        "1 was in the file and 2 in the log alone")
    }
  }

  @Test(arguments: [false, true])
  func aFileOfTheOneByteIsThereWhereAFileMustBeNewAndNothingChanges(_ besideALog: Bool) async throws
  {
    try await withScratch { folder in
      let path = try newPath(folder)
      try Lost.emptyOnFAT.leave(at: path)
      if besideALog { try Data("a log".utf8).write(to: URL(filePath: path + "-wal")) }
      let before = try filesBeside(path)
      #expect(throws: SQLiteError.fileExists(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(try filesBeside(path) == before)
    }
  }

  @Test(arguments: refusedForTheLog)
  func withTheLogMovedAwayTheOpenDoesWhatItDoesWhereNoneWas(_ file: SQLiteFile, _ lost: Lost)
    async throws
  {
    try await withScratch { folder in
      let log = try await fileAndLog(folder).log
      let path = try newPath(folder)
      try lost.leave(at: path)
      try log.write(to: URL(filePath: path + "-wal"))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .logWithoutDatabase(path, let logThere) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: \(file)) of \(lost.rawValue) beside a log threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.logWithoutDatabase with that path"
        )
        return
      }
      let moved = folder.appending(path: "moved-wal").path
      try FileManager.default.moveItem(atPath: logThere, toPath: moved)
      let opened = try await outcome(ofOpening: path, file)
      #expect(opened == outcomeWithNoLog(path, file, lost))
      #expect(try Data(contentsOf: URL(filePath: moved)) == log)
    }
  }

  private enum Outcome: Equatable {
    case refused(SQLiteError)
    case opened(tables: Int64?)
  }

  private func outcome(ofOpening path: String, _ file: SQLiteFile) async throws -> Outcome {
    let db: SQLiteDatabase
    do { db = try SQLiteDatabase(path: path, file: file) } catch { return .refused(error) }
    let tables: Int64? = try await db.read { tx in
      try tx.value("SELECT count(*) FROM sqlite_schema")
    }
    await db.close()
    return .opened(tables: tables)
  }

  /// What an open does where no log with bytes stands beside.
  private func outcomeWithNoLog(_ path: String, _ file: SQLiteFile, _ lost: Lost) -> Outcome {
    switch (file, lost) {
    case (.mustExist, .missing): .refused(.noFile(path: path))
    case (.mustExist, .empty), (.mustExist, .emptyOnFAT): .refused(.emptyFile(path: path))
    case (.mustBeNew, .empty), (.mustBeNew, .emptyOnFAT): .refused(.fileExists(path: path))
    case (.mustBeNew, .missing), (.madeIfMissing, _): .opened(tables: 0)
    }
  }

  /// A checkpoint that cuts the log leaves it empty, and a first start that was cut short leaves a journal: neither holds a
  /// write that was committed.
  @Test(arguments: HoldingNothing.allCases, Lost.allCases)
  func whatHoldsNoCommittedWriteIsNoReasonToRefuse(_ beside: HoldingNothing, _ lost: Lost)
    async throws
  {
    for file in everyKind {
      try await withScratch { folder in
        let path = try newPath(folder)
        try lost.leave(at: path)
        try beside.leave(beside: path)
        let before = try filesBeside(path)
        let opened = try await outcome(ofOpening: path, file)
        let want = outcomeWithNoLog(path, file, lost)
        #expect(opened == want, "as \(file)")
        // a refused open leaves both, and a new database ends with neither
        let after = try filesBeside(path)
        if case .refused = want {
          #expect(after == before, "as \(file)")
        } else {
          #expect(after.keys.sorted() == ["lost.db"], "as \(file)")
        }
      }
    }
  }

  /// Which of a caller's catches takes an error in.
  private func isCaught(_ open: () throws -> Void) throws -> String {
    do {
      try open()
      return "nothing thrown"
    } catch SQLiteError.noFile {
      return "noFile"
    } catch SQLiteError.emptyFile {
      return "emptyFile"
    } catch SQLiteError.logWithoutDatabase {
      return "logWithoutDatabase"
    }
  }

  /// A program that catches one of those two may go on to make a database there.
  @Test func aCatchOfNoFileOrOfEmptyFileDoesNotTakeItIn() async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      func caught() throws -> String {
        try isCaught { _ = try SQLiteDatabase(path: path, file: .mustExist) }
      }
      let log = URL(filePath: path + "-wal")
      #expect(try caught() == "noFile")
      try Data("a log".utf8).write(to: log)
      #expect(try caught() == "logWithoutDatabase", "with no file")
      try Data().write(to: URL(filePath: path))
      #expect(try caught() == "logWithoutDatabase", "with an empty file")
      try FileManager.default.removeItem(at: log)
      #expect(try caught() == "emptyFile")
    }
  }

  /// SQLite follows a link to a target that is missing, and drops a `/` at the end and a `..`, where the system finds
  /// nothing: the log is the one beside the file SQLite would make.
  @Test(arguments: ["lost.db/", "missing/../lost.db", "link.db"], everyKind)
  func theLogIsLookedForWhereSQLiteWouldMakeTheFile(_ name: String, _ file: SQLiteFile)
    async throws
  {
    try await withScratch { folder in
      let log = try await fileAndLog(folder).log
      let target = try newPath(folder)
      let home = String(target.dropLast("/lost.db".count))
      try log.write(to: URL(filePath: target + "-wal"))
      if name == "link.db" {
        try FileManager.default.createSymbolicLink(
          atPath: home + "/link.db", withDestinationPath: "lost.db")
      }
      let path = home + "/" + name
      let before = try FileManager.default.contentsOfDirectory(atPath: home).sorted()
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: target + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: home).sorted() == before)
      #expect(try Data(contentsOf: URL(filePath: target + "-wal")) == log)
    }
  }

  /// Moved to the path the caller gave, as `mv` does, the file would replace the link: SQLite would look for the log beside
  /// `link.db`, find none, and open the file without the row 2. `cp` writes through a link whose target is there, and GNU's
  /// refuses one whose target is missing.
  @Test func theFileCopiedWhereTheWordsSayBehindALinkHasTheRowsOfTheFileAndOfTheLog() async throws {
    try await withScratch { folder in
      let (file, log) = try await fileAndLog(folder)
      let target = try newPath(folder)
      let link = String(target.dropLast("lost.db".count)) + "link.db"
      try log.write(to: URL(filePath: target + "-wal"))
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "lost.db")
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: link, file: .mustExist)
      }
      #expect(
        refused?.description.contains("Copy it to `\(target)`, leave `\(target)-wal` where it is")
          == true,
        "it says: \(refused.map { "\($0)" } ?? "nothing")")
      try file.write(to: URL(filePath: target))
      #expect(try await rows(ofDatabaseAt: link, .mustExist) == [1, 2])
    }
  }

  /// Another process that began a new database there would delete the log, which the first program still writes to and which
  /// alone holds its rows. The first itself goes on by the log it has open, refusal or not. It reads inside a write, as the
  /// documentation of the error says: SQLite cannot open the log for a reader that has read nothing before the file went.
  @Test(.timeLimit(.minutes(1)))
  func theLogOfAProgramWhoseFileIsMovedWhileItIsOpenIsKeptFromAnotherProcessThatOpensThePath()
    async throws
  {
    try await withScratch { folder in
      let path = try newPath(folder)
      let first = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await first.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      let moved = folder.appending(path: "moved.db").path
      try FileManager.default.moveItem(atPath: path, toPath: moved)
      // opens the path as .mustBeNew
      let second = try Child(
        try productsFolder().appending(path: "OneSQLiteCrashChild").path, arguments: [path],
        joiningErrors: true)
      let said = await second.nextLine()
      _ = try second.kill()
      #expect(
        said?.contains("no database is at `\(path)`: the file is missing or empty") == true,
        "OneSQLiteCrashChild printed \(said ?? "nothing"), want the words of SQLiteError.logWithoutDatabase"
      )
      let rowsOfTheFirst: [Int64] = try await first.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rowsOfTheFirst == [1, 2])
      await first.close()
      let putBack = unsafe rename(moved, path)
      try #require(putBack == 0, "errno \(errno)")
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1, 2])
    }
  }

  /// Who reads the words has a server's log before them, and perhaps not the package.
  @Test func theDocumentationIsWhereTheWordsSay() throws {
    let words = SQLiteError.logWithoutDatabase(path: "P", log: "P-wal").description
    let file = "Sources/OneSQLite/SQLiteError.swift"
    let repository = "github.com/at-least/one-sqlite"
    #expect(words.hasSuffix("in \(file) of \(repository)"), "the words end otherwise: \(words)")
    let text = try String(contentsOf: packageRoot.appending(path: file), encoding: .utf8)
    #expect(text.contains("  case logWithoutDatabase(path: String, log: String)"))
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    #expect(readme.contains("https://\(repository).git"))
  }

  /// A character of the name may take the `-` of `-wal` in, as one that begins with U+0600 does.
  @Test func theWordsNameTheFileOfALogByTheBytesOfItsName() {
    func words(_ file: String) -> String {
      SQLiteError.logWithoutDatabase(path: file, log: file + "-wal").description
    }
    let named = words("/lost\u{600}").unicodeScalars.map { $0 == "\u{600}" ? "Ω" : $0 }
    #expect(named == Array(words("/lostΩ").unicodeScalars))
  }

  /// The words are followed with a copy of the file from before the row 2, which is in the
  /// log alone. The close copies the log into the emptied file and deletes the log, but not where the database is more than
  /// 64 KiB larger than the two: SQLite then takes the log for damaged and leaves both.
  @Test(arguments: [false, true])
  func aFileEmptiedWhileAProgramHasItOpenLosesNoRowWhereTheWordsAreFollowed(
    _ closeLeavesTheLog: Bool
  ) async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute("CREATE TABLE \"b\" (\"bytes\" BLOB NOT NULL) STRICT")
        if closeLeavesTheLog {
          try tx.execute("INSERT INTO \"b\" (\"bytes\") VALUES (zeroblob(200000))")
        }
      }
      await making.close()
      let copy = try Data(contentsOf: URL(filePath: path))
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      let emptied = unsafe truncate(path, 0)
      try #require(emptied == 0, "errno \(errno)")
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }

      let moved = folder.appending(path: "moved")
      try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: false)
      try FileManager.default.copyItem(
        atPath: path + "-wal", toPath: moved.appending(path: "copy-of-the-log").path)
      let copiedOut: [Int64] = try await program.write { tx in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(copiedOut == [1, 2])
      await program.close()
      let left = try filesBeside(path)
      #expect((left["lost.db-wal"] != nil) == closeLeavesTheLog, "\(left.mapValues(\.count))")
      #expect(left["lost.db"]?.isEmpty == closeLeavesTheLog, "\(left.mapValues(\.count))")
      for name in ["lost.db", "lost.db-wal"] where left[name] != nil {
        try FileManager.default.moveItem(
          atPath: URL(filePath: path).deletingLastPathComponent().appending(path: name).path,
          toPath: moved.appending(path: name).path)
      }

      try copy.write(to: URL(filePath: path))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let integrity: [String] = try await db.write { tx in
        try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
      }
      #expect(integrity == ["ok"])
      await db.close()
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1])
    }
  }

  /// As the words say. The row 2 of the copy is in the log that was kept with it, and the row 3 in the log of the lost
  /// database alone.
  @Test func anOlderCopyPutThereWithTheLogKeptWithItHasTheRowsOfBoth() async throws {
    try await withScratch { folder in
      let kept = try await fileAndLog(folder)
      let path = try newPath(folder)
      try kept.file.write(to: URL(filePath: path))
      try kept.log.write(to: URL(filePath: path + "-wal"))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      try FileManager.default.removeItem(atPath: path)
      await db.close()
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      try FileManager.default.moveItem(
        atPath: path + "-wal", toPath: folder.appending(path: "moved-wal").path)
      try kept.file.write(to: URL(filePath: path))
      try kept.log.write(to: URL(filePath: path + "-wal"))
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1, 2])
    }
  }

  /// A program goes on with its file though that was renamed: it writes the row 2, copies the log into the file, as SQLite does by
  /// itself once a log is long, and writes to another table. Copied back before the program was ended, the file shares the
  /// log with the one the program writes to, and lacks what was copied into that: a sound database without the row 2.
  @Test(arguments: [true, false])
  func theVeryFileCopiedBackHasEveryRowOnlyWhereTheProgramThatHadItOpenWasEndedFirst(
    _ endsTheProgramFirst: Bool
  ) async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute("CREATE TABLE \"later\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      await making.close()
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in try tx.execute("INSERT INTO \"later\" (\"x\") VALUES (1)") }
      let renamed = folder.appending(path: "renamed.db").path
      try FileManager.default.moveItem(atPath: path, toPath: renamed)
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }

      func copyItBack() throws { try FileManager.default.copyItem(atPath: renamed, toPath: path) }
      if !endsTheProgramFirst { try copyItBack() }
      try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      try await program.emptyWriteAheadLog()
      try await program.write { tx in try tx.execute("INSERT INTO \"later\" (\"x\") VALUES (2)") }
      await program.close()
      if endsTheProgramFirst { try copyItBack() }

      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let integrity: [String] = try await db.write { tx in
        try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
      }
      #expect(integrity == ["ok"])
      let later: [Int64] = try await db.read { tx in
        try tx.values("SELECT \"x\" FROM \"later\" ORDER BY \"x\"")
      }
      #expect(later == [1, 2])
      await db.close()
      #expect(
        try await rows(ofDatabaseAt: path, .mustExist) == (endsTheProgramFirst ? [1, 2] : [1]))
    }
  }

  /// A database whose row 1 is in its file and whose row 2 is in its log alone, with the program that has it open.
  private func programWithARowInTheLog(_ folder: URL) async throws -> (SQLiteDatabase, path: String)
  {
    let path = try newPath(folder)
    let (file, _) = try await fileAndLog(folder)
    try file.write(to: URL(filePath: path))
    let program = try SQLiteDatabase(path: path, file: .mustExist)
    try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    return (program, path)
  }

  @Test func aRenamedFileThatWasReadUnderItsNewNameIsStillTheVeryFile() async throws {
    try await withScratch { folder in
      let (program, path) = try await programWithARowInTheLog(folder)
      let renamed = folder.appending(path: "renamed.db").path
      try FileManager.default.moveItem(atPath: path, toPath: renamed)
      await program.close()
      let before = try Data(contentsOf: URL(filePath: renamed))
      #expect(try await rows(ofDatabaseAt: renamed, .mustExist) == [1])
      #expect(try Data(contentsOf: URL(filePath: renamed)) == before, "the read changed the file")
      try FileManager.default.copyItem(atPath: renamed, toPath: path)
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1, 2])
    }
  }

  /// The copy that was begun before a write is one more backup: the log was copied into the file since, and begun anew, so
  /// the row 2 is in neither.
  @Test(arguments: [true, false])
  func aCopyCountsAsTheVeryFileOnlyWhereNothingWasWrittenAfterIt(_ isAfterTheLastWrite: Bool)
    async throws
  {
    try await withScratch { folder in
      let (program, path) = try await programWithARowInTheLog(folder)
      try await program.write { tx in
        try tx.execute("CREATE TABLE \"later\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      let copy = folder.appending(path: "copy.db").path
      if !isAfterTheLastWrite { try FileManager.default.copyItem(atPath: path, toPath: copy) }
      try await program.emptyWriteAheadLog()
      try await program.write { tx in try tx.execute("INSERT INTO \"later\" (\"x\") VALUES (1)") }
      if isAfterTheLastWrite { try FileManager.default.copyItem(atPath: path, toPath: copy) }
      try FileManager.default.removeItem(atPath: path)
      await program.close()
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let found = try? await db.read { tx -> [Int64] in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(
        (found == [1, 2]) == isAfterTheLastWrite,
        "the rows are \(found.map { "\($0)" } ?? "not read")")
      await db.close()
    }
  }

  /// The `sqlite3` program refuses nothing: it takes a path with no file for a new database's.
  @Test func aToolThatLooksAtThePathDeletesTheLogAndTheCopyOfItTakesItsPlace() async throws {
    try await withScratch { folder in
      let (program, path) = try await programWithARowInTheLog(folder)
      let renamed = folder.appending(path: "renamed.db").path
      try FileManager.default.moveItem(atPath: path, toPath: renamed)
      await program.close()
      let copyOfTheLog = folder.appending(path: "copy-of-the-log").path
      try FileManager.default.copyItem(atPath: path + "-wal", toPath: copyOfTheLog)
      let looked = try Child(
        try productsFolder().appending(path: "sqlite3").path, arguments: [path, ".tables"],
        joiningErrors: true)
      let ended = try await onAThreadOfItsOwn {
        try looked.toItsEnd(within: patience, awaiting: "sqlite3 to list the tables")
      }
      #expect(ended.status == 0, "sqlite3 printed \(ended.printed)")
      #expect(!FileManager.default.fileExists(atPath: path + "-wal"), "sqlite3 left the log")

      let file = try Data(contentsOf: URL(filePath: renamed))
      try file.write(to: URL(filePath: path))
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1], "without the log")
      try file.write(to: URL(filePath: path))
      try FileManager.default.copyItem(atPath: copyOfTheLog, toPath: path + "-wal")
      #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1, 2], "with the copy of the log")
    }
  }

  /// The program alone has the row 1, which was in the file: ended before it gave its rows, it leaves the log alone.
  @Test func aProgramWhoseFileWasDeletedGivesEveryRowUntilItsEnd() async throws {
    try await withScratch { folder in
      _ = try await fileAndLog(folder)
      let path = try realPath(folder.appending(path: "test.db"))
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      try FileManager.default.removeItem(atPath: path)
      let copiedOut: [Int64] = try await program.write { tx in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(copiedOut == [1, 2, 3])
      await program.close()
      #expect(!FileManager.default.fileExists(atPath: path))
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
    }
  }

  /// The rows from 401 on are in the log alone, and most of the others were in the file alone.
  @Test func aProgramWhoseFileWasEmptiedGivesTheRowsOfTheLogToNarrowReads() async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      func write(_ ids: ClosedRange<Int64>, to db: SQLiteDatabase) async throws {
        try await db.write { tx in
          for id in ids {
            try tx.execute("INSERT INTO \"n\" (\"id\", \"data\") VALUES (\(id), zeroblob(200))")
          }
        }
      }
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute(
          "CREATE TABLE \"n\" (\"id\" INTEGER PRIMARY KEY, \"data\" BLOB NOT NULL) STRICT")
      }
      try await write(1...400, to: making)
      await making.close()
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await write(401...500, to: program)
      let emptied = unsafe truncate(path, 0)
      try #require(emptied == 0, "errno \(errno)")

      let refused = await #expect(throws: SQLiteError.self) {
        try await program.write { tx in _ = try tx.rows("SELECT \"id\", \"data\" FROM \"n\"") }
      }
      guard case .failed(let failure) = refused, failure.isCorrupt else {
        Issue.record(
          "the read of the whole table threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with isCorrupt"
        )
        return
      }
      let newest: [Int64] = try await program.write { tx in
        try tx.rows("SELECT \"id\", \"data\" FROM \"n\" WHERE \"id\" BETWEEN 401 AND 500").map {
          try $0["id"]
        }
      }
      #expect(newest == Array(401...500))
      await program.close()
    }
  }

  #if os(Linux)
    /// The way the documentation of the error names for a program that cannot copy its rows out.
    @Test func aDeletedFileTakenFromTheProgramThatHasItOpenIsTheVeryFile() async throws {
      try await withScratch { folder in
        _ = try await fileAndLog(folder)
        let path = try realPath(folder.appending(path: "test.db"))
        let program = try SQLiteDatabase(path: path, file: .mustExist)
        try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
        try FileManager.default.removeItem(atPath: path)
        let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")
        let open = try #require(
          descriptors.first {
            // nil: a descriptor closed since the listing
            (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0))
              == path + " (deleted)"
          }, "no descriptor of this process is of \(path) (deleted)")
        let taken = try Data(contentsOf: URL(filePath: "/proc/self/fd/" + open))
        await program.close()
        try taken.write(to: URL(filePath: path))
        #expect(try await rows(ofDatabaseAt: path, .mustExist) == [1, 2, 3])
      }
    }
  #endif

  // Apple's file systems take no name that is not UTF-8
  #if os(Linux)
    /// A String of the target's bytes names another file, where nothing is.
    @Test(arguments: everyKind)
    func aLogBesideTheTargetOfALinkWhoseNameIsNotUTF8IsFoundAndNoFileIsMade(_ file: SQLiteFile)
      async throws
    {
      try await withScratch { folder in
        let path = try newPath(folder)
        let home = String(path.dropLast("lost.db".count))
        func name(_ end: String) -> [CChar] {
          home.utf8CString.dropLast() + [CChar(bitPattern: 0xE9)] + end.utf8CString
        }
        let log = unsafe open(name(".db-wal"), O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        try #require(log >= 0, "errno \(errno) as the log was made")
        let written = unsafe write(log, "a log", 5)
        close(log)
        try #require(written == 5)
        let linked = unsafe symlink(name(".db"), path)
        try #require(linked == 0, "errno \(errno) as the link was made")
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
        guard case .logWithoutDatabase(path, _) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: \(file)), a link beside whose target a log is, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.logWithoutDatabase with that path"
          )
          return
        }
        #expect(unsafe access(name(".db"), F_OK) != 0, "the refused open made the target")
        #expect(unsafe access(name(".db-wal"), F_OK) == 0, "the refused open deleted the log")
      }
    }
  #endif
}

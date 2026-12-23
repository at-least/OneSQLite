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
    guard let real = unsafe realpath(home.path, nil) else {
      throw TestSupportFailure(
        "realpath(\(home.path)) gave no path, errno \(errno), wanted that of the folder just made")
    }
    defer { unsafe free(real) }
    return unsafe String(cString: real) + "/lost.db"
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
            == "no database is at `\(path)`, where the file is missing or empty, but its log is still at `\(path)-wal`: a database was there, and the log may hold its last writes, so the open changed nothing; if you have the very file the log belongs to, move a journal (-journal) that stands beside that path to another folder, put the file back at that path and open again (an older copy beside this log gives a damaged database); if no database at that path is needed, move the log to another folder and open again"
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
          "SQLiteDatabase(path: \(path), file: .\(file)) of \(lost.rawValue) beside a log threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.logWithoutDatabase with that path"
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

  /// A new database made there would delete the log that the first still writes to. The first reads inside a write, as the
  /// documentation of the error says: SQLite cannot open the log for a reader that has read nothing before the file went.
  @Test(arguments: everyKind)
  func aProgramWhoseFileIsDeletedWhileItIsOpenGoesOnAfterASecondOpen(_ file: SQLiteFile)
    async throws
  {
    try await withScratch { folder in
      let path = try newPath(folder)
      let first = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await first.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      try FileManager.default.removeItem(atPath: path)
      // held where it was not refused, as another program would hold it
      var second: SQLiteDatabase?
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        second = try SQLiteDatabase(path: path, file: file)
      }
      let rows: [Int64] = try await first.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rows == [1, 2])
      await second?.close()
      await first.close()
    }
  }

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

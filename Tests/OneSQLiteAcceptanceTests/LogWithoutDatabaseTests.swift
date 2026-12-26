import Foundation
import OneSQLite
import OneSQLiteTesting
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
    try await made.closeWithEveryFileThere()
    let path = folder.appending(path: "test.db").path
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    let file = try Data(contentsOf: URL(filePath: path))
    let log = try Data(contentsOf: URL(filePath: path + "-wal"))
    try await db.closeWithEveryFileThere()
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
            == "no database is at `\(path)`: the file is missing or empty, and the log (-wal) beside it, or beside the target where a link is there, may hold the last writes of the one that was there, so the open left the log as it was. A wrong step now loses rows. Delete nothing, let no program start that opens this path, end none that may still have that database open, look at it with no other tool (sqlite3 would delete the log), and copy the log, whose path is the last here, to a new folder. Then go by the steps of https://github.com/at-least/one-sqlite#a-log-without-its-database in their order; the path they call F is `\(path)`, and the path they call L is `\(path)-wal`"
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
        try await rows(ofDatabaseAt: path) == [1, 2],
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
    let tables: Int64 = try await db.read { tx in
      try tx.oneValue("SELECT count(*) FROM sqlite_schema")
    }
    try await db.closeWithEveryFileThere()
    return .opened(tables: tables)
  }

  /// What an open does where no log with bytes stands beside.
  private func outcomeWithNoLog(_ path: String, _ file: SQLiteFile, _ lost: Lost) -> Outcome {
    switch (file, lost) {
    case (.mustExist, .missing): .refused(.noFile(path: path, log: path + "-wal"))
    case (.mustExist, .empty), (.mustExist, .emptyOnFAT):
      .refused(.emptyFile(path: path, log: path + "-wal"))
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
  /// refuses one whose target is missing. The log that the words name is the target's, and README's steps, under "A log
  /// without its database", put the file at the path of the log without its `-wal`.
  @Test func theFileCopiedBesideTheLogTheWordsNameBehindALinkHasTheRowsOfBoth() async throws {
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
        refused?.description.contains("the path they call L is `\(target)-wal`")
          == true,
        "it says: \(refused.map { "\($0)" } ?? "nothing")")
      try file.write(to: URL(filePath: target))
      #expect(try await rows(ofDatabaseAt: link) == [1, 2])
    }
  }

  /// Another process that began a new database there would delete the log, which the first program still writes to and which
  /// alone holds its rows. The first itself goes on by the log it has open, refusal or not. It reads inside a write, as
  /// README says under "A log without its database": SQLite cannot open the log for a reader that has read nothing before
  /// the file went.
  @Test(.timeLimit(.minutes(testLimitInMinutes)))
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
      let ended = try await onAThreadOfItsOwn {
        try second.toItsEnd(within: patience, awaiting: "the end of a refused OneSQLiteCrashChild")
      }
      #expect(ended.status == 3, "the status of its own for an error")
      #expect(
        ended.printed.contains("no database is at `\(path)`: the file is missing or empty"),
        "OneSQLiteCrashChild printed \(ended.printed), want the words of SQLiteError.logWithoutDatabase"
      )
      let rowsOfTheFirst: [Int64] = try await first.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rowsOfTheFirst == [1, 2])
      await first.closeGivingUpLostFiles()
      let putBack = unsafe rename(moved, path)
      try #require(putBack == 0, "errno \(errno)")
      #expect(try await rows(ofDatabaseAt: path) == [1, 2])
    }
  }

  /// The `-shm` file stays, by which the second process takes the first's log to be there. What it leaves is what README names
  /// under "Watch the files of an open database". The first goes on with its own files.
  @Test(.timeLimit(.minutes(testLimitInMinutes)))
  func anOpenAfterTheFileAndItsLogWereMovedNamesTheRunningProgramAndLeavesTwoFilesWithoutARow()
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
      for end in ["", "-wal"] {
        try FileManager.default.moveItem(atPath: path + end, toPath: moved + end)
      }
      // opens the path as .mustBeNew
      let second = try Child(
        try productsFolder().appending(path: "OneSQLiteCrashChild").path, arguments: [path],
        joiningErrors: true)
      let ended = try await onAThreadOfItsOwn {
        try second.toItsEnd(within: patience, awaiting: "the end of a refused OneSQLiteCrashChild")
      }
      let said = ended.printed
      #expect(ended.status == 3, "the status of its own for an error")
      #expect(said.contains("(522)"), "it says: \(said)")
      #expect(try faultsOfTheLinksToSteps(in: said) == [])
      #expect(said.contains("#watch-the-files-of-an-open-database"), "it says: \(said)")
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == Data())
      #expect(try Data(contentsOf: URL(filePath: path)).count == 4096)
      #expect(try await tablesOfTheFileAlone(path, in: folder) == "")
      let rowsOfTheFirst: [Int64] = try await first.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rowsOfTheFirst == [1, 2])
      await first.closeGivingUpLostFiles()
    }
  }

  /// So README has the log looked at before a file without a table is taken for one that a refused open left.
  @Test func aYoungDatabaseHasNoTableInItsFileAloneAndItsRowsInItsLog() async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      let young = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await young.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      #expect(try Data(contentsOf: URL(filePath: path)).count == 4096)
      #expect(try await tablesOfTheFileAlone(path, in: folder) == "")
      #expect(!log.isEmpty)
      let both = folder.appending(path: "both.db").path
      try FileManager.default.copyItem(atPath: path, toPath: both)
      try log.write(to: URL(filePath: both + "-wal"))
      #expect(try await rows(ofDatabaseAt: both) == [1])
      try await young.closeWithEveryFileThere()
    }
  }

  private func tablesOfTheFileAlone(_ path: String, in folder: URL) async throws -> String {
    try FileManager.default.copyItem(
      atPath: path, toPath: folder.appending(path: "alone.db").path)
    return try await shell("sqlite3 alone.db .tables", in: folder)
  }

  /// The steps stand in README alone, and who reads the words has a server's log before them, and perhaps not the package.
  @Test(arguments: [
    SQLiteError.logWithoutDatabase(path: "P", log: "P-wal"), .emptyFile(path: "P", log: "P-wal"),
    .noFile(path: "P", log: "P-wal"), .noFile(path: "P", log: nil),
  ])
  func theWordsLinkToTheOneHeadingOfREADMEThatHasTheSteps(_ error: SQLiteError) throws {
    #expect(try faultsOfTheLinksToSteps(in: error.description) == [])
    #expect(try faultsOfTheLinksToSteps(in: try #require(error.addressOfTheSteps)) == [])
  }

  @Test func theWordsForAFileThatIsNoDatabaseLinkToTheOneHeadingOfREADMEThatHasTheSteps()
    async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "page.html").path
      try Data("a page of text".utf8).write(to: URL(filePath: path))
      let refused = try #require(
        #expect(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path, file: .mustExist) })
      #expect(try faultsOfTheLinksToSteps(in: refused.description) == [])
    }
  }

  @Test
  func theWordsForAFileThatWasReplacedDuringTheOpenLinkToTheOneHeadingOfREADMEThatHasTheSteps()
    async throws
  {
    try await withScratch { folder in
      try await freshDatabase(folder).closeWithEveryFileThere()
      let path = folder.appending(path: "test.db").path
      let refused = try #require(
        await #expect(throws: SQLiteError.self) {
          try await losing(.log, duringTheOpenOf: path) {
            _ = try SQLiteDatabase(path: path, file: .mustExist)
          }
        })
      #expect(refused.description.contains("#a-file-that-was-replaced-during-the-open"))
      #expect(try faultsOfTheLinksToSteps(in: refused.description) == [])
    }
  }

  /// The first link is for a program that has the file open, and the second for a file that none has open.
  @Test func theWordsForADamagedFileLinkToBothHeadingsOfREADMEThatHaveTheSteps() async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.closeWithEveryFileThere()
      let file = folder.appending(path: "test.db")
      var bytes = try Data(contentsOf: file)
      bytes.replaceSubrange(100..<200, with: Data(repeating: 0xA7, count: 100))
      try bytes.write(to: file)
      let refused = try #require(
        #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: file.path, file: .mustExist)
        })
      #expect(refused.description.contains("the file is damaged"))
      #expect(refused.description.contains("#read-the-rows-out-of-a-damaged-file"))
      #expect(try faultsOfTheLinksToSteps(in: refused.description) == [])
    }
  }

  /// What is wrong with the links of an error's words, of which each is to lead to one heading of README with numbered steps.
  private func faultsOfTheLinksToSteps(in words: String) throws -> [String] {
    let links = words.matches(of: /https:\/\/(github\.com\/[^# ]+)#([^ ;]+)/)
    if links.isEmpty { return ["the words have no link: \(words)"] }
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let headings = ReadmeHeading.all(in: readme)
    var faults: [String] = []
    for link in links {
      let (address, heading) = (String(link.1), String(link.2))
      if !readme.contains("https://\(address).git") {
        faults.append("README gives another address of the package than \(address)")
      }
      let named = headings.filter { $0.link == heading }
      if named.count != 1 {
        faults.append(
          "the words link to #\(heading), and README's headings are \(headings.map(\.link)): give the heading of the steps the name of the link, or the words the link of the heading"
        )
      } else if !named[0].hasSteps {
        faults.append(
          "README has no numbered step under the heading #\(heading) that the words link to: a line that begins with \"1. \""
        )
      }
    }
    return faults
  }

  /// By the very statement of README, under "Have a running program give its rows", and through the `sqlite3` program both
  /// ways. That program takes a carriage return before a line's end away as it reads, and prints a control character as two
  /// others.
  @Test(arguments: [
    "'it''s | a \"name\"; -- \\'", "'two' || char(10) || 'lines'",
    "'two' || char(13, 10) || 'lines'",
    "'an end' || char(13)", "char(13, 10, 13, 10)", "'before' || char(0) || 'after'",
    "char(9, 27) || '[0m' || char(1, 127)", "'é, e' || char(769, 65279) || ' and 𝄞'", "''", "NULL",
    "-7",
    "0.1", "x'000D0A00'", "x''",
  ])
  func theStatementOfREADMEWritesARowAgainAsItWas(_ value: String) async throws {
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let statement = try #require(
      readme.firstMatch(of: /SELECT 'INSERT OR REPLACE INTO "t"[^`]*? WHERE "id" = 1000;/),
      "README has no statement that reads the row 1000 of \"t\" as one that writes it again: correct it, or what this test looks for"
    ).output
    try await withScratch { folder in
      let sqlite3 = try productsFolder().appending(path: "sqlite3").path
      func answer(of name: String, _ lines: String) async throws -> String {
        let child = try Child(
          sqlite3, arguments: [folder.appending(path: name).path, lines], joiningErrors: true)
        return try await onAThreadOfItsOwn {
          try child.toItsEnd(within: patience, awaiting: "the end of sqlite3")
        }.printed
      }
      let table = "CREATE TABLE \"t\" (\"id\" INTEGER PRIMARY KEY, \"name\")"
      let made = try await answer(
        of: "program.db", "\(table); INSERT INTO \"t\" VALUES (999, 'another'), (1000, \(value))")
      try #require(made == "")
      let copied = try await answer(of: "program.db", String(statement))
      #expect(copied.utf8.count { $0 == UInt8(ascii: "\n") } == 1, "the answer is one line")

      let answers = folder.appending(path: "rows.sql")
      try Data(copied.utf8).write(to: answers)
      let other = try await answer(
        of: "backup.db", "\(table); INSERT INTO \"t\" VALUES (1000, 'an older one')")
      try #require(other == "")
      let read = try await answer(of: "backup.db", ".read '\(answers.path)'")
      #expect(read == "")
      let rows = "SELECT \"id\", typeof(\"name\"), hex(\"name\") FROM \"t\" WHERE \"id\" = 1000"
      let (got, want) = try await (
        answer(of: "backup.db", rows), answer(of: "program.db", rows)
      )
      #expect(got == want, "of \(value), written again by \(copied)")
    }
  }

  /// The harm to the file of a database whose last row is in its log alone, or in no log.
  enum Harm: String, CaseIterable, CustomTestStringConvertible {
    case zeros = "its first 100 bytes are zeros"
    case otherBytes = "its first 100 bytes are other bytes"
    case text = "a text was copied over it"
    case emptied = "it was emptied"
    case deleted = "it was deleted"
    case textBesideALateLog = "a text was copied over it, and its log was begun after a checkpoint"
    case emptiedBesideALateLog = "it was emptied, and its log was begun after a checkpoint"
    case deletedBesideALateLog = "it was deleted, and its log was begun after a checkpoint"
    var testDescription: String { rawValue }
    /// Its log has every page: nothing was copied into the file before.
    var needsTheWholeLog: Bool { self == .text || self == .emptied || self == .deleted }
    /// Nor any other place: the log has the one page of the table alone, which is the second, and `.recover` knows no table.
    var leavesALogWithoutTheFirstPage: Bool {
      self == .textBesideALateLog || self == .emptiedBesideALateLog
        || self == .deletedBesideALateLog
    }
    var isRefusedAtFirst: Bool { self == .otherBytes || self == .textBesideALateLog }

    func harm(_ file: Data) -> Data? {
      switch self {
      case .zeros: Data(count: 100) + file.dropFirst(100)
      case .otherBytes: Data(repeating: 0xA7, count: 100) + file.dropFirst(100)
      case .text, .textBesideALateLog: Data("a text".utf8)
      case .emptied, .emptiedBesideALateLog: Data()
      case .deleted, .deletedBesideALateLog: nil
      }
    }
  }

  /// The encoding of a database's texts, which stands in the first 100 bytes of its file and nowhere else.
  enum TextEncoding: String, CaseIterable, CustomTestStringConvertible {
    case utf8 = "UTF-8"
    case utf16le = "UTF-16le"
    case utf16be = "UTF-16be"
    var testDescription: String { rawValue }
  }

  /// The line of README that writes the encoding into a file that lost it, of which README gives the one for UTF-16le whole.
  private func lineOfREADMEThatWrites(_ encoding: TextEncoding) throws -> String? {
    let ofUTF16le = try commandOfREADME(
      "printf '\\002' | dd of=copy/app.db bs=1 seek=59 conv=notrunc")
    switch encoding {
    case .utf8: return nil
    case .utf16le: return ofUTF16le
    case .utf16be:
      _ = try commandOfREADME("For `UTF-16be` it has `'\\003'` in place of `'\\002'`")
      return ofUTF16le.replacing("\\002", with: "\\003")
    }
  }

  /// By the very commands of README, under "Read the rows out of a damaged file", in the order in which its step 2 gives them.
  @Test(arguments: Harm.allCases, TextEncoding.allCases)
  func theCommandsOfREADMEReadEveryRowOutOfADamagedFileAndItsLog(
    _ harm: Harm, _ encoding: TextEncoding
  ) async throws {
    var makeAFileOfTheLog = try Self.makeAFileOfTheLog.map(commandOfREADME)
    let writeTheEncoding = try lineOfREADMEThatWrites(encoding)
    if let writeTheEncoding { makeAFileOfTheLog.insert(writeTheEncoding, at: 3) }
    let recover = try commandOfREADME(Self.takeTheRowsOut)
    let write = try commandOfREADME(Self.writeTheRows)
    let beginningOfZeros = try commandOfREADME(
      "dd if=/dev/zero of=copy/app.db bs=100 count=1 conv=notrunc")
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let begun = try await shell(
        "sqlite3 test.db \"PRAGMA encoding = '\(encoding.rawValue)'; CREATE TABLE first (x); DROP TABLE first\"",
        in: folder)
      try #require(begun == "")
      let made = try SQLiteDatabase(path: path, file: .mustExist)
      try await made.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL, \"text\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\", \"text\") VALUES (1, 'the é of 𝄞')")
      }
      if !harm.needsTheWholeLog { try await made.emptyWriteAheadLog() }
      try await made.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\", \"text\") VALUES (2, 'a later one')")
      }
      let file = try harm.harm(Data(contentsOf: URL(filePath: path)))
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      try await made.closeWithEveryFileThere()
      let kept = folder.appending(path: "kept")
      try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
      try log.write(to: kept.appending(path: "app.db-wal"))
      let copy = folder.appending(path: "copy")
      func makeTheFolderOfTheCopy() throws {
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
      }
      func makeTheCopy() throws {
        try makeTheFolderOfTheCopy()
        try file?.write(to: copy.appending(path: "app.db"))
        try log.write(to: copy.appending(path: "app.db-wal"))
      }
      func makeTheCopyOfTheLogAlone() async throws {
        try makeTheFolderOfTheCopy()
        for command in makeAFileOfTheLog.dropLast() { _ = try await shell(command, in: folder) }
        let copied = try await shell(try #require(makeAFileOfTheLog.last), in: folder)
        #expect(copied.wholeMatch(of: /0\|([1-9][0-9]*)\|\1\n/) != nil, "it said: \(copied)")
      }
      var said = "file is not a database"
      if file?.isEmpty == false {
        try makeTheCopy()
        said = try await shell(recover, in: folder)
        #expect(
          said.contains("file is not a database") == harm.isRefusedAtFirst, "it said: \(said)")
        if harm.isRefusedAtFirst {
          try makeTheCopy()
          _ = try await shell(beginningOfZeros, in: folder)
          if let writeTheEncoding { _ = try await shell(writeTheEncoding, in: folder) }
          said = try await shell(recover, in: folder)
        } else if harm == .zeros, let writeTheEncoding {
          _ = try await shell(write, in: folder)
          #expect(
            try await shell("sqlite3 rows.db .tables", in: folder) == "",
            "without its encoding the file gives no table, of which README tells")
          try FileManager.default.removeItem(at: folder.appending(path: "rows.db"))
          try makeTheCopy()
          _ = try await shell(writeTheEncoding, in: folder)
          said = try await shell(recover, in: folder)
        }
      }
      if said.contains("file is not a database") {
        try await makeTheCopyOfTheLogAlone()
        said = try await shell(recover, in: folder)
      }
      #expect(said == "")
      _ = try await shell(write, in: folder)
      if harm.leavesALogWithoutTheFirstPage {
        #expect(
          try await shell(
            "sqlite3 rows.db 'SELECT \"c0\", \"c1\" FROM \"lost_and_found\" ORDER BY 1' .tables",
            in: folder) == "1|the é of 𝄞\n2|a later one\nlost_and_found\n")
      } else {
        #expect(
          try await shell(
            "sqlite3 rows.db 'SELECT \"x\", \"text\" FROM \"t\" ORDER BY 1' .tables", in: folder)
            == "1|the é of 𝄞\n2|a later one\nt\n")
      }
    }
  }

  /// README has the steps taken with the file alone too, for this.
  @Test func theLogOfAnotherDatabaseHidesTheRowsOfADamagedFileThatTheFileAloneGives() async throws {
    try await withScratch { folder in
      let copy = folder.appending(path: "copy")
      let other = folder.appending(path: "other")
      for each in [copy, other] {
        try FileManager.default.createDirectory(at: each, withIntermediateDirectories: false)
      }
      let own = try await freshDatabase(copy)
      try await own.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      try await own.closeWithEveryFileThere()
      let foreign = try await freshDatabase(other)
      try await foreign.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (101)") }
      let foreignLog = try Data(contentsOf: other.appending(path: "test.db-wal"))
      try await foreign.closeWithEveryFileThere()
      let damaged =
        try Data(count: 100)
        + Data(contentsOf: copy.appending(path: "test.db")).dropFirst(100)
      func recovered(withTheLog: Bool, to name: String) async throws -> [Int64] {
        try damaged.write(to: copy.appending(path: "app.db"))
        if withTheLog { try foreignLog.write(to: copy.appending(path: "app.db-wal")) }
        let said = try await shell(
          "sqlite3 copy/app.db .recover > \(name).sql && sqlite3 \(name) < \(name).sql", in: folder)
        #expect(!said.contains("rror"), "it said: \(said)")
        return try await rows(ofDatabaseAt: folder.appending(path: name).path)
      }
      #expect(try await recovered(withTheLog: false, to: "alone.db") == [1])
      #expect(try await recovered(withTheLog: true, to: "both.db") == [101])
    }
  }

  /// A log begun after a checkpoint has a few pages alone, and the rows on them stand among the file's own. The keys and the
  /// check look better than those of the file alone, and what the statements of README give tells the two logs apart.
  @Test(arguments: [false, true])
  func theLogOfAnotherDatabaseMixesWithTheRowsOfAFileAndTheStatementsOfREADMEShowIt(
    _ isTheFilesOwn: Bool
  ) async throws {
    let brought = try commandOfREADME(
      "SELECT * FROM \"main\".\"t\" EXCEPT SELECT * FROM \"alone\".\"t\";")
    let taken = try commandOfREADME(
      "SELECT * FROM \"alone\".\"t\" EXCEPT SELECT * FROM \"main\".\"t\";")
    try await withScratch { folder in
      let names = ["alone", "both"]
      for name in names {
        try FileManager.default.createDirectory(
          at: folder.appending(path: name), withIntermediateDirectories: false)
      }
      /// The file as it was copied into, and the log begun after that. The owners' names are of one length, so that the pages fit.
      func filesOfADatabase(of owner: String) async throws -> (file: Data, log: Data) {
        let path = folder.appending(path: "\(owner).db").path
        let made = try SQLiteDatabase(path: path, file: .mustBeNew)
        func write(_ ids: ClosedRange<Int>) async throws {
          try await made.write { tx in
            for id in ids {
              try tx.execute(
                "INSERT INTO \"t\" (\"id\", \"body\") VALUES (\(id), \("\(owner) \(10000 + id) of this one"))"
              )
            }
          }
        }
        try await made.write { tx in
          try tx.execute(
            "CREATE TABLE \"t\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT NOT NULL) STRICT")
        }
        try await write(1...5000)
        try await made.emptyWriteAheadLog()
        try await write(5001...5040)
        let files = (
          try Data(contentsOf: URL(filePath: path)),
          try Data(contentsOf: URL(filePath: path + "-wal"))
        )
        try await made.closeWithEveryFileThere()
        return files
      }
      let own = try await filesOfADatabase(of: "first")
      let other = try await filesOfADatabase(of: "other")
      for name in names { try own.file.write(to: folder.appending(path: "\(name)/app.db")) }
      try (isTheFilesOwn ? own.log : other.log).write(
        to: folder.appending(path: "both/app.db-wal"))
      func ask(_ statements: String) async throws -> [Substring] {
        try Data("ATTACH 'alone/app.db' AS \"alone\";\n\(statements)\n".utf8).write(
          to: folder.appending(path: "ask.sql"))
        return try await shell("sqlite3 both/app.db < ask.sql", in: folder).split(separator: "\n")
      }
      #expect(
        try await ask("PRAGMA integrity_check; SELECT count(*), max(\"id\") FROM \"t\";")
          == ["ok", "5040|5040"])
      let (new, gone) = (try await ask(brought), try await ask(taken))
      #expect(new.contains { $0.contains("|other ") } == !isTheFilesOwn)
      #expect(new.count >= 40)
      #expect(gone.isEmpty == isTheFilesOwn)
      #expect(gone.allSatisfy { $0.contains("|first ") })
    }
  }

  /// So README has these keys listed before a row is written: written first, a row of the one database refers to the row that the
  /// other has under the same key, and no check of SQLite's says so.
  @Test func theStatementOfREADMEListsTheKeysOfTwoRowsWhoseReferencesNoCheckTellsApart()
    async throws
  {
    let list = try commandOfREADME(
      "SELECT * FROM \"read\".\"t\" WHERE \"id\" IN (SELECT \"id\" FROM \"main\".\"t\") EXCEPT SELECT * FROM \"main\".\"t\";"
    )
    try await withScratch { folder in
      let statements = """
        ATTACH 'b.db' AS "read";
        CREATE TABLE "main"."t" ("id" INTEGER PRIMARY KEY, "name" TEXT);
        CREATE TABLE "main"."child" ("id" INTEGER PRIMARY KEY, "t" INTEGER REFERENCES "t" ("id"));
        CREATE TABLE "read"."t" ("id" INTEGER PRIMARY KEY, "name" TEXT);
        CREATE TABLE "read"."child" ("id" INTEGER PRIMARY KEY, "t" INTEGER REFERENCES "t" ("id"));
        INSERT INTO "main"."t" VALUES (1, 'same'), (2, 'of a');
        INSERT INTO "read"."t" VALUES (1, 'same'), (2, 'of b'), (3, 'of b alone');
        INSERT INTO "read"."child" VALUES (7, 2);
        \(list)
        PRAGMA foreign_keys = OFF;
        INSERT INTO "main"."child" SELECT * FROM "read"."child";
        PRAGMA "main".foreign_key_check;
        SELECT "name" FROM "main"."child" JOIN "main"."t" ON "t"."id" = "child"."t";
        """
      try Data(statements.utf8).write(to: folder.appending(path: "join.sql"))
      #expect(try await shell("sqlite3 a.db < join.sql", in: folder) == "2|of b\nof a\n")
    }
  }

  /// README gives the change of the statement for such a table, as its key is not one column by a name of its own.
  @Test func theStatementOfREADMEListsTheRowsWithAKeyOfTwoColumnsAndThoseOfAFullTextIndex()
    async throws
  {
    let whereTwo = try commandOfREADME(
      "WHERE (\"a\", \"b\") IN (SELECT \"a\", \"b\" FROM \"main\".\"t\")")
    let rowidAndAll = try commandOfREADME("SELECT \"rowid\", *")
    try await withScratch { folder in
      let statements = """
        ATTACH 'b.db' AS "read";
        CREATE TABLE "main"."t" ("a" INTEGER, "b" INTEGER, "x" TEXT, PRIMARY KEY ("a", "b"));
        CREATE TABLE "read"."t" ("a" INTEGER, "b" INTEGER, "x" TEXT, PRIMARY KEY ("a", "b"));
        INSERT INTO "main"."t" VALUES (1, 1, 'same'), (1, 2, 'of a');
        INSERT INTO "read"."t" VALUES (1, 1, 'same'), (1, 2, 'of b'), (2, 1, 'of b alone');
        SELECT * FROM "read"."t" \(whereTwo) EXCEPT SELECT * FROM "main"."t";
        CREATE VIRTUAL TABLE "main"."f" USING fts5("x");
        CREATE VIRTUAL TABLE "read"."f" USING fts5("x");
        INSERT INTO "main"."f" ("rowid", "x") VALUES (1, 'same'), (2, 'of a');
        INSERT INTO "read"."f" ("rowid", "x") VALUES (1, 'same'), (2, 'of b'), (3, 'of b alone');
        \(rowidAndAll) FROM "read"."f" WHERE "rowid" IN (SELECT "rowid" FROM "main"."f")
          EXCEPT \(rowidAndAll) FROM "main"."f";
        """
      try Data(statements.utf8).write(to: folder.appending(path: "join.sql"))
      #expect(try await shell("sqlite3 a.db < join.sql", in: folder) == "1|2|of b\n2|of b\n")
    }
  }

  /// An encoding with rows of bytes that are no valid text in it, as `hex` gives them: those that hold a NUL, those that hold
  /// none, and those of UTF-16 where SQLite takes a NUL after a half of a surrogate pair for the other half.
  struct Encoded: Sendable, CustomTestStringConvertible {
    let name: String
    let (whole, cut): (String, String)
    let (invalidWithNUL, invalidWithNone, invalidMerged): ([String], [String], [String])
    var testDescription: String { name }

    static let all = [
      Encoded(
        name: "UTF-8", whole: "0A6C007A", cut: "0A6C",
        invalidWithNUL: ["FF0041", "C300", "E28200"],
        invalidWithNone: ["FF41", "C3"], invalidMerged: []),
      Encoded(
        name: "UTF-16le", whole: "0A006C0000007A00", cut: "0A006C00",
        invalidWithNUL: ["00D841000000"], invalidWithNone: ["00DC4100", "00D84100"],
        invalidMerged: ["00D800004100", "00DC00004100"]),
      Encoded(
        name: "UTF-16be", whole: "000A006C0000007A", cut: "000A006C",
        invalidWithNUL: ["D80000410000"], invalidWithNone: ["DC000041", "D8000041"],
        invalidMerged: ["D80000000041", "DC0000000041"]),
    ]
  }

  /// A text is looked for in a table with an INTEGER PRIMARY KEY, in one that has only a rowid, and in a key itself.
  @Test(arguments: Encoded.all)
  func aTextThatRecoverCutsOrChangesIsNamedWholeByTheComparisonOfREADMEAndNoMoreOnceItIsWrittenBack(
    _ encoded: Encoded
  )
    async throws
  {
    let recover = try commandOfREADME(Self.takeTheRowsOut)
    let write = try commandOfREADME(Self.writeTheRows)
    let compare = try commandOfREADME(
      """
      ATTACH 'rows.db' AS "read";
           SELECT "t"."id", hex("t"."x"), hex("r"."x") FROM "main"."t" AS "t" LEFT JOIN "read"."t" AS "r" ON "r"."id" = "t"."id"
             WHERE typeof("t"."x") = 'text' AND CAST("t"."x" AS BLOB) IS NOT CAST("r"."x" AS BLOB);
      """)
    // README's form of a text by its bytes, with those of this encoding
    let form = try commandOfREADME("CAST(x'0A6C007A' AS TEXT)")
    func text(_ hex: String) -> String { form.replacing("0A6C007A", with: hex) }
    try await withScratch { folder in
      try FileManager.default.createDirectory(
        at: folder.appending(path: "copy"), withIntermediateDirectories: false)
      func ask(_ database: String, _ statements: String) async throws -> String {
        try Data(statements.utf8).write(to: folder.appending(path: "ask.sql"))
        return try await shell("sqlite3 \(database) < ask.sql", in: folder)
      }
      let named = [encoded.whole] + encoded.invalidWithNUL
      let notNamed = encoded.invalidWithNone + encoded.invalidMerged
      let rows = (named + notNamed).enumerated().map { "(\($0 + 1), \(text($1)))" }
      let made = try await ask(
        "copy/app.db",
        """
        PRAGMA encoding = '\(encoded.name)';
        CREATE TABLE "t" ("id" INTEGER PRIMARY KEY, "x" ANY) STRICT;
        INSERT INTO "t" VALUES \(rows.joined(separator: ", ")), (100, 'a'), (101, 'é漢'), (102, x'00'), (103, 7), (104, NULL);
        CREATE TABLE "of rowid" ("x" TEXT);
        INSERT INTO "of rowid" (rowid, "x") VALUES (7, \(text(encoded.whole))), (9, 'a');
        CREATE TABLE "of keys" ("x" TEXT PRIMARY KEY) WITHOUT ROWID;
        INSERT INTO "of keys" VALUES (\(text(encoded.whole))), ('a');
        """)
      #expect(made == "")
      _ = try await shell(recover, in: folder)
      _ = try await shell(write, in: folder)
      // each named is shorter by its NUL at least, and one whose NUL SQLite took for half of a character is as long as before
      let lengths =
        "SELECT \"id\" || ' ' || length(CAST(\"x\" AS BLOB)) FROM \"t\" WHERE \"id\" < 100"
      let (before, after) = (
        try await ask("copy/app.db", "\(lengths);").split(separator: "\n"),
        try await ask("rows.db", "\(lengths);").split(separator: "\n")
      )
      try #require(before.count == rows.count)
      try #require(after.count == rows.count)
      let changed = zip(before, after).map { $0 != $1 }
      #expect(changed.prefix(named.count).allSatisfy { $0 }, "\(before) \(after)")
      #expect(changed.suffix(encoded.invalidMerged.count).allSatisfy { !$0 }, "\(before) \(after)")
      // each that `.recover` cut or changed is named, and no text that it left as it was
      let texts = named + notNamed
      let compared = try await ask("copy/app.db", compare).split(separator: "\n")
        .map { $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
      let wantCompared = (encoded.name == "UTF-8" ? named : texts).enumerated()
        .map { ["\($0 + 1)", $1] }
      #expect(compared.map { Array($0.prefix(2)) } == wantCompared)
      #expect(compared.first?.last == encoded.cut)
      func comparison(of table: String, by key: String) -> String {
        compare.replacing("\"t\" AS", with: "\"\(table)\" AS").replacing(
          "\"id\"", with: "\"\(key)\"")
      }
      #expect(
        try await ask("copy/app.db", comparison(of: "of rowid", by: "rowid"))
          == "7|\(encoded.whole)|\(encoded.cut)\n")
      // the key is cut too, so rows.db has no row with it
      #expect(
        try await ask("copy/app.db", comparison(of: "of keys", by: "x"))
          .hasSuffix("|\(encoded.whole)|\n"))
      let form = try commandOfREADME(
        "UPDATE \"t\" SET \"x\" = CAST(x'0A6C007A' AS TEXT) WHERE \"id\" = 17;")
      let writtenBack = wantCompared.map {
        form.replacing("0A6C007A", with: $0[1]).replacing("17", with: $0[0])
      }
      #expect(try await ask("rows.db", writtenBack.joined(separator: "\n")) == "")
      #expect(try await ask("copy/app.db", compare) == "")
    }
  }

  @Test(arguments: Encoded.all)
  func theStatementOfREADMEForZerosNamesAPageOfThemAndNoOrdinaryTextInEachEncoding(
    _ encoded: Encoded
  ) async throws {
    let list = try commandOfREADME(
      "SELECT \"id\" FROM \"t\" WHERE instr(CAST(\"x\" AS BLOB), zeroblob(500));")
    try await withScratch { folder in
      let statements = """
        PRAGMA encoding = '\(encoded.name)';
        CREATE TABLE "t" ("id" INTEGER PRIMARY KEY, "x" ANY) STRICT;
        INSERT INTO "t" VALUES (1, CAST('before' || zeroblob(500) || 'after' AS TEXT)),
          (2, replace(hex(zeroblob(2000)), '00', 'a')), (3, replace(hex(zeroblob(2000)), '00', 'é漢')),
          (5, zeroblob(500)), (6, zeroblob(499)), (7, 'a' || char(0) || 'b'), (8, 7), (9, NULL),
          (10, replace(hex(zeroblob(500)), '00', char(0)));
        \(list)
        """
      try Data(statements.utf8).write(to: folder.appending(path: "ask.sql"))
      #expect(try await shell("sqlite3 a.db < ask.sql", in: folder) == "1\n5\n10\n")
    }
  }

  /// A `sqlite3` without `.recover` leaves `rows.sql` empty, and the commands after that one end well on it.
  @Test func theCommandOfREADMEShowsThatThisSqlite3HasRecoverAndAnEmptyFileIsReadWithoutAWord()
    async throws
  {
    let look = try commandOfREADME("sqlite3 :memory: .recover")
    let after = try [Self.writeTheRows, Self.nameWhatIsLeftOut].map(commandOfREADME)
    try await withScratch { folder in
      #expect(try await shell(look, in: folder).split(separator: "\n").contains("BEGIN;"))
      #expect(
        try await shell("sqlite3 :memory: .unknown", in: folder).contains("unknown command"))
      try Data().write(to: folder.appending(path: "rows.sql"))
      for command in after { #expect(try await shell(command, in: folder) == "") }
      let made = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(made.contains("rows.db"))
    }
  }

  /// So README has the file made out of the log before it gives the command that reads: who takes the commands as they stand
  /// comes to it first.
  @Test(arguments: [Lost.empty, .missing])
  func recoverBesideNoFileDeletesTheLogWithoutAWordAndREADMEHasTheFileMadeOfTheLogBeforeIt(
    _ lost: Lost
  ) async throws {
    let recover = try commandOfREADME(Self.takeTheRowsOut)
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let read = try #require(readme.range(of: recover))
    for command in Self.makeAFileOfTheLog {
      let made = try #require(readme.range(of: command))
      #expect(
        made.lowerBound < read.lowerBound,
        "README gives `\(command)` after `\(recover)`, which deletes the log where the file is empty or lost: put it before"
      )
    }
    try await withScratch { folder in
      let log = try await fileAndLog(folder).log
      let copy = folder.appending(path: "copy")
      try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
      try lost.leave(at: copy.appending(path: "app.db").path)
      try log.write(to: copy.appending(path: "app.db-wal"))
      #expect(try await shell(recover, in: folder) == "")
      let rows = try String(contentsOf: folder.appending(path: "rows.sql"), encoding: .utf8)
      #expect(!rows.contains("INSERT"))
      #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "app.db-wal").path))
    }
  }

  private static let makeAFileOfTheLog = [
    "sqlite3 copy/app.db \"PRAGMA page_size = 4096; PRAGMA user_version = 0\"",
    "dd if=/dev/zero of=copy/app.db bs=1 count=1 seek=1073741823 conv=notrunc",
    "dd if=/dev/zero of=copy/app.db bs=1 count=4 seek=92 conv=notrunc",
    "cp kept/app.db-wal copy/app.db-wal",
    "sqlite3 copy/app.db \"PRAGMA wal_checkpoint\"",
  ]
  private static let takeTheRowsOut = "sqlite3 copy/app.db .recover > rows.sql"
  private static let writeTheRows = "sqlite3 -cmd \"PRAGMA foreign_keys = OFF\" rows.db < rows.sql"
  private static let nameWhatIsLeftOut =
    "sed 's/^INSERT OR IGNORE INTO/INSERT INTO/' rows.sql | sqlite3 -cmd \"PRAGMA foreign_keys = OFF\" check.db"

  enum HarmToTheParents: CaseIterable { case none, onePageLost, onePageTwice }

  /// `sqlite3` begins with foreign keys on, and what `.recover` writes turns them off in a transaction, where that does nothing.
  @Test(arguments: HarmToTheParents.allCases, ["", " DEFERRABLE INITIALLY DEFERRED"])
  func theCommandsOfREADMEWriteEachRowThatRefersToOneNotThereYetOrLost(
    _ harm: HarmToTheParents, _ deferrable: String
  ) async throws {
    let commands = try [Self.takeTheRowsOut, Self.writeTheRows, Self.nameWhatIsLeftOut].map(
      commandOfREADME)
    try await withScratch { folder in
      let copy = folder.appending(path: "copy")
      try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
      let file = copy.appending(path: "app.db")
      let made = try SQLiteDatabase(path: file.path, file: .mustBeNew)
      try await made.write { tx in
        try tx.execute(
          SQL(
            trusted:
              "CREATE TABLE \"child\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER NOT NULL REFERENCES \"parent\" (\"id\")\(deferrable)) STRICT"
          ))
        try tx.execute(
          "CREATE TABLE \"parent\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT NOT NULL) STRICT")
        for id in 1001...1500 {
          let name = "parent-\(id)-" + String(repeating: "x", count: 60)
          try tx.execute("INSERT INTO \"parent\" (\"id\", \"name\") VALUES (\(id), \(name))")
          try tx.execute("INSERT INTO \"child\" (\"id\", \"parent\") VALUES (\(id), \(id))")
        }
      }
      try await made.closeWithEveryFileThere()
      var bytes = try Data(contentsOf: file)
      func page(ofParent id: Int) throws -> Range<Int> {
        let start = try #require(bytes.range(of: Data("parent-\(id)-".utf8))).lowerBound
        return start / 4096 * 4096..<(start / 4096 + 1) * 4096
      }
      let (one, another) = (try page(ofParent: 1250), try page(ofParent: 1100))
      try #require(one != another)
      switch harm {
      case .none: break
      case .onePageLost: bytes.replaceSubrange(one, with: Data(repeating: 0xA5, count: 4096))
      case .onePageTwice: bytes.replaceSubrange(one, with: Data(bytes[another]))
      }
      try bytes.write(to: file)

      var said: [String] = []
      for command in commands { said.append(try await shell(command, in: folder)) }
      #expect(said[0] == "")
      #expect(said[1].trimmingCharacters(in: .whitespacesAndNewlines) == "defensive off")
      let found = try SQLiteDatabase(
        path: folder.appending(path: "rows.db").path, file: .mustExist)
      let (children, parents, without) = try await found.read { tx in
        (
          try tx.values("SELECT \"id\" FROM \"child\" ORDER BY \"id\"") as [Int],
          try tx.values("SELECT \"id\" FROM \"parent\" ORDER BY \"id\"") as [Int],
          try tx.rows("PRAGMA foreign_key_check").count
        )
      }
      try await found.closeWithEveryFileThere()
      #expect(children == Array(1001...1500))
      #expect(without == 500 - parents.count)
      #expect((parents.count == 500) == (harm == .none))
      let namedAsLeftOut = said[2].split(separator: "\n").filter {
        $0.contains(/near line [0-9]+: UNIQUE constraint failed: parent\.id/)
      }
      let statements = try String(
        contentsOf: folder.appending(path: "rows.sql"), encoding: .utf8
      ).split(separator: "\n").filter { $0.hasPrefix("INSERT OR IGNORE INTO 'parent'") }
      #expect(namedAsLeftOut.count == statements.count - parents.count)
      #expect(namedAsLeftOut.isEmpty == (harm != .onePageTwice))
    }
  }

  /// README says which columns of `lost_and_found` are the key and the values, as nothing prints that the tables are gone.
  @Test
  func theRowsOfADatabaseWhoseFirstPageIsLostAreInLostAndFoundWithTheirKeysAndTheEntriesOfIndexes()
    async throws
  {
    let commands = try [Self.takeTheRowsOut, Self.writeTheRows].map(commandOfREADME)
    try await withScratch { folder in
      let copy = folder.appending(path: "copy")
      try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
      let file = copy.appending(path: "app.db")
      let made = try SQLiteDatabase(path: file.path, file: .mustBeNew)
      try await made.write { tx in
        try tx.execute(
          "CREATE TABLE \"a\" (\"id\" INTEGER PRIMARY KEY, \"v\" TEXT AS (\"x\" || '?') VIRTUAL, \"x\" TEXT NOT NULL) STRICT"
        )
        try tx.execute(
          "CREATE TABLE \"b\" (\"n\" INTEGER, \"x\" TEXT PRIMARY KEY) STRICT, WITHOUT ROWID")
        try tx.execute("CREATE INDEX \"a_x\" ON \"a\" (\"x\")")
        try tx.execute("CREATE INDEX \"b_n\" ON \"b\" (\"n\")")
        try tx.execute("INSERT INTO \"a\" (\"id\", \"x\") VALUES (5, 'five'), (9, 'nine')")
        try tx.execute("INSERT INTO \"b\" (\"n\", \"x\") VALUES (7, 'of b')")
      }
      try await made.closeWithEveryFileThere()
      var bytes = try Data(contentsOf: file)
      bytes.replaceSubrange(100..<200, with: Data(repeating: 0xA7, count: 100))
      try bytes.write(to: file)
      for command in commands {
        let said = try await shell(command, in: folder)
        #expect(
          ["", "defensive off"].contains(said.trimmingCharacters(in: .whitespacesAndNewlines)))
      }
      let definitions = try await shell(
        try commandOfREADME("grep -a 'CREATE ' copy/app.db"), in: folder)
      #expect(definitions.contains("CREATE TABLE \"a\" (\"id\" INTEGER PRIMARY KEY"))
      let rows = try await shell(
        "sqlite3 rows.db 'SELECT \"rootpgno\", \"nfield\", quote(\"id\"), quote(\"c0\"), quote(\"c1\") FROM \"lost_and_found\" ORDER BY \"rootpgno\", \"id\", \"c0\"'",
        in: folder)
      // in turn: the table "a", the table "b" with its key first, the index of "a" with the rowid last, that of "b" with the key
      let expected = """
        2|2|5|NULL|'five'
        2|2|9|NULL|'nine'
        3|2|NULL|'of b'|7
        4|2|NULL|'five'|5
        4|2|NULL|'nine'|9
        5|2|NULL|7|'of b'

        """
      #expect(rows == expected)
      #expect(try await shell("sqlite3 rows.db .tables", in: folder) == "lost_and_found\n")
    }
  }

  /// Of a value whose write makes the log longer than the 1000 pages past which SQLite copies it into the file at the commit.
  private static let bytesOfALongLog = 4_200_000

  /// As a program that opens again and again until it is let in. SQLite copies the pages that were written since into the empty
  /// file, and the first page with them where a write made the database longer: the file is then a database again, and those
  /// pages that no write touched are zeros. SQLite makes the copy by itself once the log is long.
  @Test func theRefusalOfAnEmptiedFileEndsByItselfAndTheOpenThatGoesThroughLacksRows() async throws
  {
    try await withScratch { folder in
      let path = try newPath(folder)
      let long = String(repeating: "a", count: 4500)
      let program = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await program.write { tx in
        for table in ["t", "u"] {
          try tx.execute("CREATE TABLE \(identifier: table) (\"x\" INTEGER NOT NULL) STRICT")
        }
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute(
          "CREATE TABLE \"long\" (\"id\" INTEGER PRIMARY KEY, \"x\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"long\" VALUES (1, \(long))")
      }
      try await program.emptyWriteAheadLog()
      let emptied = unsafe truncate(path, 0)
      try #require(emptied == 0, "errno \(errno)")
      let open = { try SQLiteDatabase(path: path, file: .mustExist) }
      #expect(throws: SQLiteError.emptyFile(path: path, log: path + "-wal")) { _ = try open() }

      try await program.write { tx in
        try tx.execute("INSERT INTO \"long\" VALUES (2, 'short')")
        for x in 1...2000 { try tx.execute("INSERT INTO \"u\" (\"x\") VALUES (\(x))") }
      }
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try open()
      }

      try await program.write { tx in
        try tx.execute("INSERT INTO \"long\" VALUES (3, printf('%.*c', \(Self.bytesOfALongLog), 'x'))")
      }
      let second = try open()
      let ofU: Int64 = try await second.read { tx in try tx.oneValue("SELECT count(*) FROM \"u\"") }
      #expect(ofU == 2000)
      let refused = await #expect(throws: SQLiteError.self) { try await rowCountOfT(in: second) }
      guard case .failed(let failure) = refused else {
        Issue.record(
          "a read of the lost page threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      #expect(failure.isCorrupt)

      let ofTheLongValue: SQL = "SELECT hex(\"x\") FROM \"long\" WHERE \"id\" = 1"
      let whole = String(repeating: "61", count: 4500)
      let withZeros = String(repeating: "61", count: 485) + String(repeating: "00", count: 4015)
      let ofTheSecond: String = try await second.read { tx in try tx.oneValue(ofTheLongValue) }
      #expect(ofTheSecond == withZeros)
      let checked: [String] = try await second.read { tx in
        try tx.values("PRAGMA integrity_check(\"long\")")
      }
      #expect(checked == ["ok"])
      let ofREADME = try commandOfREADME(
        "SELECT \"id\" FROM \"t\" WHERE instr(CAST(\"x\" AS BLOB), zeroblob(500));")
      let list = ofREADME.replacing("\"t\"", with: "\"long\"")
      #expect(try await shell("sqlite3 '\(path)' '\(list)'", in: folder) == "1\n")
      let ofTheProgram: String = try await program.write { tx in try tx.oneValue(ofTheLongValue) }
      #expect(ofTheProgram == withZeros)
      let onceItChanged: String = try await program.write { tx in
        try tx.execute("PRAGMA user_version = 0")
        return try tx.oneValue(ofTheLongValue)
      }
      #expect(
        onceItChanged == whole,
        "as step 7 of README's \"Have a running program give its rows\" reads it")
      let stillThere: [Int64] = try await program.write { tx in
        try tx.values("SELECT \"x\" FROM \"t\"")
      }
      #expect(stillThere == [1], "the program has the row in the memory of its writer")
      #expect(try await program.lostFiles().isEmpty)
      try await second.closeWithEveryFileThere()
      try await program.closeWithEveryFileThere()
    }
  }

  /// As README says above the steps of "An empty file without a log".
  /// The program is one that uses SQLite by itself, and waits where it opens the pipe `go` to read it.
  #if !os(iOS)
    @Test(.timeLimit(.minutes(testLimitInMinutes)))
    func theRefusalOfADeletedFileEndsByItselfAndTheOpenThatMakesAFileHasNoTable() async throws {
      try await withScratch { folder in
        let path = try newPath(folder)
        let go = folder.appending(path: "go").path
        try #require(unsafe mkfifo(go, 0o600) == 0)
        let wait = ".shell cat '\(go)'"
        let count = "SELECT count(*) FROM \"t\""
        let program = try Child(
          try productsFolder().appending(path: "sqlite3").path,
          arguments: [
            path, "PRAGMA journal_mode = WAL", "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL)",
            "INSERT INTO \"t\" (\"x\") VALUES (1)", ".shell rm '\(path)' && echo deleted", wait,
            "PRAGMA wal_checkpoint(TRUNCATE)", count, ".shell echo emptied", wait, count,
          ], joiningErrors: true)
        func letItGoOn() async throws {
          try await onAThreadOfItsOwn { try Data("on\n".utf8).write(to: URL(filePath: go)) }
        }
        #expect(await program.nextLine() == "deleted")
        let refusal = SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")
        #expect(throws: refusal) { _ = try SQLiteDatabase(path: path, file: .madeIfMissing) }

        try await letItGoOn()
        while let line = await program.nextLine(), line != "emptied" {}
        #expect(throws: SQLiteError.noFile(path: path, log: path + "-wal")) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        let second = try SQLiteDatabase(path: path, file: .madeIfMissing)
        let tables: Int64 = try await second.read { tx in
          try tx.oneValue("SELECT count(*) FROM sqlite_schema")
        }
        #expect(tables == 0)
        try await letItGoOn()
        let rest = try await onAThreadOfItsOwn {
          try program.toItsEnd(within: patience, awaiting: "the end of the program")
        }.printed
        #expect(
          rest.contains("no such table: t"),
          "the program reads the log of the new database, which is its own: \(rest)")
        await second.closeGivingUpLostFiles()
      }
    }
  #endif

  /// The steps of README's "A log without its database" are followed with a copy of the file from before the row 2, which
  /// is in the log alone, and those of "Write copied rows into a backup" with that copy and the rows that the program gave. The
  /// close copies the log into the emptied file and deletes the log, but not where the database is more than 64 KiB larger than
  /// the two: SQLite then takes the log for damaged and leaves both.
  @Test(arguments: [false, true])
  func aFileEmptiedWhileAProgramHasItOpenLosesNoRowWhereTheStepsAreFollowed(
    _ closeLeavesTheLog: Bool
  ) async throws {
    let ofOtherValues = try commandOfREADME(
      "SELECT * FROM \"read\".\"t\" EXCEPT SELECT * FROM \"main\".\"t\"")
    let lackedByTheResult = try commandOfREADME(
      "SELECT * FROM \"old\".\"t\" EXCEPT SELECT * FROM \"main\".\"t\"")
    try await withScratch { folder in
      let path = try newPath(folder)
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute("CREATE TABLE \"b\" (\"bytes\" BLOB NOT NULL) STRICT")
        if closeLeavesTheLog {
          try tx.execute("INSERT INTO \"b\" (\"bytes\") VALUES (zeroblob(200000))")
        }
      }
      try await making.closeWithEveryFileThere()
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
      await program.closeGivingUpLostFiles()
      let left = try filesBeside(path)
      #expect((left["lost.db-wal"] != nil) == closeLeavesTheLog, "\(left.mapValues(\.count))")
      #expect(left["lost.db"]?.isEmpty == closeLeavesTheLog, "\(left.mapValues(\.count))")
      for name in ["lost.db", "lost.db-wal"] where left[name] != nil {
        try FileManager.default.moveItem(
          atPath: URL(filePath: path).deletingLastPathComponent().appending(path: name).path,
          toPath: moved.appending(path: name).path)
      }

      let work = folder.appending(path: "work")
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
      for name in ["backup.db", "result.db"] { try copy.write(to: work.appending(path: name)) }
      let values = copiedOut.map { "(\($0))" }.joined(separator: ", ")
      let made = try await shell(
        "sqlite3 read.db 'CREATE TABLE \"t\" (\"x\" INTEGER PRIMARY KEY) STRICT; INSERT INTO \"t\" (\"x\") VALUES \(values)'",
        in: work)
      #expect(made == "")
      let written = try await shell(
        """
        sqlite3 result.db 'ATTACH "read.db" AS "read"; ATTACH "backup.db" AS "old";
        INSERT INTO "main"."t" SELECT * FROM "read"."t" WHERE "x" NOT IN (SELECT "x" FROM "main"."t");
        \(ofOtherValues); \(lackedByTheResult);
        PRAGMA integrity_check; PRAGMA journal_mode = DELETE'
        """, in: work)
      #expect(written == "ok\ndelete\n")
      try FileManager.default.copyItem(atPath: work.appending(path: "result.db").path, toPath: path)
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let integrity: [String] = try await db.write { tx in
        try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
      }
      #expect(integrity == ["ok"])
      try await db.closeWithEveryFileThere()
      #expect(try await rows(ofDatabaseAt: path) == [1, 2])
    }
  }

  /// As step 5 of README's "A log without its database" says. The row 2 of the copy is in the log that was kept with it,
  /// and the row 3 in the log of the lost database alone.
  @Test func anOlderCopyPutThereWithTheLogKeptWithItHasTheRowsOfBoth() async throws {
    try await withScratch { folder in
      let kept = try await fileAndLog(folder)
      let path = try newPath(folder)
      try kept.file.write(to: URL(filePath: path))
      try kept.log.write(to: URL(filePath: path + "-wal"))
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      try FileManager.default.removeItem(atPath: path)
      await db.closeGivingUpLostFiles()
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      try FileManager.default.moveItem(
        atPath: path + "-wal", toPath: folder.appending(path: "moved-wal").path)
      try kept.file.write(to: URL(filePath: path))
      try kept.log.write(to: URL(filePath: path + "-wal"))
      #expect(try await rows(ofDatabaseAt: path) == [1, 2])
    }
  }

  /// As a program that was killed leaves the two, of which a person renamed the file alone, and the log once rows were missing.
  /// Of the renamed file, `aRenamedFileThatWasReadUnderItsNewNameIsStillTheVeryFile` shows that it opens without the row 2.
  @Test func theLogPutBesideItsRenamedFileAfterNewWritesDamagesTheDatabase() async throws {
    try await withScratch { folder in
      let (file, log) = try await fileAndLog(folder)
      let new = folder.appending(path: "new.db").path
      try file.write(to: URL(filePath: new))
      let db = try SQLiteDatabase(path: new, file: .mustExist)
      try await db.write { tx in
        for x in 3...2000 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
      }
      try await db.closeWithEveryFileThere()
      try log.write(to: URL(filePath: new + "-wal"))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: new, file: .mustExist)
      }
      guard case .cannotOpen(new, _, let failure) = refused else {
        Issue.record(
          "an open of the file with its old log threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with its path"
        )
        return
      }
      #expect(failure.isCorrupt)
    }
  }

  /// A program goes on with its file though that was renamed: it writes the row 2 and so much more that SQLite copies the log into the file by
  /// itself, and writes to another table. Copied back before the program was ended, the file shares the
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
        try tx.execute("CREATE TABLE \"much\" (\"b\" BLOB NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"much\" VALUES (zeroblob(\(Self.bytesOfALongLog)))")
      }
      try await making.closeWithEveryFileThere()
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in try tx.execute("INSERT INTO \"later\" (\"x\") VALUES (1)") }
      let renamed = folder.appending(path: "renamed.db").path
      try FileManager.default.moveItem(atPath: path, toPath: renamed)
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }

      func copyItBack() throws { try FileManager.default.copyItem(atPath: renamed, toPath: path) }
      if !endsTheProgramFirst { try copyItBack() }
      try await program.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        // the same pages, so that the database is no longer than the file from before
        try tx.execute("UPDATE \"much\" SET \"b\" = randomblob(\(Self.bytesOfALongLog))")
      }
      try await program.write { tx in try tx.execute("INSERT INTO \"later\" (\"x\") VALUES (2)") }
      await program.closeGivingUpLostFiles()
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
      try await db.closeWithEveryFileThere()
      #expect(
        try await rows(ofDatabaseAt: path) == (endsTheProgramFirst ? [1, 2] : [1]))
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
      await program.closeGivingUpLostFiles()
      let before = try Data(contentsOf: URL(filePath: renamed))
      #expect(try await rows(ofDatabaseAt: renamed) == [1])
      #expect(try Data(contentsOf: URL(filePath: renamed)) == before, "the read changed the file")
      try FileManager.default.copyItem(atPath: renamed, toPath: path)
      #expect(try await rows(ofDatabaseAt: path) == [1, 2])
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
      await program.closeGivingUpLostFiles()
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let found = try? await db.read { tx -> [Int64] in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(
        (found == [1, 2]) == isAfterTheLastWrite,
        "the rows are \(found.map { "\($0)" } ?? "not read")")
      try await db.closeWithEveryFileThere()
    }
  }

  /// A copy by `VACUUM INTO` has every row, those of the log too, but on other pages than the log has them: so many rows were
  /// deleted here before that the pages lie otherwise in it. README's steps, under "A log without its database", take it as
  /// any other file, for which the log is moved away.
  @Test func aCopyByVACUUMINTOIsDamagedByTheLogAndHasEveryRowOnceTheLogIsMovedAway() async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute(
          "CREATE TABLE \"t\" (\"x\" INTEGER PRIMARY KEY, \"data\" BLOB NOT NULL) STRICT")
        for x: Int64 in 1...600 {
          try tx.execute("INSERT INTO \"t\" (\"x\", \"data\") VALUES (\(x), zeroblob(200))")
        }
        try tx.execute("DELETE FROM \"t\" WHERE \"x\" <= 300")
      }
      try await making.closeWithEveryFileThere()
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in
        for x: Int64 in 601...700 {
          try tx.execute("INSERT INTO \"t\" (\"x\", \"data\") VALUES (\(x), zeroblob(200))")
        }
      }
      let copy = folder.appending(path: "copy.db").path
      let copying = try Child(
        try productsFolder().appending(path: "sqlite3").path,
        arguments: [path, "VACUUM INTO '\(copy)'"], joiningErrors: true)
      let ended = try await onAThreadOfItsOwn {
        try copying.toItsEnd(within: patience, awaiting: "sqlite3 to copy the database")
      }
      #expect(ended.status == 0, "sqlite3 printed \(ended.printed)")
      try FileManager.default.removeItem(atPath: path)
      await program.closeGivingUpLostFiles()
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }

      func found() async throws -> (rows: [Int64]?, integrity: [String]?) {
        let db = try SQLiteDatabase(path: path, file: .mustExist)
        // nil: refused as damaged
        let rows = try? await db.read { tx -> [Int64] in
          try tx.rows("SELECT \"x\", \"data\" FROM \"t\" ORDER BY \"x\"").map { try $0["x"] }
        }
        let integrity = try? await db.write { tx -> [String] in
          try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
        }
        try await db.closeWithEveryFileThere()
        return (rows, integrity)
      }
      let every = [Int64](301...700)
      let log = folder.appending(path: "moved-wal").path
      try FileManager.default.moveItem(atPath: path + "-wal", toPath: log)
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      let alone = try await found()
      #expect(alone.rows == every)
      #expect(alone.integrity == ["ok"])

      for name in try filesBeside(path).keys {
        try FileManager.default.removeItem(
          at: URL(filePath: path).deletingLastPathComponent().appending(path: name))
      }
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      try FileManager.default.copyItem(atPath: log, toPath: path + "-wal")
      let besideTheLog = try await found()
      // which pages of the two mix decides how: a read that fails, rows that lack, or an integrity check that says so
      let harmed = besideTheLog.rows != every || besideTheLog.integrity != ["ok"]
      #expect(harmed, "the log did the copy no harm: it has every row, and its integrity is ok")
    }
  }

  /// So README has the log read alone where the file says "ok" and the file with the log does not, or where the log brings
  /// nothing: the rows that only the log has are in neither of the two.
  @Test func theRowsOfALogThatDoesNotFitACopyByVACUUMINTOAreReadOutOfTheLogAlone() async throws {
    let commands = try (Self.makeAFileOfTheLog + [Self.takeTheRowsOut, Self.writeTheRows]).map(
      commandOfREADME)
    try await withScratch { folder in
      let path = folder.appending(path: "original.db").path
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute(
          "CREATE TABLE \"t\" (\"x\" INTEGER PRIMARY KEY, \"data\" BLOB NOT NULL) STRICT")
        for x: Int64 in 1...600 {
          try tx.execute("INSERT INTO \"t\" (\"x\", \"data\") VALUES (\(x), zeroblob(200))")
        }
        try tx.execute("DELETE FROM \"t\" WHERE \"x\" <= 300")
      }
      try await making.closeWithEveryFileThere()
      let pair = folder.appending(path: "pair")
      try FileManager.default.createDirectory(at: pair, withIntermediateDirectories: false)
      #expect(
        try await shell("sqlite3 original.db \"VACUUM INTO 'pair/app.db'\"", in: folder) == "")
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await program.write { tx in
        for x: Int64 in 601...610 {
          try tx.execute("INSERT INTO \"t\" (\"x\", \"data\") VALUES (\(x), zeroblob(200))")
        }
      }
      for name in ["kept", "copy"] {
        try FileManager.default.createDirectory(
          at: folder.appending(path: name), withIntermediateDirectories: false)
      }
      let kept = folder.appending(path: "kept/app.db-wal")
      try FileManager.default.copyItem(at: URL(filePath: path + "-wal"), to: kept)
      try await program.closeWithEveryFileThere()
      let alone = try await shell(
        "sqlite3 pair/app.db 'PRAGMA integrity_check; SELECT max(\"x\") FROM \"t\"'", in: folder)
      #expect(alone == "ok\n600\n")
      try FileManager.default.copyItem(at: kept, to: pair.appending(path: "app.db-wal"))
      let withTheLog = try await shell(
        "sqlite3 pair/app.db 'PRAGMA integrity_check' || true", in: folder)
      #expect(withTheLog != "ok\n", "the log fits the copy")

      for command in commands { _ = try await shell(command, in: folder) }
      let ofTheLog = try await shell(
        "sqlite3 rows.db 'SELECT count(*) FROM \"t\" WHERE \"x\" > 600'", in: folder)
      #expect(ofTheLog == "10\n")
    }
  }

  /// The `sqlite3` program refuses nothing: it takes a path with no file for a new database's.
  @Test func aToolThatLooksAtThePathDeletesTheLogAndTheCopyOfItTakesItsPlace() async throws {
    try await withScratch { folder in
      let (program, path) = try await programWithARowInTheLog(folder)
      let renamed = folder.appending(path: "renamed.db").path
      try FileManager.default.moveItem(atPath: path, toPath: renamed)
      await program.closeGivingUpLostFiles()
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
      #expect(try await rows(ofDatabaseAt: path) == [1], "without the log")
      try file.write(to: URL(filePath: path))
      try FileManager.default.copyItem(atPath: copyOfTheLog, toPath: path + "-wal")
      #expect(try await rows(ofDatabaseAt: path) == [1, 2], "with the copy of the log")
    }
  }

  /// As README says under "A log without its database": the end of the program copies no log into a file that has another name
  /// now, and leaves the two together.
  @Test func aLogMovedTogetherWithItsFileStaysBesideItAtTheProgramsEndAndHasTheLastWrites()
    async throws
  {
    try await withScratch { folder in
      let (program, path) = try await programWithARowInTheLog(folder)
      let moved = folder.appending(path: "moved.db").path
      for end in ["", "-wal"] {
        try FileManager.default.moveItem(atPath: path + end, toPath: moved + end)
      }
      try Data().write(to: URL(filePath: path))
      #expect(throws: SQLiteError.emptyFile(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      await program.closeGivingUpLostFiles()

      let log = try Data(contentsOf: URL(filePath: moved + "-wal"))
      let file = try Data(contentsOf: URL(filePath: moved))
      try file.write(to: URL(filePath: path))
      #expect(try await rows(ofDatabaseAt: path) == [1], "without the log")
      try log.write(to: URL(filePath: path + "-wal"))
      try file.write(to: URL(filePath: path))
      #expect(try await rows(ofDatabaseAt: path) == [1, 2, 3], "with the log")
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
      await program.closeGivingUpLostFiles()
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
      try await making.closeWithEveryFileThere()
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
      await program.closeGivingUpLostFiles()
    }
  }

  /// The rows from 1501 to 1550 were copied into the file before it was emptied, and are in the program's memory alone. That
  /// holds about 500 pages, and a read of a page that is missing takes the place of another.
  @Test(arguments: [true, false])
  func aProgramWhoseFileWasEmptiedGivesTheRowsOfItsMemoryToReadsFromTheHighestKeyDown(
    _ fromTheHighest: Bool
  ) async throws {
    try await withScratch { folder in
      let path = try newPath(folder)
      func write(_ ids: ClosedRange<Int64>, to db: SQLiteDatabase) async throws {
        try await db.write { tx in
          for id in ids {
            try tx.execute("INSERT INTO \"n\" (\"id\", \"data\") VALUES (\(id), zeroblob(3000))")
          }
        }
      }
      let making = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await making.write { tx in
        try tx.execute(
          "CREATE TABLE \"n\" (\"id\" INTEGER PRIMARY KEY, \"data\" BLOB NOT NULL) STRICT")
      }
      try await write(1...1500, to: making)
      try await making.closeWithEveryFileThere()
      let program = try SQLiteDatabase(path: path, file: .mustExist)
      try await write(1501...1550, to: program)
      try await program.emptyWriteAheadLog()
      let emptied = unsafe truncate(path, 0)
      try #require(emptied == 0, "errno \(errno)")
      try await write(1551...1555, to: program)

      let keys = [Int64](1...1555)
      var read: [Int64] = []
      for key in fromTheHighest ? keys.reversed() : keys {
        // nil: refused, as its page is missing
        let row = try? await program.write { tx in
          try tx.row("SELECT \"id\", \"data\" FROM \"n\" WHERE \"id\" = \(key)")
        }
        if let row { read.append(try row["id"]) }
      }
      if fromTheHighest {
        #expect(read.sorted().suffix(55) == Array(1501...1555))
      } else {
        #expect(read == Array(1551...1555), "the rows that the log has")
      }
      // why each key has a write of its own
      let refused = await #expect(throws: SQLiteError.self) {
        try await program.write { tx in
          _ = try? tx.row("SELECT \"data\" FROM \"n\" WHERE \"id\" = 1")
        }
      }
      if case .failed(let failure) = refused {
        #expect(failure.isCorrupt)
        #expect(failure.step == .commit)
      } else {
        Issue.record(
          "a write whose body caught the error of a read threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
      }
      await program.closeGivingUpLostFiles()
    }
  }

  #if os(Linux)
    /// The bytes of the file that was deleted from `path` and that this process has open.
    private func openAndDeleted(_ path: String) throws -> Data {
      let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")
      let open = try #require(
        descriptors.first {
          // nil: a descriptor closed since the listing
          (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0))
            == path + " (deleted)"
        }, "no descriptor of this process is of \(path) (deleted)")
      return try Data(contentsOf: URL(filePath: "/proc/self/fd/" + open))
    }

    /// README says how, under "Take a deleted file out of a program on Linux": from another
    /// process, which stops the program first and kills it after. This one writes nothing in between.
    @Test func aDeletedFileTakenFromTheProgramThatHasItOpenIsTheVeryFile() async throws {
      try await withScratch { folder in
        _ = try await fileAndLog(folder)
        let path = try realPath(folder.appending(path: "test.db"))
        let program = try SQLiteDatabase(path: path, file: .mustExist)
        try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
        try FileManager.default.removeItem(atPath: path)
        let taken = try openAndDeleted(path)
        await program.closeGivingUpLostFiles()
        try taken.write(to: URL(filePath: path))
        #expect(try await rows(ofDatabaseAt: path) == [1, 2, 3])
      }
    }

    /// As README says under "A log without its database", from another process as above. The row 2 is in the log alone.
    @Test(arguments: ["deleted", "renamed"])
    func aDeletedLogTakenFromTheProgramThatHasItOpenHasTheRowsThatItsFileLacks(_ fileWas: String)
      async throws
    {
      try await withScratch { folder in
        let (program, path) = try await programWithARowInTheLog(folder)
        let kept = folder.appending(path: "kept.db")
        if fileWas == "renamed" {
          try FileManager.default.moveItem(atPath: path, toPath: kept.path)
        } else {
          try FileManager.default.removeItem(atPath: path)
        }
        try FileManager.default.removeItem(atPath: path + "-wal")
        try Data().write(to: URL(filePath: path))
        #expect(throws: SQLiteError.emptyFile(path: path, log: path + "-wal")) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        if fileWas == "deleted" { try openAndDeleted(path).write(to: kept) }
        let log = try openAndDeleted(path + "-wal")
        await program.closeGivingUpLostFiles()

        let file = try Data(contentsOf: kept)
        try file.write(to: URL(filePath: path))
        #expect(try await rows(ofDatabaseAt: path) == [1], "without the log")
        try file.write(to: URL(filePath: path))
        try log.write(to: URL(filePath: path + "-wal"))
        #expect(try await rows(ofDatabaseAt: path) == [1, 2], "with the log")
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

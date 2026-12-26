import Foundation
import OneSQLite
import Synchronization
import TestSupport
import Testing

/// README's "Watch the files of an open database": its program, and then its person's steps where the copy has everything.
@Suite struct WatchFilesTests {
  private actor Seen {
    private(set) var did: [String] = []
    func add(_ deed: String) { did.append(deed) }
  }

  private struct Program {
    let seen = Seen()
    /// Where given, each message is a line of this file too, for a test of a program that ends.
    var told: URL?

    func stopWork() async { await seen.add("stopped the work") }
    func tellAPerson(_ message: String) async {
      await seen.add("told: \(message)")
      guard let told else { return }
      let before = (try? Data(contentsOf: told)) ?? Data()
      do { try (before + Data("\(message)\n".utf8)).write(to: told) } catch {
        Issue.record(
          "the write of \(told.path) with the message \(message) added failed with \(error), want it in that file, which the test reads"
        )
      }
    }

    /// Called until it returns true, each time a second after the last call has returned, and never twice at once: a file is
    /// lost then, and a person was told.
    func saveIfAFileIsLost(from db: SQLiteDatabase, into folder: String) async throws -> Bool {
      let lost = try await db.lostFiles()
      if lost.isEmpty { return false }
      // the program's own: it takes no more work, and this returns when no write is under way
      await stopWork()
      let copy = "\(folder)/saved-\(UUID().uuidString).db"
      do {
        try await db.writeCopy(to: copy)
        await tellAPerson(
          "\(lost). A copy is at \(copy). It can lack rows, and another program can write after it, so do not end this one: "
            + "take the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"
        )
      } catch {
        await tellAPerson(
          "\(lost). The copy failed: \(error). Do not end this program: it alone may have the rows."
        )
      }
      return true
    }

    /// What the readers of `db` give for one statement, and a line that begins with `--` for each failure, and where a reader may
    /// not have been asked. A row that one of them alone has in its memory is among it where no line begins with `-- not all
    /// readers`. A reader that cannot begin a read, as one that lacks the first page of the file, has its `-- a reader failed`.
    func askEachReader(of db: SQLiteDatabase, _ statement: String) async -> Set<String> {
      struct Asked {
        var said: Set<String> = []
        /// The tasks whose read has begun. Each holds its reader until all are settled, so each has another one.
        var begun: Set<Int> = []
        var gaveUp = false
      }
      let asked = Mutex(Asked())
      let count = db.readerCount
      let unsettled = DispatchGroup()
      for _ in 0..<count { unsettled.enter() }
      let end = DispatchTime.now() + 10
      await withTaskGroup(of: Void.self) { group in
        for task in 0..<count {
          group.addTask {
            // a reader that cannot begin is free again at once, and can be given the next call too, so a task asks on
            for _ in 1...100 {
              let isLast = asked.withLock { $0.begun.count == count - 1 }
              do {
                let answer = try await db.read { tx in
                  asked.withLock { _ = $0.begun.insert(task) }
                  unsettled.leave()
                  // a second is for a task whose call still waits, as another read holds a reader
                  if unsettled.wait(timeout: .now() + 1) == .timedOut {
                    asked.withLock {
                      _ = $0.said.insert(
                        "-- not all readers were asked at once: end the other reads, and ask ten times in all, one call after the other"
                      )
                    }
                  }
                  return try tx.values(SQL(trusted: statement)) as [String]
                }
                return asked.withLock { $0.said.formUnion(answer) }
              } catch {
                // on one line, as the error can name a statement of several, of which `--` makes only the first a comment
                let words = "\(error)".split(whereSeparator: \.isNewline).joined(separator: " ")
                let hasBegun = asked.withLock {
                  $0.said.insert("-- a reader failed: \(words)")
                  return $0.begun.contains(task)
                }
                if hasBegun { return }
                // by the pages that a reader has it cannot begin, now and at each later call. All others were held by then, so it
                // was the one left. Any other error says nothing of that reader: a lock passes, and a call that is cancelled met none
                if isLast, case SQLiteError.failed(let failure) = error,
                  failure.isNotADatabase || failure.isCorrupt || failure.extendedCode == 522
                {
                  return unsettled.leave()
                }
                // asking on is of no use, or takes long, as where each call waits its whole time for a lock
                if case SQLiteError.closed = error { break }
                if error is CancellationError || .now() > end { break }
              }
            }
            asked.withLock { $0.gaveUp = true }
            unsettled.leave()
          }
        }
      }
      return asked.withLock {
        $0.gaveUp
          ? $0.said.union([
            "-- not all readers are known to be asked: \($0.begun.count) of \(count) began a read, and a call that fails before that does not say which reader it met: end the other reads, and ask ten times in all, as another call can meet another reader"
          ])
          : $0.said
      }
    }

    /// Asked before each open of the database, with the folders that `end` is given: whether the program may open it. Where it may
    /// not, a person was told why, and the program ends with the status 75.
    func mayOpenTheDatabase(whoseEndWritesInto folders: [String]) async -> Bool {
      for folder in folders {
        do {
          let names = try FileManager.default.contentsOfDirectory(atPath: folder)
          if let mark = names.first(where: { $0.hasPrefix("do-not-open") }) {
            await tellAPerson(
              "\(folder)/\(mark) is there: a program was told to end after its database's files were lost or damaged. Nothing is opened: take the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"
            )
            return false
          }
        } catch {
          await tellAPerson(
            "\(folder) cannot be looked at, and a file do-not-open can be in it. Nothing is opened. See that its disk is there: \(error)"
          )
          return false
        }
      }
      var canOneBeWritten = false
      for folder in folders {
        let trial = URL(filePath: "\(folder)/written-at-a-start-\(UUID().uuidString)")
        do {
          try Data("written".utf8).write(to: trial, options: .withoutOverwriting)
          try FileManager.default.removeItem(at: trial)
          canOneBeWritten = true
        } catch {
          await tellAPerson("\(folder) cannot be written, and could save nothing: \(error)")
        }
      }
      // an end before can have been unable to leave its mark
      if !canOneBeWritten { await tellAPerson("Nothing is opened, as no folder can be written.") }
      return canOneBeWritten
    }

    /// Whether a copy can lack rows for good, with no error, once `db.lostFiles()` or `tx.lostFiles()` gave this answer: the program
    /// remembers that one did, as a later answer may not show it any more.
    func aCopyCanLackRows(after lost: [SQLiteLostFile]) -> Bool {
      if lost.isEmpty { return false }
      let log = lost.first { $0.path.hasSuffix("-wal") }
      let index = lost.first { $0.path.hasSuffix("-shm") }
      let file = lost.first { !$0.path.hasSuffix("-wal") && !$0.path.hasSuffix("-shm") }
      // not named: it is at its path, where a program that opens it without its log or by another -shm file can write over its rows.
      // Replaced: a program that looked at the other one can have marked the log as written into the file, which was that one
      if file?.loss != .missing { return true }
      // a program made these as it opened the path, and there was a file then
      if log?.loss == .replaced || index?.loss == .replaced { return true }
      // by another -shm file a program can have written over rows in the log, while there was a file
      return index != nil && log == nil
    }

    /// The one way out of a program that lost a file, or met a damaged one, and that has to end all the same: in place of
    /// `db.close()`, and of letting go of `db`, which closes it too. `rows`: statements that give one row each as a statement that
    /// writes it again, the keys that no backup has first. `time`: what the reads may take before the copy has its turn, but for one
    /// call that waits for a lock of another program. `folders`: of this database alone, on other disks than the database's, the next
    /// for where one cannot be written.
    func end(
      _ db: SQLiteDatabase, whoseCopyCanLackRows canLackRows: Bool, rows: [String],
      within time: Duration, into folders: [String]
    ) async -> Never {
      let name = "ended-\(UUID().uuidString)"
      let left = Mutex(folders)
      struct NoFolderIsLeft: Error {}
      @Sendable func inOneLine(_ words: String) -> String {
        words.split(whereSeparator: \.isNewline).joined(separator: " ")
      }
      @Sendable func add(_ lines: [String], of statement: String, to end: String) throws {
        let text = (["-- \(inOneLine(statement))"] + lines).joined(separator: "\n") + "\n"
        while let folder = left.withLock({ $0.first }) {
          do {
            let path = "\(folder)/\(name)\(end)"
            if !FileManager.default.fileExists(atPath: path) {
              try Data().write(to: URL(filePath: path), options: .withoutOverwriting)
            }
            let file = try FileHandle(forWritingTo: URL(filePath: path))
            defer { try? file.close() }
            try file.seekToEnd()
            return try file.write(contentsOf: Data(text.utf8))
          } catch {
            // a folder that is gone or a disk that is full: this answer and all after it go into the next
            let isLast = left.withLock {
              $0.removeFirst()
              return $0.isEmpty
            }
            if isLast { throw error }
          }
        }
        throw NoFolderIsLeft()
      }
      /// By the connection that writes. A read that failed is a line that begins with `--`.
      @Sendable func givenByTheWriter(_ statement: String) async -> [String] {
        do {
          return try await db.write { tx in try tx.values(SQL(trusted: statement)) as [String] }
        } catch { return ["-- the writer failed: \(inOneLine("\(error)"))"] }
      }
      /// Whether a row of the answer stood in one page, whatever its table. Of a longer one a part stands in pages of its own, which
      /// SQLite can have read in the file, where they are gone or another's.
      @Sendable func isSurelyWhole(_ answer: [String], inPagesOf pageSize: Int) -> Bool {
        // the bytes that a row has in one page at the most, by SQLite's file format, where its table is WITHOUT ROWID; and half of
        // that, as a number can take more bytes than its digits
        let most = ((pageSize - 12) * 64 / 255 - 23) / 2
        return answer.contains { $0.hasPrefix("INSERT") && $0.utf8.count <= most }
      }
      @Sendable func notAsked(_ count: Int) -> [String] {
        ["-- the time was over: the last \(count) statements were not asked here"]
      }
      @Sendable func giveRows() async throws {
        let start = ContinuousClock.now
        // the smallest that there is, for where the writer does not say it
        var pageSize = 512
        for statement in [
          "SELECT 'PRAGMA page_size = ' || \"page_size\" || ';' FROM pragma_page_size",
          "SELECT 'PRAGMA encoding = ''' || \"encoding\" || ''';' FROM pragma_encoding",
          "SELECT \"sql\" || ';' FROM sqlite_schema WHERE \"sql\" IS NOT NULL",
          "SELECT 'PRAGMA user_version = ' || \"user_version\" || ';' FROM pragma_user_version",
        ] {
          if .now >= start + time / 2 {
            try add(notAsked(1), of: statement, to: "-definitions.sql")
            continue
          }
          let answer = await givenByTheWriter(statement)
          try add(answer, of: statement, to: "-definitions.sql")
          if let words = answer.first, words.hasPrefix("PRAGMA page_size = ") {
            pageSize = Int(words.dropFirst("PRAGMA page_size = ".count).dropLast()) ?? pageSize
          }
        }
        var (missing, given): ([String], [String]) = ([], [])
        var isNoRowToTheWriter: Set<String> = []
        for (asked, row) in rows.enumerated() {
          // a quarter is then left for the readers, and one for the last reads
          if .now >= start + time / 2 {
            try add(notAsked(rows.count - asked), of: row, to: "-writer.sql")
            missing += rows[asked...]
            break
          }
          let answer = await givenByTheWriter(row)
          try add(answer, of: row, to: "-writer.sql")
          if isSurelyWhole(answer, inPagesOf: pageSize) {
            given.append(row)
          } else {
            missing.append(row)
            if answer.isEmpty { isNoRowToTheWriter.insert(row) }
          }
        }
        // those that the writer lacks first: what a reader reads takes the place of other rows in its memory
        var (toAsk, isGivenByAReader) = (missing + given, Set<String>())
        rounds: for _ in 1...10 where !toAsk.isEmpty {
          var again: [String] = []
          for (asked, row) in toAsk.enumerated() {
            if .now >= start + time * 3 / 4 {
              try add(notAsked(toAsk.count - asked), of: row, to: "-readers.sql")
              break rounds
            }
            let answer = await askEachReader(of: db, row).sorted()
            try add(answer, of: row, to: "-readers.sql")
            if isSurelyWhole(answer, inPagesOf: pageSize) { isGivenByAReader.insert(row) }
            if answer.contains(where: { $0.hasPrefix("-- not all readers") }) { again.append(row) }
          }
          toAsk = again
        }
        // step 7 of "Have a running program give its rows": no read of the writer may come after it. What a reader gave takes no row
        // off, as it can be the older one of a file that was copied over this one, while the writer has the newer one in its memory
        struct NothingIsCommitted: Error {}
        // first those that no reader gave whole, and at the end those that are no row to the writer, as it says so again
        let last = (0...2).flatMap { turn in
          missing.filter {
            turn == (isNoRowToTheWriter.contains($0) ? 2 : isGivenByAReader.contains($0) ? 1 : 0)
          }
        }
        if last.isEmpty { return }
        // not begun then, as its begin can wait for a lock
        if .now >= start + time {
          return try add(notAsked(last.count), of: last[0], to: "-last.sql")
        }
        do {
          try await db.write { tx in
            try tx.execute("PRAGMA user_version = 0")
            for (asked, row) in last.enumerated() {
              if .now >= start + time {
                try add(notAsked(last.count - asked), of: row, to: "-last.sql")
                break
              }
              let answer: [String]
              do { answer = try tx.values(SQL(trusted: row)) } catch {
                answer = ["-- the writer failed: \(inOneLine("\(error)"))"]
              }
              try add(answer, of: row, to: "-last.sql")
            }
            throw NothingIsCommitted()
          }
        } catch is NothingIsCommitted {}
      }
      @Sendable func writeACopy() async -> Bool {
        for folder in folders {
          let copy = "\(folder)/\(name).db"
          do {
            try await db.writeCopy(to: copy)
            await tellAPerson("A copy is at \(copy).")
            return true
          } catch { await tellAPerson("No copy was written: \(error)") }
        }
        return false
      }

      // before all else, as the end can come at any moment: the program looks for it before each open
      let unmarked = folders.filter {
        !FileManager.default.createFile(
          atPath: "\($0)/do-not-open-\(name)", contents: Data("\(name)\n".utf8))
      }
      await tellAPerson(
        "This program was told to end after its database's files were lost or damaged. What it still has goes to files that begin with \(name) in \(folders). Let nothing open the database: take the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"
          + (unmarked.isEmpty
            ? ""
            : ". The file do-not-open-\(name) could not be written into \(unmarked): see that nothing starts this program")
      )
      var hasTheCopyAll = false
      do {
        let lost = try await db.lostFiles()
        // with none lost it was a read, a write or a copy that failed
        hasTheCopyAll = !canLackRows && !lost.isEmpty && !aCopyCanLackRows(after: lost)
      } catch {
        await tellAPerson(
          "Which files are lost could not be asked, so the rows are read before a copy is written: \(error)"
        )
      }
      if hasTheCopyAll, await writeACopy() { exit(75) }
      do {
        try await giveRows()
        await tellAPerson(
          "The rows that it still gave, if any, are in the files that begin with \(name).")
      } catch { await tellAPerson("Not all rows were given: \(error)") }
      if !hasTheCopyAll { _ = await writeACopy() }
      exit(75)
    }
  }

  private static let notAll =
    "-- not all readers were asked at once: end the other reads, and ask ten times in all, one call after the other"

  /// As README has the person do it: the program is asked again for as long as its answer has the line that not all readers were
  /// asked. It has that line too where one of the four reads got no turn within the program's second, or had failed a hundred times
  /// before the others began.
  private func answerOfAllReaders(
    of db: SQLiteDatabase, to statement: String, file: String = #fileID, line: Int = #line
  ) async throws -> Set<String> {
    var answer: Set<String> = []
    try await until(
      { !answer.contains { $0.hasPrefix("-- not all readers ") } },
      after: { answer = await Program().askEachReader(of: db, statement) },
      awaiting:
        "an answer of askEachReader without a line \"-- not all readers\", where no other read is under way and one reader at most cannot begin",
      file: file, line: line)
    return answer
  }

  private enum Fate: String, CaseIterable, CustomTestStringConvertible {
    case fileDeleted = "the file was deleted"
    case allDeleted = "the file, the log and the -shm file were deleted"
    case renamed = "the file was renamed"
    case emptied = "the file was emptied"
    var testDescription: String { rawValue }

    func befall(_ path: String) throws {
      let files = FileManager.default
      switch self {
      case .fileDeleted: try files.removeItem(atPath: path)
      case .allDeleted:
        for end in ["", "-wal", "-shm"] { try files.removeItem(atPath: path + end) }
      case .renamed: try files.moveItem(atPath: path, toPath: path + ".renamed")
      case .emptied: try #require(unsafe truncate(path, 0) == 0)
      }
    }
  }

  @Test(arguments: Fate.allCases)
  private func theCopyThatTheWatchingProgramWritesTakesThePlaceOfTheLostFiles(_ fate: Fate)
    async throws
  {
    try await withScratch { folder in
      let (path, saved) = (folder.appending(path: "test.db").path, folder.appending(path: "saved"))
      let moved = folder.appending(path: "moved")
      for new in [saved, moved] {
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false)
      }
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let program = Program()
      #expect(try await !program.saveIfAFileIsLost(from: db, into: saved.path))
      #expect(await program.seen.did == [])
      try fate.befall(path)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }

      #expect(try await program.saveIfAFileIsLost(from: db, into: saved.path))
      let copies = try FileManager.default.contentsOfDirectory(atPath: saved.path)
      let copy = saved.appending(path: try #require(copies.first)).path
      #expect(copies.count == 1)
      let did = await program.seen.did
      try #require(did.count == 2)
      #expect(did[0] == "stopped the work")
      #expect(did[1].contains("A copy is at \(copy)."))

      await db.closeGivingUpLostFiles()
      for end in ["", "-wal", "-journal"] where FileManager.default.fileExists(atPath: path + end) {
        try FileManager.default.moveItem(
          atPath: path + end, toPath: moved.appending(path: "test.db" + end).path)
      }
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      let again = try SQLiteDatabase(path: path, file: .mustExist)
      #expect(try await again.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") } == [1, 2])
      try await again.closeWithEveryFileThere()
    }
  }

  /// Each reader is given a quarter of the rows by a read that ends only once all four have begun, and then an older copy is
  /// written over the file, as by `cp`.
  @Test func aRowThatOneReaderAloneHasInItsMemoryIsGivenWhereEachReaderIsAsked() async throws {
    try await withScratch { folder in
      let (path, backup) = (folder.appending(path: "test.db").path, folder.appending(path: "old"))
      let db = try await freshDatabase(folder)
      try await db.writeCopy(to: backup.path)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"long\" (\"id\" INTEGER PRIMARY KEY, \"note\" TEXT NOT NULL)")
        for _ in 1...1000 {
          try tx.execute(
            "INSERT INTO \"long\" (\"note\") VALUES (\(String(repeating: "n", count: 400)))")
        }
      }
      try await db.emptyWriteAheadLog()
      let begun = DispatchGroup()
      for _ in 0..<db.readerCount { begun.enter() }
      try await withThrowingTaskGroup(of: Void.self) { group in
        for quarter in 0..<4 {
          group.addTask {
            let count = try await db.read { tx in
              begun.leave()
              try #require(begun.wait(timeout: .now() + patience) == .success)
              return try tx.rows(
                "SELECT \"note\" FROM \"long\" WHERE \"id\" > \(quarter * 250) AND \"id\" <= \(quarter * 250 + 250)"
              ).count
            }
            #expect(count == 250)
          }
        }
        try await group.waitForAll()
      }
      let file = try FileHandle(forWritingTo: URL(filePath: path))
      try file.truncate(atOffset: 0)
      try file.write(contentsOf: Data(contentsOf: backup))
      try file.close()

      for id in [125, 375, 625, 875] {
        let given = try await answerOfAllReaders(
          of: db,
          to: "SELECT \"id\" || ' ' || length(\"note\")\nFROM \"long\" WHERE \"id\" = \(id)")
        #expect(given.contains("\(id) 400"))
        let failed = given.filter { $0 != "\(id) 400" }
        #expect(
          !failed.isEmpty, "the readers without the row read a file that lacks it, and say so")
        #expect(
          failed.allSatisfy { $0.hasPrefix("-- a reader failed: ") && !$0.contains("\n") },
          "sqlite3 takes one line for a comment, and the rest of a longer answer for a statement that the next rows are part of"
        )
      }
    }
  }

  /// What a person can have the program do before the readers are asked for a row that no other place has.
  enum AskedBefore: CaseIterable { case nothing, aCopy, manyOtherRows }

  /// So README has the keys that gave no row asked for before all others, and a copy after them. Three readers are held, so that
  /// the fourth has the row in its memory, and is the one that does what is asked for.
  @Test(arguments: AskedBefore.allCases)
  func aCopyOrManyOtherRowsAskedForFirstTakeTheRowThatOneReaderAloneHas(_ before: AskedBefore)
    async throws
  {
    try await withScratch { folder in
      let (path, backup) = (folder.appending(path: "test.db").path, folder.appending(path: "old"))
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"long\" (\"id\" INTEGER PRIMARY KEY, \"note\" TEXT NOT NULL)")
        for _ in 1...1000 {
          try tx.execute(
            "INSERT INTO \"long\" (\"note\") VALUES (\(String(repeating: "n", count: 3500)))")
        }
      }
      try await db.writeCopy(to: backup.path)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      try await db.emptyWriteAheadLog()

      try await withReadersHeld(db.readerCount - 1, of: db) {
        let row: SQL = "SELECT CAST(\"x\" AS TEXT) FROM \"t\""
        #expect(try await db.read { tx in try tx.values(row) as [String] } == ["7"])
        let file = try FileHandle(forWritingTo: URL(filePath: path))
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data(contentsOf: backup))
        try file.close()
        switch before {
        case .nothing: break
        case .aCopy: try await db.writeCopy(to: folder.appending(path: "copy").path)
        case .manyOtherRows:
          let count = try await db.read { tx in try tx.rows("SELECT \"note\" FROM \"long\"").count }
          #expect(count == 1000)
        }
        let given = try await db.read { tx in try tx.values(row) as [String] }
        #expect(given == (before == .nothing ? ["7"] : []))
      }
    }
  }

  @Test func anAnswerSaysThatNotAllReadersWereAskedWhereAnotherReadHoldsOne() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let statement = "SELECT CAST(\"x\" AS TEXT) FROM \"t\""
      try await withReadersHeld(1, of: db) {
        #expect(await Program().askEachReader(of: db, statement) == ["1", Self.notAll])
      }
      #expect(try await answerOfAllReaders(of: db, to: statement) == ["1"])
    }
  }

  private static let row = "SELECT CAST(\"x\" AS TEXT) FROM \"t\""

  /// A database with the row 7 in its log alone, of whose readers `having` have it in their memory. The others read last before it
  /// was written, and lack the page that a read begins with too: the log is cut to no bytes.
  private func databaseWithItsLogCut(_ folder: URL, readersHavingTheRow having: Int) async throws
    -> SQLiteDatabase
  {
    let db = try await freshDatabase(folder)
    try await withReadersHeld(db.readerCount - having, of: db) {
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      // at once, so that each is another reader's
      try await withReadersHeld(
        having, of: db,
        eachAfter: { tx in
          let read = try tx.values(SQL(trusted: Self.row)) as [String]
          try #require(read == ["7"])
        }
      ) {}
      let log = folder.appending(path: "test.db-wal").path
      try #require(unsafe truncate(log, 0) == 0)
    }
    return db
  }

  /// The reader with the row is held first, so that all calls meet the other three, each of which is free again at once.
  @Test func anAnswerWithoutTheRowOfOneReaderSaysSoWhereTheOtherThreeCannotBegin() async throws {
    try await withScratch { folder in
      let db = try await databaseWithItsLogCut(folder, readersHavingTheRow: 1)
      let latch = Latch()
      let holding = Task {
        // each other reader throws before it holds anything
        while true {
          do {
            return try await db.read { _ in try latch.hold() }
          } catch let error as SQLiteError {
            guard case .failed = error else { throw error }
          }
        }
      }
      try await latch.waitEntered()
      let without = await Program().askEachReader(of: db, Self.row)
      #expect(!without.contains("7"))
      #expect(without.contains { $0.hasPrefix("-- a reader failed: SQLite failed (522): ") })
      #expect(
        without.contains { $0.hasPrefix(Self.notKnown(0)) },
        "the answer that lacks the row: \(without)")
      latch.release()
      try await holding.value

      var answer: Set<String> = []
      try await until(
        { answer.contains("7") },
        after: { answer = await Program().askEachReader(of: db, Self.row) },
        awaiting: "an answer of askEachReader with the row that one reader has")
      #expect(answer.contains { $0.hasPrefix(Self.notKnown(1)) }, "\(answer)")
      #expect(!answer.contains(Self.notAll), "no other read is under way: \(answer)")
    }
  }

  /// Its call fails before its read began, as that of a reader that cannot begin does, and says nothing of the reader, which has the
  /// row. The three others wait a second for it: where that is over before the cancellation comes, the answer has its line by that.
  @Test func anAnswerSaysThatAReaderMayNotHaveBeenAskedWhereTheCallThatWaitedForItWasCancelled()
    async throws
  {
    try await withScratch { folder in
      let (path, backup) = (folder.appending(path: "test.db").path, folder.appending(path: "old"))
      let db = try await freshDatabase(folder)
      try await db.writeCopy(to: backup.path)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      try await db.emptyWriteAheadLog()
      let answer = try await withReadersHeld(
        1, of: db,
        eachAfter: { tx in
          let read = try tx.values(SQL(trusted: Self.row)) as [String]
          try #require(read == ["7"])
        }
      ) {
        let file = try FileHandle(forWritingTo: URL(filePath: path))
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data(contentsOf: backup))
        try file.close()
        let asking = Task { await Program().askEachReader(of: db, Self.row) }
        // a read finds no reader free once the other three have begun theirs
        var isNoneFree = false
        try await until(
          { isNoneFree },
          after: {
            do { try await db.read(within: .milliseconds(20)) { _ in } } catch SQLiteError.timedOut
            {
              isNoneFree = true
            }
          }, awaiting: "the three readers that are not held to have a read of askEachReader each")
        asking.cancel()
        return await asking.value
      }
      #expect(!answer.contains("7"))
      #expect(
        answer.contains { $0.hasPrefix("-- not all readers") },
        "the answer that lacks the row: \(answer)")
      try await db.closeWithEveryFileThere()
      #expect(
        await Program().askEachReader(of: db, Self.row).contains { $0.hasPrefix(Self.notKnown(0)) })
    }
  }

  @Test func anAnswerIsWholeWhereOneReaderAloneCannotBegin() async throws {
    try await withScratch { folder in
      let db = try await databaseWithItsLogCut(folder, readersHavingTheRow: 3)
      let answer = try await answerOfAllReaders(of: db, to: Self.row)
      #expect(answer.contains("7"))
      let failed = answer.filter { $0 != "7" }
      #expect(failed.count == 1, "\(answer)")
      #expect(failed.allSatisfy { $0.hasPrefix("-- a reader failed: SQLite failed (522): ") })
    }
  }

  /// README's steps for a person read a program's messages by the same table, under "One copy has everything".
  @Test func aCopyIsWholeOnlyWhereTheFileAloneTheFileAndItsLogOrAllThreeAreMissing() {
    let wholeAfter: Set<[SQLiteLostFile.Loss?]> = [
      [nil, nil, nil], [.missing, nil, nil], [.missing, .missing, nil],
      [.missing, .missing, .missing],
    ]
    for file in [nil, .missing, .replaced, .emptied] as [SQLiteLostFile.Loss?] {
      for log in [nil, .missing, .replaced] as [SQLiteLostFile.Loss?] {
        for index in [nil, .missing, .replaced] as [SQLiteLostFile.Loss?] {
          let losses = [file, log, index]
          let lost = zip(["", "-wal", "-shm"], losses).compactMap { end, loss in
            loss.map { SQLiteLostFile(path: "/data/test.db" + end, loss: $0) }
          }
          #expect(
            Program().aCopyCanLackRows(after: lost) == !wholeAfter.contains(losses), "\(lost)")
        }
      }
    }
  }

  // iOS starts no other program, and so has no exit test.
  #if !os(iOS)
    /// So README has the old log moved away before the file with the added rows is put at the path, also where the person had laid
    /// that log there beside the very file. The log was moved away first, another program deleted the row 7 in the file, and the
    /// program then wrote the row 8 into its log, on the page of the file that lacked the row 7 by then.
    @Test func aFileToWhichRowsWereAddedLosesThemBesideItsOldLogAndKeepsThemAlone() async throws {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db").path
        let first = try await freshDatabase(folder)
        try await first.write { tx in
          for x in [1, 2, 3, 7] { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
        }
        try await first.closeWithEveryFileThere()
        let db = try SQLiteDatabase(path: path, file: .mustExist)
        for end in ["-wal", "-shm"] {
          try FileManager.default.moveItem(atPath: path + end, toPath: path + ".lost" + end)
        }
        let deleted = try await shell(
          "sqlite3 test.db 'DELETE FROM \"t\" WHERE \"x\" = 7' 'PRAGMA wal_checkpoint(TRUNCATE)' && mkdir last && cp test.db last",
          in: folder)
        #expect(deleted == "0|0|0\n")
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (8)") }
        let rows = "'SELECT group_concat(\"x\" ORDER BY \"x\") FROM \"t\"'"
        let added = try await shell(
          "cp test.db.lost-wal log && cp log last/test.db-wal && sqlite3 last/test.db \(rows) 'PRAGMA journal_mode = DELETE' 'INSERT INTO \"t\" (\"x\") VALUES (7)' \(rows)",
          in: folder)
        #expect(
          added == "1,2,3,8\ndelete\n1,2,3,7,8\n",
          "the very file with its log, and then with the row 7 added")
        for (new, log, wanted) in [
          ("beside", "cp log beside/test.db-wal &&", "1,2,3,8"), ("alone", "", "1,2,3,7,8"),
        ] {
          let read = try await shell(
            "mkdir \(new) && cp last/test.db \(new) && \(log) sqlite3 \(new)/test.db \(rows) 'PRAGMA integrity_check'",
            in: folder)
          #expect(read == "\(wanted)\nok\n", "the file with the row 7 added, \(new)")
        }
        await db.closeGivingUpLostFiles()
      }
    }

    /// What befell the files of a program that is then told to end.
    enum BeforeTheEnd: String, CaseIterable, Codable, CustomTestStringConvertible {
      case emptied = "the file was emptied"
      case writtenOver = "an older copy was written over the file"
      case writtenOverWithNoTime =
        "an older copy was written over the file, and no time is left for the reads"
      case writtenOverWithSmallPages =
        "an older copy was written over the file, whose pages have 512 bytes"
      case writtenOverByAShorterText =
        "an older copy, in which the long text is a short one, was written over the file"
      case replaced = "another file was moved to the path, and another program looked at it"
      case indexLost =
        "the -shm file was deleted, and another program opened the path and wrote into the log"
      case indexThenFileLost =
        "the -shm file was deleted, another program wrote into the log, and the file was moved away"
      case logLostThenFileMoved =
        "the log and the -shm file were deleted, another program deleted a row in the file, and all was moved away"
      case logReplacedThenFileMoved =
        "between two looks the log and the -shm file were deleted, another program deleted a row in the file, and the file was moved away"
      case deleted = "the file, the log and the -shm file were deleted"
      case closed = "the program's database was closed, and no more can be asked"
      var testDescription: String { rawValue }

      /// Which a program knows by a call that failed.
      var isKnownToCostRows: Bool {
        switch self {
        case .emptied, .writtenOver, .writtenOverWithNoTime, .writtenOverWithSmallPages,
          .writtenOverByAShorterText:
          true
        case .replaced, .indexLost, .indexThenFileLost, .logLostThenFileMoved,
          .logReplacedThenFileMoved, .deleted, .closed:
          false
        }
      }
      var isACopyWritten: Bool {
        ![.emptied, .writtenOverByAShorterText, .indexLost, .indexThenFileLost, .closed]
          .contains(self)
      }
      /// Of a text in the table `long`: past the bytes that a row has in one page.
      var lengthOfTheLongText: Int { self == .writtenOverWithSmallPages ? 700 : 20000 }
      /// The text in the place of the long one in the backup.
      var textInTheBackup: String {
        self == .writtenOverByAShorterText
          ? "draft" : String(repeating: "a", count: lengthOfTheLongText)
      }
    }

    private static func rowOfT(_ x: Int) -> String {
      "SELECT 'INSERT INTO \"t\" (\"x\") VALUES (' || \"x\" || ');' FROM \"t\" WHERE \"x\" = \(x)"
    }
    private static func longRow(_ id: Int) -> String {
      "SELECT 'INSERT INTO \"long\" VALUES (\(id), CAST(X''' || hex(\"note\") || ''' AS TEXT));' FROM \"long\" WHERE \"id\" = \(id)"
    }

    private static func contents(at path: String) -> [Data?] {
      ["", "-wal"].map { FileManager.default.contents(atPath: path + $0) }
    }

    /// By README's `end(_:whoseCopyCanLackRows:rows:within:into:)`, in a process of its own. The rows 1 to 3 are in a backup, the row
    /// 7 in the memory of the program alone where the file was emptied or written over, and the row 8 in the log. No close comes: the
    /// file and the log at the path are byte for byte what they were as the program was told to end.
    @Test(arguments: BeforeTheEnd.allCases)
    func aProgramThatIsToldToEndGivesItsRowsAndLeavesTheFilesAtThePathAsTheyWere(
      _ befell: BeforeTheEnd
    ) async throws {
      try await withScratch { folder in
        let (path, saved) = (
          folder.appending(path: "test.db").path, folder.appending(path: "saved")
        )
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: false)
        await #expect(processExitsWith: .exitCode(75)) {
          [folder = folder as URL, befell = befell as BeforeTheEnd] in
          let path = folder.appending(path: "test.db").path
          if befell == .writtenOverWithSmallPages {
            let made = try await shell(
              "sqlite3 test.db 'PRAGMA page_size = 512; PRAGMA journal_mode = WAL; CREATE TABLE \"made\" (\"x\")'",
              in: folder)
            try #require(made == "wal\n", "sqlite3 printed \(made)")
          }
          let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
          try await db.write { tx in
            try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER PRIMARY KEY) STRICT")
          }
          try await db.write { tx in
            for x in 1...3 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
          }
          try await db.write { tx in
            try tx.execute(
              "CREATE TABLE \"long\" (\"id\" INTEGER PRIMARY KEY, \"note\" TEXT NOT NULL) STRICT")
            try tx.execute("INSERT INTO \"long\" VALUES (1, \(befell.textInTheBackup))")
          }
          let backup = folder.appending(path: "backup.db").path
          try await db.writeCopy(to: backup)
          try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
          try await db.write { tx in
            try tx.execute(
              "UPDATE \"long\" SET \"note\" = \(String(repeating: "b", count: befell.lengthOfTheLongText))"
            )
            if befell == .writtenOverByAShorterText {
              try tx.execute(
                "INSERT INTO \"long\" VALUES (2, \(String(repeating: "c", count: befell.lengthOfTheLongText)))"
              )
            }
          }
          try await db.emptyWriteAheadLog()
          try await db.write { tx in
            _ = try tx.rows("SELECT \"x\" FROM \"t\"")
            _ = try tx.rows("SELECT \"note\" FROM \"long\"")
            try tx.execute("CREATE TABLE \"later\" (\"y\" INTEGER PRIMARY KEY) STRICT")
            try tx.execute("INSERT INTO \"later\" (\"y\") VALUES (8)")
          }
          let program = Program(told: folder.appending(path: "told"))
          var canTheCopyLackRows = befell.isKnownToCostRows
          switch befell {
          case .emptied: try #require(unsafe truncate(path, 0) == 0)
          case .writtenOver, .writtenOverWithNoTime, .writtenOverWithSmallPages,
            .writtenOverByAShorterText:
            let file = try FileHandle(forWritingTo: URL(filePath: path))
            // as `cp` does: what is past the end of the shorter copy is gone too
            if befell == .writtenOverByAShorterText { try file.truncate(atOffset: 0) }
            try file.write(contentsOf: Data(contentsOf: URL(filePath: backup)))
            try file.close()
          case .replaced:
            try #require(unsafe rename(backup, path) == 0)
            // the checkpoint and the deletion are what an sqlite3 up to 3.46 at the least does by itself at its end
            let seen = try await shell(
              "sqlite3 test.db .tables 'PRAGMA wal_checkpoint' && rm test.db-wal test.db-shm",
              in: folder)
            #expect(seen.contains("later"), "sqlite3 printed \(seen)")
          case .indexLost, .indexThenFileLost:
            try FileManager.default.removeItem(atPath: path + "-shm")
            let wrote = try await shell(
              "sqlite3 test.db 'PRAGMA wal_checkpoint(RESTART); CREATE TABLE \"others\" (\"y\"); INSERT INTO \"others\" VALUES (randomblob(200000))'",
              in: folder)
            #expect(!wrote.contains("rror"), "sqlite3 printed \(wrote)")
            if befell == .indexThenFileLost {
              try FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
            }
          case .logLostThenFileMoved, .logReplacedThenFileMoved:
            for end in ["-wal", "-shm"] {
              try FileManager.default.removeItem(atPath: path + end)
            }
            if befell == .logLostThenFileMoved {
              // the look of each second
              canTheCopyLackRows = program.aCopyCanLackRows(after: try await db.lostFiles())
            }
            let wrote = try await shell(
              "sqlite3 test.db 'DELETE FROM \"t\" WHERE \"x\" = 7; PRAGMA wal_checkpoint(TRUNCATE)'",
              in: folder)
            #expect(!wrote.contains("rror"), "sqlite3 printed \(wrote)")
            // where all three are away no later look shows that another program made two of them
            for end in befell == .logLostThenFileMoved ? ["", "-wal", "-shm"] : [""] {
              let file = path + end
              if FileManager.default.fileExists(atPath: file) {
                try FileManager.default.moveItem(atPath: file, toPath: file + ".moved")
              }
            }
          case .deleted:
            for end in ["", "-wal", "-shm"] {
              try FileManager.default.removeItem(atPath: path + end)
            }
          case .closed: try await db.closeWithEveryFileThere()
          }
          for end in ["", "-wal"]
          where FileManager.default.fileExists(atPath: path + end) {
            try FileManager.default.copyItem(
              atPath: path + end, toPath: folder.appending(path: "then" + end).path)
          }
          let rows =
            [
              "SELECT 'INSERT INTO \"later\" (\"y\") VALUES (' || \"y\" || ');' FROM \"later\" WHERE \"y\" = 8"
            ]
            + [7, 6, 5, 4, 3, 2, 1].map(Self.rowOfT)
            + (befell == .writtenOverByAShorterText ? [1, 2] : [1]).map(Self.longRow)
          await program.end(
            db, whoseCopyCanLackRows: canTheCopyLackRows, rows: rows,
            within: befell == .writtenOverWithNoTime ? .zero : .seconds(patienceInSeconds),
            into: ["missing", "saved"].map { folder.appending(path: $0).path })
        }
        #expect(Self.contents(at: path) == Self.contents(at: folder.appending(path: "then").path))
        let files = FileManager.default
        let names = try files.contentsOfDirectory(atPath: saved.path).sorted()
        let mark = try #require(names.first { $0.hasPrefix("do-not-open-") })
        let begin = String(mark.dropFirst("do-not-open-".count))
        #expect(
          try String(contentsOf: saved.appending(path: mark), encoding: .utf8) == begin + "\n")
        // a file that was deleted is whole here, and so is its copy, so no row is read beside that
        let ofTheRows =
          befell == .deleted
          ? []
          : ["definitions", "last", "readers", "writer"]
            // its write cannot begin, and says so in a message
            .filter { befell != .closed || $0 != "last" }.map { "\(begin)-\($0).sql" }
        let copy = "\(begin).db"
        try #require(
          names == [mark] + ofTheRows + (befell.isACopyWritten ? [copy] : []))
        if befell != .deleted {
          let given = try String(
            contentsOf: saved.appending(path: "\(begin)-writer.sql"), encoding: .utf8)
          let inserts = given.split(separator: "\n").filter {
            $0.hasPrefix("INSERT") && !$0.hasPrefix("INSERT INTO \"long\"")
          }
          if befell == .closed {
            #expect(inserts == [])
          } else if befell == .writtenOverWithNoTime {
            #expect(inserts == [])
            #expect(
              given.contains("-- the time was over: the last 9 statements were not asked here"))
          } else {
            #expect(
              // the row 7 is in the program's own file still where another took its place
              inserts
                == ["INSERT INTO \"later\" (\"y\") VALUES (8);"]
                + [7, 3, 2, 1].map { "INSERT INTO \"t\" (\"x\") VALUES (\($0));" })
            let last = try String(
              contentsOf: saved.appending(path: "\(begin)-last.sql"), encoding: .utf8)
            #expect(
              last.contains("X'\(String(repeating: "62", count: befell.lengthOfTheLongText))'"),
              "the long text as the program wrote it last, of which other reads give what was written over it"
            )
            if befell == .writtenOverByAShorterText {
              #expect(
                try String(
                  contentsOf: saved.appending(path: "\(begin)-readers.sql"), encoding: .utf8
                ).contains("X'6472616674'"), "the older text, which is short, as a reader gives it")
              #expect(
                last.split(separator: "\n").filter { $0.hasPrefix("-- SELECT") }
                  == [Self.longRow(2), Self.longRow(1)].map { "-- \($0)" }
                  + [6, 5, 4].map { "-- \(Self.rowOfT($0))" },
                "first what no reader gave whole, and last what the writer said is no row")
            }
          }
        }
        let told = try String(contentsOf: folder.appending(path: "told"), encoding: .utf8)
          .split(separator: "\n")
        #expect(told.first?.hasPrefix("This program was told to end") == true, "it told: \(told)")
        #expect(
          told.first?.contains("could not be written into [\"\(folder.path)/missing\"]") == true)
        let next = told.dropFirst().map {
          $0.split(separator: " ").prefix(3).joined(separator: " ")
        }
        // the copy after the last read, as it can cost rows that one reader alone has in its memory, but of a file that was deleted
        let ofTheCopy =
          befell.isACopyWritten ? ["No copy was", "A copy is"] : ["No copy was", "No copy was"]
        #expect(
          next
            == (befell == .closed ? ["Which files are"] : [])
              + (befell == .deleted ? [] : [befell == .closed ? "Not all rows" : "The rows that"])
              + ofTheCopy,
          "it told: \(told)")
        if !befell.isACopyWritten { return }
        let copied = try SQLiteDatabase(path: saved.appending(path: copy).path, file: .mustExist)
        let (early, tables): ([Int], [String]) = try await copied.read { tx in
          (
            try tx.values("SELECT \"x\" FROM \"t\""),
            try tx.values("SELECT \"name\" FROM \"sqlite_schema\" WHERE \"name\" = 'later'")
          )
        }
        try await copied.closeWithEveryFileThere()
        // with no error, and though the program's own reads gave each of these rows
        #expect(
          early == ([.deleted, .replaced].contains(befell) ? [1, 2, 3, 7] : [1, 2, 3]),
          "a copy of a file that was written over, or that another program wrote into, lacks the row that the program read before it"
        )
        #expect(
          tables == (befell == .replaced ? [] : ["later"]),
          "a copy lacks the table that was in the log, where another program looked at another file beside it"
        )
      }
    }

    /// What a program meets in one of its two folders as it starts.
    enum BeforeAStart: String, CaseIterable, CustomTestStringConvertible {
      case nothing = "nothing"
      case oneThatCannotBeWritten = "one folder cannot be written"
      case noneThatCanBeWritten = "no folder can be written"
      case oneThatIsNotThere = "one folder is not there"
      case aMarkOfAnotherProgram = "a mark of another program is in one"
      case aMarkMadeByHand = "a mark made by hand, with nothing in it, is in one"
      var testDescription: String { rawValue }
    }

    @Test(arguments: BeforeAStart.allCases)
    func aProgramOpensTheDatabaseOnlyWhereEachFolderIsThereWithNoMarkAndOneCanBeWritten(
      _ met: BeforeAStart
    ) async throws {
      try await withScratch { folder in
        let folders = ["one", "two"].map { folder.appending(path: $0).path }
        for new in folders {
          try FileManager.default.createDirectory(
            atPath: new, withIntermediateDirectories: false)
        }
        let isRoot = geteuid() == 0
        switch met {
        case .nothing: break
        case .oneThatCannotBeWritten: try #require(unsafe chmod(folders[1], 0o500) == 0)
        case .noneThatCanBeWritten:
          for shut in folders { try #require(unsafe chmod(shut, 0o500) == 0) }
        case .oneThatIsNotThere: try FileManager.default.removeItem(atPath: folders[1])
        case .aMarkOfAnotherProgram:
          try Data("ended-1\n".utf8).write(to: URL(filePath: folders[1] + "/do-not-open-ended-1"))
        case .aMarkMadeByHand:
          try Data().write(to: URL(filePath: folders[1] + "/do-not-open"))
        }
        let program = Program()
        let mayOpen = await program.mayOpenTheDatabase(whoseEndWritesInto: folders)
        let told = await program.seen.did
        if [.oneThatCannotBeWritten, .noneThatCanBeWritten].contains(met) {
          for shut in folders { try #require(unsafe chmod(shut, 0o700) == 0) }
          if isRoot {
            print("root may write into each folder, so nothing was held where \(met.rawValue)")
            return
          }
        }
        #expect(mayOpen == [.nothing, .oneThatCannotBeWritten].contains(met), "it told: \(told)")
        #expect(told.isEmpty == (met == .nothing), "it told: \(told)")
        for new in folders where met != .oneThatIsNotThere {
          let left = try FileManager.default.contentsOfDirectory(atPath: new)
          #expect(left.allSatisfy { $0.hasPrefix("do-not-open") }, "it left \(left)")
        }
      }
    }

    /// So README has the program end by `exit` while it holds its database, and calls no `close()`. One that is let go closes itself
    /// too, by connections that close in no set order, so that its log can stay: no test can hold which comes last.
    @Test func aCloseOfADatabaseWhoseFileWasEmptiedWritesItsLogIntoTheFileAndDeletesIt()
      async throws
    {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db").path
        let db = try await freshDatabase(folder)
        try await db.emptyWriteAheadLog()
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
        try #require(unsafe truncate(path, 0) == 0)
        try #require((Self.contents(at: path)[1]?.count ?? 0) > 0)
        await db.closeGivingUpLostFiles()
        #expect(Self.contents(at: path)[1] == nil)
        #expect((Self.contents(at: path)[0]?.count ?? 0) > 0)
      }
    }
  #endif

  private static func notKnown(_ begun: Int) -> String {
    "-- not all readers are known to be asked: \(begun) of 4 began a read, "
  }

  @Test(arguments: [
    "/// Called until it returns true", "/// What the readers of `db` give",
    "/// Asked before each open of the database", "/// Whether a copy can lack rows for good",
    "/// The one way out of a program",
  ])
  func theProgramOfREADMEIsTheOneTestedHere(_ firstWords: String) throws {
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let tested = try function(
      in: String(contentsOfFile: #filePath, encoding: .utf8), beginningWith: firstWords)
    #expect(
      readme.contains("\n## Watch the files of an open database\n"),
      "the words of a copy that failed link to a heading of README that is gone: change adviceOnCopying in SQLiteError.swift with it"
    )
    #expect(
      try function(in: readme, beginningWith: firstWords) == tested,
      "README's program under \"Watch the files of an open database\" is not the one of this file: write there what stands here"
    )
  }
}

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
        Issue.record("the message \(message) was not written: \(error)")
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
          "\(lost). A whole copy is at \(copy). Another program can write after it, so do not end this one: "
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

    /// The one way out of a program that lost a file, or met a damaged one, and that has to end all the same: in place of
    /// `db.close()`, and of letting go of `db`, which closes it too. `rows`: statements that give one row each as a statement that
    /// writes it again, the keys that no backup has first. `time`: what the reads may take before the copy has its turn. `folders`:
    /// of this database alone, on other disks than the database's, the next for where one cannot be written.
    func end(
      _ db: SQLiteDatabase, whoseFileMayBeDamaged mayBeDamaged: Bool, rows: [String],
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
      @Sendable func isSurelyWhole(_ answer: [String]) -> Bool {
        // a part of a longer row stands in pages of its own, which SQLite can have read in the file, where they are gone or another's
        answer.contains { $0.hasPrefix("INSERT") && $0.utf8.count < 2000 }
      }
      @Sendable func notAsked(_ count: Int) -> [String] {
        ["-- the time was over: the last \(count) statements were not asked here"]
      }
      @Sendable func giveRows() async throws {
        let start = ContinuousClock.now
        for statement in [
          "SELECT 'PRAGMA encoding = ''' || \"encoding\" || ''';' FROM pragma_encoding",
          "SELECT \"sql\" || ';' FROM sqlite_schema WHERE \"sql\" IS NOT NULL",
          "SELECT 'PRAGMA user_version = ' || \"user_version\" || ';' FROM pragma_user_version",
        ] {
          try add(await givenByTheWriter(statement), of: statement, to: "-definitions.sql")
        }
        var (missing, given): ([String], [String]) = ([], [])
        for (asked, row) in rows.enumerated() {
          // a quarter is then left for the readers, and one for the last reads
          if .now >= start + time / 2 {
            try add(notAsked(rows.count - asked), of: row, to: "-writer.sql")
            missing += rows[asked...]
            break
          }
          let answer = await givenByTheWriter(row)
          try add(answer, of: row, to: "-writer.sql")
          if isSurelyWhole(answer) { given.append(row) } else { missing.append(row) }
        }
        // those that the writer lacks first: what a reader reads takes the place of other rows in its memory
        var (toAsk, stillMissing) = (missing + given, Set(missing))
        rounds: for _ in 1...10 where !toAsk.isEmpty {
          var again: [String] = []
          for (asked, row) in toAsk.enumerated() {
            if .now >= start + time * 3 / 4 {
              try add(notAsked(toAsk.count - asked), of: row, to: "-readers.sql")
              break rounds
            }
            let answer = await askEachReader(of: db, row).sorted()
            try add(answer, of: row, to: "-readers.sql")
            if isSurelyWhole(answer) { stillMissing.remove(row) }
            if answer.contains(where: { $0.hasPrefix("-- not all readers") }) { again.append(row) }
          }
          toAsk = again
        }
        // step 7 of "Have a running program give its rows": no read of the writer may come after it
        struct NothingIsCommitted: Error {}
        let last = missing.filter(stillMissing.contains)
        if last.isEmpty { return }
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
          atPath: "\($0)/do-not-open", contents: Data("\(name)\n".utf8))
      }
      await tellAPerson(
        "This program was told to end after its database's files were lost or damaged. What it still has goes to files that begin with \(name) in \(folders). Let nothing open the database: take the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"
          + (unmarked.isEmpty
            ? ""
            : ". The file do-not-open could not be written into \(unmarked): see that nothing starts this program")
      )
      let lost = (try? await db.lostFiles()) ?? []
      let isTheLogLost = lost.contains { $0.path.hasSuffix("-wal") }
      let isTheIndexLost = lost.contains { $0.path.hasSuffix("-shm") }
      let isTheFileGone = lost.contains {
        !$0.path.hasSuffix("-wal") && !$0.path.hasSuffix("-shm") && $0.loss != .emptied
      }
      // with the log at the path and another -shm file beside it, another program can have written over rows in it
      let hasTheCopyAll = !mayBeDamaged && isTheFileGone && (isTheLogLost || !isTheIndexLost)
      if hasTheCopyAll, await writeACopy() { exit(75) }
      do {
        try await giveRows()
        await tellAPerson("The rows that it still gave are in the files that begin with \(name).")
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
      #expect(did[1].contains("A whole copy is at \(copy)."))

      await db.close()
      for end in ["", "-wal", "-journal"] where FileManager.default.fileExists(atPath: path + end) {
        try FileManager.default.moveItem(
          atPath: path + end, toPath: moved.appending(path: "test.db" + end).path)
      }
      try FileManager.default.copyItem(atPath: copy, toPath: path)
      let again = try SQLiteDatabase(path: path, file: .mustExist)
      #expect(try await again.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") } == [1, 2])
      await again.close()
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
      await db.close()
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

  // iOS starts no other program, and so has no exit test.
  #if !os(iOS)
    /// What befell the files of a program that is then told to end.
    enum BeforeTheEnd: String, CaseIterable, Codable, CustomTestStringConvertible {
      case emptied = "the file was emptied"
      case writtenOver = "an older copy was written over the file"
      case writtenOverWithNoTime =
        "an older copy was written over the file, and no time is left for the reads"
      case deleted = "the file, the log and the -shm file were deleted"
      var testDescription: String { rawValue }
    }

    private static func contents(at path: String) -> [Data?] {
      ["", "-wal"].map { FileManager.default.contents(atPath: path + $0) }
    }

    /// By README's `end(_:whoseFileMayBeDamaged:rows:within:into:)`, in a process of its own. The rows 1 to 3 are in a backup, the row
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
          let db = try await freshDatabase(folder)
          try await db.write { tx in
            for x in 1...3 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
          }
          try await db.write { tx in
            try tx.execute(
              "CREATE TABLE \"long\" (\"id\" INTEGER PRIMARY KEY, \"note\" TEXT NOT NULL) STRICT")
            try tx.execute(
              "INSERT INTO \"long\" VALUES (1, \(String(repeating: "a", count: 20000)))")
          }
          let backup = folder.appending(path: "backup.db").path
          try await db.writeCopy(to: backup)
          try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
          try await db.write { tx in
            try tx.execute(
              "UPDATE \"long\" SET \"note\" = \(String(repeating: "b", count: 20000))")
          }
          try await db.emptyWriteAheadLog()
          try await db.write { tx in
            _ = try tx.rows("SELECT \"x\" FROM \"t\"")
            try tx.execute("CREATE TABLE \"later\" (\"y\" INTEGER PRIMARY KEY) STRICT")
            try tx.execute("INSERT INTO \"later\" (\"y\") VALUES (8)")
          }
          switch befell {
          case .emptied: try #require(unsafe truncate(path, 0) == 0)
          case .writtenOver, .writtenOverWithNoTime:
            let file = try FileHandle(forWritingTo: URL(filePath: path))
            try file.write(contentsOf: Data(contentsOf: URL(filePath: backup)))
            try file.close()
          case .deleted:
            for end in ["", "-wal", "-shm"] {
              try FileManager.default.removeItem(atPath: path + end)
            }
          }
          for end in ["", "-wal"] where befell != .deleted {
            try FileManager.default.copyItem(
              atPath: path + end, toPath: folder.appending(path: "then" + end).path)
          }
          let rows =
            [
              "SELECT 'INSERT INTO \"later\" (\"y\") VALUES (' || \"y\" || ');' FROM \"later\" WHERE \"y\" = 8"
            ]
            + [7, 6, 5, 4, 3, 2, 1].map {
              "SELECT 'INSERT INTO \"t\" (\"x\") VALUES (' || \"x\" || ');' FROM \"t\" WHERE \"x\" = \($0)"
            }
            + [
              "SELECT 'INSERT INTO \"long\" VALUES (1, CAST(X''' || hex(\"note\") || ''' AS TEXT));' FROM \"long\" WHERE \"id\" = 1"
            ]
          await Program(told: folder.appending(path: "told")).end(
            db, whoseFileMayBeDamaged: befell != .deleted, rows: rows,
            within: befell == .writtenOverWithNoTime ? .zero : .seconds(patienceInSeconds),
            into: ["missing", "saved"].map { folder.appending(path: $0).path })
        }
        #expect(Self.contents(at: path) == Self.contents(at: folder.appending(path: "then").path))
        let files = FileManager.default
        let names = try files.contentsOfDirectory(atPath: saved.path).sorted()
        let mark = try String(contentsOf: saved.appending(path: "do-not-open"), encoding: .utf8)
        let begin = URL(filePath: mark.trimmingCharacters(in: .newlines)).lastPathComponent
        let ofTheRows = ["definitions", "last", "readers", "writer"].map { "\(begin)-\($0).sql" }
        let copy = "\(begin).db"
        // a copy of an emptied file is refused, and one of a file that was deleted has all, so no row is read beside it
        let want =
          switch befell {
          case .emptied: ofTheRows
          case .writtenOver, .writtenOverWithNoTime: ofTheRows + [copy]
          case .deleted: [copy]
          }
        try #require(names == ["do-not-open"] + want)
        if befell != .deleted {
          let given = try String(
            contentsOf: saved.appending(path: "\(begin)-writer.sql"), encoding: .utf8)
          let inserts = given.split(separator: "\n").filter {
            $0.hasPrefix("INSERT") && !$0.hasPrefix("INSERT INTO \"long\"")
          }
          if befell == .writtenOverWithNoTime {
            #expect(inserts == [])
            #expect(
              given.contains("-- the time was over: the last 9 statements were not asked here"))
          } else {
            #expect(
              inserts
                == ["INSERT INTO \"later\" (\"y\") VALUES (8);"]
                + [7, 3, 2, 1].map { "INSERT INTO \"t\" (\"x\") VALUES (\($0));" })
            let last = try String(
              contentsOf: saved.appending(path: "\(begin)-last.sql"), encoding: .utf8)
            #expect(
              last.contains("X'\(String(repeating: "62", count: 20000))'"),
              "the long text as the program wrote it last, of which other reads give what was written over it"
            )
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
        // the copy after the last read, as it can cost rows that one reader alone has in its memory
        #expect(
          next
            == (befell == .deleted
              ? ["No copy was", "A copy is"]
              : ["The rows that", "No copy was", befell == .emptied ? "No copy was" : "A copy is"]),
          "it told: \(told)")
        if befell == .emptied { return }
        let copied = try SQLiteDatabase(path: saved.appending(path: copy).path, file: .mustExist)
        let (early, late): ([Int], [Int]) = try await copied.read { tx in
          (try tx.values("SELECT \"x\" FROM \"t\""), try tx.values("SELECT \"y\" FROM \"later\""))
        }
        await copied.close()
        #expect(
          early == (befell == .deleted ? [1, 2, 3, 7] : [1, 2, 3]),
          "a copy of a file that was written over lacks the row that the program read before it, with no error"
        )
        #expect(late == [8])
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
        await db.close()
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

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

    func stopWork() async { await seen.add("stopped the work") }
    func tellAPerson(_ message: String) async { await seen.add("told: \(message)") }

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

    /// What the readers of `db` give for one statement, and a line that begins with `--` for each that failed, and where not all
    /// were asked. A row that one of them alone has in its memory is among it where no such line says that not all were asked.
    func askEachReader(of db: SQLiteDatabase, _ statement: String) async -> Set<String> {
      let begun = DispatchGroup()
      let wereAll = Mutex(true)
      for _ in 0..<db.readerCount { begun.enter() }
      var said = await withTaskGroup(of: [String].self) { group in
        for _ in 0..<db.readerCount {
          group.addTask {
            do {
              return try await db.read { tx in
                begun.leave()
                // none ends before all have begun, so that each has a reader of its own; a second is for one that cannot begin
                if begun.wait(timeout: .now() + 1) == .timedOut { wereAll.withLock { $0 = false } }
                return try tx.values(SQL(trusted: statement)) as [String]
              }
            } catch {
              // on one line, as the error can name a statement of several, of which `--` makes only the first a comment
              let words = "\(error)".split(whereSeparator: \.isNewline).joined(separator: " ")
              return ["-- a reader failed: \(words)"]
            }
          }
        }
        return await group.reduce(into: Set<String>()) { $0.formUnion($1) }
      }
      if !wereAll.withLock({ $0 }) {
        said.insert(
          "-- not all readers were asked at once: end the other reads, and ask again, one call after the other"
        )
      }
      return said
    }
  }

  private static let notAll =
    "-- not all readers were asked at once: end the other reads, and ask again, one call after the other"

  /// As README has the person do it: the program is asked again for as long as its answer has the line that not all readers were
  /// asked. It has that line too where one of the four reads got no turn within the program's second.
  private func answerOfAllReaders(
    of db: SQLiteDatabase, to statement: String, file: String = #fileID, line: Int = #line
  ) async throws -> Set<String> {
    var answer: Set<String> = []
    try await until(
      { !answer.contains(Self.notAll) },
      after: { answer = await Program().askEachReader(of: db, statement) },
      awaiting:
        "an answer of askEachReader without the line \"\(Self.notAll)\", where no other read is under way",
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

      let latches = (1..<db.readerCount).map { _ in Latch() }
      let others = latches.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      for latch in latches { try await latch.waitEntered() }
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
      for latch in latches { latch.release() }
      for other in others { try await other.value }
    }
  }

  @Test func anAnswerSaysThatNotAllReadersWereAskedWhereAnotherReadHoldsOne() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let statement = "SELECT CAST(\"x\" AS TEXT) FROM \"t\""
      let latch = Latch()
      let other = Task { try await db.read { _ in try latch.hold() } }
      try await latch.waitEntered()
      #expect(await Program().askEachReader(of: db, statement) == ["1", Self.notAll])
      latch.release()
      try await other.value
      #expect(try await answerOfAllReaders(of: db, to: statement) == ["1"])
    }
  }

  @Test(arguments: ["/// Called until it returns true", "/// What the readers of `db` give"])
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

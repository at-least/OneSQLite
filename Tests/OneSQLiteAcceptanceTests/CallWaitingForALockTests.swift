import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// Of a call of a reader, `WaitForALockTests` holds it: what makes one wait is another program in the middle of its reading of a
/// log, which takes SQLite's own C API.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct CallWaitingForALockTests {
  /// As a type of a program's own, whose database no test sees.
  private struct Notebook {
    private let db: SQLiteDatabase

    init(path: String) throws {
      db = try SQLiteDatabase(path: path, file: .mustExist, busyTimeout: longerThanPatience)
    }

    func save(_ number: Int) async throws -> Int {
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(number))")
        return number
      }
    }
    func close() async throws { try await db.closeWithEveryFileThere() }
  }

  /// A write whose body is held, and with it the lock on the file, until `end()`.
  private struct HeldWrite {
    private let latch = Latch()
    private let write: Task<Void, any Error>

    init(on db: SQLiteDatabase) async throws {
      write = Task { [latch] in try await db.write { _ in try latch.hold() } }
      try await latch.waitEntered()
    }

    func release() { latch.release() }
    func end() async throws {
      release()
      try await write.value
    }
  }

  private func description(ofTheRefusalOf call: @escaping @Sendable () async throws -> Void)
    async throws -> String
  {
    do { _ = try await callWaitingForALock(call) } catch let refused as SQLiteTestingError {
      return refused.description
    }
    throw TestSupportFailure(
      "callWaitingForALock returned a task, as if the call given to it waited for a lock; wanted the SQLiteTestingError of one that ended and waited for none"
    )
  }

  @Test func aProgramWhoseDatabaseIsItsOwnIsReturnedAsItsWriteWaitsAndGoesOnOnceTheOtherEnds()
    async throws
  {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let notebook = try Notebook(path: folder.appending(path: "test.db").path)
      // the second time as the first: what was told of the first says nothing any more
      for number in 1...2 {
        let held = try await HeldWrite(on: other)
        defer { held.release() }
        let saving = try await callWaitingForALock { try await notebook.save(number) }
        #expect(try await rowCountOfT(in: other) == number - 1, "the write that waits has run")
        try await held.end()
        #expect(try await saving.value == number)
      }
      #expect(try await rowCountOfT(in: other) == 2)
      try await notebook.close()
      try await other.closeWithEveryFileThere()
    }
  }

  private enum BegunInside: String, CaseIterable, CustomTestStringConvertible {
    case asyncLet = "async let"
    case taskGroup = "a task group"
    case task = "Task { … }"
    var testDescription: String { rawValue }

    func callAsFunction(_ call: @escaping @Sendable () async throws -> Void) async throws {
      switch self {
      case .asyncLet:
        async let made: Void = call()
        try await made
      case .taskGroup:
        try await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask { try await call() }
          try await group.waitForAll()
        }
      case .task: try await Task { try await call() }.value
      }
    }
  }

  @Test(arguments: BegunInside.allCases)
  private func aCallMadeInATaskThatIsBegunInsideIsSeen(_ begun: BegunInside) async throws {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let notebook = try Notebook(path: folder.appending(path: "test.db").path)
      let held = try await HeldWrite(on: other)
      defer { held.release() }
      let saving = try await callWaitingForALock {
        try await begun { _ = try await notebook.save(1) }
      }
      try await held.end()
      try await saving.value
      try await notebook.close()
      try await other.closeWithEveryFileThere()
    }
  }

  @Test func anEmptyingOfTheLogWaitsForAReadOfTheSameDatabase() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, busyTimeout: longerThanPatience)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let latch = Latch()
      let holding = Task { try await db.read { _ in try latch.hold() } }
      defer { latch.release() }
      try await latch.waitEntered()
      let emptying = try await callWaitingForALock { try await db.emptyWriteAheadLog() }
      let log = URL(filePath: folder.appending(path: "test.db-wal").path)
      #expect(try !Data(contentsOf: log).isEmpty, "the log was emptied under the read")
      latch.release()
      try await holding.value
      try await emptying.value
      #expect(try Data(contentsOf: log).isEmpty)
      try await db.closeWithEveryFileThere()
    }
  }

  /// The write ahead has the writer until its own wait is over, after a second: only then does the one behind it wait. One of the
  /// pauses of the write ahead, taken for the other's, would come within a tenth of a second.
  @Test func aCallBehindAWriteThatWaitsIsReturnedOnceItWaitsItself() async throws {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let wait = Duration.seconds(1)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist, busyTimeout: wait)
      let held = try await HeldWrite(on: other)
      defer { held.release() }
      let began = ContinuousClock.now
      let ahead = try await callWaitingForALock { try await db.write { _ in } }
      let behind = try await callWaitingForALock { try await db.write { _ in } }
      let passed = ContinuousClock.now - began
      #expect(passed >= wait, "the call behind was returned after \(passed), in the other's wait")
      let refused = await #expect(throws: SQLiteError.self) { try await ahead.value }
      guard case .busy = refused else {
        Issue.record("the write ahead threw \(refused.map { "\($0)" } ?? "nothing"), want busy")
        return
      }
      try await held.end()
      // it may have waited its second too by now
      _ = await behind.result
      try await db.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }

  /// Another write of the same database waits for a lock the whole time.
  @Test func aCallThatWaitsForNoLockBesideOneThatDoesIsRefusedWithHowItEnded() async throws {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist,
        busyTimeout: longerThanPatience)
      let held = try await HeldWrite(on: other)
      defer { held.release() }
      let waiting = try await callWaitingForALock { try await db.write { _ in } }
      let words =
        "the call given to callWaitingForALock ended, and no call of a SQLiteDatabase seen in it waited for a lock: have another connection hold the lock before, and until this has returned (for an emptyWriteAheadLog() a read begun after a write does so too, one of the same database; no write makes a read wait), and open the database with a busyTimeout above zero, which db.busyTimeout reads. Not seen is the wait of a call made by Task.detached, or by a task that began before, as one that serves a queue of the program's own, nor of one that still runs as the call given ends, so await each inside it, nor that of an open. "
      #expect(
        try await description(ofTheRefusalOf: { try await db.read { _ in } })
          == words + "It returned")
      #expect(
        try await description(ofTheRefusalOf: {
          try await db.read { _ in }
          throw SQLiteError.closed
        }) == words + "It threw: \(SQLiteError.closed)")
      try await held.end()
      try await waiting.value
      try await db.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }

  /// The write ahead waits for nothing, and the one behind it for its turn alone.
  @Test func aCallThatWaitsForItsTurnAloneIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let held = try await HeldWrite(on: db)
      defer { held.release() }
      let order = CallOrder()
      let begun = DispatchSemaphore(value: 0)
      let refusal = Task {
        try await description(ofTheRefusalOf: {
          let write = Task(executorPreference: order) { try await db.write { _ in } }
          begun.signal()
          try await write.value
        })
      }
      try await waitOffPool(for: begun, awaiting: "the write behind the held one to be begun")
      // it stands in the writer's queue once that returns
      await order.allCalled()
      try await held.end()
      let said = try await refusal.value
      #expect(said.contains("seen in it waited for a lock"), "it says: \(said)")
      #expect(said.hasSuffix("It returned"), "it says: \(said)")
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aDatabaseThatWaitsForNoLockIsRefusedAsBusyAndToldSo() async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist, busyTimeout: .zero)
      let held = try await HeldWrite(on: made)
      defer { held.release() }
      let said = try await description(ofTheRefusalOf: { try await db.write { _ in } })
      #expect(said.contains("with a busyTimeout above zero"), "it says: \(said)")
      #expect(said.contains("It threw: "), "it says: \(said)")
      #expect(said.contains("for the whole wait of \(Duration.zero)"), "it says: \(said)")
      try await held.end()
      try await db.closeWithEveryFileThere()
      try await made.closeWithEveryFileThere()
    }
  }

  private enum Unseen: String, CaseIterable, CustomTestStringConvertible {
    case detached = "Task.detached"
    case taskFromBefore = "a task that began before"
    case afterItsEnd = "a task begun inside and not awaited"
    var testDescription: String { rawValue }
  }

  /// The lock is held, and each of them waits for it. Of an open `WaitForALockTests` holds it.
  @Test(arguments: Unseen.allCases)
  private func aCallThatIsNotSeenIsRefusedAsNone(_ unseen: Unseen) async throws {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist,
        busyTimeout: .milliseconds(50))
      let held = try await HeldWrite(on: other)
      defer { held.release() }
      let refused = Counter()
      let write: @Sendable () async -> Void = {
        do { try await db.write { _ in } } catch SQLiteError.busy { refused.add() } catch {}
      }
      let (orders, order) = AsyncStream.makeStream(of: Void.self)
      let (answers, answer) = AsyncStream.makeStream(of: Void.self)
      let work: @Sendable () async -> Void = {
        for await _ in orders {
          await write()
          answer.yield()
        }
        answer.finish()
      }
      let queue = Task { if unseen == .taskFromBefore { await work() } }
      let said = try await description(ofTheRefusalOf: {
        switch unseen {
        case .detached: await Task.detached { await write() }.value
        case .taskFromBefore:
          order.yield()
          for await _ in answers { return }
        case .afterItsEnd: Task { await work() }
        }
      })
      #expect(
        said
          == "the call given to callWaitingForALock ended, and no call of a SQLiteDatabase was seen in it: have it await one that is made in its own task, or in a task begun inside it. Not seen is one made by Task.detached, or by a task that began before, as one that serves a queue of the program's own, nor one that still is to come as the call given ends, nor an open. It returned"
      )
      if unseen == .afterItsEnd {
        order.yield()
        for await _ in answers { break }
      }
      #expect(refused.now == 1, "the write did not wait for the lock")
      order.finish()
      await queue.value
      try await held.end()
      try await db.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }

  @Test func aTestThatIsCancelledCancelsTheCall() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let began = Latch()
      let ended = Events()
      let test = Task {
        _ = try await callWaitingForALock {
          try await db.read { _ in try began.hold() }
          if Task.isCancelled { ended.add("cancelled") }
        }
      }
      try await began.waitEntered()
      test.cancel()
      await #expect(throws: CancellationError.self) { try await test.value }
      began.release()
      try await until({ ended.list == ["cancelled"] }, awaiting: "the end of the cancelled call")
      try await db.closeWithEveryFileThere()
    }
  }
}

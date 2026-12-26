import Dispatch
import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// Which of the calls that wait for the writer a `db.write(turn:)` goes before.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct WriteTurnTests {
  /// Calls made in turn behind a write that is under way until `letGo()`, so that each of them waits.
  private struct CallsThatWait {
    let db: SQLiteDatabase
    let ran = Events()
    private let latch = Latch()
    private let order = CallOrder()
    private let holder: Task<Void, any Error>

    init(on db: SQLiteDatabase) async throws {
      self.db = db
      holder = Task { [latch] in try await db.write { _ in try latch.hold() } }
      try await latch.waitEntered()
    }

    /// Returns once `call` waits.
    func call(_ call: @escaping @Sendable () async throws -> Void) async -> Ending {
      let ended = DispatchSemaphore(value: 0)
      let task = Task(executorPreference: order) {
        defer { ended.signal() }
        try await call()
      }
      await order.allCalled()
      return Ending(task: task, ended: ended)
    }

    /// A write that notes `name` once its body runs, and adds a row to `t`. Where `turn` is nil it is called without the argument.
    func write(_ name: String, turn: SQLiteWriteTurn?) async -> Ending {
      await call { [db, ran] in
        let body: @Sendable (SQLiteWriteTx) throws -> Void = { tx in
          ran.add(name)
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        }
        if let turn {
          try await db.write(turn: turn, body)
        } else {
          try await db.write(body)
        }
      }
    }

    /// Ends the write under way.
    func letGo() async throws {
      latch.release()
      try await holder.value
    }
  }

  private struct Ending {
    let task: Task<Void, any Error>
    let ended: DispatchSemaphore

    /// What the call threw is thrown.
    func value(of call: String) async throws {
      try await waitOffPool(for: ended, awaiting: "the end of \(call)")
      try await task.value
    }
  }

  private func inTheOrderTheyRan(
    _ calls: [(name: String, turn: SQLiteWriteTurn?)]
  ) async throws -> [String] {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let waiting = try await CallsThatWait(on: db)
      var writes: [(String, Ending)] = []
      for (name, turn) in calls {
        writes.append((name, await waiting.write(name, turn: turn)))
      }
      try #require(waiting.ran.list == [], "each waits behind the write under way")
      try await waiting.letGo()
      for (name, write) in writes { try await write.value(of: "the write \(name)") }
      try await db.closeWithEveryFileThere()
      return waiting.ran.list
    }
  }

  @Test func aWriteWithTheTurnBeforeOrdinaryWritesThatWaitGoesBeforeThem() async throws {
    let ran = try await inTheOrderTheyRan([
      ("ordinary", .ordinary), ("without the argument", nil),
      ("a person's", .beforeOrdinaryWritesThatWait),
    ])
    #expect(ran == ["a person's", "ordinary", "without the argument"])
  }

  @Test func writesWithTheTurnBeforeOrdinaryWritesThatWaitRunInTheOrderCalledAmongThemselves()
    async throws
  {
    let ran = try await inTheOrderTheyRan([
      ("a person's 1", .beforeOrdinaryWritesThatWait), ("ordinary", .ordinary),
      ("a person's 2", .beforeOrdinaryWritesThatWait),
      ("a person's 3", .beforeOrdinaryWritesThatWait),
    ])
    #expect(ran == ["a person's 1", "a person's 2", "a person's 3", "ordinary"])
  }

  /// The write under way is held inside a statement, which an interrupt of SQLite's would end.
  @Test func aWriteWithTheTurnBeforeOrdinaryWritesThatWaitDoesNotInterruptTheOneUnderWay()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let (latch, order, ran) = (Latch(), CallOrder(), Events())
      let underWay = Task {
        try await db.write { tx in
          var rows = 0
          try tx.forEachRow("SELECT 1 AS \"n\" UNION ALL SELECT 2") { _ in
            if rows == 0 { try latch.hold() }
            rows += 1
          }
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(rows))")
          ran.add("the end of the one under way")
        }
      }
      try await latch.waitEntered()
      let next = Task(executorPreference: order) {
        try await db.write(turn: .beforeOrdinaryWritesThatWait) { tx in
          ran.add("the next")
          return try tx.values("SELECT \"x\" FROM \"t\"") as [Int]
        }
      }
      await order.allCalled()
      latch.release()
      await #expect(throws: Never.self) { try await underWay.value }
      #expect(try await next.value == [2], "what the one under way has committed")
      #expect(ran.list == ["the end of the one under way", "the next"])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test(arguments: [SQLiteWriteTurn.ordinary, .beforeOrdinaryWritesThatWait])
  func aWriteOfEitherTurnCancelledWhileItWaitsIsToldAtOnceAndNeverRuns(_ turn: SQLiteWriteTurn)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let waiting = try await CallsThatWait(on: db)
      let cancelled = await waiting.write("cancelled", turn: turn)
      let behind = await waiting.write("behind it", turn: turn)
      cancelled.task.cancel()
      // while the write under way is held still
      await #expect(throws: CancellationError.self) {
        try await cancelled.value(of: "the write cancelled while it waited")
      }
      try await waiting.letGo()
      try await behind.value(of: "the write behind the cancelled one")
      #expect(waiting.ran.list == ["behind it"])
      #expect(try await rowCountOfT(in: db) == 1)
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func closeRunsTheWritesOfBothTurnsCalledBeforeItAndNoneCalledAfter() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let waiting = try await CallsThatWait(on: db)
      let ordinary = await waiting.write("ordinary", turn: .ordinary)
      let first = await waiting.write("a person's", turn: .beforeOrdinaryWritesThatWait)
      let closed = DispatchSemaphore(value: 0)
      let closing = Task {
        defer { closed.signal() }
        try await db.closeWithEveryFileThere()
      }
      // a read is refused once the writer takes no call any more
      try await untilCloseBegan(refusing: { try await db.read { _ in } })
      for turn in [SQLiteWriteTurn.ordinary, .beforeOrdinaryWritesThatWait] {
        let late = await waiting.write("late", turn: turn)
        await #expect(throws: SQLiteError.closed) {
          try await late.value(of: "a write called after close()")
        }
      }
      try await waiting.letGo()
      try await first.value(of: "the write of that turn called before close()")
      try await ordinary.value(of: "the ordinary write called before close()")
      try await waitOffPool(for: closed, awaiting: "the end of close()")
      try await closing.value
      #expect(waiting.ran.list == ["a person's", "ordinary"])
      let path = folder.appending(path: "test.db").path
      #expect(try await rows(ofDatabaseAt: path) == [1, 1])
    }
  }

  /// The rows deleted leave free pages, which the vacuum takes away.
  @Test func aWriteWithTheTurnBeforeOrdinaryWritesThatWaitGoesBeforeAVacuum() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"long\" (\"data\" BLOB NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"long\" VALUES (randomblob(100000))")
      }
      try await db.write { tx in try tx.execute("DELETE FROM \"long\"") }
      let waiting = try await CallsThatWait(on: db)
      let vacuum = await waiting.call { try await db.vacuum() }
      let write = await waiting.call {
        let free: Int = try await db.write(turn: .beforeOrdinaryWritesThatWait) { tx in
          try tx.oneValue("PRAGMA freelist_count")
        }
        #expect(free > 0, "the vacuum called before it has run already")
      }
      try await waiting.letGo()
      try await write.value(of: "the write called behind a vacuum")
      try await vacuum.value(of: "the vacuum")
      let free: Int = try await db.read { tx in try tx.oneValue("PRAGMA freelist_count") }
      #expect(free == 0, "the vacuum ran")
      try await db.closeWithEveryFileThere()
    }
  }

  @Test
  func
    aWriteWithTheTurnBeforeOrdinaryWritesThatWaitGoesBeforeAWriteWithoutForeignKeysAndTheEmptyingOfTheLog()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let log = folder.appending(path: "test.db-wal")
      let waiting = try await CallsThatWait(on: db)
      let ran = waiting.ran
      let emptying = await waiting.call { try await db.emptyWriteAheadLog() }
      let migration = await waiting.call {
        try await db.writeWithoutForeignKeys { _ in ran.add("without foreign keys") }
      }
      let write = await waiting.call {
        try await db.write(turn: .beforeOrdinaryWritesThatWait) { _ in
          ran.add("a person's, with \(try Data(contentsOf: log).isEmpty ? "no" : "a") log")
        }
      }
      try await waiting.letGo()
      try await write.value(of: "the write called behind the two")
      try await emptying.value(of: "the emptying of the log")
      try await migration.value(of: "the write without foreign keys")
      #expect(ran.list == ["a person's, with a log", "without foreign keys"])
      #expect(try Data(contentsOf: log).isEmpty, "the log was emptied")
      try await db.closeWithEveryFileThere()
    }
  }

  /// `pagesWritten()` has no body in which to note its turn: what it counts tells which write went before it.
  @Test func aWriteWithTheTurnBeforeOrdinaryWritesThatWaitGoesBeforeACountOfThePagesWritten()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let before = try await db.pagesWritten()
      let waiting = try await CallsThatWait(on: db)
      let ran = waiting.ran
      let count = await waiting.call {
        let pages = try await db.pagesWritten()
        ran.add(pages > before ? "counted with the write" : "counted without the write")
      }
      let write = await waiting.write("a person's", turn: .beforeOrdinaryWritesThatWait)
      try await waiting.letGo()
      try await write.value(of: "the write called behind a pagesWritten()")
      try await count.value(of: "the pagesWritten()")
      #expect(ran.list == ["a person's", "counted with the write"])
      try await db.closeWithEveryFileThere()
    }
  }

  /// By this a program that stops its work knows that no write is under way: the caller of a write that is cancelled is told before
  /// the write has let go of its wait for a lock.
  @Test func pagesWrittenReturnsOnceEachWriteCalledBeforeItHasEndedAlsoOneThatThrewOrWasCancelled()
    async throws
  {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist,
        busyTimeout: longerThanPatience)
      let (lock, body, order, ran) = (Latch(), Latch(), CallOrder(), Events())
      func pagesWritten() async -> Task<Void, any Error> {
        let task = Task(executorPreference: order) {
          _ = try await db.pagesWritten()
          ran.add("pagesWritten() returned")
        }
        await order.allCalled()
        return task
      }

      let holder = Task { try await other.write { _ in try lock.hold() } }
      try await lock.waitEntered()
      let cancelled = try await callWaitingForALock {
        try await db.write { _ in ran.add("the body of a write that was cancelled before it") }
      }
      cancelled.cancel()
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      let throwing = Task(executorPreference: order) {
        try await db.write { _ in
          ran.add("the write that throws")
          throw NeverHappened("a body's own error")
        }
      }
      await order.allCalled()
      let counted = await pagesWritten()
      ran.add("the lock is let go")
      lock.release()
      try await holder.value
      await #expect(throws: NeverHappened.self) { try await throwing.value }
      try await counted.value

      let inItsBody = Task {
        try await db.write { _ in
          try body.hold()
          ran.add("the body that was cancelled under way ended")
        }
      }
      try await body.waitEntered()
      inItsBody.cancel()
      let countedAfterIt = await pagesWritten()
      body.release()
      _ = await inItsBody.result
      try await countedAfterIt.value
      #expect(
        ran.list == [
          "the lock is let go", "the write that throws", "pagesWritten() returned",
          "the body that was cancelled under way ended", "pagesWritten() returned",
        ])
      try await db.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }

  /// That one is under way, though its body has not begun.
  @Test func aWriteWithTheTurnBeforeOrdinaryWritesThatWaitGoesBehindOneThatWaitsForALock()
    async throws
  {
    try await withScratch { folder in
      let other = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist,
        busyTimeout: longerThanPatience)
      let (latch, order, ran) = (Latch(), CallOrder(), Events())
      let holder = Task { try await other.write { _ in try latch.hold() } }
      try await latch.waitEntered()
      let underWay = try await callWaitingForALock {
        try await db.write { _ in ran.add("the one that waits for the lock") }
      }
      let next = Task(executorPreference: order) {
        try await db.write(turn: .beforeOrdinaryWritesThatWait) { _ in ran.add("the next") }
      }
      await order.allCalled()
      latch.release()
      try await holder.value
      try await underWay.value
      try await next.value
      #expect(ran.list == ["the one that waits for the lock", "the next"])
      try await db.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }
}

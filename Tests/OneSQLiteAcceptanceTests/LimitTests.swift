import Foundation
import OneSQLite
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct LimitTests {
  @Test func aStatementRunningPastTheLimitIsStopped() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let read = try await limitedRead(of: db) { tx, _, reached in
        reached()
        return try tx.rows(longCount).count
      }
      #expect(throws: SQLiteError.timedOut(sql: longCount.text, limit: read.limit)) {
        try read.result.get()
      }
    }
  }

  @Test func manyShortStatementsAreStoppedAtTheLimitOfTheirBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let read = try await limitedRead(of: db) { tx, _, reached in
        reached()
        // `limitedRead` has given it up by then: the end is there so that one that is not stopped blocks no thread for good
        let end = ContinuousClock.now + longerThanPatience
        var n = 0
        while ContinuousClock.now < end {
          n += 1
          _ = try tx.rows("SELECT \(literal: n) AS \"x\"")
        }
      }
      guard case .failure(SQLiteError.timedOut(sql: .some, limit: read.limit)) = read.result else {
        Issue.record(
          "db.read(within: \(read.limit)) of a body that runs short statements until it is stopped gave \(read.result), want SQLiteError.timedOut with that limit and the sql of one of them"
        )
        return
      }
    }
  }

  @Test func aBodyThatCatchesTheStopReadsNothingMoreAndItsCallerIsTold() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let read = try await limitedRead(of: db) { tx, limit, reached in
        reached()
        let stopped = SQLiteError.timedOut(sql: longCount.text, limit: limit)
        #expect(throws: stopped) { try tx.rows(longCount) }
        #expect(throws: stopped) { try tx.rows("SELECT 1 AS \"x\"") }
        #expect(throws: stopped) { try tx.prepare("SELECT 1 AS \"x\"") }
      }
      #expect(throws: SQLiteError.timedOut(sql: longCount.text, limit: read.limit)) {
        try read.result.get()
      }
    }
  }

  @Test func theErrorABodyThrowsInPlaceOfTheStopReachesItsCaller() async throws {
    struct AskForLess: Error {}
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let read = try await limitedRead(of: db) { tx, _, reached in
        reached()
        do { _ = try tx.rows(longCount) } catch SQLiteError.timedOut { throw AskForLess() }
      }
      #expect(throws: AskForLess.self) { try read.result.get() }
    }
  }

  @Test func aShortStatementCalledAfterTheLimitIsRefused() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let late: SQL = "SELECT 1 AS \"x\""
      let read = try await limitedRead(of: db) { tx, limit, reached in
        reached()
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {}
        return try tx.rows(late).count
      }
      #expect(throws: SQLiteError.timedOut(sql: late.text, limit: read.limit)) {
        try read.result.get()
      }
    }
  }

  @Test func aBodyThatReadAllItAskedForReturnsItThoughItsOwnCodeOutlastsTheLimit() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let read = try await limitedRead(of: db) { tx, limit, reached in
        let rows = try tx.rows("SELECT 1 AS \"x\"").count
        // not before: a read that the limit met is stopped by right
        reached()
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {}
        return rows
      }
      #expect(try read.result.get() == 1)
    }
  }

  @Test func aReadThatWaitsItsWholeLimitForAReaderIsToldWhileTheReadersAreHeld() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let held = (0..<db.readerCount).map { _ in Latch() }
      let holders = held.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      for latch in held { try await latch.waitEntered() }
      let limit = Duration.seconds(1)
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let waiting = Task {
        defer { ended.signal() }
        try await db.read(within: limit) { _ in ran.add() }
      }
      try await waitOffPool(
        for: ended,
        awaiting: "the end of db.read(within: \(limit)) called while all four readers are held")
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: limit)) {
        try await waiting.value
      }
      for latch in held { latch.release() }
      for holder in holders { try await holder.value }
      // a read after them: had the refused one stayed queued, it ran before this one
      #expect(try await rowCountOfT(in: db) == 0)
      #expect(ran.now == 0, "the refused read's body ran \(ran.now) times, want 0")
    }
  }

  @Test func aReadWhoseLimitIsSpentAtTheCallNeverRunsItsBody() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ran = Counter()
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: .zero)) {
        try await db.read(within: .zero) { _ in ran.add() }
      }
      #expect(ran.now == 0, "its body ran \(ran.now) times, want 0")
    }
  }

  @Test(arguments: [Duration.seconds(Int64.max), .seconds(Int64.min)])
  func aLimitOfAnyLengthIsTaken(_ extreme: Duration) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      if extreme > .zero {
        #expect(
          try await db.read(within: extreme) { tx in try tx.rows("SELECT 1 AS \"x\"").count } == 1)
      } else {
        await #expect(throws: SQLiteError.timedOut(sql: nil, limit: extreme)) {
          try await db.read(within: extreme) { _ in }
        }
      }
    }
  }

  @Test func aLimitedReadCalledAfterCloseIsToldTheDatabaseIsClosed() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.closeWithEveryFileThere()
      await #expect(throws: SQLiteError.closed) {
        try await db.read(within: longerThanPatience) { _ in }
      }
    }
  }
}

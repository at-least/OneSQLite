import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct LimitTests {
  /// One reader, so the read after the limited one runs on its connection.
  @Test func aReaderStoppedAtALimitServesTheNextRead() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 1)
      let read = try await limitedRead(of: db) { tx, _, reached in
        reached()
        return try tx.rows(longCount).count
      }
      #expect(throws: SQLiteError.timedOut(sql: longCount.text, limit: read.limit)) {
        try read.result.get()
      }
      // written since: the stopped read's snapshot is gone too
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await rowCountOfT(in: db) == 1)
    }
  }

  /// With no timer, which would interrupt the statement and so stop it too: the limit has passed as the first row comes, and
  /// the look between two rows alone tells it.
  @Test func noFurtherRowComesOnceTheLimitPassedBetweenTwo() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "t.db").path, file: .madeIfMissing, busyTimeout: .seconds(1)
      )
      defer { connection.close() }
      let three = "VALUES (1), (2), (3)"
      let limit = ReadLimit(.zero)
      var rows = 0
      try connection.control("BEGIN DEFERRED", during: .beginRead)
      #expect(throws: SQLiteError.timedOut(sql: three, limit: .zero)) {
        try connection.limited(to: limit) {
          try connection.forEachRow(three, binding: [], pieces: [three], readOnly: true) { _ in
            rows += 1
          }
        }
      }
      #expect(rows == 1)
    }
  }

  /// What `work` gives as a call of the database on `connection`, while a thread stops the call's body again and again, from
  /// before it begins until all is over.
  private func interrupted<T: Sendable>(
    on connection: Connection, in frame: Lane.Frame = .none,
    _ work: @escaping @Sendable (Connection) throws -> T
  ) async throws -> T {
    let job = Job(work)
    let done = Counter()
    let interrupted = DispatchSemaphore(value: 0)
    let thread = Thread {
      while done.now == 0 {
        job.interrupt()
        interrupted.signal()
      }
    }
    defer { done.add() }
    thread.start()
    try await waitOffPool(
      for: interrupted,
      awaiting: "the thread that interrupted(on:in:_:) started to call interrupt() on its Job")
    return try await withCheckedThrowingContinuation { continuation in
      if job.arm(continuation) { job.run(on: connection, in: frame) }
    }
  }

  /// The limit itself is far off, so only an interrupt that reached the count ends it.
  @Test func aCountOfAWholeTableOneStepInSQLiteIsStopped() async throws {
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "t.db").path, file: .madeIfMissing, busyTimeout: .seconds(1)
      )
      defer { connection.close() }
      for sql in [
        "CREATE TABLE \"pages\" (\"b\" BLOB NOT NULL) STRICT",
        "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 4000) INSERT INTO \"pages\" SELECT zeroblob(3000) FROM \"c\"",
      ] { _ = try connection.execute(sql, binding: [], pieces: [sql]) }
      let limit = ReadLimit(.seconds(3600))
      let counting = "SELECT count(*) AS \"n\" FROM \"pages\""
      await #expect(throws: SQLiteError.timedOut(sql: counting, limit: limit.duration)) {
        try await interrupted(on: connection) { connection in
          try connection.limited(to: limit) {
            // the interrupting thread can be without a turn for a while, after its first interrupt too
            let deadline = DispatchTime.now() + patience
            while DispatchTime.now() < deadline {
              _ = try connection.rows(
                counting, binding: [], pieces: [counting], readOnly: true,
                atMostOne: true,
                oneColumn: true)
            }
          }
        }
      }
    }
  }

  /// The statements that follow a body on its connection are the package's own: one stopped halfway would leave the
  /// transaction open for the next call.
  @Test(arguments: [true, false])
  func anInterruptThatComesAfterItsBodyEndedStopsNoLaterStatement(_ bodyReturns: Bool) async throws
  {
    struct Thrown: Error {}
    try await withScratch { folder in
      let connection = try Connection(
        writing: folder.appending(path: "t.db").path, file: .madeIfMissing, busyTimeout: .seconds(1)
      )
      defer { connection.close() }
      let ran = Events()
      @Sendable func count(_ connection: Connection, for part: String) throws {
        let counting =
          "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 1000000) SELECT count(*) AS \"n\" FROM \"c\""
        let counted: Int64 = try connection.rows(
          counting, binding: [], pieces: [counting], readOnly: true, atMostOne: true,
          oneColumn: true)[0]["n"]
        ran.add("\(part) \(counted)")
      }
      @Sendable func countOrSay(_ connection: Connection, for part: String) {
        do { try count(connection, for: part) } catch { ran.add("\(part): \(error)") }
      }
      let frame = Lane.Frame(
        begin: { try count($0, for: "begin") }, commit: { try count($0, for: "commit") },
        undo: { countOrSay($0, for: "undo") }, end: { countOrSay($0, for: "end") })
      do {
        try await interrupted(on: connection, in: frame) { _ in if !bodyReturns { throw Thrown() } }
      } catch is Thrown {}
      #expect(
        ran.list == [
          "begin 1000000", bodyReturns ? "commit 1000000" : "undo 1000000", "end 1000000",
        ])
    }
  }
}

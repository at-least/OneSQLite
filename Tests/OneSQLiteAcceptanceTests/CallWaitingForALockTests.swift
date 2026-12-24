import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// Of a read, `WaitForALockTests` holds it: what makes one wait is another program in the middle of its reading of a log, which
/// takes SQLite's own C API.
@Suite(.timeLimit(.minutes(1))) struct CallWaitingForALockTests {
  @Test func aWriteThatWaitsForAnotherDatabasesWriteIsReturnedAndGoesOnOnceThatEnds() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let other = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist)
      let ran = Events()
      // the second time as the first: what the writer had told of the first says nothing any more
      for number in 1...2 {
        let latch = Latch()
        let holding = Task { try await other.write { _ in try latch.hold() } }
        defer { latch.release() }
        try await latch.waitEntered()
        let waiting = try await callWaitingForALock(onTheWriterOf: db) {
          try await db.write { tx in
            ran.add("the write \(number)")
            try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(number))")
            return number
          }
        }
        #expect(ran.list.count == number - 1, "the write that waits has run: \(ran.list)")
        latch.release()
        try await holding.value
        #expect(try await waiting.value == number)
      }
      #expect(try await rowCountOfT(in: db) == 2)
      await other.close()
      await db.close()
    }
  }

  @Test func aCallThatEndsAndWaitedForNoLockIsRefusedWithHowItEnded() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let ofAWrite = await #expect(throws: SQLiteTestingError.self) {
        _ = try await callWaitingForALock(onTheWriterOf: db) { try await db.read { _ in } }
      }
      #expect(
        ofAWrite?.description
          == "the call given to callWaitingForALock(onTheWriterOf:) ended and waited for no lock: have another connection hold the lock before, and until this has returned; open the database with a busyTimeout above zero, where it is \(Duration.seconds(10)); and give a read or a writeCopy(to:) to callWaitingForALock(onAReaderOf:). It returned"
      )
      let ofARead = await #expect(throws: SQLiteTestingError.self) {
        _ = try await callWaitingForALock(onAReaderOf: db) { throw SQLiteError.closed }
      }
      #expect(
        ofARead?.description
          == "the call given to callWaitingForALock(onAReaderOf:) ended and waited for no lock: have another connection hold the lock before, and until this has returned; open the database with a busyTimeout above zero, where it is \(Duration.seconds(10)); and give a write, a vacuum() or an emptyWriteAheadLog() to callWaitingForALock(onTheWriterOf:). It threw: \(SQLiteError.closed)"
      )
      await db.close()
    }
  }

  @Test func aDatabaseThatWaitsForNoLockIsRefusedAsBusyAndToldSo() async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      let db = try SQLiteDatabase(
        path: folder.appending(path: "test.db").path, file: .mustExist, busyTimeout: .zero)
      let latch = Latch()
      let holding = Task { try await made.write { _ in try latch.hold() } }
      defer { latch.release() }
      try await latch.waitEntered()
      let refused = await #expect(throws: SQLiteTestingError.self) {
        _ = try await callWaitingForALock(onTheWriterOf: db) { try await db.write { _ in } }
      }
      let said = refused?.description ?? "nothing"
      #expect(said.contains("where it is \(Duration.zero)"), "it says: \(said)")
      #expect(said.contains("It threw: "), "it says: \(said)")
      #expect(said.contains("database is locked"), "it says: \(said)")
      latch.release()
      try await holding.value
      await db.close()
      await made.close()
    }
  }

  @Test func aTestThatIsCancelledCancelsTheCall() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let began = Latch()
      let ended = Events()
      let test = Task {
        _ = try await callWaitingForALock(onTheWriterOf: db) {
          try await db.read { _ in try began.hold() }
          if Task.isCancelled { ended.add("cancelled") }
        }
      }
      try await began.waitEntered()
      test.cancel()
      await #expect(throws: CancellationError.self) { try await test.value }
      began.release()
      try await until({ ended.list == ["cancelled"] }, awaiting: "the end of the cancelled call")
      await db.close()
    }
  }
}

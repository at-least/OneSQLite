import CSQLite
import Foundation
import OneSQLiteTesting
import TestSupport
import Testing

@testable import OneSQLite

@Suite(.timeLimit(.minutes(1))) struct EmptyWriteAheadLogTests {
  private func busy(_ whatHeldTheLog: String, after busyTimeout: Duration) -> SQLiteError {
    .busy(
      SQLiteFailure(
        code: SQLITE_BUSY, extendedCode: SQLITE_BUSY, message: whatHeldTheLog, sql: "",
        step: .emptyWriteAheadLog, busyTimeout: busyTimeout))
  }

  /// `textToForget` stands in a row of its table `notes`, and in its log alone.
  private func databaseHoldingTheText(_ folder: URL, busyTimeout: Duration) async throws
    -> SQLiteDatabase
  {
    let db = try await freshDatabase(folder, readers: 1, busyTimeout: busyTimeout)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT) STRICT")
      try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
    }
    return db
  }

  private static let removing: SQL = "UPDATE \"notes\" SET \"body\" = NULL"

  /// A read older than the last write keeps the log from being copied whole, one as new keeps it from being cut.
  @Test(arguments: [false, true])
  func aLogAReadHoldsPastTheWaitIsNotEmptiedAndTheNextCallEmptiesIt(_ readIsNewest: Bool)
    async throws
  {
    try await withScratch { folder in
      let db = try await databaseHoldingTheText(folder, busyTimeout: .milliseconds(50))
      if readIsNewest { try await db.write { tx in try tx.execute(Self.removing) } }
      let reading = Latch()
      let read = Task { try await db.read { _ in try reading.hold() } }
      try await reading.waitEntered()
      if !readIsNewest { try await db.write { tx in try tx.execute(Self.removing) } }

      await #expect(
        throws: busy(
          "a read under way, of this database or of another connection, or another connection's write held the log for the whole wait of 0.05 seconds",
          after: .milliseconds(50)
        )
      ) { try await db.emptyWriteAheadLog() }
      #expect(
        try filesHolding(textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
          .contains("test.db-wal"))

      reading.release()
      try await read.value
      try await db.emptyWriteAheadLog()
      #expect(
        try filesHolding(textToForget, ofDatabaseAt: folder.appending(path: "test.db").path) == [])
      await db.close()
    }
  }

  /// What README says of a close and of the call before it: the emptying alone tells that the log was not copied.
  @Test func aLogThatAFullDiskKeepsFromTheFileIsToldByTheEmptyingAndLeftByTheClose() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let made = try await freshDatabase(folder)
      await made.close()
      let path = folder.appending(path: VFSByFileName.refusesTheCopyOfItsLog).path
      try FileManager.default.copyItem(
        atPath: folder.appending(path: "test.db").path, toPath: path)
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      let refused = await #expect(throws: SQLiteError.self) { try await db.emptyWriteAheadLog() }
      if case .failed(let failure) = refused {
        #expect(failure.code == SQLITE_FULL)
        #expect(failure.step == .emptyWriteAheadLog)
      } else {
        Issue.record(
          "emptyWriteAheadLog() threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
      }
      await db.close()
      #expect((FileManager.default.contents(atPath: path + "-wal")?.count ?? 0) > 0)
      let copy = folder.appending(path: "copy.db").path
      try FileManager.default.copyItem(atPath: path, toPath: copy)
      let copied = try SQLiteDatabase(path: copy, file: .mustExist)
      #expect(try await rowCountOfT(in: copied) == 0, "the row is in the log alone")
      await copied.close()
    }
  }

  @Test(arguments: ["BEGIN; SELECT count(*) FROM \"t\"", "BEGIN IMMEDIATE"])
  func aLogAnotherConnectionsTransactionHoldsIsEmptiedOnceItEnded(_ transaction: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await databaseHoldingTheText(folder, busyTimeout: .milliseconds(50))
      try await db.write { tx in try tx.execute(Self.removing) }
      let other = try unsafe otherConnection(
        folder.appending(path: "test.db").path, flags: SQLITE_OPEN_READWRITE, running: transaction)
      let refused = await #expect(throws: SQLiteError.self) { try await db.emptyWriteAheadLog() }
      unsafe sqlite3_close_v2(other)
      #expect(
        refused
          == busy(
            "a read under way, of this database or of another connection, or another connection's write held the log for the whole wait of 0.05 seconds",
            after: .milliseconds(50)
          ))
      try await db.emptyWriteAheadLog()
      #expect(
        try filesHolding(textToForget, ofDatabaseAt: folder.appending(path: "test.db").path) == [])
      await db.close()
    }
  }

  /// SQLite takes the lock of a checkpoint and then waits for the reads: the other connection's busy handler is called
  /// with that lock held. The wait of the database here is longer than the test's limit, so a call that waits fails it.
  @Test func aLogAnotherConnectionIsCopyingIsToldSoAtOnce() async throws {
    try await withScratch { folder in
      let db = try await databaseHoldingTheText(folder, busyTimeout: .seconds(120))
      let reading = Latch()
      let read = Task { try await db.read { _ in try reading.hold() } }
      try await reading.waitEntered()
      try await db.write { tx in try tx.execute(Self.removing) }
      let copying = Latch()
      let copied = DispatchSemaphore(value: 0)
      let path = folder.appending(path: "test.db").path
      let thread = Thread {
        defer { copied.signal() }
        guard
          let other = try? unsafe otherConnection(
            path, flags: SQLITE_OPEN_READWRITE, running: "SELECT count(*) FROM \"t\"")
        else { return }
        unsafe sqlite3_busy_handler(
          other,
          { latch, _ in
            guard let latch = unsafe latch else { return 0 }
            try? unsafe Unmanaged<Latch>.fromOpaque(latch).takeUnretainedValue().hold()
            return 0
          }, unsafe Unmanaged.passUnretained(copying).toOpaque())
        unsafe sqlite3_wal_checkpoint_v2(other, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        unsafe sqlite3_close_v2(other)
      }
      thread.start()
      try await copying.waitEntered()

      await #expect(
        throws: busy(
          "another connection was copying the log into the file, or recovering the log after a crash, which SQLite does not wait for",
          after: .seconds(120)
        )
      ) { try await db.emptyWriteAheadLog() }

      copying.release()
      try await waitOffPool(for: copied, awaiting: "the other connection to end its checkpoint")
      reading.release()
      try await read.value
      try await db.emptyWriteAheadLog()
      #expect(
        try filesHolding(textToForget, ofDatabaseAt: folder.appending(path: "test.db").path) == [])
      await db.close()
    }
  }

  /// Another connection's SQLITE_CHECKPOINT_NOOP, which copies nothing, says when the whole log is copied: from then on a
  /// read reads the file alone.
  @Test func aReadThatStartsOnceTheLogIsCopiedIsNotWaitedFor() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, readers: 2)
      let reading = Latch()
      let read = Task { try await db.read { _ in try reading.hold() } }
      try await reading.waitEntered()
      let other = try unsafe otherConnection(
        folder.appending(path: "test.db").path, flags: SQLITE_OPEN_READWRITE,
        running: "SELECT count(*) FROM \"t\"")
      defer { unsafe sqlite3_close_v2(other) }
      let emptying = Task { try await db.emptyWriteAheadLog() }
      try await until(
        {
          var frames: Int32 = 0
          var copied: Int32 = 0
          let code = unsafe sqlite3_wal_checkpoint_v2(
            other, "main", SQLITE_CHECKPOINT_NOOP, &frames, &copied)
          return code == SQLITE_OK && frames > 0 && copied == frames
        }, awaiting: "emptyWriteAheadLog() to copy the whole log while a read is under way")
      let readingLater = Latch()
      let laterRead = Task { try await db.read { _ in try readingLater.hold() } }
      try await readingLater.waitEntered()

      reading.release()
      try await read.value
      try await emptying.value

      readingLater.release()
      try await laterRead.value
      await db.close()
    }
  }

  /// A power cut would bring back a log whose cut is not synced, which no test can make: the order of the calls stands
  /// for it.
  @Test func theCutOfTheLogIsSynced() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let db = try SQLiteDatabase(
        path: folder.appending(path: VFSByFileName.notedLog).path, file: .mustBeNew, readers: 0,
        busyTimeout: .seconds(1))
      try await db.write { tx in try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER) STRICT") }
      try await db.emptyWriteAheadLog()
      let asked = VFSByFileName.askedOfTheLog.list
      #expect(
        asked.suffix(2) == ["cut to 0 bytes", "sync"],
        "SQLite's calls on the log, the last of them emptyWriteAheadLog()'s: \(asked), want them to end with the cut and its sync"
      )
      await db.close()
    }
  }

  /// A program calls it after each open. The open leaves no log of a file just made or just put in WAL, so nothing is there
  /// to empty: the call has SQLite make the log, finds it empty and throws nothing, and so again with the log there. That a
  /// log with bytes is emptied, the tests above hold.
  @Test(arguments: [SQLiteFile.mustBeNew, .mustExist])
  func aFileJustOpenedHasNoLogAndTheCallMakesAnEmptyOne(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "opened.db").path
      if file == .mustExist {
        unsafe sqlite3_close_v2(
          try otherConnection(
            path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            running:
              "PRAGMA journal_mode = DELETE; CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT"))
      }
      let db = try SQLiteDatabase(path: path, file: file)
      func log() -> Data? { FileManager.default.contents(atPath: path + "-wal") }
      #expect(log() == nil, "the open left a log: it may have bytes to empty")
      for call in 1...2 {
        try await db.emptyWriteAheadLog()
        #expect(log() == Data(), "after call \(call) of emptyWriteAheadLog()")
      }
      await db.close()
    }
  }

  /// SQLite's own checkpoint copies nothing in these two and answers SQLITE_OK, as the log of a file just made is not
  /// open yet.
  @Test func aFileJustMadeThatAnotherConnectionHoldsLockedWholeIsToldSo() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "locked.db").path
      let db = try SQLiteDatabase(
        path: path, file: .mustBeNew, readers: 0, busyTimeout: .milliseconds(50))
      let other = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE,
        running: "PRAGMA locking_mode = EXCLUSIVE; CREATE TABLE \"held\" (\"x\")")
      await #expect(
        throws: busy(
          "another connection held the whole file locked for the whole wait of 0.05 seconds",
          after: .milliseconds(50))
      ) { try await db.emptyWriteAheadLog() }
      unsafe sqlite3_close_v2(other)
      try await db.emptyWriteAheadLog()
      await db.close()
    }
  }

  @Test func aFileAnotherProgramTookOutOfWALIsToldSoAndNeverThatItsLogIsEmpty() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "taken.db").path
      let db = try SQLiteDatabase(
        path: path, file: .mustBeNew, readers: 0, busyTimeout: .milliseconds(50))
      unsafe sqlite3_close_v2(
        try otherConnection(
          path, flags: SQLITE_OPEN_READWRITE, running: "PRAGMA journal_mode = DELETE"))
      let refused = await #expect(throws: SQLiteError.self) { try await db.emptyWriteAheadLog() }
      let words = refused?.description ?? ""
      #expect(
        words
          == "SQLite failed (1): another program took the file out of WAL mode, so there is no log to empty, in emptyWriteAheadLog(): the log and the file may still hold what writes removed; end that program, then close this database and open it again",
        "emptyWriteAheadLog() of a file that is no longer in WAL mode says: \(words)")
      await db.close()
    }
  }

  @Test func aLogNotEmptiedIsToldWhatItMayHoldAndWhatToDo() {
    #expect(
      busy("H", after: .seconds(10)).description
        == "the write-ahead log was not emptied (5): H; what writes removed may still be read in the log and in the file, and no committed write is lost: call db.emptyWriteAheadLog() again once that has ended, and give a read that may last as long as that wait a shorter limit with db.read(within:)"
    )
  }
}

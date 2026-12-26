import CSQLite
import Foundation
import OneSQLiteTesting
import TestSupport
import Testing

@testable import OneSQLite

/// What a cancel and a read's limit do to a call that has its thread and waits there for another connection's lock. The
/// wait of the database is longer than a test's patience: a caller told only at its end is one that is never told.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct WaitForALockTests {
  private func database(_ folder: URL) throws -> (SQLiteDatabase, path: String) {
    let path = folder.appending(path: "test.db").path
    return (try SQLiteDatabase(path: path, file: .mustBeNew, busyTimeout: longerThanPatience), path)
  }

  enum Write: CaseIterable, Sendable {
    case write, writeWithoutForeignKeys

    func callAsFunction(
      _ db: SQLiteDatabase, _ body: @Sendable (SQLiteWriteTx) throws -> Void
    ) async throws {
      switch self {
      case .write: try await db.write(body)
      case .writeWithoutForeignKeys: try await db.writeWithoutForeignKeys(body)
      }
    }
  }

  @Test(arguments: Write.allCases)
  func aWriteCancelledWhileItWaitsForTheLockIsToldAtOnceAndItsBodyNeverRuns(_ write: Write)
    async throws
  {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute("CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\")) STRICT")
      }
      let holder = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE, running: "BEGIN IMMEDIATE")
      let ran = Events()
      let ended = DispatchSemaphore(value: 0)
      let cancelled = try await callWaitingForALock {
        defer { ended.signal() }
        try await write(db) { tx in
          ran.add("the cancelled write")
          try tx.execute("INSERT INTO \"p\" (\"id\") VALUES (1)")
        }
      }
      cancelled.cancel()
      await #expect(throws: Never.self) {
        try await waitOffPool(
          for: ended, awaiting: "the end of a cancelled write whose lock is still held")
      }
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      // on the same connection: in a transaction of its own, with the foreign keys enforced
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          ran.add("the next write")
          try tx.execute("INSERT INTO \"c\" (\"p\") VALUES (9)")
        }
      }
      guard case .constraint = refused else {
        Issue.record(
          "a write that breaks a reference, after the cancelled one, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(ran.list == ["the next write"])
      let rows: [Int64] = try await db.read { tx in try tx.values("SELECT \"id\" FROM \"p\"") }
      #expect(rows == [])
      try await db.closeWithEveryFileThere()
    }
  }

  /// Another connection that is in the middle of its recovery of the log, as one is that opens the database after a program
  /// was killed: the one thing that a read waits for once the database is open. It holds the locks that SQLite takes for it,
  /// and has written the first of the two copies of the index's header (https://sqlite.org/walformat.html, 2.1).
  @safe private struct Recovery {
    private let connection: OpaquePointer
    private let file: UnsafeMutablePointer<sqlite3_file>
    private let methods: UnsafePointer<sqlite3_io_methods>
    /// Those of the writer, the checkpoint and the recovery stand first.
    private static let lockCount: Int32 = 3

    init(ofTheLogOf path: String) throws {
      unsafe connection = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE, running: "SELECT count(*) FROM \"sqlite_schema\"")
      var open: UnsafeMutablePointer<sqlite3_file>?
      unsafe sqlite3_file_control(connection, "main", SQLITE_FCNTL_FILE_POINTER, &open)
      unsafe file = try #require(unsafe open)
      unsafe methods = try #require(unsafe file.pointee.pMethods)
      try #require(
        unsafe methods.pointee.xShmLock(
          file, 0, Self.lockCount, SQLITE_SHM_LOCK | SQLITE_SHM_EXCLUSIVE) == SQLITE_OK)
      var index: UnsafeMutableRawPointer?
      try #require(unsafe methods.pointee.xShmMap(file, 0, 32768, 0, &index) == SQLITE_OK)
      let counterOfChanges = unsafe try #require(unsafe index) + 8
      unsafe counterOfChanges.storeBytes(
        of: counterOfChanges.load(as: UInt32.self) &+ 1, as: UInt32.self)
    }

    /// As by the end of its program: the next connection to need the index recovers it.
    func end() {
      _ = unsafe methods.pointee.xShmLock(
        file, 0, Self.lockCount, SQLITE_SHM_UNLOCK | SQLITE_SHM_EXCLUSIVE)
      unsafe sqlite3_close_v2(connection)
    }
  }

  /// A read that waits for the lock before its limit is over, that limit, and what is signalled at its end. One whose limit
  /// passed before it came to the lock, as where the system gave its thread no turn for so long, is made again with twice the
  /// limit, until `patience` is over.
  private func readWaitingForALock(
    of db: SQLiteDatabase, _ body: @escaping @Sendable () -> Void
  ) async throws -> (read: Task<Void, any Error>, limit: Duration, ended: DispatchSemaphore) {
    let deadline = DispatchTime.now() + patience
    var next = Duration.seconds(1)
    while true {
      let limit = next
      let (timedOut, ended) = (Counter(), DispatchSemaphore(value: 0))
      let began = ContinuousClock.now
      do {
        let read = try await callWaitingForALock {
          defer { ended.signal() }
          do { try await db.read(within: limit) { _ in body() } } catch {
            if case SQLiteError.timedOut = error { timedOut.add() }
            throw error
          }
        }
        return (read, limit, ended)
      } catch let neverWaited as SQLiteTestingError {
        guard timedOut.now == 1, ContinuousClock.now - began >= limit,
          DispatchTime.now() < deadline
        else { throw neverWaited }
      }
      next = limit * 2
    }
  }

  @Test func aReadWhoseLimitPassesWhileItWaitsForTheLockIsToldThenAndItsBodyNeverRuns()
    async throws
  {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let ran = Counter()
      let (limited, limit, ended) = try await readWaitingForALock(of: db) { ran.add() }
      await #expect(throws: Never.self) {
        try await waitOffPool(
          for: ended, awaiting: "the end of a read past its limit whose lock is still held")
      }
      recovery.end()
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: limit)) {
        try await limited.value
      }
      // on the same reader
      let tables: [String] = try await db.read { tx in
        try tx.values("SELECT \"name\" FROM \"sqlite_schema\"")
      }
      #expect(tables == [])
      #expect(ran.now == 0, "the read's body ran \(ran.now) times, want 0")
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aReadCancelledWhileItWaitsForTheLockIsToldAtOnceAndItsBodyNeverRuns() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let cancelled = try await callWaitingForALock {
        defer { ended.signal() }
        try await db.read { _ in ran.add() }
      }
      cancelled.cancel()
      await #expect(throws: Never.self) {
        try await waitOffPool(
          for: ended, awaiting: "the end of a cancelled read whose lock is still held")
      }
      recovery.end()
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      let tables: [String] = try await db.read { tx in
        try tx.values("SELECT \"name\" FROM \"sqlite_schema\"")
      }
      #expect(tables == [])
      #expect(ran.now == 0, "the read's body ran \(ran.now) times, want 0")
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite has one handler for each connection, and each read here has a reader of its own, as those before it wait still.
  @Test func eachReaderTellsThatItWaitsForALock() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      var reads: [Task<Void, any Error>] = []
      for _ in 0..<db.readerCount {
        reads.append(try await callWaitingForALock { try await db.read { _ in } })
      }
      recovery.end()
      for read in reads { try await read.value }
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func theWaitOfAnOpenIsNoCallOfADatabase() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let wait = Duration.milliseconds(50)
      let refused = await #expect(throws: SQLiteTestingError.self) {
        _ = try await callWaitingForALock {
          _ = try SQLiteDatabase(path: path, file: .mustExist, busyTimeout: wait)
        }
      }
      let said = refused?.description ?? "nothing"
      #expect(said.contains("no call of a SQLiteDatabase was seen in it"), "it says: \(said)")
      #expect(said.contains("for the whole wait of \(wait)"), "it says: \(said)")
      recovery.end()
      try await db.closeWithEveryFileThere()
    }
  }

  /// A wait of 300 milliseconds has more than ten pauses. The call after it has no listener, and none is told of its wait.
  @Test func oneWaitIsToldOnceAndThatOfALaterCallNotAtAll() async throws {
    try await withScratch { folder in
      let (made, path) = try database(folder)
      let db = try SQLiteDatabase(
        path: path, file: .mustExist, busyTimeout: .milliseconds(300))
      let holder = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE, running: "BEGIN IMMEDIATE")
      let told = Events()
      let listener = LockWaitListener(
        aCallIsMade: { told.add("a call") }, itWaits: { told.add("it waits") })
      let write: @Sendable () async -> Void = {
        await #expect(throws: SQLiteError.self) { try await db.write { _ in } }
      }
      await LockWaitListener.$ofThisTask.withValue(listener) { await write() }
      #expect(told.list == ["a call", "it waits"])
      // one that is seen and does not wait, right before one that waits and is not seen
      try await LockWaitListener.$ofThisTask.withValue(listener) { _ = try await db.pagesWritten() }
      await write()
      #expect(told.list == ["a call", "it waits", "a call"])
      unsafe sqlite3_close_v2(holder)
      try await db.closeWithEveryFileThere()
      try await made.closeWithEveryFileThere()
    }
  }

  enum WholeFile: CaseIterable, Sendable {
    case vacuum, emptyWriteAheadLog

    func callAsFunction(_ db: SQLiteDatabase) async throws {
      switch self {
      case .vacuum: try await db.vacuum()
      case .emptyWriteAheadLog: try await db.emptyWriteAheadLog()
      }
    }
  }

  /// Each waits and works inside one call of SQLite's, so nothing tells the package when the wait is over: a caller told of
  /// its cancel meanwhile would take for undone what is then done.
  @Test(arguments: WholeFile.allCases)
  func aCancelledVacuumOrEmptyingThatWaitsForTheLockGoesOnAndItsCallerIsToldOfItsEnd(
    _ call: WholeFile
  ) async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      try await db.write { tx in try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER) STRICT") }
      let holder = try unsafe otherConnection(
        path, flags: SQLITE_OPEN_READWRITE, running: "BEGIN IMMEDIATE")
      let cancelled = try await callWaitingForALock { try await call(db) }
      cancelled.cancel()
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: Never.self) { try await cancelled.value }
      try await db.closeWithEveryFileThere()
    }
  }

  /// As README says at the open: it holds the write lock as it asks whether it can write, and a wait is the way out for the other program.
  /// The act runs while it holds the lock, on the open's own thread, and returns once the other has met it.
  @Test(.timeLimit(.minutes(testLimitInMinutes)), arguments: [false, true])
  func aConnectionThatWaitsForNoLockMeetsTheOneOfAnOpenAndOneThatWaitsWritesAfterIt(
    _ itWaits: Bool
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      try await freshDatabase(folder).closeWithEveryFileThere()
      let path = folder.appending(path: VFSByFileName.actedOnOnceItHoldsTheWriteLock).path
      try FileManager.default.moveItem(atPath: folder.appending(path: "test.db").path, toPath: path)
      // it has the log and the `-shm` file open, so that no lock is taken for their making
      let other = try unsafe Handover(
        otherConnection(
          path, flags: SQLITE_OPEN_READWRITE, running: "SELECT * FROM \"t\""))
      let hasMetTheLock = DispatchSemaphore(value: 0)
      let hasEnded = DispatchSemaphore(value: 0)
      let codes = Events()
      VFSByFileName.once(in: folder) {
        Thread {
          defer { hasEnded.signal() }
          guard let other = unsafe other.take() else { return }
          defer { unsafe sqlite3_close_v2(other) }
          if itWaits {
            unsafe sqlite3_busy_handler(
              other,
              { semaphore, tries in
                guard let semaphore = unsafe semaphore else { return 0 }
                if tries == 0 {
                  unsafe Unmanaged<DispatchSemaphore>.fromOpaque(semaphore).takeUnretainedValue()
                    .signal()
                }
                pause(.milliseconds(1))
                return 1
              }, unsafe Unmanaged.passUnretained(hasMetTheLock).toOpaque())
          }
          codes.add(
            "\(unsafe sqlite3_exec(other, "INSERT INTO \"t\" VALUES (7)", nil, nil, nil))")
          if !itWaits { hasMetTheLock.signal() }
        }.start()
        return hasMetTheLock.wait(timeout: .now() + patience) == .success
          ? SQLITE_OK : SQLITE_IOERR
      }
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      try await waitOffPool(for: hasEnded, awaiting: "the end of the other connection's write")
      #expect(codes.list == ["\(itWaits ? SQLITE_OK : SQLITE_BUSY)"])
      #expect(try await rowCountOfT(in: db) == (itWaits ? 1 : 0))
      try await db.closeWithEveryFileThere()
    }
  }
}

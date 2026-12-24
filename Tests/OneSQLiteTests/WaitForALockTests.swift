import CSQLite
import Foundation
import OneSQLiteTesting
import Synchronization
import TestSupport
import Testing

@testable import OneSQLite

/// What a cancel and a read's limit do to a call that has its thread and waits there for another connection's lock. The
/// wait of the database is longer than a test's patience: a caller told only at its end is one that is never told.
@Suite(.timeLimit(.minutes(1))) struct WaitForALockTests {
  private func database(_ folder: URL) throws -> (SQLiteDatabase, path: String) {
    let path = folder.appending(path: "test.db").path
    return (try SQLiteDatabase(path: path, file: .mustBeNew, busyTimeout: .seconds(120)), path)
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
      let cancelled = try await callWaitingForALock(onTheWriterOf: db) {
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
      await db.close()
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

  @Test func aReadWhoseLimitPassesWhileItWaitsForTheLockIsToldThenAndItsBodyNeverRuns()
    async throws
  {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let ran = Counter()
      // `callWaitingForALock` throws where the read does not reach the lock within it, and the wait for its end lasts longer
      let limit = Duration.seconds(12)
      let ended = DispatchSemaphore(value: 0)
      let limited = try await callWaitingForALock(onAReaderOf: db) {
        defer { ended.signal() }
        try await db.read(within: limit) { _ in ran.add() }
      }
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
      await db.close()
    }
  }

  @Test func aReadCancelledWhileItWaitsForTheLockIsToldAtOnceAndItsBodyNeverRuns() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let ran = Counter()
      let ended = DispatchSemaphore(value: 0)
      let cancelled = try await callWaitingForALock(onAReaderOf: db) {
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
      await db.close()
    }
  }

  /// SQLite has one handler for each connection, and which of them takes a read is not known.
  @Test func eachReaderTellsThatItWaitsForALock() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let recovery = try Recovery(ofTheLogOf: path)
      let threads = Mutex<Set<ObjectIdentifier>>([])
      try await db.tellWaits(for: .readers) {
        let thread = ObjectIdentifier(Thread.current)
        _ = threads.withLock { $0.insert(thread) }
      }
      let reads = (0..<db.readerCount).map { _ in Task { try await db.read { _ in } } }
      defer { for read in reads { read.cancel() } }
      try await until(
        { threads.withLock { $0.count } == db.readerCount },
        awaiting: "each reader to tell that it waits for the lock")
      recovery.end()
      for read in reads { try await read.value }
      await db.close()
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
      let cancelled = try await callWaitingForALock(onTheWriterOf: db) { try await call(db) }
      cancelled.cancel()
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: Never.self) { try await cancelled.value }
      await db.close()
    }
  }
}

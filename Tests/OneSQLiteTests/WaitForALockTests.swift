import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// What a cancel and a read's limit do to a call that has its thread and waits there for another connection's lock. The
/// wait of the database is longer than a test's patience: a caller told only at its end is one that is never told.
@Suite(.timeLimit(.minutes(1))) struct WaitForALockTests {
  private func database(_ folder: URL) throws -> (SQLiteDatabase, path: String) {
    try requireVFSByFileName()
    let path = folder.appending(path: VFSByFileName.itsRefusedLocksAreCounted).path
    return (
      try SQLiteDatabase(path: path, file: .mustBeNew, readers: 1, busyTimeout: .seconds(120)),
      path
    )
  }

  /// `call`, once SQLite was refused the lock that it needs.
  private func waiting<T: Sendable>(
    in folder: URL, _ call: @escaping @Sendable () async throws -> T
  ) async throws -> (Task<T, any Error>, ended: DispatchSemaphore) {
    let before = VFSByFileName.refusedLocks(in: folder)
    let ended = DispatchSemaphore(value: 0)
    let task = Task {
      defer { ended.signal() }
      return try await call()
    }
    try await until(
      { VFSByFileName.refusedLocks(in: folder) > before },
      awaiting: "SQLite to be refused the lock that the other connection holds")
    return (task, ended)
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
      let (cancelled, ended) = try await waiting(in: folder) {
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

  /// A database that no statement of the readers' has read yet: another connection can lock its file whole.
  private func lockedWhole(_ path: String) throws -> OpaquePointer {
    try unsafe otherConnection(
      path, flags: SQLITE_OPEN_READWRITE,
      running: "PRAGMA locking_mode = EXCLUSIVE; CREATE TABLE \"held\" (\"x\")")
  }

  @Test func aReadWhoseLimitPassesWhileItWaitsForTheLockIsToldThenAndItsBodyNeverRuns()
    async throws
  {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let holder = try unsafe lockedWhole(path)
      let ran = Counter()
      // `waiting` throws where the read does not reach the lock within it, and the wait for its end lasts longer
      let limit = Duration.seconds(12)
      let (limited, ended) = try await waiting(in: folder) {
        try await db.read(within: limit) { _ in ran.add() }
      }
      await #expect(throws: Never.self) {
        try await waitOffPool(
          for: ended, awaiting: "the end of a read past its limit whose lock is still held")
      }
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: SQLiteError.timedOut(sql: nil, limit: limit)) {
        try await limited.value
      }
      // on the same reader
      let tables: [String] = try await db.read { tx in
        try tx.values("SELECT \"name\" FROM \"sqlite_schema\"")
      }
      #expect(tables == ["held"])
      #expect(ran.now == 0, "the read's body ran \(ran.now) times, want 0")
      await db.close()
    }
  }

  @Test func aReadCancelledWhileItWaitsForTheLockIsToldAtOnceAndItsBodyNeverRuns() async throws {
    try await withScratch { folder in
      let (db, path) = try database(folder)
      let holder = try unsafe lockedWhole(path)
      let ran = Counter()
      let (cancelled, ended) = try await waiting(in: folder) {
        try await db.read { _ in ran.add() }
      }
      cancelled.cancel()
      await #expect(throws: Never.self) {
        try await waitOffPool(
          for: ended, awaiting: "the end of a cancelled read whose lock is still held")
      }
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      let tables: [String] = try await db.read { tx in
        try tx.values("SELECT \"name\" FROM \"sqlite_schema\"")
      }
      #expect(tables == ["held"])
      #expect(ran.now == 0, "the read's body ran \(ran.now) times, want 0")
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
      let (cancelled, _) = try await waiting(in: folder) { try await call(db) }
      cancelled.cancel()
      unsafe sqlite3_close_v2(holder)
      await #expect(throws: Never.self) { try await cancelled.value }
      await db.close()
    }
  }
}

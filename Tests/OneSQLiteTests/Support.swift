import CSQLite
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import OneSQLite

/// Thrown by `otherConnection` where SQLite refused its open or its SQL.
struct SQLiteSaid: Error, CustomStringConvertible {
  let call: String
  let code: Int32
  let message: String
  let file: String
  let line: Int
  var description: String {
    "otherConnection(_:flags:running:), called at \(file):\(line): SQLite answered \(call) with code \(code), \(message), wanted SQLITE_OK (0): "
      + "correct the path, the flags or the SQL given there, or what already holds the file"
  }
}

/// One value given from the call that made it to the one that takes it, which alone has it then: the first `take` gives it, a
/// later one nil. For a connection that an act of `VFSByFileName` opens and the test closes.
final class Handover<Value>: Sendable {
  private let held: Mutex<Value?>

  init(_ value: sending Value) { held = Mutex(value) }

  func take() -> sending Value? {
    held.withLock { value in
      let taken = value
      value = nil
      return taken
    }
  }
}

/// Opens the file at `path` through SQLite's C API, beside any connection of the package, and runs `sql` on it. The
/// connection returned holds what `sql` left open (a lock, a transaction) until the caller closes it with
/// `sqlite3_close_v2`.
func otherConnection(
  _ path: String, flags: Int32, running sql: String, file: String = #fileID, line: Int = #line
) throws -> OpaquePointer {
  var opened: OpaquePointer?
  let code = unsafe sqlite3_open_v2(path, &opened, flags, nil)
  guard code == SQLITE_OK, let opened = unsafe opened else {
    let said = unsafe SQLiteSaid(
      call: "sqlite3_open_v2 of \(path) with flags \(flags)", code: code,
      message: String(cString: sqlite3_errmsg(opened)), file: file, line: line)
    unsafe sqlite3_close_v2(opened)
    throw said
  }
  let ran = unsafe sqlite3_exec(opened, sql, nil, nil, nil)
  guard ran == SQLITE_OK else {
    let said = unsafe SQLiteSaid(
      call: "sqlite3_exec on \(path) of \(sql)", code: ran,
      message: String(cString: sqlite3_errmsg(opened)), file: file, line: line)
    unsafe sqlite3_close_v2(opened)
    throw said
  }
  return unsafe opened
}

/// TestSupport's `freshDatabase(_:)` with a count of readers, which only the package's internal init takes, and a wait.
func freshDatabase(
  _ folder: URL, readers: Int, busyTimeout: Duration = SQLiteDatabase.busyTimeoutLeftOut
) async throws -> SQLiteDatabase {
  let db = try SQLiteDatabase(
    path: folder.appending(path: "test.db").path, file: .mustBeNew, readers: readers,
    busyTimeout: busyTimeout)
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

/// A database of one row, `x`, as a program that was killed leaves it: the row is in its log alone.
func killedDatabase(_ name: String, holding x: Int, in folder: URL) async throws -> String {
  let (open, path) = (
    folder.appending(path: name + ".open").path, folder.appending(path: name).path
  )
  let db = try SQLiteDatabase(path: open, file: .mustBeNew)
  try await db.write { tx in try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  try await db.emptyWriteAheadLog()
  try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
  for end in ["", "-wal"] {
    try FileManager.default.copyItem(atPath: open + end, toPath: path + end)
  }
  try await db.closeWithEveryFileThere()
  return path
}

func requireVFSByFileName() throws {
  try #require(
    VFSByFileName.isInstalledByFirstRead,
    "SQLite's default VFS is not VFSByFileName, want it registered: see in VFSByFileName.swift whether sqlite3_vfs_find found \"unix\", and what sqlite3_vfs_register returned"
  )
}

/// What a real first start leaves which is ended after page 1 is in the file and before the journal is deleted.
func firstStartCutShort(_ folder: URL) async throws -> VFSByFileName.FirstStart {
  try requireVFSByFileName()
  let db = try SQLiteDatabase(
    path: folder.appending(path: VFSByFileName.firstStart).path, file: .madeIfMissing)
  try await db.closeWithEveryFileThere()
  return try #require(
    VFSByFileName.firstStart(in: folder),
    "SQLite deleted no journal beside \(VFSByFileName.firstStart) as it made the database, want the one of the write of page 1: look at how the SQLite carried puts a new file in WAL"
  )
}

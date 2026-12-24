import CSQLite
import Foundation
import OneSQLite
import Synchronization

/// A file that SQLite keeps beside a database's own while it is open.
public enum SQLiteFileBeside: Hashable, Sendable {
  /// The `-wal` file, with the last writes.
  case log
  /// The `-shm` file, which holds no row.
  case sharedMemory
}

/// For a test: runs `body`, and deletes the log or the `-shm` file of the database at `path` in the middle of the first
/// `SQLiteDatabase` that `body` opens there, as another program can at that moment. That open is then refused with
/// `SQLiteError.cannotOpen`, always, and for the log its failure has a `lostLog`: so a test sees what a program makes of it.
///
///     let shown = try await losing(.log, duringTheOpenOf: path) { await program.start() }
///
/// The file is deleted once the open's writer has it open and before its first reader opens the database. A second open in
/// `body` loses nothing. The first thing that `body` opens at `path` is that `SQLiteDatabase`, and no other connection has the
/// database open, in this process or in another, as it would lose the file too.
///
/// Returns or throws what `body` does. Where `body` opened no database at `path` it throws `SQLiteTestingError`, as it does where
/// another call of this for the same path is under way.
///
/// From its first call on, SQLite opens each file of this process through a layer of OneSQLiteTesting's, which hands every
/// other call on as it is.
nonisolated(nonsending) public func losing<T>(
  _ lost: SQLiteFileBeside, duringTheOpenOf path: String,
  _ body: nonisolated(nonsending) () async throws -> T
) async throws -> T {
  guard !path.isEmpty, !path.utf8.contains(0), let file = FileLayer.resolved(path) else {
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) was given the path \(path.debugDescription), of which SQLite makes the name of no file: give the path that the program opens its database at"
    )
  }
  guard isInstalledByFirstRead, let layer = unsafe sqlite3_vfs_find(nil),
    unsafe String(cString: layer.pointee.zName) == layersName
  else {
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) is not SQLite's layer over the file system in this process, as SQLite refused it or another was made the default since: make no other the default (sqlite3_vfs_register) in a test that calls this"
    )
  }
  let isFirst = plans.withLock { plans in
    guard plans[file] == nil else { return false }
    plans[file] = Plan(lost: lost)
    return true
  }
  guard isFirst else {
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) was called for `\(path)` while another call of it for that path was under way: give each test a database of its own"
    )
  }
  let result: Result<T, any Error>
  do { result = .success(try await body()) } catch { result = .failure(error) }
  let outcome = plans.withLock { $0.removeValue(forKey: file)?.outcome }
  switch outcome {
  case .deleted: return try result.get()
  case .refused(let reason):
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) could not delete the file beside `\(path)`: \(unsafe String(cString: strerror(reason))): the database must be opened by a SQLiteDatabase first, and this process be allowed to delete in its folder"
    )
  case nil:
    let end =
      switch result {
      case .success: "returned"
      case .failure(let error): "threw: \(error)"
      }
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) deleted nothing, as its body opened no SQLiteDatabase at `\(path)`, or one whose open ended before its first reader: open the database inside the body, at that path. The body \(end)"
    )
  }
}

private struct Plan {
  enum Outcome {
    case deleted
    /// By the system, for this errno.
    case refused(Int32)
  }

  let lost: SQLiteFileBeside
  /// The writer of an open is the first to open the database's file, and its readers come after it.
  var isOpenedOnce = false
  var outcome: Outcome?
}

/// By the path of the database's file as SQLite opens it, and the 0 that ends it.
// one-owner: synchronous-caller: SQLite calls xOpen of its VFS from the thread that opens a database, gives it no context of the caller's, and waits for its answer
private let plans = Mutex<[[CChar]: Plan]>([:])

private func actBeforeAnOpen(ofTheDatabaseAt file: [CChar]) {
  plans.withLock { plans in
    guard var plan = plans[file], plan.outcome == nil else { return }
    if plan.isOpenedOnce {
      let end = plan.lost == .log ? "-wal" : "-shm"
      let code = unsafe unlink(file.dropLast() + Array(end.utf8CString))
      plan.outcome = code == 0 ? .deleted : .refused(errno)
    }
    plan.isOpenedOnce = true
    plans[file] = plan
  }
}

private let layersName = "onesqlite-testing-losing"

/// SQLite's own layer, as it was before this one.
nonisolated(unsafe) private let layerBefore: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find(nil)

/// The first read makes the layer the default of the whole process, for good: a connection keeps the one it was opened by, so
/// none may go.
private let isInstalledByFirstRead: Bool = {
  guard let standard = unsafe layerBefore else { return false }
  let layer = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
  unsafe layer.initialize(to: standard.pointee)
  unsafe layer.pointee.pNext = nil
  unsafe layer.pointee.zName = unsafe UnsafePointer(strdup(layersName))
  unsafe layer.pointee.xOpen = { _, name, file, flags, flagsOpened in
    guard let standard = unsafe layerBefore, let open = unsafe standard.pointee.xOpen else {
      return SQLITE_CANTOPEN
    }
    if flags & SQLITE_OPEN_MAIN_DB != 0, let name = unsafe name {
      unsafe actBeforeAnOpen(
        ofTheDatabaseAt: Array(UnsafeBufferPointer(start: name, count: strlen(name) + 1)))
    }
    return unsafe open(standard, name, file, flags, flagsOpened)
  }
  return unsafe sqlite3_vfs_register(layer, 1) == SQLITE_OK
}()

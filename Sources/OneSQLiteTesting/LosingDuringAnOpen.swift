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

/// For a test: runs `body`, and deletes the log or the `-shm` file of the database at `path` in the middle of a
/// `SQLiteDatabase` that `body` opens there, as another program can at that moment. That open is then refused with
/// `SQLiteError.cannotOpen`, always, whose failure has `filesChangedDuringTheOpen`, and for the log a `lostLog` too: so a test
/// sees what a program makes of it, as that it opens nothing at `path` again by itself.
///
///     let shown = try await losing(.log, duringTheOpenOf: path) { await program.start() }
///
/// The file is deleted once the open's writer has it open and before its first reader opens the database, in the first
/// open that comes so far: one refused before, as where no file or no database is at `path`, loses nothing, and neither does any
/// after it. No other connection has the database open meanwhile, in this process or in another, as it would lose the file too.
///
/// The one moment stands for all: a log or a `-shm` file that goes at another one, once the open's writer has it open and before the
/// last reader has read by it, refuses the open with the same error, equal by every value and in its words with the link to
/// README's steps. That holds before the writer has noted which files it has open too, as the test
/// `aFileThatGoesBeforeTheWriterHasNotedItRefusesTheOpenByTheSameErrorAsLosing` of this package shows, and so this has no
/// argument for the moment. One that goes later refuses none, and `lostFiles()` tells it.
///
/// Returns or throws what `body` does. Where `body` opened no database at `path` it throws `SQLiteTestingError`, as it does where
/// another call of this for the same path is under way.
///
/// From its first call on, SQLite opens each file of this process through a layer of OneSQLiteTesting's, which hands every
/// call on as it is.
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
    guard plans.byPath[file] == nil else { return false }
    plans.byPath[file] = Plan(lost: lost)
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
  let outcome = plans.withLock { $0.byPath.removeValue(forKey: file)?.outcome }
  switch outcome {
  case .deleted: return try result.get()
  case .refused(let reason):
    throw SQLiteTestingError(
      description:
        "losing(_:duringTheOpenOf:) could not delete the file beside `\(path)`: \(unsafe String(cString: strerror(reason))): let no other connection open the database in the body before that open, let this process delete in that folder, and let nothing else delete the file while the body runs"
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
  /// The database's files that SQLite has open since, by the address of each. The writer of an open has its file open still,
  /// and the log, as its first reader comes; one that is refused closes it, so that the next writer finds none here.
  var openFiles: Set<UInt> = []
  var outcome: Outcome?
}

private struct Plans {
  /// Of a database's file opened under a plan: it can be closed when the plan is long gone.
  @safe struct OpenFile: Sendable {
    let path: [CChar]
    nonisolated(unsafe) let methods: UnsafePointer<sqlite3_io_methods>
  }

  /// By the path of the database's file as SQLite opens it, and the 0 that ends it.
  var byPath: [[CChar]: Plan] = [:]
  var openFiles: [UInt: OpenFile] = [:]
}

// one-owner: synchronous-caller: SQLite calls xOpen of its VFS from the thread that opens a database, and xClose of a file's methods from the one that closes it, gives neither a context of the caller's, and waits for their answers
private let plans = Mutex(Plans())

private func actBeforeAnOpen(ofTheDatabaseAt path: [CChar]) {
  plans.withLock { plans in
    guard let plan = plans.byPath[path], plan.outcome == nil, !plan.openFiles.isEmpty else {
      return
    }
    let end = plan.lost == .log ? "-wal" : "-shm"
    let code = unsafe unlink(FileLayer.path(end, beside: path))
    plans.byPath[path]?.outcome = code == 0 ? .deleted : .refused(errno)
  }
}

/// Has `file`, just opened, tell of its close, where a plan is for its path.
private func noteTheOpen(
  of file: UnsafeMutablePointer<sqlite3_file>, ofTheDatabaseAt path: [CChar]
) {
  guard let methods = unsafe file.pointee.pMethods else { return }
  let address = UInt(bitPattern: file)
  let isPlanned = plans.withLock { plans in
    guard plans.byPath[path]?.openFiles.insert(address) != nil else { return false }
    plans.openFiles[address] = unsafe Plans.OpenFile(path: path, methods: methods)
    return true
  }
  guard isPlanned else { return }
  let telling = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe telling.initialize(to: methods.pointee)
  unsafe telling.pointee.xClose = { file in
    let address = UInt(bitPattern: file)
    let closed = plans.withLock { plans in
      let closed = plans.openFiles.removeValue(forKey: address)
      if let closed { plans.byPath[closed.path]?.openFiles.remove(address) }
      return closed
    }
    guard let file = unsafe file, let closed else {
      fatalError(
        "a fault of OneSQLiteTesting: SQLite closed a file by the methods of losing(_:duringTheOpenOf:) that it had not noted; look at noteTheOpen(of:ofTheDatabaseAt:), which gives a file these methods and notes it"
      )
    }
    let telling = unsafe file.pointee.pMethods
    unsafe file.pointee.pMethods = unsafe closed.methods
    unsafe telling?.deallocate()
    return unsafe closed.methods.pointee.xClose(file)
  }
  unsafe file.pointee.pMethods = unsafe UnsafePointer(telling)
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
    guard flags & SQLITE_OPEN_MAIN_DB != 0, let name = unsafe name else {
      return unsafe open(standard, name, file, flags, flagsOpened)
    }
    let path = unsafe Array(UnsafeBufferPointer(start: name, count: strlen(name) + 1))
    actBeforeAnOpen(ofTheDatabaseAt: path)
    let code = unsafe open(standard, name, file, flags, flagsOpened)
    if code == SQLITE_OK, let file = unsafe file {
      unsafe noteTheOpen(of: file, ofTheDatabaseAt: path)
    }
    return code
  }
  return unsafe sqlite3_vfs_register(layer, 1) == SQLITE_OK
}()

import CSQLite
import Foundation
import Synchronization
import TestSupport

/// A VFS (SQLite's layer over the file system) that treats the files named below apart and opens every other through
/// "unix". `Connection.init` names no VFS, so this one is made the process's default.
enum VFSByFileName {
  /// Opened through "unix-dotfile", which has no shared memory: SQLite keeps a file out of WAL only where it was opened
  /// without it.
  static let withoutSharedMemory = "no-shared-memory.db"
  /// Opened three times, and refused after.
  static let refusedFromItsFourthOpen = "refused-from-its-fourth-open.db"
  /// The opens of `refusedFromItsFourthOpen`, those refused included, by the name of its folder: SQLite follows the links
  /// in the path it is given.
  private static let opensOfTheRefused = Mutex<[String: Int]>([:])

  static func opensOfTheRefused(in folder: URL) -> Int {
    opensOfTheRefused.withLock { $0[folder.lastPathComponent, default: 0] }
  }

  private static func countAnOpenOfTheRefused(_ path: String) -> Int {
    let folder = URL(filePath: path).deletingLastPathComponent().lastPathComponent
    return opensOfTheRefused.withLock {
      $0[folder, default: 0] += 1
      return $0[folder, default: 0]
    }
  }

  /// Deleted once SQLite has opened it, as by another process at that moment.
  static let deletedOnceOpened = "deleted-once-opened.db"

  /// What SQLite asks of its log's file, a cut or a sync, is noted in `askedOfTheLog` and done: for one test alone.
  static let notedLog = "noted-log.db"
  static let askedOfTheLog = Events()

  /// The first read registers the VFS as the default of the whole test process, for good. False where SQLite has no VFS
  /// named "unix", or refused to register this one.
  static let isInstalledByFirstRead: Bool = {
    guard let standard = unsafe posix else { return false }
    let byName = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
    unsafe byName.initialize(to: standard.pointee)
    unsafe byName.pointee.pNext = nil
    unsafe byName.pointee.zName = unsafe UnsafePointer(strdup("unix-by-file-name"))
    unsafe byName.pointee.xOpen = { _, name, file, flags, flagsOpened in
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      if path.hasSuffix(VFSByFileName.refusedFromItsFourthOpen),
        VFSByFileName.countAnOpenOfTheRefused(path) > 3
      {
        // SQLite closes a file whose methods are set, though its open failed
        unsafe file?.pointee.pMethods = nil
        // as where the process may open no more files: the package tells a missing file by this number
        errno = EMFILE
        return SQLITE_CANTOPEN
      }
      let isWithoutSharedMemory = path.hasSuffix(VFSByFileName.withoutSharedMemory)
      guard let vfs = unsafe isWithoutSharedMemory ? dotfile : posix,
        let open = unsafe vfs.pointee.xOpen
      else { return SQLITE_CANTOPEN }
      let code = unsafe open(vfs, name, file, flags, flagsOpened)
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.deletedOnceOpened) {
        _ = unsafe unlink(path)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.notedLog + "-wal"), let file = unsafe file
      {
        unsafe file.pointee.pMethods = unsafe notingMethods(as: file.pointee.pMethods)
      }
      return code
    }
    return unsafe sqlite3_vfs_register(byName, 1) == SQLITE_OK
  }()
}

/// Where `notingMethods(as:)` keeps the methods it was given, for one connection alone.
nonisolated(unsafe) private let methodsNoted: UnsafeMutablePointer<sqlite3_io_methods> =
  .allocate(capacity: 1)

private func notingMethods(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  unsafe methodsNoted.initialize(to: methods.pointee)
  let noting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe noting.initialize(to: methods.pointee)
  unsafe noting.pointee.xTruncate = { file, size in
    VFSByFileName.askedOfTheLog.add("cut to \(size) bytes")
    return unsafe methodsNoted.pointee.xTruncate(file, size)
  }
  unsafe noting.pointee.xSync = { file, flags in
    VFSByFileName.askedOfTheLog.add("sync")
    return unsafe methodsNoted.pointee.xSync(file, flags)
  }
  return unsafe UnsafePointer(noting)
}

nonisolated(unsafe) private let posix: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix-dotfile")

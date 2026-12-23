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
    let folder = folderName(path)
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

  /// A first start is one database made where none was. As SQLite deletes its journal, page 1 is in the file: what the
  /// file and the journal then hold is kept, by the name of the folder, as an end of the process at that call leaves both.
  static let firstStart = "first-start.db"
  private static let firstStarts = Mutex<[String: FirstStart]>([:])

  struct FirstStart {
    let file: Data
    let journal: Data
  }

  static func firstStart(in folder: URL) -> FirstStart? {
    firstStarts.withLock { $0[folder.lastPathComponent] }
  }

  /// On the next file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right
  /// after the read of the file's first 16 bytes, or right before the first lock, whichever comes first. SQLite locks the
  /// file at its first statement, and reads at the open itself more bytes than 16.
  static let actedOnBeforeItsFirstLock = "acted-on-before-its-first-lock.db"
  private static let acts = Mutex<[String: Act]>([:])
  fileprivate static let actsByOpenFile = Mutex<[UInt: ActOnFile]>([:])

  /// A code other than SQLITE_OK is what the read or the lock then answers.
  typealias Act = @Sendable () -> Int32

  @safe fileprivate struct ActOnFile: Sendable {
    let act: Act
    nonisolated(unsafe) let methods: UnsafePointer<sqlite3_io_methods>
  }

  static func once(in folder: URL, _ act: @escaping Act) {
    acts.withLock { $0[folder.lastPathComponent] = act }
  }

  private static func folderName(_ path: String) -> String {
    URL(filePath: path).deletingLastPathComponent().lastPathComponent
  }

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
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnBeforeItsFirstLock),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods,
        let act = VFSByFileName.acts.withLock({ $0.removeValue(forKey: folderName(path)) })
      {
        VFSByFileName.actsByOpenFile.withLock {
          $0[UInt(bitPattern: file)] = unsafe ActOnFile(act: act, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe actingMethods(as: methods)
      }
      return code
    }
    unsafe byName.pointee.xDelete = { _, name, syncsFolder in
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      if path.hasSuffix(VFSByFileName.firstStart + "-journal"),
        let journal = FileManager.default.contents(atPath: path),
        // its close drops the locks of this process on the file, which no other connection has open
        let file = FileManager.default.contents(atPath: String(path.dropLast("-journal".count)))
      {
        VFSByFileName.firstStarts.withLock {
          $0[folderName(path)] = FirstStart(file: file, journal: journal)
        }
      }
      guard let vfs = unsafe posix, let delete = unsafe vfs.pointee.xDelete else {
        return SQLITE_IOERR
      }
      return unsafe delete(vfs, name, syncsFolder)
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

/// `methods`, but for the read and the lock at which an act of `VFSByFileName.once(in:_:)` is run.
private func actingMethods(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xRead = { file, buffer, count, offset in
    guard let file = unsafe file,
      let methods = unsafe VFSByFileName.actsByOpenFile.withLock({
        unsafe $0[UInt(bitPattern: file)]?.methods
      })
    else { return SQLITE_IOERR }
    let code = unsafe methods.pointee.xRead(file, buffer, count, offset)
    guard count == 16, offset == 0 else { return code }
    let answer = unsafe actOnce(on: file)
    return answer == SQLITE_OK ? code : answer
  }
  unsafe acting.pointee.xLock = { file, level in
    guard let file = unsafe file else { return SQLITE_IOERR }
    let answer = unsafe actOnce(on: file)
    return answer == SQLITE_OK ? unsafe file.pointee.pMethods.pointee.xLock(file, level) : answer
  }
  return unsafe UnsafePointer(acting)
}

/// The file has its own methods again before the act runs.
private func actOnce(on file: UnsafeMutablePointer<sqlite3_file>) -> Int32 {
  let taken = VFSByFileName.actsByOpenFile.withLock {
    $0.removeValue(forKey: UInt(bitPattern: file))
  }
  guard let taken else { return SQLITE_IOERR }
  unsafe file.pointee.pMethods = unsafe taken.methods
  return taken.act()
}

nonisolated(unsafe) private let posix: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix-dotfile")

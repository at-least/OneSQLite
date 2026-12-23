import CSQLite
import Foundation

/// SQLite's own layer over the file system, its default VFS, which `sqlite3_open_v2` opens every database through. What is
/// asked here is asked of the names SQLite uses, by its own questions. A file is opened and closed through it alone: its
/// close keeps the descriptor while this process holds a lock on the file, and any other close would take from every
/// connection of this process its locks there (https://sqlite.org/howtocorrupt.html, 2.2).
enum FileLayer {
  /// The path of the file that SQLite opens for `path`: it follows a link, also one whose target is missing, drops a `/` at
  /// the end and takes a `..` off by the text. Nil where SQLite can make none of it, and its open is then refused for that.
  static func resolved(_ path: String) -> Name? {
    guard let vfs = unsafe sqlite3_vfs_find(nil), let resolve = unsafe vfs.pointee.xFullPathname
    else { return nil }
    var full = [CChar](repeating: 0, count: unsafe Int(vfs.pointee.mxPathname) + 1)
    let code = unsafe resolve(vfs, path, Int32(full.count), &full)
    // SQLITE_OK_SYMLINK, which Swift is not given: the path led through a link
    guard code == SQLITE_OK || code == SQLITE_OK | (2 << 8) else { return nil }
    return Name(bytes: Array(full.prefix { $0 != 0 }))
  }

  /// A path by its bytes: a link's target need not be UTF-8, and a String of it would name another file.
  struct Name {
    fileprivate let bytes: [CChar]
    fileprivate init(bytes: [CChar]) { self.bytes = bytes }
    fileprivate init(_ path: String) { bytes = path.utf8CString.dropLast() }

    func appending(_ suffix: String) -> Name { Name(bytes: bytes + Name(suffix).bytes) }
    /// Ended by the 0 that C asks for.
    fileprivate var cString: [CChar] { bytes + [0] }
    /// For a person to read, and for a caller to open: that of a name that is not UTF-8 names no file.
    var text: String { String(decoding: bytes.map(UInt8.init(bitPattern:)), as: UTF8.self) }
    /// Nil where the system finds nothing by it.
    var found: stat? {
      var found = stat()
      return unsafe stat(cString, &found) == 0 ? found : nil
    }
  }

  /// What SQLite asks before it opens a log or deletes it: true of a file with bytes and of whatever is no file (a folder),
  /// false where a file is empty and where nothing is.
  static func holdsSomething(at resolved: Name) throws(Refusal) -> Bool {
    guard let vfs = unsafe sqlite3_vfs_find(nil), let ask = unsafe vfs.pointee.xAccess else {
      throw Refusal(code: SQLITE_ERROR, errno: 0)
    }
    var holds: Int32 = 0
    let code = unsafe ask(vfs, resolved.cString, SQLITE_ACCESS_EXISTS, &holds)
    guard code == SQLITE_OK else { throw Refusal(code: code, errno: errno) }
    return holds != 0
  }

  /// On a FAT volume of a Mac SQLite writes this byte into an empty file as it opens it (`findInodeInfo`), and on every system
  /// it takes a file of one byte for an empty one (`unixFileSize`). It is also the first byte of every database.
  static let byteOfAnEmptyFile = UInt8(ascii: "S")

  /// Whether SQLite would make a database there: nothing is at the path, or a file with no bytes or with that one alone.
  /// Only a file of one byte is opened.
  static func isMissingOrEmpty(at resolved: Name) throws(Refusal) -> Bool {
    guard try holdsSomething(at: resolved) else { return true }
    guard let found = resolved.found, found.st_mode & S_IFMT == S_IFREG, found.st_size == 1
    else { return false }
    return try unsafe open(resolved, SQLITE_OPEN_READONLY) { file, _ throws(Refusal) in
      var byte: UInt8 = 0
      guard let read = unsafe file.pointee.pMethods?.pointee.xRead else {
        throw Refusal(code: SQLITE_IOERR, errno: 0)
      }
      let code = unsafe read(file, &byte, 1, 0)
      guard code == SQLITE_OK else { throw Refusal(code: code, errno: errno) }
      return byte == byteOfAnEmptyFile
    }
  }

  /// Makes an empty file at `path`, with the permissions SQLite gives a file it makes. False where a file is there already,
  /// which it leaves as it is.
  static func makeFile(at path: String) throws(Refusal) -> Bool {
    try unsafe open(
      Name(path), SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE
    ) { file, given throws(Refusal) in
      // what it cannot make it opens for reading, and says so
      guard given & SQLITE_OPEN_CREATE != 0 else { return false }
      // and it says that it made a file where it took a descriptor that a closed connection of this process left waiting for
      // the locks of another (`findReusableFd`): that other has written its database there by then
      guard let measure = unsafe file.pointee.pMethods?.pointee.xFileSize else {
        throw Refusal(code: SQLITE_IOERR, errno: 0)
      }
      var size: Int64 = 0
      let code = unsafe measure(file, &size)
      guard code == SQLITE_OK else { throw Refusal(code: code, errno: Foundation.errno) }
      return size == 0
    }
  }

  /// Runs `body` with the file at `path` open as a database's, and the flags SQLite opened it with, and closes it.
  private static func open<T>(
    _ path: Name, _ flags: Int32,
    _ body: (UnsafeMutablePointer<sqlite3_file>, _ given: Int32) throws(Refusal) -> T
  ) throws(Refusal) -> T {
    // the form SQLite's layer reads a database's name in
    guard let vfs = unsafe sqlite3_vfs_find(nil), let open = unsafe vfs.pointee.xOpen,
      let name = unsafe sqlite3_create_filename(
        path.cString, path.appending("-journal").cString, path.appending("-wal").cString, 0, nil)
    else { throw Refusal(code: SQLITE_NOMEM, errno: 0) }
    defer { unsafe sqlite3_free_filename(name) }
    let size = unsafe Int(vfs.pointee.szOsFile)
    let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    defer { unsafe memory.deallocate() }
    unsafe memory.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    let file = unsafe memory.assumingMemoryBound(to: sqlite3_file.self)
    var given: Int32 = 0
    let code = unsafe open(vfs, name, file, SQLITE_OPEN_MAIN_DB | flags, &given)
    let reason = errno
    // SQLite closes a file whose methods are set, though its open failed
    defer { _ = unsafe file.pointee.pMethods?.pointee.xClose(file) }
    guard code == SQLITE_OK else { throw Refusal(code: code, errno: reason) }
    return try unsafe body(file, given)
  }

  struct Refusal: Error {
    let code: Int32
    /// The system's, of the last call SQLite made.
    let errno: Int32
  }
}

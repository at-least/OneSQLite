import CSQLite
import Foundation

/// SQLite's own layer over the file system, its default VFS, which `sqlite3_open_v2` opens every database through. What is
/// asked here is asked of the names SQLite uses, by its own questions, and with no file opened.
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
      throw Refusal(code: SQLITE_ERROR)
    }
    var holds: Int32 = 0
    let code = unsafe ask(vfs, resolved.cString, SQLITE_ACCESS_EXISTS, &holds)
    guard code == SQLITE_OK else { throw Refusal(code: code) }
    return holds != 0
  }

  struct Refusal: Error {
    let code: Int32
  }
}

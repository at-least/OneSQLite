import CSQLite
import Foundation

/// SQLite's own layer over the file system, its default VFS, which `sqlite3_open_v2` opens every database through. What is
/// asked here is asked by SQLite's own questions, and with no file opened. OneSQLiteTesting's `filesHolding` asks it too.
package enum FileLayer {
  /// The path of the file that SQLite opens for `path`: it follows a link, also one whose target is missing, drops a `/` at
  /// the end and takes a `..` off by the text. Nil where SQLite can make none of it, and its open is then refused for that.
  /// Its bytes and the 0 that ends them, as a link or the working folder may give it a name that is not UTF-8, for which a
  /// String would name another file.
  package static func resolved(_ path: String) -> [CChar]? {
    guard let vfs = unsafe sqlite3_vfs_find(nil), let resolve = unsafe vfs.pointee.xFullPathname
    else { return nil }
    var full = [CChar](repeating: 0, count: unsafe Int(vfs.pointee.mxPathname) + 1)
    let code = unsafe resolve(vfs, path, Int32(full.count), &full)
    // SQLITE_OK_SYMLINK, which Swift is not given: the path led through a link
    guard code == SQLITE_OK || code == SQLITE_OK | (2 << 8) else { return nil }
    return full.prefix { $0 != 0 } + [0]
  }

  /// SQLite puts eight bytes more behind the name of a file, of a journal beside it.
  static let longestPath: Int = {
    guard let vfs = unsafe sqlite3_vfs_find(nil) else { return 0 }
    return unsafe Int(vfs.pointee.mxPathname) - 8
  }()

  /// Whether `path` is relative and the folder that it is relative to is gone, also where another has its name now. SQLite
  /// asks for the name of that folder before it opens a relative path, and none has one then.
  static func isRelativeToADeletedFolder(_ path: String) -> Bool {
    guard path.utf8.first != UInt8(ascii: "/") else { return false }
    let folder = unsafe getcwd(nil, 0)
    let reason = errno
    defer { unsafe free(folder) }
    return unsafe folder == nil && reason == ENOENT
  }

  /// What SQLite asks before it opens a log or deletes it: true of a file with bytes and of whatever is no file (a folder),
  /// false where a file is empty and where nothing is. The question itself never fails on unix (`unixAccess`), and one that did
  /// counts as false.
  static func holdsSomething(at resolved: [CChar]) -> Bool {
    var holds: Int32 = 0
    guard let vfs = unsafe sqlite3_vfs_find(nil), let ask = unsafe vfs.pointee.xAccess,
      unsafe ask(vfs, resolved, SQLITE_ACCESS_EXISTS, &holds) == SQLITE_OK
    else { return false }
    return holds != 0
  }
}

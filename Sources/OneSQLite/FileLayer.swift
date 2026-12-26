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
    guard let vfs = unsafe sqlite3_vfs_find(nil) else { return nil }
    return resolved(path, inRoomFor: unsafe Int(vfs.pointee.mxPathname))
  }

  /// As `resolved(_:)`, also for a path of more bytes than SQLite's open takes.
  private static func resolved(_ path: String, inRoomFor bytes: Int) -> [CChar]? {
    guard let vfs = unsafe sqlite3_vfs_find(nil), let resolve = unsafe vfs.pointee.xFullPathname
    else { return nil }
    var full = [CChar](repeating: 0, count: bytes + 1)
    let code = unsafe resolve(vfs, path, Int32(full.count), &full)
    // SQLITE_OK_SYMLINK, which Swift is not given: the path led through a link
    guard code == SQLITE_OK || code == SQLITE_OK | (2 << 8) else { return nil }
    return full.prefix { $0 != 0 } + [0]
  }

  /// The path of the file that SQLite keeps beside the database's at `resolved`, with `suffix` after its name: `-wal`, `-shm` or
  /// `-journal`. Each path is its bytes and the 0 that ends them.
  package static func path(_ suffix: String, beside resolved: [CChar]) -> [CChar] {
    Array(resolved.dropLast()) + suffix.utf8CString
  }

  /// What an error or a caller is told of a path, given as its bytes and the 0 that ends them: U+FFFD stands where they are not
  /// UTF-8, so a file is opened by the bytes and never by this.
  package static func text(of path: [CChar]) -> String {
    String(decoding: path.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
  }

  /// SQLite's open takes no path to whose end it cannot add `-journal`.
  private static let longestPath: Int = {
    guard let vfs = unsafe sqlite3_vfs_find(nil) else { return 0 }
    return unsafe Int(vfs.pointee.mxPathname) - "-journal".utf8.count
  }()

  /// What to say of a path that is too long for SQLite or for the system, whatever is there. Nil where it is not.
  static func wordsOfAPathTooLong(_ path: String) -> String? {
    // room for the working folder and for a link's target, each the longest that the system takes
    let room = path.utf8.count + 2 * Int(FILENAME_MAX)
    guard let full = resolved(path, inRoomFor: room) else {
      var found = stat()
      return unsafe stat(path, &found) != 0 && errno == ENAMETOOLONG
        ? "the path, or one name in it, is longer than the system takes: give a shorter one" : nil
    }
    let count = full.count - 1
    return count > longestPath
      ? "written out from `/`, with every link in it followed, the path has \(count) bytes, and SQLite takes no more than \(longestPath): give one that is shorter from `/` on"
      : nil
  }

  /// What to say of a path whose last name leaves no room for `-journal` after it, by which SQLite makes a file beside a new
  /// database, and what to do about it. Nil where it does. A database that is there and in WAL mode is opened all the same where
  /// `-wal` has room.
  static func wordsOfANameTooLong(_ path: String) -> String? {
    whyANameIsTooLong(path).map {
      "\($0): give the file a shorter name, \(shorterNameThatIsEnough)"
    }
  }

  /// Why SQLite could not open or make a file beside the database's own at `resolved`, which it has open, and what to do about it.
  /// SQLite does not say which file it was, so what hinders each is looked for, by questions alone: a file opened and closed here
  /// would take the locks of this process from it. `reason` is the system's, or 0.
  static func whyNoneIsOpened(beside resolved: [CChar], reason: Int32) -> String {
    if reason == EMFILE {
      return
        "this process has as many files open as it may: have it close some, or give it a higher limit (ulimit -n)"
    }
    if reason == ENFILE {
      return "all programs together have as many files open as the system takes: end some of them"
    }
    var hindered: [String] = []
    var missing: [String] = []
    for suffix in ["-wal", "-shm", "-journal"] {
      let file = path(suffix, beside: resolved)
      let name = "`\(text(of: file))`"
      var found = stat()
      guard unsafe lstat(file, &found) == 0 else {
        // a database in WAL has no journal, so a missing one is a hindrance only where the log is missing too
        if errno == ENOENT, suffix != "-journal" || missing.count == 2 { missing.append(name) }
        continue
      }
      switch found.st_mode & S_IFMT {
      case S_IFDIR:
        hindered.append(
          "a folder is at \(name), where SQLite has a file: move the folder to another place")
      case S_IFLNK:
        hindered.append(
          "a link is at \(name), and SQLite follows none there: the file itself has to be at that path"
        )
      default:
        if unsafe faccessat(AT_FDCWD, file, R_OK, AT_EACCESS) != 0 {
          let why = unsafe String(cString: strerror(errno))
          hindered.append(
            "this process may not read \(name) (\(why)): give it the right to read and write that file"
          )
        }
      }
    }
    if !missing.isEmpty {
      let folder =
        Array(resolved.prefix(through: resolved.lastIndex(of: CChar(UInt8(ascii: "/"))) ?? 0)) + [0]
      if unsafe faccessat(AT_FDCWD, folder, W_OK | X_OK, AT_EACCESS) != 0 {
        let why = unsafe String(cString: strerror(errno))
        hindered.append(
          "no file is at \(missing.joined(separator: " and at ")), and this process may not make one in that folder (\(why)): give it the right to write in the folder"
        )
      }
    }
    if !hindered.isEmpty { return hindered.joined(separator: "; ") }
    let names = ["-wal", "-shm", "-journal"].map { "`\(text(of: path($0, beside: resolved)))`" }
    // of a file that is missing SQLite's second try, without making it, says so alone, and the reason why none could be made is gone
    let why =
      reason == 0 || reason == ENOENT ? "" : " (\(unsafe String(cString: strerror(reason))))"
    return
      "SQLite does not tell which it was\(why), and nothing is seen to hinder it by now: look at \(names.joined(separator: ", at ")). What is there has to be a file, no folder and no link, which this process may read and write, and where nothing is, this process has to be allowed to make a file in the folder, on a disk that has room and is not read-only"
  }

  static let shorterNameThatIsEnough = "for which 8 bytes less are always enough"

  /// `wordsOfANameTooLong` without the way out, which would be wrong where a file is there that may not be renamed yet.
  static func whyANameIsTooLong(_ path: String) -> String? {
    guard let full = resolved(path) else { return nil }
    var found = stat()
    guard unsafe lstat(Self.path("-journal", beside: full), &found) != 0,
      errno == ENAMETOOLONG
    else { return nil }
    let name = full.dropLast().reversed().prefix { $0 != CChar(UInt8(ascii: "/")) }
    return
      "the name of the file has \(name.count) bytes, and SQLite makes files beside it with -journal, -wal and -shm after that name, which is then longer than the file system takes"
  }

  /// Whether `path` is relative and the folder that it is relative to is gone, also where another has its name now. SQLite
  /// asks for the name of that folder before it opens a relative path, and none has one then.
  static func isRelativeToADeletedFolder(_ path: String) -> Bool {
    guard path.utf8.first != UInt8(ascii: "/") else { return false }
    let folder = unsafe getcwd(nil, 0)
    let reason = errno
    defer { unsafe free(folder) }
    return unsafe folder == nil && reason == ENOENT
  }

  static let wordsOfADeletedFolder =
    "the path is relative, and the folder that this process runs in was deleted, so the path leads to no file, also where another folder has that name now"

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

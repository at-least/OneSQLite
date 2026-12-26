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

  /// What is at a path where it is no file, and how the words speak of it after that. Nil of a file.
  static func whatIsNoFile(_ found: stat) -> (there: String, it: String)? {
    switch found.st_mode & S_IFMT {
    case S_IFREG: nil
    case S_IFDIR: ("a folder", "the folder")
    case S_IFIFO: ("a pipe", "the pipe")
    case S_IFSOCK: ("a socket", "the socket")
    case S_IFCHR, S_IFBLK: ("a device", "the device")
    default: ("something other than a file", "it")
    }
  }

  /// What the database's own file holds, as far as it says what SQLite does with the files beside it at its first statements.
  enum Holding {
    case databaseInWAL
    case databaseNotInWAL
    /// Nothing, or what a first start that was cut short leaves: SQLite deletes a log and a journal with bytes beside it, or takes the
    /// file back by the journal.
    case noDatabaseYet
  }

  /// What at a path beside the database's own file at `resolved` SQLite cannot use, and what to do about it. Nil where nothing is seen to
  /// hinder it. Asked before SQLite opens any of them, as it does not refuse each of these: a folder at `-shm` it takes for a file that
  /// may not be written, a pipe at `-wal` for an empty log, which its last close then deletes, and of a folder at `-journal` it says
  /// "disk I/O error" alone. Its open of a pipe at `-journal` waits until another program writes to it.
  ///
  /// With it, of a database that is not in WAL, the rights to all three: SQLite puts the database into WAL and opens
  /// the log and the `-shm` file after that, so it was refused once its file was changed, and the program that had it open could write
  /// nothing more. Of a journal that may only be read SQLite said "disk I/O error" there, and deleted one that held nothing. Where no
  /// database is yet, the rights to the `-shm` file, and to a log and a journal that are empty: SQLite takes these for none there, so it
  /// deletes neither, and opens them once it has written to the database's file.
  static func whatHindersTheFirstStatement(beside resolved: [CChar], holding: Holding) -> String? {
    let isInWAL = holding == .databaseInWAL
    let hindered = ["-wal", "-shm", "-journal"].compactMap { suffix -> String? in
      let file = path(suffix, beside: resolved)
      var found = stat()
      guard unsafe lstat(file, &found) == 0 else { return nil }
      let isRightNeeded =
        holding == .databaseNotInWAL
        || !isInWAL && (suffix == "-shm" || found.st_size == 0)
      let isAsked =
        found.st_mode & S_IFMT == S_IFLNK ? !isInWAL : isRightNeeded || whatIsNoFile(found) != nil
      return isAsked ? hindrance(at: file, found) : nil
    }
    return hindered.isEmpty ? nil : hindered.joined(separator: "; ")
  }

  /// Why SQLite cannot put the database at `resolved` into WAL in its folder, and what to do about it, by the right that this process
  /// has there. Nil where nothing is seen to hinder it. SQLite wrote into a journal that was there, changed the file, and could not delete
  /// the journal after that.
  static func whatHindersAChangeIntoWAL(inTheFolderOf resolved: [CChar]) -> String? {
    let folder = folder(of: resolved)
    return refusal(of: W_OK | X_OK, at: folder).map {
      "this process may not make and delete files in the folder `\(text(of: folder))` (\(unsafe String(cString: strerror($0)))), as SQLite does with a journal to put a database into WAL: \(wayToWrite(inAFolderRefusedFor: $0))"
    }
  }

  /// The path of the folder that the file at `resolved` is in: its bytes and the 0 that ends them.
  private static func folder(of resolved: [CChar]) -> [CChar] {
    let end = resolved.lastIndex(of: CChar(UInt8(ascii: "/"))) ?? 0
    return Array(resolved.prefix(max(end, 1))) + [0]
  }

  private static func wayToWrite(inAFolderRefusedFor reason: Int32) -> String {
    reason == EROFS
      ? wayToWriteOnADiskForReadingAlone : "give it the right to write in the folder"
  }

  /// `hindrance(at:_:)` of a database's own file, by the path that SQLite makes of it: nil too where the system does not say what is
  /// there.
  static func hindrance(atTheDatabase resolved: [CChar]) -> String? {
    var found = stat()
    return unsafe lstat(resolved, &found) == 0 ? hindrance(at: resolved, found) : nil
  }

  /// What hinders SQLite to open what is at `file`, a database's own or a path beside it, for reading and writing, and what to do
  /// about it. Nil where nothing does, and where nothing is there any more. `found`: what the system said of it, of a link and not of
  /// its target. By questions alone: a file opened and closed here would take the locks of this process from it.
  static func hindrance(at file: [CChar], _ found: stat) -> String? {
    let name = "`\(text(of: file))`"
    if found.st_mode & S_IFMT == S_IFLNK {
      return
        "a link is at \(name), and SQLite follows none there: the file itself has to be at that path"
    }
    if let (there, it) = whatIsNoFile(found) {
      return "\(there) is at \(name), where SQLite has a file: move \(it) to another place"
    }
    if let reason = refusal(of: R_OK, at: file) {
      return
        "this process may not read \(name) (\(unsafe String(cString: strerror(reason)))): \(wayToUse(found, refusedFor: reason, to: "read and write"))"
    }
    return refusal(of: W_OK, at: file).map {
      "this process may read \(name) and not write it (\(unsafe String(cString: strerror($0)))): \(wayToUse(found, refusedFor: $0, to: "write"))"
    }
  }

  /// The system's reason why this process may not use what is at `path` so, as its effective user. Nil where it may, and where the
  /// system has another answer than that a right is lacking: what stood there a moment ago can be gone, as another program deletes
  /// its journal at each commit, and the log and the `-shm` file as its last connection closes.
  static func refusal(of use: Int32, at path: [CChar]) -> Int32? {
    guard unsafe faccessat(AT_FDCWD, path, use, AT_EACCESS) != 0 else { return nil }
    let reason = errno
    return [EACCES, EPERM, EROFS].contains(reason) ? reason : nil
  }

  /// Who may use the file, and what is to change so that this process may, `use` being what it lacks the right to.
  static func wayToUse(_ found: stat, refusedFor reason: Int32, to use: String) -> String {
    if reason == EROFS { return wayToWriteOnADiskForReadingAlone }
    let mode = String(found.st_mode & 0o7777, radix: 8)
    return
      "it belongs to the user \(user(found.st_uid)) and has the permissions 0\(mode), and this process runs as the user \(user(geteuid())): give this process the right to \(use) it"
  }

  private static let wayToWriteOnADiskForReadingAlone =
    "its disk is mounted for reading alone: have it mounted so that files on it can be written"

  /// The number, and the name before it where the system has one.
  private static func user(_ id: uid_t) -> String {
    var entry = unsafe passwd()
    var found: UnsafeMutablePointer<passwd>?
    var room = [CChar](repeating: 0, count: 4096)
    guard unsafe getpwuid_r(id, &entry, &room, room.count, &found) == 0,
      let name = unsafe found?.pointee.pw_name
    else { return "\(id)" }
    return "`\(unsafe String(cString: name))` (\(id))"
  }

  /// Why SQLite can write nothing to a database whose own file at `resolved` it may write, and what to do about it: it keeps each
  /// write in the log, and says by the `-shm` file what is there.
  static func whyNoneIsWritten(beside resolved: [CChar]) -> String {
    let files = ["-wal", "-shm"].map { path($0, beside: resolved) }
    let hindered = files.compactMap { file -> String? in
      var found = stat()
      return unsafe lstat(file, &found) == 0 ? hindrance(at: file, found) : nil
    }
    if !hindered.isEmpty { return hindered.joined(separator: "; ") }
    let names = files.map { "`\(text(of: $0))`" }.joined(separator: " and ")
    return
      "SQLite does not tell which file it was, and nothing is seen to hinder it by now, so open the database again. Where that is refused so too, \(names) have each to be a file that this process may write, and each connection that this process has to the database since before it was given that right has to be closed, as SQLite keeps the -shm file as it was opened first"
  }

  /// Why SQLite could not open or make a file beside the database's own at `resolved`, which it has open, and what to do about it.
  /// SQLite does not say which file it was, so what hinders each is looked for. `reason` is the system's, or 0.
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
      var found = stat()
      guard unsafe lstat(file, &found) == 0 else {
        // a database in WAL has no journal, so a missing one is a hindrance only where the log is missing too
        if errno == ENOENT, suffix != "-journal" || missing.count == 2 {
          missing.append("`\(text(of: file))`")
        }
        continue
      }
      if let hindrance = hindrance(at: file, found) { hindered.append(hindrance) }
    }
    if !missing.isEmpty {
      if let reason = refusal(of: W_OK | X_OK, at: folder(of: resolved)) {
        hindered.append(
          "no file is at \(missing.joined(separator: " and at ")), and this process may not make one in that folder (\(unsafe String(cString: strerror(reason)))): \(wayToWrite(inAFolderRefusedFor: reason))"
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

  static let wordsOfAnOpenInADeletedFolder: Words =
    "\(wordsOfADeletedFolder). If a database was in the deleted folder, or if you do not know, a program may still have it open, and a wrong step now loses rows: make no file in its place, end no program that may still have it open, go by the steps of \(ReadmeSteps.anEmptyFileWithoutALog) in their order, and give an absolute path once they are taken. If no database was in the deleted folder, give an absolute path, by the steps of \(ReadmeSteps.beforeYouOpenADatabaseThatWasMoved) where the database was moved or renamed"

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

import CSQLite
import Foundation

/// The file that `db.writeCopy(to:)` makes and SQLite then writes the copy into. It is made here, as SQLite takes an empty
/// file that is there, and writes into it. It is told from another that is put at its path later, which is never deleted.
struct NewCopy: ~Copyable {
  struct Refusal: Error {
    let code: Int32
    let words: String

    /// By the system.
    init(_ what: String, errno reason: Int32) {
      code = SQLITE_CANTOPEN
      words = "\(what): \(unsafe String(cString: strerror(reason)))"
    }

    init(_ words: String) {
      code = SQLITE_MISUSE
      self.words = words
    }

    /// The one refusal of a copy that is written and synced, and stays: `SQLiteError.description` begins with other words for it.
    init(folderNotSynced reason: Int32) {
      code = SQLiteFailure.folderNotSynced
      words = "the system could not sync its folder: \(unsafe String(cString: strerror(reason)))"
    }

    static func taken(_ path: String) -> Refusal {
      Refusal(
        "something is at `\(path)` already, and a copy is never written over a file: give a path where nothing is, nor at it with -journal, -wal or -shm after it"
      )
    }
  }

  let path: String
  /// The file, open until SQLite has closed the copy, as the close of a file drops the locks that SQLite has on it. By it the
  /// file is told from another at its path later, and not by its number as it was made: on macOS a FAT or exFAT volume gives a
  /// file of no bytes another number than it has with its first.
  private let file: Int32
  /// Open from before the file is made, so that one that this process may not open is told before anything is written.
  private let folder: Int32

  /// `path` names a file: `Connection.wordsOfNoFile(_:)` found nothing to say of it.
  static func make(at path: String) throws(Refusal) -> NewCopy {
    // first: whatever else is asked of such a path, the system answers of no folder that the caller knows
    if FileLayer.isRelativeToADeletedFolder(path) {
      throw Refusal("\(FileLayer.wordsOfADeletedFolder): give an absolute path")
    }
    // SQLite would delete a log or a journal that is there, and it may be a lost database's
    for end in ["", "-journal", "-wal", "-shm"] where isTaken(path + end) {
      throw .taken(path + end)
    }
    let folderPath = folder(of: path)
    let folder = unsafe open(folderPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard folder >= 0 else {
      throw Refusal("the folder `\(folderPath)` cannot be opened", errno: errno)
    }
    do throws(Refusal) {
      // before a file is made into which SQLite would write no copy
      if let words = FileLayer.wordsOfAPathTooLong(path) ?? FileLayer.wordsOfANameTooLong(path) {
        throw Refusal(words)
      }
      return NewCopy(path: path, file: try makeFile(at: path), folder: folder)
    } catch {
      close(folder)
      throw error
    }
  }

  private init(path: String, file: Int32, folder: Int32) {
    (self.path, self.file, self.folder) = (path, file, folder)
  }

  deinit {
    close(file)
    close(folder)
  }

  /// For its owner alone, whatever the database's own file has: it holds every row, and may be in a folder that others read.
  private static func makeFile(at path: String) throws(Refusal) -> Int32 {
    let file = unsafe open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
    guard file >= 0 else {
      let reason = errno
      throw reason == EEXIST ? .taken(path) : Refusal("the file cannot be made", errno: reason)
    }
    return file
  }

  /// By anything, a link to nowhere too.
  private static func isTaken(_ path: String) -> Bool {
    var found = stat()
    return unsafe lstat(path, &found) == 0
  }

  private static func folder(of path: String) -> String {
    guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "." }
    return slash == path.utf8.startIndex ? "/" : String(path[..<slash])
  }

  private enum AtThePath { case it, nothing, another }

  private var atThePath: AtThePath {
    var (found, its) = (stat(), stat())
    guard unsafe lstat(path, &found) == 0 else { return .nothing }
    return unsafe fstat(file, &its) == 0 && FileIdentity(found) == FileIdentity(its)
      ? .it : .another
  }

  /// Once SQLite has written and synced the copy, and has deleted its journal. It leaves that deletion to no sync: after a
  /// power cut the journal could be back, and the next open would take the copy back to empty by it. Nothing is deleted
  /// where it throws: the copy is whole.
  func syncFolder() throws(Refusal) {
    guard case .it = atThePath else {
      throw Refusal(
        "the file was moved, deleted or replaced while the copy was written, and what is at the path now was left: see that nothing else uses the path, and call again"
      )
    }
    guard fsync(folder) != 0 else { return }
    let reason = errno
    // a file system that syncs no folder answers so, and SQLite goes on by it for the same reason
    if reason == EINVAL || reason == ENOTSUP { return }
    throw Refusal(folderNotSynced: reason)
  }

  /// Deletes what is no whole copy, with a journal beside it, which SQLite made for it: none was there. Returns the words for
  /// what is left.
  func remove() -> String? {
    switch atThePath {
    case .it: break
    case .nothing: return nil
    case .another: return "; another file was put at the path meanwhile, and was left there"
    }
    let left = [path + "-journal", path].compactMap { file -> String? in
      if unsafe unlink(file) == 0 || errno == ENOENT { return nil }
      return "`\(file)` (\(unsafe String(cString: strerror(errno))))"
    }
    return left.isEmpty
      ? nil
      : "; a part of the copy is left, which cannot be deleted and is no database to use: \(left.joined(separator: ", "))"
  }
}

/// The log (`-wal`) that a database lost while it was being opened, and what became of the writes in it: see
/// `SQLiteFailure.lostLog`.
public struct SQLiteLostLog: Hashable, Sendable, CustomStringConvertible {
  public enum Writes: Hashable, Sendable {
    /// Each is in the database's file now. Where another database had been written over that file before the open, as by a
    /// backup that `cp` put there, the file is a mix of the two.
    case copied
    /// A read under way in another connection held the rest back. The programs that have that log open are the only ones to have it
    /// still.
    case copiedInPart(pages: Int, copied: Int)
    /// None is in the database's file, or not all are. They are lost where no other program has that log open. The code and the
    /// words say why, and are one of these:
    /// - SQLite's as it could not copy them, as on a full disk;
    /// - SQLite's of the file, SQLITE_CORRUPT (11) or SQLITE_NOTADB (26), as this open read it with that log: the file is damaged or
    ///   no database, or the two do not go together, as a sound backup that was put beside the log of another. SQLite was not
    ///   asked to copy then, and this open has written nothing into the file, which may be the only one. It costs the writes of a
    ///   log that did belong to a damaged file;
    /// - SQLITE_READONLY_DBMOVED (1032) and words of the package's: the file was away from its path as they were to be copied, and
    ///   was back as the open ended. SQLite was not asked to copy.
    case notCopied(code: Int32, message: String)
  }

  /// The whole path of the log as SQLite opened it. Another file can be there now, one of another database or an empty one
  /// that SQLite made as the open went on. Where the path is not UTF-8 it cannot name the file, as a String cannot.
  public let path: String
  public let writes: Writes

  /// For a test of the program that acts on one: the refused open makes those that are true.
  public init(path: String, writes: Writes) {
    self.path = path
    self.writes = writes
  }

  static func met(beside file: String) -> String {
    "the log beside \(file) was deleted, or another was put in its place"
  }

  /// `file`: how the words call the database's file, which is not the one that the steps call `F` where a link was changed.
  func whatBecameOfTheWrites(of file: String) -> String {
    let became =
      switch writes {
      case .copied:
        "this open has copied the writes of the log from before into \(file), which is a mix of two databases now where another had been written over it"
      case .copiedInPart(let pages, let copied):
        "of the \(pages) pages in the log from before this open could copy \(copied) into \(file), as a read under way elsewhere holds the rest back: only the programs that have that log open have those still"
      case .notCopied(let code, let message):
        "the writes of the log from before were not copied into \(file): \(message) (\(code)); they are lost where no other program has that log open"
      }
    return "What became of the lost log: \(became)"
  }

  /// What was met, what is safe, where the steps are, and which files they mean by `F` and `L`: the whole of what a person has to
  /// be told of it. The refused open's own message has these words too. But where a link in the path was pointed elsewhere during
  /// the open as well, its message says that too, with the path of the file that had the log, and names as `F` the one to which the
  /// link leads now; these words call the one that had the log so.
  public var description: String { words.text }

  var words: Words {
    Self.words(
      ofWhatWasMet: Self.met(beside: "the file"), log: path,
      then: [whatBecameOfTheWrites(of: "the file")])
  }

  /// Of every open that found not the same files for all its connections. `log` is where that of the file at the path is, or would
  /// be. `met` holds no path and no words of SQLite's or the system's, which can be long: those are for `then`, the sentences after
  /// the steps, as a log can cut the words.
  static func words(ofWhatWasMet met: String, log: String, then: [String] = []) -> Words {
    "while this open was under way \(met). A wrong step now can lose rows: until the steps say so, let no program open the path, end none that has the database open, and move nothing there. Go by the steps of \(ReadmeSteps.aFileThatWasReplacedDuringTheOpen) in their order\(pathsOfTheSteps(log: log))\(then.map { ". " + $0 }.joined())"
  }
}

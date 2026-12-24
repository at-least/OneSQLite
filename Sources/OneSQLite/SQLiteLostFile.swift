/// A file of a database that is open here, where the path no longer leads to it or it was emptied: see `db.lostFiles()`.
public struct SQLiteLostFile: Hashable, Sendable, CustomStringConvertible {
  public enum Loss: Hashable, Sendable {
    /// The file was deleted or moved, and nothing is at the path, or its folder is one that this process may not search.
    case missing
    /// The file was deleted or moved, and something else is at the path.
    case replaced
    /// The file is at the path, and holds nothing. Of the database's file alone: a log of no bytes is one that was emptied
    /// into the file, as `emptyWriteAheadLog()` leaves it, and a `-shm` file is not looked at for its size.
    case emptied
  }

  /// The whole path as SQLite opened it, each link in the caller's path followed: that of the database's file, of its log,
  /// which ends in `-wal`, or of its `-shm` file. Where it is not UTF-8 it cannot name the file, as a String cannot.
  public let path: String
  public let loss: Loss

  /// For a test of the program that acts on one: `db.lostFiles()` makes those that are true.
  public init(path: String, loss: Loss) {
    self.path = path
    self.loss = loss
  }

  public var description: String {
    let met =
      switch loss {
      case .missing: "nothing is at `\(path)` any more"
      case .replaced: "another file is at `\(path)`"
      case .emptied: "the file at `\(path)` was emptied"
      }
    return
      "\(met), which this program has open as a part of its database: what it writes can be gone, with its end or before"
  }
}

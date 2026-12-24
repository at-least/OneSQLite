import Foundation

/// Which file the system had at a path at one moment: another file put there has another number, while one that was cut,
/// written to or renamed keeps its own.
struct FileIdentity: Hashable, Sendable {
  private let volume: UInt64
  private let number: UInt64

  init(_ found: stat) {
    volume = UInt64(truncatingIfNeeded: found.st_dev)
    number = UInt64(truncatingIfNeeded: found.st_ino)
  }

  /// Of the file that the path leads to, its bytes and the 0 that ends them; nil where the system finds none. No file is
  /// opened: the close would drop SQLite's locks on it.
  init?(at path: [CChar]) {
    var found = stat()
    guard unsafe stat(path, &found) == 0 else { return nil }
    self.init(found)
  }
}

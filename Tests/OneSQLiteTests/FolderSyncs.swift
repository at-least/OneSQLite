import Foundation
import Synchronization

/// The syncs of a test's own folder, which SQLite and the package ask the system for by `fsync`. In this test program that name
/// is the function below, as the linker takes a program's own before the system's: so what is asked is seen as it is asked,
/// and nothing of the package is made for it.
enum FolderSyncs {
  private struct Watched {
    let folder: URL
    /// Nil where the system answers.
    let refusal: Int32?
    /// The names that were in the folder at each sync of it.
    var found: [[String]] = []
  }
  private static let watched = Mutex<[UInt64: Watched]>([:])

  private static func number(ofFolderAt folder: URL) -> UInt64? {
    var found = stat()
    return unsafe stat(folder.path, &found) == 0 ? UInt64(found.st_ino) : nil
  }

  /// From here on each sync of `folder`, which is there, is noted, and answered with the errno `refusal` where there is one.
  static func watch(_ folder: URL, refusing refusal: Int32? = nil) {
    guard let number = number(ofFolderAt: folder) else { return }
    watched.withLock { $0[number] = Watched(folder: folder, refusal: refusal) }
  }

  static func namesFoundAtEach(of folder: URL) -> [[String]] {
    guard let number = number(ofFolderAt: folder) else { return [] }
    return watched.withLock { $0[number]?.found ?? [] }
  }

  /// The errno to answer with. Nil where the system is to be asked.
  fileprivate static func refusal(of file: Int32) -> Int32? {
    var found = stat()
    guard unsafe fstat(file, &found) == 0, found.st_mode & S_IFMT == S_IFDIR else { return nil }
    let number = UInt64(found.st_ino)
    return watched.withLock { watched in
      guard let folder = watched[number]?.folder else { return nil }
      let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
      watched[number]?.found.append((names ?? ["the folder could not be read"]).sorted())
      return watched[number]?.refusal
    }
  }

  fileprivate typealias Sync = @convention(c) (Int32) -> Int32

  /// The system's own.
  fileprivate static let systems: Sync = {
    // RTLD_NEXT, a macro Swift is not given: the one after this program's
    let next = unsafe UnsafeMutableRawPointer(bitPattern: -1)
    guard let found = unsafe dlsym(next, "fsync") else {
      fatalError("the system's fsync was not found behind that of FolderSyncs.swift: look at dlsym")
    }
    return unsafe unsafeBitCast(found, to: Sync.self)
  }()
}

@_cdecl("fsync")
public func fsyncOfThisTestProgram(_ file: Int32) -> Int32 {
  guard let refusal = FolderSyncs.refusal(of: file) else { return FolderSyncs.systems(file) }
  errno = refusal
  return -1
}

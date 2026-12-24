import Foundation
import Synchronization
import Testing

/// The numbers of a test's own files as a FAT or exFAT volume gives them on macOS: a file of no bytes has another than it has
/// with its first byte. `fstat` and `lstat`, by which the package asks for them, are the functions below in this test program,
/// as the linker takes a program's own before the system's (`FolderSyncs` does so with `fsync`), and nothing of the package is
/// made for it.
enum FileNumbers {
  private static let folders = Mutex<Set<String>>([])

  /// While `body` runs, the files that stand in `folder` itself are numbered so.
  static func asOnFAT<T>(in folder: URL, while body: () async throws -> T) async rethrows -> T {
    let path = folder.path
    folders.withLock { _ = $0.insert(path) }
    defer { folders.withLock { _ = $0.remove(path) } }
    return try await body()
  }

  fileprivate static func number(anEmptyFile found: inout stat) {
    guard found.st_mode & S_IFMT == S_IFREG, found.st_size == 0 else { return }
    let number = found.st_ino
    let isOfOne = folders.withLock { $0 }.contains { folder in
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
      return names.contains { name in
        var other = stat()
        return unsafe systemsLstat(folder + "/" + name, &other) == 0 && other.st_ino == number
      }
    }
    // no file system of a test gives a number this high
    if isOfOne { found.st_ino = number | 1 << 62 }
  }

  fileprivate typealias OfAnOpenFile =
    @convention(c) (Int32, UnsafeMutablePointer<stat>) -> Int32
  fileprivate typealias OfAPath =
    @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<stat>) -> Int32

  /// The system's own, behind this program's.
  private static func systems(_ name: String) -> UnsafeMutableRawPointer? {
    // RTLD_NEXT, a macro Swift is not given
    let found = unsafe dlsym(UnsafeMutableRawPointer(bitPattern: -1), name)
    if unsafe found == nil {
      Issue.record("no \(name) of the system was found behind this file's: look at dlsym")
    }
    return unsafe found
  }

  fileprivate static let systemsFstat = unsafe systems("fstat").map {
    unsafe unsafeBitCast($0, to: OfAnOpenFile.self)
  }
  private static let lstatOfTheSystem = unsafe systems("lstat").map {
    unsafe unsafeBitCast($0, to: OfAPath.self)
  }
  fileprivate static func systemsLstat(
    _ path: UnsafePointer<CChar>, _ found: UnsafeMutablePointer<stat>
  ) -> Int32 {
    unsafe lstatOfTheSystem?(path, found) ?? -1
  }
}

@_cdecl("fstat")
func fstatOfThisTestProgram(_ file: Int32, _ found: UnsafeMutablePointer<stat>) -> Int32 {
  let answer = unsafe FileNumbers.systemsFstat?(file, found) ?? -1
  if answer == 0 { unsafe FileNumbers.number(anEmptyFile: &found.pointee) }
  return answer
}

@_cdecl("lstat")
func lstatOfThisTestProgram(
  _ path: UnsafePointer<CChar>, _ found: UnsafeMutablePointer<stat>
) -> Int32 {
  let answer = unsafe FileNumbers.systemsLstat(path, found)
  if answer == 0 { unsafe FileNumbers.number(anEmptyFile: &found.pointee) }
  return answer
}

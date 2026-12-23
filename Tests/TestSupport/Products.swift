public import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// The folder the build puts its products in: the first that holds OneSQLite.swiftmodule of the test runner's path, the test
/// bundle's path and the two folders above each. The bundle is a start too: on macOS the runner is the xctest host, in
/// the toolchain.
public func productsFolder() throws -> URL {
  let fileManager = FileManager.default
  let starts = [Bundle.main.executableURL, Bundle(for: Anchor.self).bundleURL].compactMap { $0 }
  for start in starts {
    var folder = start
    for _ in 0..<3 {
      if fileManager.fileExists(atPath: folder.appending(path: "OneSQLite.swiftmodule").path) {
        return folder
      }
      folder.deleteLastPathComponent()
    }
  }
  throw TestSupportFailure(
    "productsFolder() found no OneSQLite.swiftmodule at \(starts.map(\.path)) or in the two folders above each, wanted it beside the built tests: "
      + "run swift build --build-tests; where it is built, correct the folders productsFolder() in Tests/TestSupport/Products.swift looks in"
  )
}

private final class Anchor {}

/// What `holderOfTheLock(on:)` answers where this process holds it.
public let thisProcess = "process \(getpid())"

/// Who holds the lock that each of SQLite's connections has on a file in WAL it has open, as a process of its own is told it:
/// the system names no lock to the process that holds it.
public func holderOfTheLock(on path: String) async throws -> String {
  let asker = try Child(
    try productsFolder().appending(path: "OneSQLiteLockAsker").path, arguments: [path])
  let answer = await asker.nextLine()
  _ = try asker.kill()
  return answer ?? "not told: see standard error"
}

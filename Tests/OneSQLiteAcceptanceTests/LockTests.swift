import Foundation
import OneSQLite
import TestSupport
import Testing

/// POSIX drops every lock that a process holds on a file as the process closes any descriptor of it, so an open that looks
/// at a file by an open and a close of its own takes the lock from the databases this process has open there.
/// https://sqlite.org/howtocorrupt.html, 2.2
@Suite struct LockTests {
  private let thisProcess = "process \(getpid())"

  /// As a process of its own is told it.
  private func holderOfTheLock(on path: String) async throws -> String {
    let asker = try Child(
      try productsFolder().appending(path: "OneSQLiteLockAsker").path, arguments: [path])
    let answer = await asker.nextLine()
    _ = try asker.kill()
    return answer ?? "not told: see standard error"
  }

  @Test(.timeLimit(.minutes(testLimitInMinutes)))
  func aSecondOpenOfAnOpenDatabaseLeavesTheFirstItsLock() async throws {
    try await withScratch { folder in
      let first = try await freshDatabase(folder)
      let path = folder.appending(path: "test.db").path
      let before = try await holderOfTheLock(on: path)
      try #require(before == thisProcess)
      let second = try SQLiteDatabase(path: path, file: .mustExist)
      let during = try await holderOfTheLock(on: path)
      #expect(during == thisProcess, "with the second open")
      try await second.closeWithEveryFileThere()
      let after = try await holderOfTheLock(on: path)
      #expect(after == thisProcess, "after the second's close")
      try await first.closeWithEveryFileThere()
    }
  }

  @Test(
    .timeLimit(.minutes(testLimitInMinutes)), arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aRefusedOpenOfAnOpenDatabaseLeavesTheFirstItsLock(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let first = try await freshDatabase(folder)
      let path = folder.appending(path: "test.db").path
      let right = Data("SQLite format 3\0".utf8)
      // closed last: its close drops the lock too
      let writing = unsafe open(path, O_WRONLY | O_CLOEXEC)
      try #require(writing >= 0, "\(path) opened gave \(writing), want a descriptor")
      defer { close(writing) }
      func write(_ bytes: Data) throws {
        let count = unsafe bytes.withUnsafeBytes {
          unsafe pwrite(writing, $0.baseAddress, $0.count, 0)
        }
        try #require(count == bytes.count, "pwrite gave \(count), want \(bytes.count)")
      }
      try write(Data(repeating: UInt8(ascii: "a"), count: right.count))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, _, let failure) = refused, failure.isNotADatabase else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: \(file)), whose first bytes were overwritten, threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path, of a file that is no database"
        )
        return
      }
      let holder = try await holderOfTheLock(on: path)
      #expect(holder == thisProcess)
      try write(right)
      #expect(try await rowCountOfT(in: first) == 0)
      try await first.closeWithEveryFileThere()
    }
  }
}

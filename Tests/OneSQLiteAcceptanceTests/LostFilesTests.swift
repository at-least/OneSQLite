import Foundation
import OneSQLite
import TestSupport
import Testing

/// What a program that runs still has of a database whose files were lost at the path.
@Suite struct LostFilesTests {
  /// SQLite opens the log by its path at a connection's first read. These four are the first of the four readers, side by
  /// side, so that each reader has one.
  @Test func eachReaderHasTheRowsOfADatabaseWhoseFilesWereDeletedBeforeItsFirstRead() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      for end in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: path + end) }
      let latches = (0..<4).map { _ in Latch() }
      let counts = try await withThrowingTaskGroup(of: Int64.self) { group in
        for latch in latches {
          group.addTask {
            try await db.read { tx in
              try latch.hold()
              return try tx.oneValue("SELECT count(*) FROM \"t\"")
            }
          }
        }
        defer { for latch in latches { latch.release() } }
        for latch in latches { try await latch.waitEntered() }
        for latch in latches { latch.release() }
        return try await group.reduce(into: []) { $0.append($1) }
      }
      #expect(counts == [1, 1, 1, 1])
      await db.close()
    }
  }
}

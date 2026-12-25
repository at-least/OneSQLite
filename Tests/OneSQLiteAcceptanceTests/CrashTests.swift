import Foundation
import OneSQLite
import TestSupport
import Testing

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

@Suite struct CrashTests {
  @Test(.timeLimit(.minutes(testLimitInMinutes)))
  func aProcessKilledMidWriteLeavesTheFileWholeAndTheHalfWriteAbsent() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "crash.db").path
      let child = try Child(
        try productsFolder().appending(path: "OneSQLiteCrashChild").path, arguments: [path])
      let said = await child.nextLine()
      #expect(try child.kill() == SIGKILL)
      #expect(
        said == "inside the second write transaction",
        "OneSQLiteCrashChild printed \(said ?? "nothing"), want \"inside the second write transaction\", which it prints once its second write holds 200 rows: what stopped it before is on standard error"
      )
      let wal = try #require(
        try FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int)
      // 200 rows of 64 KiB overflow SQLite's page cache, so the half transaction's pages reach the log before the kill
      #expect(wal > 4 << 20, "the WAL held \(wal) bytes")
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      let integrity: [String] = try await db.write { tx in
        try tx.rows("PRAGMA integrity_check").map { try $0["integrity_check"] }
      }
      #expect(integrity == ["ok"])
      let marks: [String] = try await db.read { tx in
        try tx.rows("SELECT \"mark\" FROM \"t\" ORDER BY \"id\"").map { try $0["mark"] }
      }
      #expect(marks == ["committed"])
    }
  }
}

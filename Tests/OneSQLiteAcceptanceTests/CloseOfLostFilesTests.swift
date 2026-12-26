import Foundation
import OneSQLite
import TestSupport
import Testing

/// SQLite copies the log into the file as the last connection closes, and deletes the log by its path. Where a file is lost that is the log
/// or the file of another, or the last place where the rows are.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct CloseOfLostFilesTests {
  /// The first row in the file, the second in the log alone.
  private func database(_ folder: URL) async throws -> (SQLiteDatabase, path: String) {
    let db = try await freshDatabase(folder)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    try await db.emptyWriteAheadLog()
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    return (db, try realPath(folder) + "/test.db")
  }

  private func atThePath(_ path: String) -> [Data?] {
    ["", "-wal"].map { FileManager.default.contents(atPath: path + $0) }
  }

  @Test(arguments: FateOfTheFiles.allCases)
  func probe(_ fate: FateOfTheFiles) async throws {
    try await withScratch { folder in
      for way in ["close", "empty"] {
        let sub = folder.appending(path: way)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let (db, path) = try await database(sub)
        _ = try fate.befall(path)
        let before = atThePath(path)
        var said = "ok"
        if way == "close" { await db.closeGivingUpLostFiles() } else {
          do { try await db.emptyWriteAheadLog() } catch { said = "\(error)".prefix(80).description }
        }
        let after = atThePath(path)
        print("PROBE", way, "|", fate.rawValue, "|", said, "| file", before[0]?.count ?? -1, "->", after[0]?.count ?? -1, before[0] == after[0] ? "same" : "CHANGED", "| log", before[1]?.count ?? -1, "->", after[1]?.count ?? -1, before[1] == after[1] ? "same" : "CHANGED")
      }
    }
  }
}

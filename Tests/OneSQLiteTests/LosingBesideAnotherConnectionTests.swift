import CSQLite
import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

@Suite struct LosingBesideAnotherConnectionTests {
  /// It is taken for the writer of the open that comes after it, and in its journal mode no log is there to delete. In a
  /// process of its own, as `losing` makes a layer of its own SQLite's default, which these tests have another for.
  @Test func aConnectionThatTheBodyOpenedBeforeInAnotherJournalModeIsNamedAsTheCause() async {
    await #expect(processExitsWith: .success) {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db").path
        let refused = await #expect(throws: SQLiteTestingError.self) {
          try await losing(.log, duringTheOpenOf: path) {
            let other = unsafe try otherConnection(
              path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
              running: "PRAGMA journal_mode = DELETE; CREATE TABLE \"t\" (\"x\" INTEGER)")
            defer { unsafe sqlite3_close_v2(other) }
            await (try SQLiteDatabase(path: path, file: .mustExist)).close()
          }
        }
        #expect(
          refused?.description
            == "losing(_:duringTheOpenOf:) could not delete the file beside `\(path)`: No such file or directory: let no other connection open the database in the body before that open, let this process delete in that folder, and let nothing else delete the file while the body runs"
        )
      }
    }
  }
}

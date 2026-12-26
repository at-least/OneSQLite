import OneSQLite
import TestSupport
import Testing

/// TestSupport's `withReadersHeld`, by which a test has other reads hold readers of a database.
@Suite struct HeldReadersTests {
  private struct EndedEarly: Error {}

  /// Held on, they would keep the database's files open in a folder that is deleted, and each its thread until `patience` is over.
  @Test func readersAreLetGoWhereTheTestThatHoldsThemThrows() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      await #expect(throws: EndedEarly.self) {
        try await withReadersHeld(db.readerCount, of: db) { throw EndedEarly() }
      }
      let count = try await db.read(within: .seconds(10)) { tx in
        try tx.oneValue("SELECT count(*) FROM \"t\"") as Int
      }
      #expect(count == 0)
      try await db.closeWithEveryFileThere()
    }
  }
}

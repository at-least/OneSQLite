import OneSQLite
import TestSupport
import Testing

/// What README says of `EXPLAIN QUERY PLAN` through `rows`.
@Suite struct PlanTests {
  /// SQLite writes a plan as it prepares the EXPLAIN, by the schema that the connection read last, and no step of one looks
  /// whether another connection changed it since.
  @Test func aReadersPlanIsByTheIndexThatAWriteHasMadeSince() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      func plans() async throws -> [[String]] {
        try await onEveryReader(of: db) { tx, _ in
          try tx.rows("EXPLAIN QUERY PLAN SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1)").map {
            try $0["detail"]
          }
        }
      }
      #expect(try await plans() == Array(repeating: ["SCAN t"], count: db.readerCount))
      try await db.write { tx in try tx.execute("CREATE INDEX \"byX\" ON \"t\" (\"x\")") }
      #expect(
        try await plans()
          == Array(
            repeating: ["SEARCH t USING COVERING INDEX byX (x=?)"], count: db.readerCount))
      try await db.closeWithEveryFileThere()
    }
  }
}

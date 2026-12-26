import Foundation
import OneSQLite
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  /// SQLite's own program, built beside the package: what it says of a statement's plan is what the package does.
  @Suite(.timeLimit(.minutes(testLimitInMinutes))) struct ProgramTests {
    /// By the option that the program has more, SQL can write over any page of the file: the library is to be without it.
    @Test func theProgramIsThePackagesOwnSQLiteWithTheSameOptionsAndTheOneThatRecoverNeeds()
      async throws
    {
      try await withScratch { folder in
        let db = try await freshDatabase(folder)
        let own: [String] = try await db.read { tx in
          try tx.values("SELECT sqlite_source_id()") + tx.values("PRAGMA compile_options")
        }
        let said = try await sqlite3(
          reading(folder), "SELECT sqlite_source_id()", "PRAGMA compile_options")
        #expect(said.filter { $0 != "ENABLE_DBPAGE_VTAB" } == own)
        #expect(said.contains("ENABLE_DBPAGE_VTAB"))
      }
    }

    @Test func theProgramPlansAStatementOfAFileThePackageHasOpenAsThePackageDoes() async throws {
      try await withScratch { folder in
        let db = try await freshDatabase(folder)
        try await db.write { tx in try tx.execute("CREATE INDEX \"byX\" ON \"t\" (\"x\")") }
        let planned: SQL = "DELETE FROM \"t\" WHERE \"x\" = \(1)"
        let own = try await db.read { tx in
          try tx.rows("EXPLAIN QUERY PLAN \(sql: planned)").map { try $0["detail"] as String }
        }
        #expect(own == ["SEARCH t USING INDEX byX (x=?)"])
        let said = try await sqlite3(
          reading(folder), "EXPLAIN QUERY PLAN \(planned.text)")
        #expect(said == ["QUERY PLAN", "`--" + own[0]])
      }
    }

    /// `.recover` is what README has in the section to which the words of a damaged file link.
    @Test func theProgramRecoversTheRowsOfADamagedFileThatStandOnNoDamagedPage() async throws {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db")
        let db = try await freshDatabase(folder)
        try await db.write { tx in
          for x in 1...5000 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
        }
        try await db.closeWithEveryFileThere()
        var bytes = try Data(contentsOf: path)
        // the fifth page: one of the leaves, as the table has more than those before it
        let page = 4 * 4096..<5 * 4096
        try #require(bytes.count > 10 * 4096)
        bytes.replaceSubrange(page, with: Data(repeating: 0xA5, count: page.count))
        try bytes.write(to: path)
        let damaged = try SQLiteDatabase(path: path.path, file: .mustExist)
        let refused = await #expect(throws: SQLiteError.self) {
          try await damaged.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") as [Int] }
        }
        #expect(
          refused?.description.contains(
            "#read-the-rows-out-of-a-damaged-file; the path they call F is ") == true)
        try await damaged.closeWithEveryFileThere()

        let statements = folder.appending(path: "recovered.sql")
        let said = try await sqlite3(reading(folder), ".recover")
        try Data(said.joined(separator: "\n").utf8).write(to: statements)
        let recovered = folder.appending(path: "recovered.db").path
        let read = try await sqlite3([recovered], ".read '\(statements.path)'")
        #expect(read.map { $0.trimmingCharacters(in: .whitespaces) } == ["defensive off"])
        let again = try SQLiteDatabase(path: recovered, file: .mustExist)
        let rows: [Int] = try await again.read { tx in
          try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
        }
        try await again.closeWithEveryFileThere()
        let lost = Set(1...5000).subtracting(rows).sorted()
        #expect(rows.count + lost.count == 5000, "each row once, and none made up")
        let (first, last) = (try #require(lost.first), try #require(lost.last))
        #expect(lost == Array(first...last), "only those of the one page are gone")
        #expect(lost.count < 1000)
      }
    }
  }

  /// The file `freshDatabase` makes, opened for reading alone.
  private func reading(_ folder: URL) -> [String] {
    ["-readonly", folder.appending(path: "test.db").path]
  }

  /// The lines SQLite's program prints for each of `statements` on `file`, the arguments that name it. Throws `NeverHappened`
  /// where it had not ended within `patience`.
  private func sqlite3(_ file: [String], _ statements: String...) async throws -> [String] {
    let program = try Child(
      try productsFolder().appending(path: "sqlite3").path,
      // -init: not the settings of whoever runs the tests
      arguments: ["-init", "/dev/null", "-batch"] + file + statements)
    let ended = try await onAThreadOfItsOwn {
      try program.toItsEnd(within: patience, awaiting: "the end of sqlite3 for \(statements)")
    }
    // the last is what stands behind the last newline: nothing
    return ended.printed.components(separatedBy: "\n").dropLast()
  }
#endif

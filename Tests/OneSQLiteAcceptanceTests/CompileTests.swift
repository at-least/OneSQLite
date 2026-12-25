import Foundation
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  struct Compiled {
    let exit: Int32
    let diagnostics: String
  }
#endif

/// The folder the build puts its products in: the first that holds OneSQLite.swiftmodule of the test runner's path, the test
/// bundle's path and the two folders above each. The bundle is a start too: on macOS the runner is the xctest host, in
/// the toolchain.
func productsFolder() throws -> URL {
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
      + "run swift build --build-tests; where it is built, correct the folders productsFolder() in CompileTests.swift looks in"
  )
}

private final class Anchor {}

#if !os(iOS)
  /// As many compilers at a time as there are cores.
  private let compilers = DispatchSemaphore(value: ProcessInfo.processInfo.activeProcessorCount)

  func compile(_ body: String, in folder: URL) async throws -> Compiled {
    try await compile(
      files: [
        "plant.swift": """
        import OneSQLite
        import OneSQLiteTesting

        func plant(_ db: SQLiteDatabase) async throws {
        \(body)
        }
        """
      ], in: folder)
  }

  /// The files as one module, by their names: the statements of a `main.swift` stand in no function.
  func compile(files: [String: String], flags: [String] = [], in folder: URL) async throws
    -> Compiled
  {
    try await onAThreadOfItsOwn {
      // no time of its own: all come here at once, and where the cores are few the last waits for many rounds. Each round ends,
      // as a compiler that does not is killed by `patienceForLongWork`, and the test that had it says so
      _ = compilers.wait(timeout: .distantFuture)
      defer { compilers.signal() }
      return try compiled(files, flags: flags, in: folder)
    }
  }

  /// Holds its thread until the compiler has ended.
  private func compiled(_ files: [String: String], flags: [String], in folder: URL) throws
    -> Compiled
  {
    let module = folder.appending(path: "module-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: module, withIntermediateDirectories: false)
    let paths = try files.sorted { $0.key < $1.key }.map { name, source in
      let file = module.appending(path: name)
      try Data(source.utf8).write(to: file)
      return file.path
    }
    let swiftc = try Child(
      "/usr/bin/env",
      arguments: [
        "swiftc", "-emit-sil", "-wmo", "-o", "/dev/null", "-swift-version", "6", "-I",
        try productsFolder().path,
        "-Xcc",
        "-fmodule-map-file=\(packageRoot.appending(path: "Sources/CSQLite/include/module.modulemap").path)",
      ] + flags + paths, joiningErrors: true)
    let ended = try swiftc.toItsEnd(
      within: patienceForLongWork, awaiting: "the end of swiftc on the sources\n\(files)\n")
    return Compiled(exit: ended.status, diagnostics: ended.printed)
  }

  @Suite struct CompileTests {
    static let plants: [(name: String, body: String, refusal: String)] = [
      (
        "an open that does not say what it expects at the path",
        "_ = try SQLiteDatabase(path: \"app.db\")",
        "missing argument for parameter 'file' in call"
      ),
      (
        "an await in a write",
        "_ = try await db.write { tx in await Task.yield(); try tx.execute(\"DELETE FROM t\"); return 1 }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "an await in a write that goes before the ordinary ones",
        "_ = try await db.write(turn: .beforeOrdinaryWritesThatWait) { tx in await Task.yield(); try tx.execute(\"DELETE FROM t\"); return 1 }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a write inside a write",
        "_ = try await db.write { tx in try await db.write { inner in try inner.execute(\"DELETE FROM t\") } }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a read inside a write",
        "_ = try await db.write { tx in try await db.read { r in try r.rows(\"SELECT 1 AS x\") } }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "the log emptied inside the write",
        "try await db.write { tx in try tx.execute(\"DELETE FROM t\"); try await db.emptyWriteAheadLog() }",
        "a body is synchronous: inside it read and write with the tx it was given (tx.rows, tx.row, tx.execute), and await before or after the call"
      ),
      (
        "an await in a read",
        "_ = try await db.read { tx in await Task.yield(); return try tx.rows(\"SELECT 1 AS x\").count }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "an await in a read with a limit",
        "_ = try await db.read(within: .seconds(1)) { tx in await Task.yield(); return try tx.rows(\"SELECT 1 AS x\").count }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "the transaction captured by a Task",
        "_ = try await db.write { tx in Task { try tx.execute(\"DELETE FROM t\") }; return 1 }",
        "risks causing data races"
      ),
      (
        "the transaction captured by a detached Task",
        "_ = try await db.read { tx in Task.detached { _ = try tx.rows(\"SELECT 1 AS x\") }; return 1 }",
        "risks causing data races"
      ),
      (
        "the transaction kept in a variable outside",
        "var kept: SQLiteWriteTx?\n_ = try await db.write { tx in kept = tx }\n_ = kept",
        "mutation of captured var 'kept' in concurrently-executing code"
      ),
      (
        "the transaction returned",
        "let tx = try await db.write { tx in tx }\n_ = tx",
        "Sendable"
      ),
      (
        "a String given as SQL",
        "let sql = \"DELETE FROM t\" + String(1)\n_ = try await db.write { tx in try tx.execute(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to rows",
        "let sql = \"SELECT 1 AS x\" + String(1)\n_ = try await db.read { tx in try tx.rows(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to row",
        "let sql = \"SELECT 1 AS x\" + String(1)\n_ = try await db.read { tx in try tx.row(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "an await in a write without foreign keys",
        "_ = try await db.writeWithoutForeignKeys { tx in await Task.yield(); return 1 }",
        "a body is synchronous: inside it read and write with the tx it was given"
      ),
      (
        "a value outside the closed set interpolated",
        """
        enum Kind: String { case a }
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE 'a' = \\(Kind.a)") }
        """,
        "convert this value to one of them (an enum's or an id's rawValue"
      ),
      (
        "a String given as a part of a statement",
        """
        let part = "x = " + String(1)
        _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE \\(sql: part)") }
        """,
        "\\(sql:) takes a SQL value, not a String: declare the part as `let part: SQL"
      ),
      (
        "an insert in a read",
        "_ = try await db.read { tx in try tx.insert(\"INSERT INTO t (x) VALUES (1)\") }",
        "'SQLiteReadTx' has no member 'insert'"
      ),
      (
        "an execute in a read",
        "_ = try await db.read { tx in try tx.execute(\"DELETE FROM t\") }",
        "'SQLiteReadTx' has no member 'execute'"
      ),
      (
        "a column read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lane: Lane = try tx.rows("SELECT 'draft' AS lane")[0]["lane"]
          return lane == .draft
        }
        """,
        "read it into one of them and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "a String given to insert",
        "let sql = \"INSERT INTO t (x) VALUES (\" + String(1) + \")\"\n_ = try await db.write { tx in try tx.insert(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to forEachRow",
        "let sql = \"SELECT 1 AS x\" + String(1)\n_ = try await db.read { tx in try tx.forEachRow(sql) { _ in } }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "an await in the closure of forEachRow",
        "_ = try await db.read { tx in try tx.forEachRow(\"SELECT 1 AS x\") { _ in await Task.yield() } }",
        "to parameter expecting synchronous function type"
      ),
      (
        "a String given to value",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in let n: Int64? = try tx.value(sql); return n }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to oneValue",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in let n: Int64 = try tx.oneValue(sql); return n }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to values",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in let ns: [Int64] = try tx.values(sql); return ns }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to prepare",
        "let sql = \"SELECT \" + String(1)\n_ = try await db.read { tx in try tx.prepare(sql) }",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a String given to executeWithoutSecureDelete",
        "let sql = \"DELETE FROM t WHERE x = \" + String(1)\ntry executeWithoutSecureDelete(sql, onDatabaseAt: \"app.db\")",
        "SQL is a string literal at the call, each value written in it as \\(value)"
      ),
      (
        "a value read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lane: Lane? = try tx.value("SELECT 'draft' AS lane")
          return lane == .draft
        }
        """,
        "read it into an Optional of one of them and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "one value read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lane: Lane = try tx.oneValue("SELECT 'draft' AS lane")
          return lane == .draft
        }
        """,
        "read it into one of them and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "values read as a type outside the closed set",
        """
        enum Lane: String { case draft }
        _ = try await db.read { tx in
          let lanes: [Lane] = try tx.values("SELECT 'draft' AS lane")
          return lanes.count
        }
        """,
        "read them into one of those and convert (an enum's or an id's init(rawValue:))"
      ),
      (
        "a String made SQL through the literal's initializer",
        """
        let built = "DELETE FROM t WHERE x = " + String(1)
        _ = SQL(stringLiteral: built)
        """,
        "cannot convert value of type 'String' to expected argument type 'StaticString'"
      ),
    ]

    /// More than the tests have threads and than Dispatch makes for work that blocks: on any of theirs, the wait for each
    /// to begin would last until the first gave up. The holders are started in `CallOrder`, so none waits for a turn on the
    /// tests' threads while the first is held.
    @Test func workThatHoldsItsThreadLeavesTheTestsTheirs() async throws {
      let held = (0..<128).map { _ in Latch() }
      let calls = CallOrder()
      let holders = held.map { latch in
        Task(executorPreference: calls) { try await onAThreadOfItsOwn { try latch.hold() } }
      }
      try await Latch.releaseOnceAllAreHeld(held)
      for holder in holders { try await holder.value }
    }

    @Test func theSameCommandBuildsWhatIsWrittenRight() async throws {
      try await withScratch { folder in
        let control = try await compile(
          """
          _ = try await db.write { tx in try tx.execute("DELETE FROM t"); return 1 }
          _ = try await db.write(turn: .beforeOrdinaryWritesThatWait) { tx in try tx.execute("DELETE FROM t"); return 1 }
          _ = try await db.read { tx in try tx.rows("SELECT 1 AS x").count }
          _ = try await db.read(within: .seconds(1)) { tx in try tx.rows("SELECT 1 AS x").count }
          let kept: SQL = "SELECT 1 AS x"
          let value: SQLiteValue = try await db.read { tx in try tx.rows(kept)[0]["x"] }
          _ = try await db.writeWithoutForeignKeys { tx in try tx.row("SELECT \\(value) AS x") }
          let ids: [Int64] = try await db.write { tx in
            let id = try tx.insert("INSERT INTO t (x) VALUES (1)")
            try tx.prepare("SELECT x FROM t WHERE x = \\(id)")
            var sum: Int64 = 0
            try tx.forEachRow("SELECT x FROM t WHERE x > \\(id)") { row in sum += try row["x"] }
            try tx.forEachRow("SELECT x FROM t") { row in
              try tx.execute("UPDATE u SET x = \\(try row["x"] as Int64)")
            }
            let n: Int = try tx.oneValue("SELECT count(*) FROM t")
            let first: Int64? = try tx.value("SELECT x FROM t ORDER BY x LIMIT 1")
            let found: [Int64?] = try tx.values("SELECT x FROM t LIMIT \\(literal: n)")
            return found.compactMap { $0 ?? first }
          }
          _ = ids
          try await db.emptyWriteAheadLog()
          try executeWithoutSecureDelete("DELETE FROM t WHERE x = \\(value)", onDatabaseAt: "app.db")
          let part: SQL = "x = \\(1)"
          let version = 3
          _ = try await db.read { tx in try tx.rows("SELECT 1 AS x WHERE \\(sql: part) LIMIT \\(literal: version)") }
          """, in: folder)
        #expect(control.exit == 0, "the control did not build: \(control.diagnostics)")
      }
    }

    @Test(arguments: plants.map(\.name)) func aPlantedMistakeDoesNotBuild(_ name: String)
      async throws
    {
      let plant = try #require(Self.plants.first { $0.name == name })
      try await withScratch { folder in
        let planted = try await compile(plant.body, in: folder)
        #expect(
          planted.exit != 0,
          "swiftc built the plant \"\(name)\", want it refused with: \(plant.refusal)")
        #expect(
          planted.diagnostics.contains(plant.refusal),
          "swiftc's words for the plant \"\(name)\" do not hold what is wanted, \(plant.refusal): \(planted.diagnostics)"
        )
      }
    }
  }
#endif

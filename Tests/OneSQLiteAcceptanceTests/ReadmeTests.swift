import Foundation
import TestSupport
import Testing

/// The blocks of README that a reader copies. What its other code says, `sqlite3`'s and the shell's, `LogWithoutDatabaseTests`
/// run where a step stands on it.
@Suite struct ReadmeTests {
  private struct Block {
    let language: String
    /// Of README, that of the block's first line of code.
    let line: Int
    /// Without the margin that a block in a list has.
    let code: String
  }

  private func lines() throws -> [Substring] {
    try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
      .split(separator: "\n", omittingEmptySubsequences: false)
  }

  private func blocks() throws -> [Block] {
    let lines = try lines()
    var blocks: [Block] = []
    var next = 0
    while let start = lines[next...].firstIndex(where: { $0.drop { $0 == " " }.hasPrefix("```") }) {
      let margin = lines[start].prefix { $0 == " " }
      let end = try #require(
        lines[(start + 1)...].firstIndex { $0 == margin + "```" },
        "README's block that begins in line \(start + 1) has no end: a line of its margin and ``` alone"
      )
      blocks.append(
        Block(
          language: String(lines[start].dropFirst(margin.count + 3)), line: start + 2,
          code: lines[(start + 1)..<end].map { $0.dropFirst(margin.count) }
            .joined(separator: "\n")))
      next = end + 1
    }
    return blocks
  }

  /// So that one of Swift is compiled below, and none is passed over unsaid.
  @Test func eachBlockOfREADMESaysItsLanguage() throws {
    for block in try blocks() {
      #expect(
        ["swift", "sql", "sh"].contains(block.language),
        "README's block at line \(block.line) says \"\(block.language)\" as its language, wanted swift, sql or sh after its ```: one of Swift is compiled by this suite, and the others are not"
      )
    }
  }

  /// Markdown has two ways to write a block, and `blocks()` finds the one.
  @Test func noBlockOfREADMEBeginsWithTildes() throws {
    for (index, line) in try lines().enumerated() {
      #expect(
        !line.drop { $0 == " " }.hasPrefix("~~~"),
        "README's line \(index + 1) begins with ~~~, as a block that no test looks at does: write ``` in its place, and in the line that ends the block"
      )
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// What README's samples leave to the reader's own program.
    private static let names = """
      import Foundation
      import OneSQLite

      let name = "a name"
      let id: Int64 = 1
      let ids: [Int64] = [1, 2]
      let sealed = Data()
      let path = "app.db"
      func stopWork() async {}
      func tellAPerson(_ message: String) async {}
      func deleteOldNotes(in db: SQLiteDatabase) async throws {}
      func makeNotes(old: Int, new: Int, in db: SQLiteDatabase) async throws {}
      """
    private static let database = """
      import OneSQLite

      let db = try! SQLiteDatabase(path: "app.db", file: .mustExist)
      """

    /// Of README itself, for its block that calls what another one has.
    private static let asking = """
      import OneSQLite

      func askEachReader(of db: SQLiteDatabase, _ statement: String) async -> Set<String> { [] }
      """

    private struct Toolchain: Decodable {
      struct Paths: Decodable { let runtimeResourcePath: String }
      let paths: Paths
    }

    private func answer(_ words: [String]) async throws -> String {
      let ended = try await onAThreadOfItsOwn {
        try Child("/usr/bin/env", arguments: words)
          .toItsEnd(within: patience, awaiting: "the end of \(words.joined(separator: " "))")
      }
      try #require(ended.status == 0, "\(words) ended with \(ended.status): \(ended.printed)")
      return ended.printed
    }

    /// Each as it is copied, in a file that has nothing else: an import that it lacks is refused. The names above stand in
    /// another file. The line for a Package.swift is told by its first word, and is compiled as a manifest is. swiftc names
    /// README's own lines.
    ///
    /// None is run, so what a statement of SQL in one says is not looked at: a misspelt word of it passes.
    @Test func eachBlockOfSwiftInREADMECompiles() async throws {
      let blocks = try blocks().filter { $0.language == "swift" }
      try #require(!blocks.isEmpty, "README has no block of Swift, wanted those of \"Use\"")
      let target = Data(try await answer(["swiftc", "-print-target-info"]).utf8)
      let resources = try JSONDecoder().decode(Toolchain.self, from: target).paths
        .runtimeResourcePath
      #if os(macOS)
        let platform = try await answer(["xcrun", "--show-sdk-platform-path"])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        // Testing is no part of the SDK there
        let testing = [
          "-F", platform + "/Developer/Library/Frameworks",
          "-plugin-path", resources + "/host/plugins/testing",
        ]
      #else
        let testing: [String] = []
      #endif
      try await withScratch { folder in
        try await withThrowingTaskGroup(of: Void.self) { group in
          for block in blocks {
            group.addTask {
              func atItsLine(_ start: String, _ line: Int) -> String {
                "#sourceLocation(file: \"README.md\", line: \(line))\n\(start)\(block.code)\n"
              }
              let compiled: Compiled
              if block.code.hasPrefix(".package(") {
                compiled = try await compile(
                  files: [
                    "manifest.swift": "import PackageDescription\n"
                      + atItsLine("let dependency: Package.Dependency =\n", block.line - 1)
                  ],
                  flags: [
                    "-I", resources + "/pm/ManifestAPI", "-package-description-version", "6.4",
                  ], in: folder)
              } else {
                var files = [
                  "main.swift": atItsLine("", block.line), "names.swift": Self.names,
                ]
                if !block.code.contains("let db = ") { files["database.swift"] = Self.database }
                if !block.code.contains("func askEachReader(") {
                  files["asking.swift"] = Self.asking
                }
                compiled = try await compile(files: files, flags: testing, in: folder)
              }
              #expect(
                compiled.exit == 0,
                "README's Swift at line \(block.line) does not compile: mend it there, with each import that it needs in the block itself, or give the names that it leaves to the reader's program in ReadmeTests.names. swiftc says: \(compiled.diagnostics)"
              )
            }
          }
          try await group.waitForAll()
        }
      }
    }
  #endif
}

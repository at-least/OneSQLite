import Foundation
import TestSupport
import Testing

// iOS has no Process to run git.
#if !os(iOS)
  @Suite struct PlaceTests {
    @Test func noUnitTestGoesThroughThePublicAPIAlone() async throws {
      try await refuseUnitTestsOfThePublicAPIAlone(in: packageRoot)
    }

    @Test(arguments: [
      ("import OneSQLite\nimport Testing\n\n@Suite struct S {\n  @Test func f() {}\n}\n", true),
      // named, and not imported
      (
        "import OneSQLite\nimport Testing\n\n/// `import CSQLite`\n@Test(arguments: [1]) func f(_: Int) {}\n",
        true
      ),
      ("import Testing\n\n@testable import OneSQLite\n\n@Test func f() {}\n", false),
      ("import Testing\n\n@testable import OneSQLiteTesting\n\n@Test func f() {}\n", false),
      ("import CSQLite\nimport Testing\n\n@Test func f() {}\n", false),
      ("private import CSQLite\nimport Testing\n\n@Test func f() {}\n", false),
      // what the tests share holds none
      ("import Foundation\n\n/// For a `@Test`.\nfunc helper() {}\n", false),
    ])
    func aUnitTestThatImportsNothingInternalIsRefused(_ source: String, isRefused: Bool)
      async throws
    {
      try await withScratch { checkout in
        let folder = checkout.appending(path: "Tests/OneSQLiteTests")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: folder.appending(path: "PlantedTests.swift"))
        // the rule reads the files git lists
        _ = try await answer(
          ["git", "init", "-q"], in: checkout, fix: "git's words above say what it lacks")
        guard isRefused else { return try await refuseUnitTestsOfThePublicAPIAlone(in: checkout) }
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseUnitTestsOfThePublicAPIAlone(in: checkout)
        }
        #expect(
          refused?.description.contains(
            "git mv Tests/OneSQLiteTests/PlantedTests.swift Tests/OneSQLiteAcceptanceTests/PlantedTests.swift"
          ) == true, "the refusal says: \(refused?.description ?? "nothing")")
      }
    }
  }

  private func refuseUnitTestsOfThePublicAPIAlone(in checkout: URL) async throws {
    let misplaced = try await filesGitLists(in: checkout, under: ["Tests/OneSQLiteTests"]).filter {
      guard $0.hasSuffix(".swift") else { return false }
      let source = try text(of: $0, in: checkout)
      return source.contains(/(?m)^ *@Test\b/)
        && !source.contains(/(?m)^ *(@testable import OneSQLite(Testing)?|(\w+ )?import CSQLite)$/)
    }
    guard misplaced.isEmpty else {
      throw TestSupportFailure(
        "\(misplaced.joined(separator: ", ")): a file with a @Test and neither @testable import OneSQLite (or OneSQLiteTesting) nor import CSQLite goes in and out through the public API alone, and is an acceptance test. Move each: "
          + misplaced.map {
            "git mv \($0) \($0.replacing("Tests/OneSQLiteTests/", with: "Tests/OneSQLiteAcceptanceTests/"))"
          }.joined(separator: " && "))
    }
  }
#endif

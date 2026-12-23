import Foundation
import TestSupport
import Testing

// iOS has no Process to run a script.
#if !os(iOS)
  /// Each runs the script itself with programs of its own in place of those that ask the network.
  ///
  /// One at a time, as Linux refuses to start a file that is open for writing ("Text file busy"): a child that another
  /// test starts while a program is written here holds that file open from its fork to its exec. one-gate.json runs this
  /// suite alone, so no other suite starts a child meanwhile. No other suite writes a program that it starts.
  @Suite(.serialized) struct ScriptTests {
    @Test(
      arguments: [
        ("update-sqlite.sh", ["3.54.0"], Int32(1)), ("update-sqlite.sh", ["--help"], 1),
        ("upstream-check.sh", [""], 2), ("upstream-check.sh", ["3.43.*"], 2),
        ("upstream-check.sh", ["3.55.0", "3.54.0"], 2),
      ])
    func aScriptGivenWhatItDoesNotTakeSaysSoAndAsksNobody(
      script: String, arguments: [String], status: Int32
    ) async throws {
      try await withCheckout(programs: noNetwork) { checkout in
        let ended = try await checkout.run(script, arguments: arguments)
        let said = ended.printed + ended.errors
        #expect(ended.status == status, "scripts/\(script) \(arguments) said: \(said)")
        #expect(!said.contains("asked the network"), "scripts/\(script) \(arguments) said: \(said)")
        let given = arguments.map { "\"\($0)\"" }.joined(separator: " ")
        #expect(
          said.contains("was given \(given), "), "scripts/\(script) \(arguments) said: \(said)")
      }
    }

    @Test func upstreamCheckSaysThatPinnedNamesNoReleaseAndAsksNobody() async throws {
      try await withCheckout(programs: noNetwork) { checkout in
        try Data("let pinnedRelease = \"3.55.0\"\n".utf8).write(to: checkout.pinned)
        let ended = try await checkout.run("upstream-check.sh", arguments: [])
        #expect(ended.status == 2)
        #expect(ended.errors == "", "what the programs that ask the network said")
        #expect(
          ended.printed.hasPrefix(
            "SQLite: Tests/OneSQLiteTests/Pinned.swift has no line let pinnedVersion = \"x.y.z\""),
          "upstream-check.sh said: \(ended.printed)")
      }
    }

    @Test(arguments: [("3.9.0", true), ("3.10.0", false), ("3.10.1", false), ("3.11.0", false)])
    func upstreamCheckCallsNewerOnlyAReleaseThatIs(checked: String, isNewer: Bool) async throws {
      let commit = String(repeating: "1", count: 40)
      try await withCheckout(programs: [
        "git": "printf '\(commit)\\trefs/tags/version-\(checked)\\n'",
        "curl": """
        case "$*" in
          *sqlite.org/download.html) echo PRODUCT,3.10.0,2026/sqlite-amalgamation-3100000.zip,1,abcd ;;
          *) echo '{}' ;;
        esac
        """,
      ]) { checkout in
        let ended = try await checkout.run("upstream-check.sh", arguments: [checked])
        let said = ended.printed + ended.errors
        #expect(
          said.contains("SQLite: newer upstream: 3.10.0") == isNewer,
          "upstream-check.sh \(checked), with 3.10.0 the newest, said: \(said)")
        #expect(ended.status == (isNewer ? 1 : 0), "upstream-check.sh \(checked) said: \(said)")
      }
    }

    @Test(arguments: [true, false]) func updateSQLiteTakesNoHeaderWithoutASourceID(hasOne: Bool)
      async throws
    {
      let sourceID = hasOne ? "#define SQLITE_SOURCE_ID \"2026-12-20 abcd\"" : ""
      try await withCheckout(programs: [
        "curl": """
        case "$*" in
          *download.html) printf 'PRODUCT,3.99.0,2026/sqlite-amalgamation-3990000.zip,4,abcd\\n' >"${@: -2:1}" ;;
          *changes.html) echo '<h3>2026-12-20 (3.99.0)</h3>' ;;
          *.zip) printf 'zip\\n' >"${@: -2:1}" ;;
        esac
        """,
        "openssl": "echo 'abcd *file'",
        "unzip": """
        from=${@: -1}/sqlite-amalgamation-3990000
        mkdir "$from"
        printf '#define SQLITE_VERSION "3.99.0"\\n%s\\n' '\(sourceID)' >"$from/sqlite3.h"
        touch "$from/sqlite3.c" "$from/shell.c"
        """,
      ]) { checkout in
        let before = try checkout.files()
        let ended = try await checkout.run("update-sqlite.sh", arguments: [])
        let after = try checkout.files()
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        let wanted =
          hasOne
          ? [
            "NOTICE", "Sources/CSQLite/include/sqlite3.h", "Sources/CSQLite/sqlite3.c",
            "Sources/sqlite3/shell.c", "Tests/OneSQLiteTests/Pinned.swift",
          ] : []
        let said = ended.printed + ended.errors
        #expect(ended.status == (hasOne ? 0 : 1), "update-sqlite.sh said: \(said)")
        #expect(changed == wanted, "the files changed, by update-sqlite.sh that said: \(said)")
        if !hasOne { #expect(ended.errors.contains("has no line #define SQLITE_SOURCE_ID")) }
      }
    }
  }

  /// On standard error, as the scripts read what these print.
  private let noNetwork = [
    "curl": "echo asked the network >&2; exit 99", "git": "echo asked the network >&2; exit 99",
  ]

  /// A copy of the scripts and of the files they read or write, and the folder of the programs they start in place of
  /// the machine's own.
  private struct ScriptCheckout {
    let root: URL
    let programs: URL
    var pinned: URL { root.appending(path: "Tests/OneSQLiteTests/Pinned.swift") }

    func run(_ script: String, arguments: [String]) async throws -> Ended {
      try await runToItsEnd(
        [root.appending(path: "scripts/\(script)").path] + arguments, in: root, searching: programs)
    }

    /// The bytes of each file, by its path from the root.
    func files() throws -> [String: Data] {
      let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
      return try Dictionary(
        uniqueKeysWithValues: paths.compactMap { path in
          let url = root.appending(path: path)
          var isFolder: ObjCBool = false
          _ = unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
          return isFolder.boolValue ? nil : (path, try Data(contentsOf: url))
        })
    }
  }

  private func withCheckout(
    programs: [String: String], _ body: (ScriptCheckout) async throws -> Void
  ) async throws {
    try await withScratch { root in
      let checkout = ScriptCheckout(root: root, programs: root.appending(path: "programs"))
      let files = FileManager.default
      for folder in [
        "programs", "scripts", "Sources/CSQLite/include", "Sources/sqlite3", "Tests/OneSQLiteTests",
      ] {
        try files.createDirectory(
          at: root.appending(path: folder), withIntermediateDirectories: true)
      }
      for file in [
        "scripts/update-sqlite.sh", "scripts/upstream-check.sh", "NOTICE",
        "Tests/OneSQLiteTests/Pinned.swift",
      ] {
        try files.copyItem(
          at: packageRoot.appending(path: file), to: root.appending(path: file))
      }
      for (name, script) in programs {
        let program = checkout.programs.appending(path: name)
        try Data("#!/usr/bin/env bash\n\(script)\n".utf8).write(to: program)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
      }
      try await body(checkout)
    }
  }
#endif

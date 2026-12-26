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

    @Test func upstreamCheckTellsWhatAPatchMendsApartOfTheReleaseVendoredAlone() async throws {
      let commit = String(repeating: "1", count: 40)
      try await withCheckout(
        programs: [
          "git": "printf '\(commit)\\trefs/tags/version-3.10.0\\n'",
          "curl": """
          case "$*" in
            *sqlite.org/download.html) echo PRODUCT,3.10.0,2026/sqlite-amalgamation-3100000.zip,1,abcd ;;
            *) echo '{"vulns": [{"id": "CVE-2026-1"}, {"id": "CVE-2026-12"}]}' ;;
          esac
          """,
        ], patches: ["01-aaaaaaaaaa.patch": "CVE: CVE-2026-12\nCVE: CVE-2026-3\n"]
      ) { checkout in
        try Data("let pinnedVersion = \"3.10.0\"\n".utf8).write(to: checkout.pinned)
        let notice = checkout.root.appending(path: "NOTICE")
        try Data("  01-aaaaaaaaaa.patch SHA-256 abcd\n".utf8).write(to: notice)
        let mended = "mended by a patch carried here: CVE-2026-12 (01-aaaaaaaaaa.patch)\n"
        let vendored = try await checkout.run("upstream-check.sh", arguments: [])
        #expect(vendored.status == 0)
        #expect(vendored.printed.contains("affecting this commit: CVE-2026-1\n"))
        #expect(vendored.printed.contains(mended), "it said: \(vendored.printed)")
        #expect(!vendored.printed.contains("CVE-2026-3"), "it said: \(vendored.printed)")

        try Data("CVE: CVE-2026-1\nCVE: CVE-2026-12\n".utf8).write(
          to: checkout.patches.appending(path: "01-aaaaaaaaaa.patch"))
        let allMended = try await checkout.run("upstream-check.sh", arguments: [])
        #expect(
          allMended.printed.contains(
            "SQLite: OSV knows none affecting this commit that no patch carried here mends\n"),
          "it said: \(allMended.printed)")

        // as it is while a patch was added and scripts/update-sqlite.sh has not run yet
        try Data("  02-aaaaaaaaaa.patch SHA-256 abcd\n".utf8).write(to: notice)
        let notApplied = try await checkout.run("upstream-check.sh", arguments: [])
        #expect(
          notApplied.printed.contains("affecting this commit: CVE-2026-1 CVE-2026-12\n"),
          "it said: \(notApplied.printed)")
        #expect(
          notApplied.printed.contains(
            "which puts it in: CVE-2026-1 (01-aaaaaaaaaa.patch) CVE-2026-12 (01-aaaaaaaaaa.patch)\n"
          ),
          "it said: \(notApplied.printed)")
        #expect(!notApplied.printed.contains("mended by"), "it said: \(notApplied.printed)")

        let released = try await checkout.run("upstream-check.sh", arguments: ["3.10.0"])
        #expect(released.status == 1)
        #expect(
          released.printed.contains("affecting this commit: CVE-2026-1 CVE-2026-12\n"),
          "it said: \(released.printed)")
      }
    }

    /// A vulnerability whose mend is in two check-ins, of which NOTICE names `applied` as put into sqlite3.c.
    @Test(arguments: [
      ([], "CVE-2026-1 (01-aaaaaaaaaa.patch) CVE-2026-1 (02-bbbbbbbbbb.patch)"),
      (["01-aaaaaaaaaa"], "CVE-2026-1 (02-bbbbbbbbbb.patch)"),
      (["02-bbbbbbbbbb"], "CVE-2026-1 (01-aaaaaaaaaa.patch)"),
      (["01-aaaaaaaaaa", "02-bbbbbbbbbb"], nil),
    ])
    func upstreamCheckCallsMendedOnlyWhatEveryPatchThatNamesItIsAppliedFor(
      applied: [String], notApplied: String?
    ) async throws {
      let commit = String(repeating: "1", count: 40)
      try await withCheckout(
        programs: [
          "git": "printf '\(commit)\\trefs/tags/version-3.10.0\\n'",
          "curl": """
          case "$*" in
            *sqlite.org/download.html) echo PRODUCT,3.10.0,2026/sqlite-amalgamation-3100000.zip,1,abcd ;;
            *) echo '{"vulns": [{"id": "CVE-2026-1"}]}' ;;
          esac
          """,
        ],
        patches: [
          "01-aaaaaaaaaa.patch": "CVE: CVE-2026-1\n", "02-bbbbbbbbbb.patch": "CVE: CVE-2026-1\n",
        ]
      ) { checkout in
        try Data("let pinnedVersion = \"3.10.0\"\n".utf8).write(to: checkout.pinned)
        try Data(applied.map { "  \($0).patch SHA-256 abcd\n" }.joined().utf8).write(
          to: checkout.root.appending(path: "NOTICE"))
        let said = try await checkout.run("upstream-check.sh", arguments: []).printed
        if let notApplied {
          #expect(said.contains("affecting this commit: CVE-2026-1\n"), "it said: \(said)")
          #expect(said.contains("which puts it in: \(notApplied)\n"), "it said: \(said)")
          #expect(!said.contains("mended by"), "it said: \(said)")
        } else {
          #expect(
            said.contains(
              "mended by a patch carried here: CVE-2026-1 (01-aaaaaaaaaa.patch 02-bbbbbbbbbb.patch)\n"
            ),
            "it said: \(said)")
          #expect(!said.contains("not mended yet"), "it said: \(said)")
        }
      }
    }

    @Test func updateSQLitePutsThePatchesIntoTheReleaseInTheOrderOfTheirNames() async throws {
      let patches = [
        "01-bbbbbbbbbb.patch": patch(from: "b", to: "second"),
        "02-aaaaaaaaaa.patch": patch(from: "second", to: "third"),
      ]
      try await withCheckout(
        programs: aRelease(sourceID: "#define SQLITE_SOURCE_ID \"2026-12-20 abcd\""),
        patches: patches
      ) { checkout in
        let ended = try await checkout.run("update-sqlite.sh", arguments: [])
        try #require(ended.status == 0, "update-sqlite.sh said: \(ended.printed + ended.errors)")
        let source = try text(of: "Sources/CSQLite/sqlite3.c", in: checkout.root)
        #expect(source == "a\nthird\nc\n")
        let notice = try text(of: "NOTICE", in: checkout.root)
        #expect(
          notice.contains(
            "  01-bbbbbbbbbb.patch SHA-256 abcd\n  02-aaaaaaaaaa.patch SHA-256 abcd\n"),
          "NOTICE says: \(notice)")
        #expect(notice.contains("  sqlite3.c as released SHA-256 abcd\n"))
      }
    }

    /// As it is on the day of a release that has the change of the first.
    @Test func updateSQLiteRefusesAPatchThatDoesNotApplyAndChangesNoFile() async throws {
      let patches = [
        "01-aaaaaaaaaa.patch": """
        Test: Sources/theirs/theirs.c SHA-256 abcd
        Goes-With: Tests/TheirsTests.swift
        Goes-With: Package.swift, the target: name: "theirs"

        """ + patch(from: "gone", to: "b"),
        "02-bbbbbbbbbb.patch": "Goes-With: Tests/OtherTests.swift\n"
          + patch(from: "b", to: "second"),
      ]
      try await withCheckout(
        programs: aRelease(sourceID: "#define SQLITE_SOURCE_ID \"2026-12-20 abcd\""),
        patches: patches
      ) { checkout in
        let before = try checkout.files()
        let ended = try await checkout.run("update-sqlite.sh", arguments: [])
        #expect(ended.status == 1)
        #expect(try checkout.files() == before)
        for words in [
          "Sources/CSQLite/patches/01-aaaaaaaaaa.patch does not apply to SQLite 3.99.0",
          """
          with 01-aaaaaaaaaa.patch, where it is deleted, go:
            Sources/theirs/theirs.c
            Tests/TheirsTests.swift
            Package.swift, the target: name: "theirs"

          """,
          "no file was changed", "3.99.0 has that change already, delete the patch",
          "otherwise make the patch anew",
        ] {
          #expect(ended.errors.contains(words), "update-sqlite.sh said: \(ended.errors)")
        }
        #expect(!ended.errors.contains("02-bbbbbbbbbb.patch does not apply"))
        #expect(!ended.errors.contains("OtherTests"), "update-sqlite.sh said: \(ended.errors)")
      }
    }

    /// Of the five files that it writes the third is cut to no bytes, as on a full disk, or is the last before a signal. A patch
    /// that was deleted and not committed yet stays deleted by the command.
    @Test(arguments: [("echo 'No space left on device' >&2; exit 1", 1), ("kill -TERM $PPID", 143)])
    func updateSQLiteStoppedWhileItWritesSaysTheCommandThatBringsTheFilesBack(
      fault: String, status: Int32
    ) async throws {
      var programs = aRelease(sourceID: "#define SQLITE_SOURCE_ID \"2026-12-20 abcd\"")
      programs["cp"] = """
        case "${@: -1}" in
          *OneSQLite-update*) ;;
          */shell.c) : >"${@: -1}"; \(fault) ;;
        esac
        exec /bin/cp "$@"
        """
      let deleted = "01-aaaaaaaaaa.patch"
      try await withCheckout(programs: programs, patches: [deleted: "a patch\n"]) { checkout in
        let sources = [
          "Sources/CSQLite/sqlite3.c", "Sources/CSQLite/include/sqlite3.h",
          "Sources/sqlite3/shell.c",
        ]
        for file in sources {
          try Data("the last release\n".utf8).write(to: checkout.root.appending(path: file))
        }
        for words in [
          ["init", "-q"], ["add", "-A"],
          [
            "-c", "user.name=t", "-c", "user.email=t", "-c", "commit.gpgsign=false", "commit",
            "-qm",
            "t",
          ],
        ] {
          _ = try await answer(
            ["git"] + words, in: checkout.root, fix: "git's words above say what it lacks")
        }
        try FileManager.default.removeItem(at: checkout.patches.appending(path: deleted))
        let before = try checkout.files()

        // the tests' threads block most signals, and a program starts with what the thread that starts it blocks
        let withNoneBlocked =
          "import os, signal, sys; signal.pthread_sigmask(signal.SIG_SETMASK, []); os.execv(sys.argv[1], sys.argv[1:])"
        let ended = try await runToItsEnd(
          [
            "python3", "-I", "-c", withNoneBlocked,
            checkout.root.appending(path: "scripts/update-sqlite.sh").path,
          ], in: checkout.root, searching: checkout.programs)
        #expect(ended.status == status, "update-sqlite.sh said: \(ended.errors)")
        let inPart = try checkout.files()
        #expect(inPart["Sources/CSQLite/sqlite3.c"] == Data("a\nb\nc\n".utf8))
        #expect(inPart["NOTICE"] == before["NOTICE"])
        #expect(
          ended.errors.contains("written in part"), "update-sqlite.sh said: \(ended.errors)")
        let command = try #require(
          ended.errors.split(separator: "\n").first { $0.hasPrefix("  git ") },
          "update-sqlite.sh said: \(ended.errors)")
        _ = try await answer(
          ["bash", "-c", String(command)], in: checkout.programs, fix: "it is the script's command")
        #expect(try checkout.files() == before)
      }
    }

    @Test(arguments: [true, false]) func updateSQLiteTakesNoHeaderWithoutASourceID(hasOne: Bool)
      async throws
    {
      let sourceID = hasOne ? "#define SQLITE_SOURCE_ID \"2026-12-20 abcd\"" : ""
      try await withCheckout(programs: aRelease(sourceID: sourceID)) { checkout in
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

  /// What scripts/update-sqlite.sh starts, giving it a release 3.99.0 whose sqlite3.c is `a`, `b` and `c`, a line each.
  private func aRelease(sourceID: String) -> [String: String] {
    [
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
      printf 'a\\nb\\nc\\n' >"$from/sqlite3.c"
      touch "$from/shell.c"
      """,
    ]
  }

  /// A patch of the second line of that sqlite3.c.
  private func patch(from old: String, to new: String) -> String {
    """
    --- a/Sources/CSQLite/sqlite3.c
    +++ b/Sources/CSQLite/sqlite3.c
    @@ -1,3 +1,3 @@
     a
    -\(old)
    +\(new)
     c

    """
  }

  /// A copy of the scripts and of the files they read or write, and the folder of the programs they start in place of
  /// the machine's own.
  private struct ScriptCheckout {
    let root: URL
    let programs: URL
    var pinned: URL { root.appending(path: "Tests/OneSQLiteTests/Pinned.swift") }
    var patches: URL { root.appending(path: "Sources/CSQLite/patches") }

    func run(_ script: String, arguments: [String]) async throws -> Ended {
      try await runToItsEnd(
        [root.appending(path: "scripts/\(script)").path] + arguments, in: root, searching: programs)
    }

    /// The bytes of each file but git's own, by its path from the root.
    func files() throws -> [String: Data] {
      let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
        !$0.hasPrefix(".git/")
      }
      return try Dictionary(
        uniqueKeysWithValues: paths.compactMap { path in
          let url = root.appending(path: path)
          var isFolder: ObjCBool = false
          _ = unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
          return isFolder.boolValue ? nil : (path, try Data(contentsOf: url))
        })
    }
  }

  /// With `patches` by their names, and none of those carried here.
  private func withCheckout(
    programs: [String: String], patches: [String: String] = [:],
    _ body: (ScriptCheckout) async throws -> Void
  ) async throws {
    try await withScratch { root in
      let checkout = ScriptCheckout(root: root, programs: root.appending(path: "programs"))
      let files = FileManager.default
      for folder in [
        "programs", "scripts", "Sources/CSQLite/include", "Sources/CSQLite/patches",
        "Sources/sqlite3",
        "Tests/OneSQLiteTests",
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
      for (name, patch) in patches {
        try Data(patch.utf8).write(to: checkout.patches.appending(path: name))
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

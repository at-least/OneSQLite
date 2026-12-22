import Foundation
import TestSupport
import Testing

// iOS has no Process to run openssl and git.
#if !os(iOS)
  @Suite struct VendoredTests {
    @Test func theVendoredFilesAreThoseNoticeNotes() async throws {
      try await refuseVendoredFilesOtherThanNoted(in: packageRoot)
    }

    @Test func theVendoredFilesAndNoOtherAreMarkedVendored() async throws {
      try await refuseMarksOtherThanTheVendoredFiles(in: packageRoot)
    }

    @Test func aVendoredFileOtherThanNoticeNotesIsRefused() async throws {
      try await withCheckout { checkout in
        try await refuseVendoredFilesOtherThanNoted(in: checkout)
        try append("// edited", to: checkout.appending(path: "Sources/CSQLite/include/sqlite3.h"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseVendoredFilesOtherThanNoted(in: checkout)
        }
        #expect(
          refused?.description.hasPrefix("Sources/CSQLite/include/sqlite3.h has SHA-256 ") == true)
      }
    }

    @Test func aVendoredFileNoticeDoesNotNameIsRefused() async throws {
      try await withCheckout { checkout in
        try Data("no hash\n".utf8).write(to: checkout.appending(path: "NOTICE"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseVendoredFilesOtherThanNoted(in: checkout)
        }
        #expect(
          refused?.description.contains(#"NOTICE has no line "  shell.c SHA-256 <hex>""#) == true)
      }
    }

    @Test func aFileNoticeNotesAndNoTestComparesIsRefused() async throws {
      try await withCheckout { checkout in
        try append("  sqlite3ext.h SHA-256 abcd", to: checkout.appending(path: "NOTICE"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseVendoredFilesOtherThanNoted(in: checkout)
        }
        #expect(
          refused?.description.hasPrefix("NOTICE notes a SHA-256 of sqlite3ext.h, which ") == true)
      }
    }

    @Test func noticeNamesEachFilesHash() {
      let notice = "  SHA-256  aaaa\n  sqlite3.c SHA-256 bbbb\n  shell.c SHA-256 cccc\n"
      #expect(notedSHA256(notice: notice, file: "sqlite3.c") == "bbbb")
      #expect(notedSHA256(notice: notice, file: "shell.c") == "cccc")
      #expect(notedSHA256(notice: notice, file: "sqlite3.h") == nil)
    }

    @Test func aVendoredFileNotMarkedIsRefused() async throws {
      try await withCheckout { checkout in
        try await refuseMarksOtherThanTheVendoredFiles(in: checkout)
        try append(
          "/Sources/sqlite3/shell.c -linguist-vendored",
          to: checkout.appending(path: ".gitattributes"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseMarksOtherThanTheVendoredFiles(in: checkout)
        }
        #expect(
          refused?.description.contains(
            #"write the line "/Sources/sqlite3/shell.c linguist-vendored" there"#) == true)
      }
    }

    @Test(arguments: ["linguist-vendored", "linguist-vendored=true"])
    func aFileOfOursMarkedVendoredIsRefused(_ mark: String) async throws {
      try await withCheckout { checkout in
        try append("/Tests/** \(mark)", to: checkout.appending(path: ".gitattributes"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseMarksOtherThanTheVendoredFiles(in: checkout)
        }
        #expect(
          refused?.description.contains("Tests/TestSupport/S.swift is not SQLite's own") == true)
      }
    }
  }

  private let vendoredFiles = [
    "Sources/CSQLite/sqlite3.c", "Sources/CSQLite/include/sqlite3.h", "Sources/sqlite3/shell.c",
  ]

  private func refuseVendoredFilesOtherThanNoted(in checkout: URL) async throws {
    let notice = try text(of: "NOTICE", in: checkout)
    let names = vendoredFiles.map { URL(filePath: $0).lastPathComponent }
    if let unknown = notice.matches(of: #/(?m)^  (\S+) SHA-256 /#).map({ String($0.output.1) })
      .first(where: { !names.contains($0) })
    {
      throw TestSupportFailure(
        "NOTICE notes a SHA-256 of \(unknown), which vendoredFiles in Tests/RepositoryTests/VendoredTests.swift does not "
          + "name, so no test compares it: add the file's path there, and its line to .gitattributes"
      )
    }
    var differ: [String] = []
    for file in vendoredFiles {
      let name = URL(filePath: file).lastPathComponent
      let got = try await sha256(of: file, in: checkout)
      if let noted = notedSHA256(notice: notice, file: name) {
        if got != noted { differ.append("\(file) has SHA-256 \(got), NOTICE says \(noted)") }
      } else {
        differ.append(
          "\(file) has SHA-256 \(got), and NOTICE has no line \"  \(name) SHA-256 <hex>\" to compare it with"
        )
      }
    }
    guard differ.isEmpty else {
      throw TestSupportFailure(
        "\(differ.joined(separator: "\n"))\nthese files and NOTICE's lines on them are written by "
          + "scripts/update-sqlite.sh alone: restore them as committed with git checkout HEAD -- NOTICE "
          + "\(vendoredFiles.joined(separator: " ")), or run scripts/update-sqlite.sh, which takes SQLite's "
          + "newest release and writes them all")
    }
  }

  /// By openssl, which macOS and Linux both carry.
  private func sha256(of file: String, in checkout: URL) async throws -> String {
    let digest = try await answer(
      ["openssl", "dgst", "-sha256", "-r", file], in: checkout,
      fix:
        "when the file is missing, restore it with git checkout HEAD -- \(file); any other fault is in openssl's "
        + "words above")
    return String(digest.prefix { $0 != " " })
  }

  /// The SHA-256 NOTICE notes for the vendored file named, from its line `  <name> SHA-256 <hex>`.
  private func notedSHA256(notice: String, file name: String) -> String? {
    let prefix = "  \(name) SHA-256 "
    return notice.split(separator: "\n").first { $0.hasPrefix(prefix) }.map {
      String($0.dropFirst(prefix.count))
    }
  }

  /// .gitattributes marks the vendored files and no other linguist-vendored, as a review leaves out what is marked.
  private func refuseMarksOtherThanTheVendoredFiles(in checkout: URL) async throws {
    // the answer is <path> NUL <attribute> NUL <value> NUL for each file
    let fields = try await answer(
      ["git", "check-attr", "-z", "linguist-vendored", "--"]
        + filesGitLists(in: checkout, under: ["."]),
      in: checkout, fix: "git's words above say what it lacks; the tests read a git checkout"
    ).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    let values = Dictionary(
      uniqueKeysWithValues: stride(from: 0, to: fields.count - 2, by: 3).map {
        (fields[$0], fields[$0 + 2])
      })
    // GitHub takes the mark given any value but false, as linguist-vendored=true
    let marked = Set(values.filter { !["unspecified", "unset", "false"].contains($0.value) }.keys)
    let unmarked = vendoredFiles.filter { values[$0] != "set" }.map {
      "\($0) is SQLite's own and .gitattributes gives it linguist-vendored \(values[$0] ?? "unspecified"), wanted set: write the line \"/\($0) linguist-vendored\" there"
    }
    let overmarked = marked.subtracting(vendoredFiles).sorted().map {
      "\($0) is not SQLite's own and .gitattributes marks it linguist-vendored, so no review would read it: name "
        + "there only \(vendoredFiles.joined(separator: ", ")), each by its whole path"
    }
    guard unmarked.isEmpty, overmarked.isEmpty else {
      throw TestSupportFailure((unmarked + overmarked).joined(separator: "\n"))
    }
  }

  /// Gives `body` a checkout whose vendored files, NOTICE and .gitattributes pass both rules.
  private func withCheckout(_ body: (URL) async throws -> Void) async throws {
    try await withScratch { checkout in
      let files = [
        "Tests/TestSupport/S.swift": "public import OneSQLite\n",
        "Sources/CSQLite/sqlite3.c": "c\n",
        "Sources/CSQLite/include/sqlite3.h": "h\n",
        "Sources/sqlite3/shell.c": "shell\n",
        ".gitattributes": vendoredFiles.map { "/\($0) linguist-vendored\n" }.joined(),
      ]
      for (file, text) in files {
        let url = checkout.appending(path: file)
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
      }
      var notice = ""
      for file in vendoredFiles {
        let name = URL(filePath: file).lastPathComponent
        notice += "  \(name) SHA-256 \(try await sha256(of: file, in: checkout))\n"
      }
      try Data(notice.utf8).write(to: checkout.appending(path: "NOTICE"))
      // the rules read the files git lists
      _ = try await answer(
        ["git", "init", "-q"], in: checkout, fix: "git's words above say what it lacks")
      try await body(checkout)
    }
  }

  private func append(_ line: String, to file: URL) throws {
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\(line)\n".utf8))
    try handle.close()
  }
#endif

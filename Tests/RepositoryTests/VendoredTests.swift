import Foundation
import TestSupport
import Testing

// iOS has no Process to run openssl and git.
#if !os(iOS)
  @Suite struct VendoredTests {
    @Test func theVendoredFilesAreThoseNoticeNotes() async throws {
      try await refuseVendoredFilesOtherThanNoted(in: packageRoot)
    }

    @Test func theVendoredFilesAreTheReleasedOnesWithThePatchesNoticeNotes() async throws {
      try await refuseChangesOtherThanThePatches(in: packageRoot)
    }

    @Test func eachPatchSaysAtItsHeadWhereItIsFrom() async throws {
      try await refusePatchesThatDoNotSayWhereTheyAreFrom(in: packageRoot)
    }

    @Test func theTestsOfSQLitesOwnAreThoseThePatchesNote() async throws {
      try await refuseTestsOfSQLitesOtherThanNoted(in: packageRoot)
    }

    @Test func eachPatchNamesWhatGoesWithIt() async throws {
      try await refuseHeadsThatDoNotNameWhatGoesWithThePatch(in: packageRoot)
    }

    @Test func packageSwiftExcludesTheFolderOfThePatchesWhileThereAreAny() async throws {
      try await refuseAnExcludeOtherThanOfThePatches(in: packageRoot)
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

    /// As one who writes the hash of a file that they edited into NOTICE leaves it.
    @Test func aChangeThatNoPatchMakesIsRefusedWhereNoticeNotesItToo() async throws {
      try await withCheckout { checkout in
        try await refuseChangesOtherThanThePatches(in: checkout)
        let file = "Sources/CSQLite/sqlite3.c"
        let before = try await sha256(of: file, in: checkout)
        try append("// edited", to: checkout.appending(path: file))
        let after = try await sha256(of: file, in: checkout)
        try replace(before, with: after, in: checkout.appending(path: "NOTICE"))
        try await refuseVendoredFilesOtherThanNoted(in: checkout)
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseChangesOtherThanThePatches(in: checkout)
        }
        #expect(
          refused?.description.hasPrefix(
            "Sources/CSQLite/sqlite3.c without the patches of Sources/CSQLite/patches has SHA-256 ")
            == true, "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    @Test(arguments: [
      (PatchFault.edited, "\(secondPatch) has SHA-256 "),
      (.notNoted, "03-cccccccccc.patch is not named by NOTICE"),
      (.missing, "\(secondPatch) is named by NOTICE and is not there"),
      (.notedInAnotherOrder, "NOTICE names the patches in the order "),
      (.notInTheFile, "\(secondPatch) cannot be taken out of the vendored files"),
    ])
    func aFaultOfThePatchesIsRefused(_ fault: PatchFault, saying words: String) async throws {
      try await withCheckout { checkout in
        let (notice, folder) = (
          checkout.appending(path: "NOTICE"), checkout.appending(path: patchFolder)
        )
        switch fault {
        case .edited: try append(" ", to: folder.appending(path: secondPatch))
        case .notNoted:
          try Data("one more\n".utf8).write(to: folder.appending(path: "03-cccccccccc.patch"))
        case .missing: try FileManager.default.removeItem(at: folder.appending(path: secondPatch))
        case .notedInAnotherOrder:
          var lines = try text(of: "NOTICE", in: checkout).split(separator: "\n").map(String.init)
          let first = try #require(lines.firstIndex { $0.hasPrefix("  \(firstPatch) ") })
          lines.swapAt(first, first + 1)
          try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: notice)
        case .notInTheFile:
          // as the first alone leaves it
          try replace(
            "third", with: "second", in: checkout.appending(path: "Sources/CSQLite/sqlite3.c"))
        }
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseChangesOtherThanThePatches(in: checkout)
        }
        #expect(
          refused?.description.contains(words) == true,
          "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    @Test(arguments: [
      "Check-in: https://sqlite.org/src/info/aaaaaaaaaa", "Parent: ", "Day: ", "Changes: ",
      "SQLite's words:",
    ])
    func aPatchThatDoesNotSayWhereItIsFromIsRefused(lacking line: String) async throws {
      try await withCheckout { checkout in
        try await refusePatchesThatDoNotSayWhereTheyAreFrom(in: checkout)
        try replace(line, with: "", in: checkout.appending(path: "\(patchFolder)/\(firstPatch)"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refusePatchesThatDoNotSayWhereTheyAreFrom(in: checkout)
        }
        #expect(
          refused?.description.contains("\(firstPatch) has no line \"\(line)") == true,
          "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    @Test func aTestOfSQLitesThatWasEditedIsRefused() async throws {
      try await withCheckout { checkout in
        try await refuseTestsOfSQLitesOtherThanNoted(in: checkout)
        try append("// edited", to: checkout.appending(path: sqlitesTest))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseTestsOfSQLitesOtherThanNoted(in: checkout)
        }
        #expect(refused?.description.hasPrefix("\(sqlitesTest) has SHA-256 ") == true)
      }
    }

    @Test(arguments: [
      (
        "Goes-With: Package.swift, the target: name: \"theirs\"\n", "",
        "Package.swift has the name theirs of the test that \(firstPatch) carries"
      ),
      (
        "name: \"theirs\"", "name: \"others\"",
        "says that Package.swift goes with it, and that has no text \"name: \"others\"\""
      ),
      (
        "Goes-With: Package.swift,", "Goes-With: Gone.swift\nGoes-With: Package.swift,",
        "says that Gone.swift goes with it, and that is not there"
      ),
      (
        "the target: name: \"theirs\"", "the target",
        "has the line \"Goes-With: Package.swift, the target\", wanted "
      ),
    ])
    func aHeadThatDoesNotNameWhatGoesWithItsPatchIsRefused(
      _ line: String, written other: String, saying words: String
    ) async throws {
      try await withCheckout { checkout in
        try await refuseHeadsThatDoNotNameWhatGoesWithThePatch(in: checkout)
        try replace(line, with: other, in: checkout.appending(path: "\(patchFolder)/\(firstPatch)"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseHeadsThatDoNotNameWhatGoesWithThePatch(in: checkout)
        }
        #expect(
          refused?.description.contains(words) == true,
          "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    @Test func theExcludeOfTheFolderOfThePatchesIsRefusedOnceTheLastIsGone() async throws {
      try await withCheckout { checkout in
        try await refuseAnExcludeOtherThanOfThePatches(in: checkout)
        try FileManager.default.removeItem(at: checkout.appending(path: patchFolder))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseAnExcludeOtherThanOfThePatches(in: checkout)
        }
        #expect(
          refused?.description.contains(#"delete exclude: ["patches"] and the comment"#) == true,
          "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    @Test func patchesThatPackageSwiftDoesNotExcludeAreRefused() async throws {
      try await withCheckout { checkout in
        try replace(
          #", exclude: ["patches"]"#, with: "", in: checkout.appending(path: "Package.swift"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseAnExcludeOtherThanOfThePatches(in: checkout)
        }
        #expect(
          refused?.description.contains(#"write exclude: ["patches"]"#) == true,
          "the refusal says: \(refused?.description ?? "nothing")")
      }
    }

    /// As the line stays where a patch is deleted with SQLite's test and without it.
    @Test func aMarkOfAFileThatIsNotThereIsRefused() async throws {
      try await withCheckout { checkout in
        try FileManager.default.removeItem(at: checkout.appending(path: sqlitesTest))
        try FileManager.default.removeItem(
          at: checkout.appending(path: "\(patchFolder)/\(firstPatch)"))
        let refused = await #expect(throws: TestSupportFailure.self) {
          try await refuseMarksOtherThanTheVendoredFiles(in: checkout)
        }
        #expect(
          refused?.description
            == ".gitattributes marks /\(sqlitesTest), and no such file is there: delete the line \"/\(sqlitesTest) linguist-vendored\""
        )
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
  /// The check-ins of SQLite's own that are in the vendored files and in no release, in the order of their names.
  private let patchFolder = "Sources/CSQLite/patches"

  // what `withCheckout` makes
  private let firstPatch = "01-aaaaaaaaaa.patch"
  private let secondPatch = "02-bbbbbbbbbb.patch"
  private let sqlitesTest = "Sources/theirs/theirs.c"
  private let releasedText = "a\nb\nc\n"
  private let releasedSHA256 =
    "880553fca8fcea94e325ee2cfb48e5a985cc797f39a14cc6d3cedecfeb2ae4d2"

  /// What can be wrong with the patches of a checkout.
  enum PatchFault { case edited, notNoted, missing, notedInAnotherOrder, notInTheFile }

  private func refuseVendoredFilesOtherThanNoted(in checkout: URL) async throws {
    let notice = try text(of: "NOTICE", in: checkout)
    let names = vendoredFiles.map { URL(filePath: $0).lastPathComponent }
    if let unknown = notice.matches(of: #/(?m)^  (\S+) SHA-256 /#).map({ String($0.output.1) })
      // the patches are `refuseChangesOtherThanThePatches`'s
      .first(where: { !names.contains($0) && !$0.hasSuffix(".patch") })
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

  /// Taken out of the vendored files again, last one first, the patches leave the files of the release: so the files hold each
  /// patch whole, and no other change.
  private func refuseChangesOtherThanThePatches(in checkout: URL) async throws {
    let rewrite =
      "run scripts/update-sqlite.sh, which puts the patches of \(patchFolder) into SQLite's newest release and writes the "
      + "vendored files and NOTICE"
    let notice = try text(of: "NOTICE", in: checkout)
    let noted = notice.matches(of: #/(?m)^  (\S+\.patch) SHA-256 (\S+)$/#).map {
      (name: String($0.output.1), hash: String($0.output.2))
    }
    let there = try await patches(in: checkout)
    var faults: [String] = []
    for name in there where !noted.contains(where: { $0.name == name }) {
      faults.append(
        "\(patchFolder)/\(name) is not named by NOTICE, so nothing says that it is in the vendored files: \(rewrite)"
      )
    }
    for (name, wanted) in noted {
      let file = "\(patchFolder)/\(name)"
      guard there.contains(name) else {
        faults.append(
          "\(file) is named by NOTICE and is not there: restore it with git checkout HEAD -- \(file); where it was "
            + "deleted because a release has its change, \(rewrite)")
        continue
      }
      let got = try await sha256(of: file, in: checkout)
      if got != wanted {
        faults.append(
          "\(file) has SHA-256 \(got), NOTICE says \(wanted): restore it with git checkout HEAD -- \(file), or \(rewrite)"
        )
      }
    }
    if faults.isEmpty, noted.map(\.name) != there {
      faults.append(
        "NOTICE names the patches in the order \(noted.map(\.name).joined(separator: ", ")), and they are applied in "
          + "that of their names, \(there.joined(separator: ", ")): \(rewrite)")
    }
    guard faults.isEmpty else { throw TestSupportFailure(faults.joined(separator: "\n")) }

    try await withScratch { released in
      for file in vendoredFiles {
        let copy = released.appending(path: file)
        try FileManager.default.createDirectory(
          at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: checkout.appending(path: file), to: copy)
      }
      for name in there.reversed() {
        // with no setting of the user's, by which git may mend white space, and outside any repository, in which it would
        // leave out a path that is not under the working folder
        let ended = try await runToItsEnd(
          [
            "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1",
            "GIT_CEILING_DIRECTORIES=\(released.deletingLastPathComponent().path)",
            "git", "apply", "--reverse", "--whitespace=nowarn",
            checkout.appending(path: "\(patchFolder)/\(name)").path,
          ], in: released)
        guard ended.status == 0 else {
          throw TestSupportFailure(
            "\(patchFolder)/\(name) cannot be taken out of the vendored files, so they do not hold it whole; git says: "
              + "\(ended.errors)restore them with git checkout HEAD -- \(vendoredFiles.joined(separator: " ")), or \(rewrite)"
          )
        }
      }
      for file in vendoredFiles {
        let got = try await sha256(of: file, in: released)
        let name = URL(filePath: file).lastPathComponent
        guard let wanted = notedSHA256(notice: notice, file: "\(name) as released") else {
          throw TestSupportFailure(
            "NOTICE has no line \"  \(name) as released SHA-256 <hex>\", with which \(file) without the patches is compared: \(rewrite)"
          )
        }
        guard got == wanted else {
          throw TestSupportFailure(
            "\(file) without the patches of \(patchFolder) has SHA-256 \(got), and NOTICE says that the release's has "
              + "\(wanted): it has a change that no patch makes. Restore it with git checkout HEAD -- \(file) NOTICE; a "
              + "change of SQLite's own is carried as a patch, as AGENTS.md says")
        }
      }
    }
  }

  /// The names of the files in `patchFolder`, in the order in which scripts/update-sqlite.sh applies them.
  private func patches(in checkout: URL) async throws -> [String] {
    try await filesGitLists(in: checkout, under: [patchFolder]).map {
      URL(filePath: $0).lastPathComponent
    }
  }

  /// What stands in a patch before its first change.
  private func head(ofPatch name: String, in checkout: URL) throws -> String {
    let patch = try text(of: "\(patchFolder)/\(name)", in: checkout)
    return String(
      patch.prefix(upTo: patch.firstRange(of: "\n--- a/")?.lowerBound ?? patch.endIndex))
  }

  private func refusePatchesThatDoNotSayWhereTheyAreFrom(in checkout: URL) async throws {
    var faults: [String] = []
    for name in try await patches(in: checkout) {
      guard let checkIn = name.wholeMatch(of: #/[0-9]{2}-([0-9a-f]{10})\.patch/#)?.output.1 else {
        faults.append(
          "\(patchFolder)/\(name) is not named <two digits, its place in the order>-<the first ten digits of SQLite's "
            + "check-in>.patch: rename it with git mv, and run scripts/update-sqlite.sh")
        continue
      }
      let lines = try head(ofPatch: name, in: checkout).split(separator: "\n")
      for wanted in [
        "Check-in: https://sqlite.org/src/info/\(checkIn)", "Parent: ", "Day: ", "Changes: ",
        "SQLite's words:",
      ] where !lines.contains(where: { $0.hasPrefix(wanted) }) {
        faults.append(
          "\(patchFolder)/\(name) has no line \"\(wanted)…\" before its first change: write it from the check-in's "
            + "page, https://sqlite.org/src/info/\(checkIn), and run scripts/update-sqlite.sh")
      }
    }
    guard faults.isEmpty else { throw TestSupportFailure(faults.joined(separator: "\n")) }
  }

  /// The tests of SQLite's own that the patches' heads name.
  private func testsOfSQLites(in checkout: URL) async throws -> [(file: String, sha256: String)] {
    try await patches(in: checkout).flatMap {
      testsOfSQLites(head: try head(ofPatch: $0, in: checkout))
    }
  }

  /// Those that one head names, as `Test: <path> SHA-256 <hex>`.
  private func testsOfSQLites(head: String) -> [(file: String, sha256: String)] {
    head.matches(of: #/(?m)^Test: (\S+) SHA-256 (\S+)$/#).map {
      (file: String($0.output.1), sha256: String($0.output.2))
    }
  }

  private func refuseTestsOfSQLitesOtherThanNoted(in checkout: URL) async throws {
    var differ: [String] = []
    for (file, noted) in try await testsOfSQLites(in: checkout) {
      let got = try await sha256(of: file, in: checkout)
      if got != noted {
        differ.append(
          "\(file) has SHA-256 \(got), and the patch in \(patchFolder) that names it says \(noted): it is SQLite's own, "
            + "carried as it is; restore it with git checkout HEAD -- \(file)")
      }
    }
    guard differ.isEmpty else { throw TestSupportFailure(differ.joined(separator: "\n")) }
  }

  /// The lines `Goes-With:` of the patches' heads are what somebody deletes with a patch, as scripts/update-sqlite.sh tells
  /// them: each names what is there, and none is left out that names the test of SQLite's own.
  private func refuseHeadsThatDoNotNameWhatGoesWithThePatch(in checkout: URL) async throws {
    let start = "Goes-With: "
    var faults: [String] = []
    for name in try await patches(in: checkout) {
      let patch = "\(patchFolder)/\(name)"
      let head = try head(ofPatch: name, in: checkout)
      let tests = testsOfSQLites(head: head).map(\.file)
      var going = tests
      for line in head.split(separator: "\n") where line.hasPrefix(start) {
        guard let parts = line.wholeMatch(of: #/Goes-With: ([^,]+)(?:, [^:]+: (.+))?/#)?.output
        else {
          faults.append(
            "\(patch) has the line \"\(line)\", wanted \"\(start)<path>\" or \"\(start)<path>, <what of it>: <text that stands there>\""
          )
          continue
        }
        let file = String(parts.1)
        going.append(file)
        if !FileManager.default.fileExists(atPath: checkout.appending(path: file).path) {
          faults.append("\(patch) says that \(file) goes with it, and that is not there")
        } else if let wanted = parts.2, !(try text(of: file, in: checkout)).contains(wanted) {
          faults.append(
            "\(patch) says that \(file) goes with it, and that has no text \"\(wanted)\"")
        }
      }
      for test in tests {
        let named = URL(filePath: test).deletingPathExtension().lastPathComponent
        // the test itself has its name in most cases, and git grep ends with 1 where no file has it
        let found = try await runToItsEnd(
          ["git", "grep", "--untracked", "-zlF", "-e", named, "--", ".", ":!\(patchFolder)"],
          in: checkout)
        guard found.status <= 1 else {
          throw TestSupportFailure("\(found.errors)git grep … ended with \(found.status)")
        }
        let files = found.printed.split(separator: "\0").map(String.init)
        for file in files where !going.contains(file) {
          faults.append(
            "\(file) has the name \(named) of the test that \(name) carries, and the patch's head does not say that it goes "
              + "with the patch: write the line \"\(start)\(file)\" there, or \"\(start)\(file), <what of it>: <text that "
              + "stands there>\" where a part of the file goes")
        }
      }
    }
    guard faults.isEmpty else {
      throw TestSupportFailure(
        "\(faults.joined(separator: "\n"))\nmend the lines at the patch's head, before its first change, and run "
          + "scripts/update-sqlite.sh, which writes the patch's SHA-256 into NOTICE")
    }
  }

  /// SwiftPM warns every program that uses the package of an exclude that names nothing, and of files that it does not know.
  private func refuseAnExcludeOtherThanOfThePatches(in checkout: URL) async throws {
    let exclude = #"exclude: ["patches"]"#
    let isExcluded = try text(of: "Package.swift", in: checkout).contains(exclude)
    let hasPatches = try await !patches(in: checkout).isEmpty
    if isExcluded, !hasPatches {
      throw TestSupportFailure(
        "Package.swift has \(exclude) and \(patchFolder) holds no patch: delete \(exclude) and the comment on the patches "
          + "above it, from the target CSQLite")
    }
    if hasPatches, !isExcluded {
      throw TestSupportFailure(
        "\(patchFolder) holds patches and Package.swift has no \(exclude): write \(exclude) in the target CSQLite, as SwiftPM "
          + "knows no file that ends in .patch")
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

  /// The SHA-256 NOTICE notes for what is named, from its line `  <name> SHA-256 <hex>`.
  private func notedSHA256(notice: String, file name: String) -> String? {
    let prefix = "  \(name) SHA-256 "
    return notice.split(separator: "\n").first { $0.hasPrefix(prefix) }.map {
      String($0.dropFirst(prefix.count))
    }
  }

  /// .gitattributes marks the vendored files and no other linguist-vendored, as a review leaves out what is marked.
  private func refuseMarksOtherThanTheVendoredFiles(in checkout: URL) async throws {
    let vendoredFiles = try await vendoredFiles + testsOfSQLites(in: checkout).map(\.file)
    // the answer is <path> NUL <attribute> NUL <value> NUL for each file
    let files = try await filesGitLists(in: checkout, under: ["."])
    let fields = try await answer(
      ["git", "check-attr", "-z", "linguist-vendored", "--"] + files, in: checkout,
      fix: "git's words above say what it lacks; the tests read a git checkout"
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
      "\($0) is not SQLite's own and .gitattributes marks it linguist-vendored, so no review would read it: where it "
        + "is a test of SQLite's whose patch is gone from \(patchFolder), delete it, its target in Package.swift and the test that "
        + "runs it; name there only \(vendoredFiles.joined(separator: ", ")), each by its whole path"
    }
    // a whole path from the root, with no pattern in it
    let stale = try text(of: ".gitattributes", in: checkout).matches(
      of: #/(?m)^\/([^\s*?\[]+)[ \t].*$/#
    ).filter { !files.contains(String($0.output.1)) }.map {
      ".gitattributes marks /\($0.output.1), and no such file is there: delete the line \"\($0.output.0)\""
    }
    guard unmarked.isEmpty, overmarked.isEmpty, stale.isEmpty else {
      throw TestSupportFailure((unmarked + overmarked + stale).joined(separator: "\n"))
    }
  }

  /// Gives `body` a checkout whose vendored files, patches, NOTICE and .gitattributes pass all the rules above.
  private func withCheckout(_ body: (URL) async throws -> Void) async throws {
    try await withScratch { checkout in
      func patch(_ checkIn: String, from old: String, to new: String, test: String = "") -> String {
        """
        Check-in: https://sqlite.org/src/info/\(checkIn)
        Parent: https://sqlite.org/src/info/0000000000
        Day: 2026-12-20
        Changes: src/b.c
        \(test)
        SQLite's words:
          Mend b.

        --- a/Sources/CSQLite/sqlite3.c
        +++ b/Sources/CSQLite/sqlite3.c
        @@ -1,3 +1,3 @@
         a
        -\(old)
        +\(new)
         c

        """
      }
      // the SHA-256 of "theirs\n"
      let theirs = "ed9c86a61e05623abeb71f9eeda8780dab0e28a2f69bb54813f99a2ec4b3602f"
      // the second changes what the first made, so that they go in and out in one order alone
      let files = [
        "Tests/TestSupport/S.swift": "public import OneSQLite\n",
        "Package.swift":
          ".target(name: \"CSQLite\", exclude: [\"patches\"]), .executableTarget(name: \"theirs\")\n",
        sqlitesTest: "theirs\n",
        "\(patchFolder)/\(firstPatch)": patch(
          "aaaaaaaaaa", from: "b", to: "second",
          test: """
            Test: \(sqlitesTest) SHA-256 \(theirs)
            Goes-With: Package.swift, the target: name: "theirs"
            Goes-With: .gitattributes, the line: /\(sqlitesTest) linguist-vendored

            """),
        "\(patchFolder)/\(secondPatch)": patch("bbbbbbbbbb", from: "second", to: "third"),
        "Sources/CSQLite/sqlite3.c": releasedText.replacing("b", with: "third"),
        "Sources/CSQLite/include/sqlite3.h": "h\n",
        "Sources/sqlite3/shell.c": "shell\n",
        ".gitattributes": (vendoredFiles + [sqlitesTest]).map { "/\($0) linguist-vendored\n" }
          .joined(),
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
        let carried = try await sha256(of: file, in: checkout)
        notice += "  \(name) SHA-256 \(carried)\n"
        let isPatched = file == "Sources/CSQLite/sqlite3.c"
        notice += "  \(name) as released SHA-256 \(isPatched ? releasedSHA256 : carried)\n"
      }
      for name in [firstPatch, secondPatch] {
        let noted = try await sha256(of: "\(patchFolder)/\(name)", in: checkout)
        notice += "  \(name) SHA-256 \(noted)\n"
      }
      try Data(notice.utf8).write(to: checkout.appending(path: "NOTICE"))
      // the rules read the files git lists
      _ = try await answer(
        ["git", "init", "-q"], in: checkout, fix: "git's words above say what it lacks")
      try await body(checkout)
    }
  }

  /// Throws where `old` is not in the file.
  private func replace(_ old: String, with new: String, in file: URL) throws {
    let text = try String(contentsOf: file, encoding: .utf8)
    try #require(text.contains(old), "\(file.path) has no \(old.debugDescription)")
    try Data(text.replacing(old, with: new).utf8).write(to: file)
  }

  private func append(_ line: String, to file: URL) throws {
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\(line)\n".utf8))
    try handle.close()
  }
#endif

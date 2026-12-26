import Foundation
import TestSupport
import Testing

/// A heading of a README, by the names that a link leads to it by.
struct ReadmeHeading {
  /// The one that GitHub makes of its text: in lower case, with a hyphen for each space, and without what is no letter, digit,
  /// hyphen or underscore.
  let link: String
  /// Those of the lines right above it that are an `<a name="…"></a>` each.
  let oldNames: [String]
  /// Whether a line that begins with "1. " is under it.
  private(set) var hasSteps = false

  static func all(in readme: String) -> [ReadmeHeading] {
    var isInCode = false
    var names: [String] = []
    var headings: [ReadmeHeading] = []
    for line in readme.split(separator: "\n") {
      if line.hasPrefix("```") { isInCode.toggle() }
      if isInCode { continue }
      if let anchor = line.wholeMatch(of: /<a name="([^"]+)"><\/a>/) {
        names.append(String(anchor.1))
        continue
      }
      if let text = line.wholeMatch(of: /#{1,6} +(.+)/)?.1 {
        let link = text.lowercased().replacing(" ", with: "-").filter {
          $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
        headings.append(ReadmeHeading(link: link, oldNames: names))
      } else if line.hasPrefix("1. "), !headings.isEmpty {
        headings[headings.count - 1].hasSteps = true
      }
      names = []
    }
    return headings
  }
}

/// The words of an installed program's errors link to the README of today, as they name no version: so its steps can be mended
/// after a release, and so a heading that a release links to stays for good.
@Suite struct ReadmeHeadingsTests {
  /// The links in the words of the errors, each with the first version that has it. One is added, and none is ever taken away.
  private static let linkedByReleases = [
    ("a-log-without-its-database", "0.19.1"),
    ("an-empty-file-without-a-log", "0.20.0"),
    ("a-file-that-was-replaced-during-the-open", "0.20.0"),
    ("watch-the-files-of-an-open-database", "0.21.0"),
    ("a-file-that-is-no-database", "0.21.1"),
    ("read-the-rows-out-of-a-damaged-file", "0.21.1"),
    ("before-you-open-a-database-that-was-moved", "0.22.0"),
  ]

  private func faults(ofTheHeadingsIn readme: String) -> [String] {
    let headings = ReadmeHeading.all(in: readme)
    return Self.linkedByReleases.compactMap { link, version in
      if headings.contains(where: { $0.link == link || $0.oldNames.contains(link) }) { return nil }
      return
        "README has no heading #\(link), to which the errors of OneSQLite \(version) and later link: a program built with one is installed, and who reads its words would look for the steps by which no row is lost, and find none. The heading may not go. Where it was renamed, write its old name in a line of its own right above the new heading: <a name=\"\(link)\"></a>. Where its steps moved, write that line above the heading that has them now. README's headings are \(headings.map(\.link))"
    }
  }

  private func readme() throws -> String {
    try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
  }

  @Test func eachHeadingThatAReleasedVersionsErrorsLinkToIsThere() throws {
    #expect(faults(ofTheHeadingsIn: try readme()) == [])
  }

  @Test func aHeadingThatIsRenamedKeepsItsOldNameAsAnAnchor() throws {
    let heading = "\n## A file that is no database\n"
    let readme = try readme()
    try #require(readme.contains(heading))
    let renamed = readme.replacing(heading, with: "\n## A file of another kind\n")
    let refused = try #require(faults(ofTheHeadingsIn: renamed).first)
    let anchor = "<a name=\"a-file-that-is-no-database\"></a>"
    #expect(refused.contains(anchor), "\(refused)")
    #expect(
      faults(
        ofTheHeadingsIn: readme.replacing(
          heading, with: "\n\(anchor)\n## A file of another kind\n")) == [])
    #expect(
      faults(ofTheHeadingsIn: renamed + "\n\(anchor)\n\nNo heading.\n").count == 1,
      "an anchor above no heading leads to no steps")
  }

  /// Else a heading that the next version links to could go after it.
  @Test func eachLinkInTheWordsOfTheErrorsIsAmongThoseThatStay() throws {
    let sources = packageRoot.appending(path: "Sources/OneSQLite")
    let kept = Self.linkedByReleases.map(\.0)
    var found: Set<String> = []
    for file in try FileManager.default.contentsOfDirectory(
      at: sources, includingPropertiesForKeys: nil)
    where file.pathExtension == "swift" {
      let source = try String(contentsOf: file, encoding: .utf8)
      #expect(
        source.firstMatch(of: /one-sqlite#[a-z0-9_-]+/) == nil,
        "\(file.lastPathComponent) has a link to README written out, which SQLiteError.addressOfTheSteps does not have: write \\(ReadmeSteps.…) in a literal of the type Words, of the case whose text is the heading's link"
      )
      guard file.lastPathComponent == "Words.swift" else { continue }
      for link in source.matches(of: /case [a-zA-Z]+ = "([a-z0-9_-]+)"/).map({ String($0.1) }) {
        found.insert(link)
        #expect(
          kept.contains(link),
          "\(file.lastPathComponent) links to README's #\(link), which is not in ReadmeHeadingsTests.linkedByReleases: add (\"\(link)\", \"<the next version>\") there, as a program built with that version leads its reader to this heading for good"
        )
      }
    }
    #expect(
      !found.isEmpty,
      "no link was found in Sources/OneSQLite/Words.swift: look at how the words link now")
  }
}

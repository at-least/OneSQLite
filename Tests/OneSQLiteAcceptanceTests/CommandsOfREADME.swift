import Foundation
import TestSupport
import Testing

/// The command, where README gives it.
func commandOfREADME(_ command: String) throws -> String {
  let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
  return try #require(
    readme.contains(command) ? command : nil,
    "README does not give the command `\(command)`: correct it, or what this test runs")
}

/// What a line of README's commands prints, given in the folder, with this package's own `sqlite3`.
func shell(_ command: String, in folder: URL) async throws -> String {
  let line = "cd '\(folder.path)' && PATH='\(try productsFolder().path)':$PATH && \(command)"
  let child = try Child("/bin/sh", arguments: ["-c", line], joiningErrors: true)
  return try await onAThreadOfItsOwn {
    try child.toItsEnd(within: patience, awaiting: "the end of \(command)")
  }.printed
}

/// The lines of a function of Swift in README or in a test's own file, from its first line of documentation to its end, without
/// the margin that it has there: so a test holds that README has the very function that it runs.
func function(in text: String, beginningWith firstWords: String) throws -> [String] {
  let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  let start = try #require(
    lines.firstIndex { $0.drop { $0 == " " }.hasPrefix(firstWords) },
    "no line begins with \"\(firstWords)\"")
  let margin = lines[start].prefix { $0 == " " }
  let end = try #require(
    lines[start...].firstIndex { $0 == margin + "}" },
    "no line ends the function whose documentation begins with \"\(firstWords)\"")
  return lines[start...end].map { String($0.dropFirst(margin.count)) }
}

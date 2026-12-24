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

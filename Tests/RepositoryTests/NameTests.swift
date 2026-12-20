import Foundation
import TestSupport
import Testing

// iOS has no Process to run git.
#if !os(iOS)
  @Suite struct NameTests {
    @Test func noNameBuiltOrLinkedDiffersFromAnotherByCaseAlone() async throws {
      let modulemaps = try await filesGitLists(in: packageRoot, under: ["Sources"]).filter {
        $0.hasSuffix("module.modulemap")
      }
      let names =
        namesBuiltAndLinked(manifest: try text(of: "Package.swift", in: packageRoot))
        + (try modulemaps.flatMap { namesLinked(modulemap: try text(of: $0, in: packageRoot)) })
      let clashes = caseClashes(names)
      guard clashes.isEmpty else {
        throw TestSupportFailure(
          "\(clashes.joined(separator: ", ")) differ only by case, which macOS's file system takes as one name. "
            + "They are written as name: \"…\" or linkedLibrary(\"…\") in Package.swift, or as link \"…\" in a "
            + "module.modulemap under Sources. Rename the one that is OneSQLite's own target or product, in "
            + "Package.swift: a system library keeps its name")
      }
    }

    @Test func namesThatDifferByCaseAreFound() {
      let manifest = #"""
        .target(name: "Webp"), .target(name: "OneSQLite"),
        linkerSettings: [.linkedLibrary("webp")]
        """#
      let names =
        namesBuiltAndLinked(manifest: manifest) + namesLinked(modulemap: #"link "onesqlite""#)
      #expect(names == ["Webp", "OneSQLite", "webp", "onesqlite"])
      #expect(caseClashes(names) == ["OneSQLite and onesqlite", "Webp and webp"])
      #expect(caseClashes(["OneSQLite", "OneSQLite", "CSQLite"]) == [])
    }
  }

  /// The names a manifest gives (its package, targets and products) and the libraries it links, which must not differ by
  /// case alone: on macOS's case-insensitive file system a target `Webp` builds libWebp.a among the -L folders, which
  /// `-lwebp` then finds instead of a system's libwebp.
  private func namesBuiltAndLinked(manifest: String) -> [String] {
    quoted(after: #"name: ""#, in: manifest) + quoted(after: #"linkedLibrary(""#, in: manifest)
  }

  /// The libraries a module map links.
  private func namesLinked(modulemap: String) -> [String] {
    quoted(after: #"link ""#, in: modulemap)
  }

  private func quoted(after opening: String, in text: String) -> [String] {
    text.components(separatedBy: opening).dropFirst().compactMap { rest in
      rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
    }
  }

  /// Each pair of names that differ only by case, as `A and a`.
  private func caseClashes(_ names: [String]) -> [String] {
    var seen: [String: String] = [:]
    var clashes: [String] = []
    for name in Set(names).sorted() {
      if let first = seen[name.lowercased()] {
        clashes.append("\(first) and \(name)")
      } else {
        seen[name.lowercased()] = name
      }
    }
    return clashes
  }
#endif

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

    /// swift format breaks a line longer than its limit after `(` and after `name:`.
    @Test(arguments: ["", "\n      "]) func namesThatDifferByCaseAreFound(lineBreak: String) {
      let manifest = """
        .target(name: \(lineBreak)"Webp"), .target(name: \(lineBreak)"OneSQLite"),
        linkerSettings: [.linkedLibrary(\(lineBreak)"webp", .when(platforms: [.linux]))]
        """
      let names =
        namesBuiltAndLinked(manifest: manifest) + namesLinked(modulemap: #"link  "onesqlite""#)
      #expect(names == ["Webp", "OneSQLite", "webp", "onesqlite"])
      #expect(caseClashes(names) == ["OneSQLite and onesqlite", "Webp and webp"])
      #expect(caseClashes(["OneSQLite", "OneSQLite", "CSQLite"]) == [])
    }
  }

  /// The names a manifest gives (its package, targets and products) and the libraries it links, which must not differ by
  /// case alone: on macOS's case-insensitive file system a target `Webp` builds libWebp.a among the -L folders, which
  /// `-lwebp` then finds instead of a system's libwebp.
  private func namesBuiltAndLinked(manifest: String) -> [String] {
    quoted(by: #/name:\s*"([^"]*)"/#, in: manifest)
      + quoted(by: #/linkedLibrary\(\s*"([^"]*)"/#, in: manifest)
  }

  /// The libraries a module map links; the frameworks (`link framework "…"`) are not looked for among the -L folders.
  private func namesLinked(modulemap: String) -> [String] {
    quoted(by: #/link\s+"([^"]*)"/#, in: modulemap)
  }

  private func quoted(by pattern: Regex<(Substring, Substring)>, in text: String) -> [String] {
    text.matches(of: pattern).map { String($0.output.1) }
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

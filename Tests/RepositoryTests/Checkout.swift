import Dispatch
import Foundation
import TestSupport
import Testing

// iOS starts no other program.
#if !os(iOS)
  func text(of file: String, in checkout: URL) throws -> String {
    do {
      return try String(contentsOf: checkout.appending(path: file), encoding: .utf8)
    } catch {
      throw TestSupportFailure(
        "\(file) cannot be read: \(error)\nwhen it is missing, restore it with git checkout HEAD -- \(file); "
          + "any other fault is in the error's words above")
    }
  }

  /// The files under `folders` that git tracks or would add, by their paths from the checkout's root; one deleted and not
  /// yet committed is left out.
  func filesGitLists(in checkout: URL, under folders: [String]) async throws -> [String] {
    let listed = try await answer(
      ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--"] + folders,
      in: checkout, fix: "git's words above say what it lacks; the tests read a git checkout")
    return Set(listed.split(separator: "\0").map(String.init)).filter {
      FileManager.default.fileExists(atPath: checkout.appending(path: $0).path)
    }.sorted()
  }

  /// What the program prints. Throws its errors and `fix` where it ended with another status than 0, and `NeverHappened`
  /// where it had not ended within `patience`.
  func answer(_ words: [String], in folder: URL, fix: String) async throws -> String {
    let ended = try await runToItsEnd(words, in: folder)
    guard ended.status == 0 else {
      throw TestSupportFailure(
        "\(ended.errors)\(words.prefix(4).joined(separator: " ")) … ended with \(ended.status): \(fix)"
      )
    }
    return ended.printed
  }

  struct Ended {
    let status: Int32
    let printed: String
    let errors: String
  }

  /// Starts `words` with `searching` before the folders of PATH. Throws `NeverHappened` where the program had not ended
  /// within `patience`.
  ///
  /// By Foundation's Process, which on Linux may crash where some 1,300 files are open (`Child` of TestSupport): one-gate.json
  /// runs each suite of this target in a process of its own, which opens no database.
  func runToItsEnd(_ words: [String], in folder: URL, searching programs: URL? = nil) async throws
    -> Ended
  {
    let path = try #require(
      ProcessInfo.processInfo.environment["PATH"], "the tests run with no PATH")
    return try await withScratch { scratch in
      let (printed, errors) = (
        scratch.appending(path: "printed"), scratch.appending(path: "errors")
      )
      for file in [printed, errors] { try Data().write(to: file) }
      let process = Process()
      process.executableURL = URL(filePath: "/usr/bin/env")
      // a git hook's GIT_DIR and its like would name another repository
      process.arguments =
        ["-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE"]
        + ["-u", "GIT_COMMON_DIR", "-u", "GIT_OBJECT_DIRECTORY"]
        + ["PATH=\(programs.map { "\($0.path):" } ?? "")\(path)"] + words
      process.currentDirectoryURL = folder
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = try FileHandle(forWritingTo: printed)
      process.standardError = try FileHandle(forWritingTo: errors)
      let exited = DispatchSemaphore(value: 0)
      process.terminationHandler = { _ in exited.signal() }
      try process.run()
      let named = words.prefix(4).joined(separator: " ")
      do {
        try await waitOffPool(for: exited, awaiting: "the end of \(named) …")
      } catch {
        process.terminate()
        throw error
      }
      return Ended(
        status: process.terminationStatus,
        printed: try String(contentsOf: printed, encoding: .utf8),
        errors: try String(contentsOf: errors, encoding: .utf8))
    }
  }
#endif

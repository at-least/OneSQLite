import Dispatch
import Foundation
import OneSQLite
import TestSupport

/// What OneSQLiteMemoryChild tells of one read, which it makes in a process of its own: no other test's memory counts there.
struct MeasuredRead {
  /// The bytes of the rows, or the files that hold the text it looked for.
  let count: Int
  /// By how much the read raised the most memory that the process had had until then.
  let kilobytesGrown: Int

  init(_ call: String, of path: String) async throws {
    let child = try Child(
      try productsFolder().appending(path: "OneSQLiteMemoryChild").path, arguments: [call, path])
    let ended = try await onAThreadOfItsOwn {
      try child.toItsEnd(
        within: patienceForLongWork, awaiting: "the end of OneSQLiteMemoryChild \(call)")
    }
    let said = ended.printed.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
    guard ended.status == 0, said.count == 2 else {
      throw TestSupportFailure(
        "OneSQLiteMemoryChild \(call) \(path) ended with \(ended.status) and printed \(ended.printed.debugDescription), wanted 0 and two numbers, what it read and the kilobytes that its memory grew by: "
          + "what stopped it is on standard error")
    }
    (count, kilobytesGrown) = (said[0], said[1])
  }
}

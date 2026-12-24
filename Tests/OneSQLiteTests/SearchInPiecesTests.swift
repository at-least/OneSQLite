import Foundation
import TestSupport
import Testing

@testable import OneSQLiteTesting

/// `filesHolding` reads a file a piece at a time: where a text stands makes no difference to what it finds.
@Suite struct SearchInPiecesTests {
  private static let text = "words to look for"
  private static let piece = bytesReadAtATime

  /// Where the text begins, and how long the file is.
  static let places: [(where: String, start: Int, size: Int)] = [
    ("at the start", 0, 3 * piece),
    ("with its last byte in the second piece", piece - text.utf8.count + 1, 3 * piece),
    ("with its first byte alone in the first piece", piece - 1, 3 * piece),
    ("at the end of the first piece", piece - text.utf8.count, 3 * piece),
    ("across the end of the second piece", 2 * piece - 5, 3 * piece),
    ("in the last bytes of a file of whole pieces", 2 * piece - text.utf8.count, 2 * piece),
    ("in the last bytes, across the end of a piece", piece - 5, piece - 5 + text.utf8.count),
    ("alone in a small file", 0, text.utf8.count),
  ]

  @Test(arguments: places.map(\.where)) func aTextIsFoundWhereverItStands(_ name: String)
    async throws
  {
    let (_, start, size) = try #require(Self.places.first { $0.where == name })
    try await withScratch { folder in
      let file = folder.appending(path: "test.db")
      var bytes = Data(repeating: UInt8(ascii: "w"), count: size)
      bytes.replaceSubrange(start..<start + Self.text.utf8.count, with: Data(Self.text.utf8))
      try bytes.write(to: file)
      #expect(try filesHolding(Self.text, ofDatabaseAt: file.path) == ["test.db"])
      // all but its last byte
      bytes[start + Self.text.utf8.count - 1] = UInt8(ascii: "w")
      try bytes.write(to: file)
      #expect(try filesHolding(Self.text, ofDatabaseAt: file.path) == [])
    }
  }

  @Test func aTextLongerThanAPieceIsFound() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "test.db")
      let long = String(repeating: "a", count: 2 * Self.piece) + "b"
      try Data(("a" + long + "c").utf8).write(to: file)
      #expect(try filesHolding(long, ofDatabaseAt: file.path) == ["test.db"])
      #expect(try filesHolding(long + "b", ofDatabaseAt: file.path) == [])
    }
  }

  @Test func anEmptyFileHoldsNoText() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "test.db")
      try Data().write(to: file)
      #expect(try filesHolding(Self.text, ofDatabaseAt: file.path) == [])
    }
  }
}

import Foundation

/// A text that SQLite reads (a statement, a piece of one, a name) as SQLite compares it: by its bytes. Two Strings are equal
/// also where only the way an accent is written differs, and a dictionary with String for its key finds the one by the other:
/// a statement kept for one table would then run for another.
struct ExactText: Hashable {
  private let text: String

  init(_ text: String) {
    var text = text
    // its bytes in one piece, which a String that Foundation holds need not have
    text.makeContiguousUTF8()
    self.text = text
  }

  /// In one call for all the bytes: this runs at each call of a kept statement.
  static func == (one: ExactText, other: ExactText) -> Bool {
    unsafe one.withBytes { one in
      unsafe other.withBytes { other in
        guard one.count == other.count else { return false }
        guard let start = one.baseAddress, let second = other.baseAddress else {
          return true
        }
        return unsafe memcmp(start, second, one.count) == 0
      }
    }
  }

  func hash(into hasher: inout Hasher) {
    unsafe withBytes { unsafe hasher.combine(bytes: $0) }
    // no byte of UTF-8, so that of two texts in a row the end of the first counts
    hasher.combine(0xFF as UInt8)
  }

  private func withBytes<T>(_ body: (UnsafeRawBufferPointer) -> T) -> T {
    guard
      let result = text.utf8.withContiguousStorageIfAvailable({
        unsafe body(UnsafeRawBufferPointer($0))
      })
    else {
      fatalError(
        "a fault of OneSQLite: a String made contiguous gave its UTF-8 in no one piece; look at ExactText.init"
      )
    }
    return result
  }
}

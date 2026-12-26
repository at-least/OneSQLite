/// README's steps that the words of an error lead to, each by the link of its heading. A released version links there for good:
/// ReadmeHeadingsTests holds each.
enum ReadmeSteps: String, CaseIterable, Hashable, Sendable {
  case aLogWithoutItsDatabase = "a-log-without-its-database"
  case anEmptyFileWithoutALog = "an-empty-file-without-a-log"
  case aFileThatWasReplacedDuringTheOpen = "a-file-that-was-replaced-during-the-open"
  case watchTheFilesOfAnOpenDatabase = "watch-the-files-of-an-open-database"
  case aFileThatIsNoDatabase = "a-file-that-is-no-database"
  case readTheRowsOutOfADamagedFile = "read-the-rows-out-of-a-damaged-file"
  case beforeYouOpenADatabaseThatWasMoved = "before-you-open-a-database-that-was-moved"

  var address: String { "https://github.com/at-least/one-sqlite#\(rawValue)" }
}

/// The words of an error, and the first of README's steps that they lead to: `\(ReadmeSteps.…)` in a literal writes the address and
/// notes the steps, so `SQLiteError.addressOfTheSteps` cannot differ from what the words say. A text from outside, as a path or
/// SQLite's own words, notes none, whatever address stands in it.
struct Words: ExpressibleByStringInterpolation, Hashable, Sendable {
  private(set) var text: String
  private(set) var steps: ReadmeSteps?

  /// Of words that were made before, with the steps that were noted then.
  init(_ text: String, steps: ReadmeSteps? = nil) {
    self.text = text
    self.steps = steps
  }

  init(stringLiteral text: String) { self.init(text) }

  init(stringInterpolation: Interpolation) { self = stringInterpolation.words }

  static func + (words: Words, more: Words) -> Words {
    Words(words.text + more.text, steps: words.steps ?? more.steps)
  }

  struct Interpolation: StringInterpolationProtocol {
    fileprivate var words = Words("")

    init(literalCapacity: Int, interpolationCount: Int) {
      words.text.reserveCapacity(literalCapacity)
    }

    mutating func appendLiteral(_ literal: String) { words.text += literal }
    mutating func appendInterpolation(_ text: String) { words.text += text }
    mutating func appendInterpolation(_ number: some BinaryInteger) { words.text += "\(number)" }
    mutating func appendInterpolation(_ number: Double) { words.text += "\(number)" }
    mutating func appendInterpolation(_ duration: Duration) { words.text += "\(duration)" }
    mutating func appendInterpolation(_ steps: ReadmeSteps) {
      words = words + Words(steps.address, steps: steps)
    }
    mutating func appendInterpolation(_ more: Words) { words = words + more }
  }
}

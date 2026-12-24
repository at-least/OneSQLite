import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The numbers that README says and the code has. The wait of an open that names none is not among them, as README does not say
/// it.
@Suite struct ReadmeNumbersTests {
  private static let words = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
  ]
  private static let ordinals = [
    "zeroth", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
    "tenth",
  ]

  /// Its lines joined, as a sentence goes on over several.
  private func readme() throws -> String {
    try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// How long SQLite tries for the log's index before it answers SQLITE_PROTOCOL: the sum of the pauses that `walTryBeginRead`
  /// makes, by the two lines of the SQLite carried that say them.
  private func secondsOfSQLitesOwnTries() throws -> Double {
    let sqlite = try String(
      contentsOf: packageRoot.appending(path: "Sources/CSQLite/sqlite3.c"), encoding: .utf8)
    let limit = try #require(
      sqlite.firstMatch(of: /#define WAL_RETRY_PROTOCOL_LIMIT (\d+)/).flatMap { Int($0.1) },
      "sqlite3.c has no WAL_RETRY_PROTOCOL_LIMIT: look at how its walTryBeginRead ends its tries now"
    )
    let pause = try #require(
      sqlite.firstMatch(of: /if\( \*pCnt>=10 \) nDelay = \(cnt-9\)\*\(cnt-9\)\*(\d+);/)
        .flatMap { Int($0.1) },
      "sqlite3.c has other pauses between the tries of walTryBeginRead: count the seconds by them here"
    )
    return Double((10...limit).reduce(0) { $0 + ($1 - 9) * ($1 - 9) * pause }) / 1_000_000
  }

  @Test func eachNumberThatREADMESaysIsTheOneTheCodeHas() throws {
    let readme = try readme()
    let readers = SQLiteDatabase.readersOfEachOpen
    let seconds = try secondsOfSQLitesOwnTries()
    let number = Self.words[readers]
    let ofTheReaders = [
      "one file, one writer connection and \(number) readers",
      "wait for the writer, or for one of the \(number) readers: none is refused",
      "\(number.capitalized) reads run side by side (`db.readerCount`), and a \(Self.ordinals[1 + readers]) waits for one of them.",
      "It waits where all \(number) readers have a read under way.",
      "Past it a read still waiting for one of the \(number) readers, or for another program's lock",
      "ask each of the \(number) readers too,",
      "as all \(number) were asked then.",
      "does not prove that all \(number) were asked:",
    ].map { ($0, "SQLiteDatabase.readersOfEachOpen") }
    let sentences =
      ofTheReaders + [
        (
          "gives no thread for one of the \(Self.words[1 + readers]) throws",
          "SQLiteDatabase.readersOfEachOpen and the writer"
        ),
        ("up to \(Connection.keptLimit) on each connection", "Connection.keptLimit"),
        (
          "the permissions SQLite gives it, 0\(String(Connection.permissionsOfANewFile, radix: 8)) less the process's umask",
          "Connection.permissionsOfANewFile"
        ),
        (
          "SQLite tries for some \(Self.words[Int(seconds.rounded())]) seconds",
          "walTryBeginRead of sqlite3.c, whose pauses are \(seconds) s together"
        ),
      ]
    let sqlite = try String(
      contentsOf: packageRoot.appending(path: "Sources/CSQLite/sqlite3.c"), encoding: .utf8)
    #expect(
      sqlite.contains(
        "# define SQLITE_DEFAULT_FILE_PERMISSIONS 0\(String(Connection.permissionsOfANewFile, radix: 8))\n"
      ),
      "SQLite gives a file it makes other permissions than Connection.permissionsOfANewFile")
    for (sentence, constant) in sentences {
      // apart, as the test's words would hold all of README
      let isSaid = readme.contains(sentence)
      #expect(
        isSaid,
        "README does not say \"\(sentence)\", whose number is that of \(constant): correct README's number, or the sentence here where README has other words for it"
      )
    }
    // and in a sentence that is not among those above
    for said in readme.matches(of: /(\w+) readers/).map({ String($0.1) })
    where Self.words.contains(said) || Int(said) != nil {
      #expect(
        said == Self.words[readers],
        "README says \"\(said) readers\", and SQLiteDatabase.readersOfEachOpen is \(readers)")
    }
  }
}

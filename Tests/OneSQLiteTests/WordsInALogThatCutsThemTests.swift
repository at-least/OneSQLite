import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// A system's log can cut a message, as macOS's unified log does after some 1,015 bytes. So of a refusal of an open that leads to
/// README's steps, what was found, what is not to be done now and the link to the steps come first, and end within 900 bytes of UTF-8
/// where the path has 200. Then come the paths that the steps call `F` and `L`, and last what holds only where no database ever was
/// there, and what can be of any length: SQLite's own words and the system's.
@Suite struct WordsInALogThatCutsThemTests {
  private static let bound = 900
  private static let lengthOfThePath = 200
  private static let link = "https://github.com/at-least/one-sqlite#"
  private static let paths = "; the path they call F is `"

  /// Each refusal of an open whose words lead to steps.
  /// `everyLinkInTheSourcesIsInTheWordsOfARefusalHeldHere` finds one that is missing here.
  enum Refusal: String, CaseIterable, CustomTestStringConvertible {
    case noFile, noFileAsAFileIsInThePath, emptyFile, logWithoutDatabase, noDatabase
    case deletedFolder, emptyFileWithATooLongName, tooLongName, tooLongPath,
      pathThatTheSystemRefuses
    case codeOfNoDatabase, codeOfADamagedFile, codeOfAShortRead
    case fileReplaced, fileGone, fileAwayForATime, linkToAnotherFile, linkToNoFile
    case logLost, logLostAndLinkToAnotherFile, logAwayForATime, sharedMemoryLost
    case logLostAndNoThread, logLostAndALock, logLostAndTheIndexHeld, logLostAndNotCopied
    case logLostAndCopiedInPart, logLostAndAFileBesideHinders
    case fileGoneAndALock, fileGoneAndNoDatabase, fileGoneAndNoThread
    var testDescription: String { rawValue }

    /// What is not to be done before the steps say so.
    var prohibitions: [String] {
      switch self {
      case .noFile, .noFileAsAFileIsInThePath:
        [
          "make no file there", "let no program start that opens this path",
          "end none that may still have that database open",
        ]
      case .emptyFile, .logWithoutDatabase:
        [
          "Delete nothing", "let no program start that opens this path",
          "end none that may still have that database open", "look at it with no other tool",
        ]
      case .noDatabase:
        [
          "Delete nothing", "put nothing at the path", "let no program start that opens it",
          "end none that may still have that database open", "look at it with no other tool",
        ]
      case .deletedFolder:
        ["make no file in its place", "end no program that may still have it open"]
      case .emptyFileWithATooLongName:
        [
          "Delete nothing", "do not rename the file before the steps have been taken",
          "let no program start that opens this path",
          "end none that may still have that database open",
        ]
      // nothing was found that a wrong step could cost
      case .tooLongName, .tooLongPath, .pathThatTheSystemRefuses: []
      case .codeOfNoDatabase:
        [
          "delete nothing", "put nothing at the path",
          "end no program that may still have that database open",
        ]
      case .codeOfADamagedFile: ["do not end it", "put no copy at the path"]
      case .codeOfAShortRead:
        [
          "do not end it", "delete nothing", "put nothing at the path",
          "let no program start that opens it",
        ]
      case .fileReplaced, .fileGone, .fileAwayForATime, .linkToAnotherFile, .linkToNoFile, .logLost,
        .logLostAndLinkToAnotherFile, .logAwayForATime, .sharedMemoryLost, .logLostAndNoThread,
        .logLostAndALock, .logLostAndTheIndexHeld, .logLostAndNotCopied, .logLostAndCopiedInPart,
        .logLostAndAFileBesideHinders, .fileGoneAndALock, .fileGoneAndNoDatabase,
        .fileGoneAndNoThread:
        [
          "let no program open the path", "end none that has the database open",
          "move nothing there",
        ]
      }
    }

    /// Whether the steps go by an `F` and an `L`, and SQLite makes a name of the path: see `PathsOfTheStepsTests`.
    var namesThePaths: Bool {
      switch self {
      case .noFileAsAFileIsInThePath, .deletedFolder, .tooLongName, .tooLongPath,
        .pathThatTheSystemRefuses:
        false
      default: true
      }
    }
  }

  /// A path of `lengthOfThePath` bytes in `folder`.
  private func path(in folder: URL) throws -> String {
    let own = try realPath(folder) + "/"
    let name = Self.lengthOfThePath - own.utf8.count
    try #require(
      (10...240).contains(name),
      "the scratch folder leaves \(name) bytes for the name of a file: run the tests with a shorter TMPDIR"
    )
    return own + String(repeating: "d", count: name)
  }

  private func refusal(ofTheOpenOf path: String, _ file: SQLiteFile = .mustExist) throws
    -> SQLiteError
  {
    try #require(throws: SQLiteError.self) { _ = try SQLiteDatabase(path: path, file: file) }
  }

  /// Of an open that is refused as its connections do not all have the same files, as `act` comes between them, or, where it lost
  /// its log, for `other` beside that.
  private func refusal(
    ofTheOpenOf path: String, lacking lost: Connection.LostBeside?, holding target: String? = nil,
    besides other: SQLiteError? = nil, once act: () throws -> Void
  ) async throws -> SQLiteError {
    let folder = URL(filePath: path).deletingLastPathComponent()
    let file = URL(filePath: target ?? path).lastPathComponent
    _ = try await killedDatabase(file, holding: 1, in: folder)
    let wait = SQLiteDatabase.busyTimeoutLeftOut
    let writer = try Connection(writing: path, file: .mustExist, busyTimeout: wait)
    let reader = try Connection(reading: path, busyTimeout: wait)
    try reader.openLog()
    try act()
    return SQLiteDatabase.refusal(
      path, for: other.map(SQLiteDatabase.Refused.by) ?? .asItWasReplaced(orWhatIsBeside: lost),
      closing: writer, and: [reader])
  }

  private func failure(
    _ code: Int32, _ message: String, _ step: SQLiteStep, at path: String,
    steps: ReadmeSteps? = nil
  ) -> SQLiteFailure {
    SQLiteFailure(
      code: code & 0xff, extendedCode: code, message: message, sql: "", step: step,
      busyTimeout: .seconds(10), log: path + "-wal", stepsOfTheMessage: steps)
  }

  /// SQLite's words can have the name of a table out of the file, which nothing bounds.
  private static let longWords = String(repeating: "w", count: 2000)

  /// The path that the caller gave, and the error of its open.
  private func refused(_ refusal: Refusal, in folder: URL) async throws -> (
    path: String, error: SQLiteError
  ) {
    let path = try path(in: folder)
    let files = FileManager.default
    func link(to target: String) throws {
      try files.createSymbolicLink(atPath: path, withDestinationPath: target)
    }
    func atTheOpen(_ failure: SQLiteFailure) -> (String, SQLiteError) {
      (path, .cannotOpen(path: path, log: path + "-wal", failure))
    }
    func losingItsLog(
      _ code: Int32, _ message: String, _ step: SQLiteStep = .open,
      _ writes: SQLiteLostLog.Writes = .copied
    ) -> (String, SQLiteError) {
      atTheOpen(
        failure(code, message, step, at: path).adding(
          SQLiteLostLog(path: path + "-wal", writes: writes)))
    }
    switch refusal {
    case .noFile: return (path, try self.refusal(ofTheOpenOf: path))
    case .noFileAsAFileIsInThePath:
      let file = path.dropLast(3)
      try Data("a file".utf8).write(to: URL(filePath: String(file)))
      return (file + "/db", try self.refusal(ofTheOpenOf: file + "/db"))
    case .emptyFile:
      try Data().write(to: URL(filePath: path))
      return (path, try self.refusal(ofTheOpenOf: path))
    case .logWithoutDatabase:
      try Data("a log".utf8).write(to: URL(filePath: path + "-wal"))
      return (path, try self.refusal(ofTheOpenOf: path))
    case .noDatabase:
      try Data("a page of text".utf8).write(to: URL(filePath: path))
      return (path, try self.refusal(ofTheOpenOf: path))
    case .deletedFolder:
      // that an open throws it a process of its own shows, in TroubleTests
      let words = FileLayer.wordsOfAnOpenInADeletedFolder
      return atTheOpen(failure(SQLITE_MISUSE, words.text, .openCheck, at: path, steps: words.steps))
    case .emptyFileWithATooLongName, .tooLongName:
      let long = try realPath(folder) + "/" + String(repeating: "n", count: 248)
      if refusal == .emptyFileWithATooLongName { try Data().write(to: URL(filePath: long)) }
      return (long, try self.refusal(ofTheOpenOf: long, .madeIfMissing))
    case .tooLongPath:
      let long = path + String(repeating: "/" + String(repeating: "n", count: 200), count: 3)
      return (long, try self.refusal(ofTheOpenOf: long, .madeIfMissing))
    case .pathThatTheSystemRefuses:
      let long = path + String(repeating: "/n", count: 4000)
      return (long, try self.refusal(ofTheOpenOf: long, .madeIfMissing))
    case .codeOfNoDatabase:
      return atTheOpen(failure(SQLITE_NOTADB, Self.longWords, .open, at: path))
    case .codeOfADamagedFile:
      return atTheOpen(failure(SQLITE_CORRUPT, Self.longWords, .open, at: path))
    case .codeOfAShortRead: return atTheOpen(failure(522, Self.longWords, .open, at: path))
    case .fileReplaced:
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      return (
        path,
        try await self.refusal(ofTheOpenOf: path, lacking: nil) {
          _ = try files.replaceItemAt(URL(filePath: path), withItemAt: URL(filePath: new))
        }
      )
    case .fileGone:
      return (
        path,
        try await self.refusal(ofTheOpenOf: path, lacking: nil) {
          try files.removeItem(atPath: path)
        }
      )
    case .fileGoneAndALock, .fileGoneAndNoDatabase, .fileGoneAndNoThread:
      let other: SQLiteError =
        switch refusal {
        case .fileGoneAndALock:
          atTheOpen(failure(SQLITE_BUSY, "database is locked", .open, at: path)).1
        case .fileGoneAndNoDatabase:
          atTheOpen(
            failure(
              SQLITE_NOTADB, Self.longWords, .openCheck, at: path, steps: .aFileThatIsNoDatabase)
          ).1
        default:
          Connection.refusedForWantOfAThread(
            path, reason: EAGAIN, threads: 5, busyTimeout: .seconds(10))
        }
      return (
        path,
        try await self.refusal(ofTheOpenOf: path, lacking: nil, besides: other) {
          try files.removeItem(atPath: path)
        }
      )
    case .fileAwayForATime:
      return (path, try await self.refusal(ofTheOpenOf: path, lacking: nil) {})
    case .linkToAnotherFile, .linkToNoFile, .logLostAndLinkToAnotherFile:
      try link(to: "app.db")
      _ = try await killedDatabase("new.db", holding: 2, in: folder)
      let own = try realPath(folder)
      return (
        path,
        try await self.refusal(
          ofTheOpenOf: path, lacking: refusal == .logLostAndLinkToAnotherFile ? .log : nil,
          holding: "app.db"
        ) {
          try files.removeItem(atPath: path)
          try link(to: refusal == .linkToNoFile ? "none.db" : "new.db")
          if refusal == .logLostAndLinkToAnotherFile {
            try files.removeItem(atPath: own + "/app.db-wal")
          }
        }
      )
    case .logLost:
      return (
        path,
        try await self.refusal(ofTheOpenOf: path, lacking: .log) {
          try files.removeItem(atPath: path + "-wal")
        }
      )
    case .logAwayForATime:
      return (path, try await self.refusal(ofTheOpenOf: path, lacking: .log) {})
    case .sharedMemoryLost:
      return (
        path,
        try await self.refusal(ofTheOpenOf: path, lacking: .sharedMemory) {
          try files.removeItem(atPath: path + "-shm")
        }
      )
    case .logLostAndNoThread:
      let noThread = Connection.refusedForWantOfAThread(
        path, reason: EAGAIN, threads: 5, busyTimeout: .seconds(10))
      guard case .cannotOpen(_, _, let failure) = noThread else { throw noThread }
      return atTheOpen(
        failure.adding(SQLiteLostLog(path: path + "-wal", writes: .copied)))
    case .logLostAndALock: return losingItsLog(SQLITE_BUSY, "database is locked")
    case .logLostAndTheIndexHeld: return losingItsLog(SQLITE_PROTOCOL, "locking protocol")
    case .logLostAndAFileBesideHinders:
      return atTheOpen(
        failure(SQLITE_CANTOPEN, Self.longWords, .open, at: path).withWordsThatSayWhatToDo()
          .adding(SQLiteLostLog(path: path + "-wal", writes: .copied)))
    case .logLostAndNotCopied:
      return losingItsLog(
        SQLITE_CANTOPEN, Self.longWords, .open,
        .notCopied(code: SQLITE_FULL, message: Self.longWords))
    case .logLostAndCopiedInPart:
      return losingItsLog(
        SQLITE_CANTOPEN, Self.longWords, .open, .copiedInPart(pages: .max, copied: .max))
    }
  }

  @Test(arguments: Refusal.allCases)
  func whatIsNotToBeDoneAndTheLinkComeWithinTheFirst900BytesAndThePathsAfterThem(
    _ refusal: Refusal
  ) async throws {
    try await withScratch { folder in
      let (path, error) = try await refused(refusal, in: folder)
      let words = error.description
      let link = try #require(words.firstRange(of: Self.link), "no link is in: \(words)")
      let slug = words[link.upperBound...].prefix { $0.isLetter || $0 == "-" }
      #expect(error.addressOfTheSteps == Self.link + slug)
      #expect(
        ReadmeSteps.allCases.contains { $0.address == error.addressOfTheSteps },
        "ReadmeHeadingsTests holds the heading of each of these")
      let paths = words.firstRange(of: Self.paths)
      #expect((paths != nil) == refusal.namesThePaths, "\(words)")
      // both links of a damaged file, where one is for a program that has it open and one for none
      let head = words[..<(paths?.lowerBound ?? slug.endIndex)]
      let rest = words[head.endIndex...]

      #expect(head.utf8.count - path.utf8.count <= Self.bound - Self.lengthOfThePath, "\(head)")
      #expect(head.ranges(of: path).count == 1, "the path is said once in: \(head)")
      #expect(link.lowerBound < head.endIndex)
      for prohibition in refusal.prohibitions {
        let said = try #require(
          words.firstRange(of: prohibition), "want \(prohibition) in: \(words)")
        #expect(
          said.upperBound <= link.lowerBound, "\(prohibition) stands after the link: \(words)")
      }
      let never = /(?i)(if|where) no database (was )?ever/
      #expect(head.firstMatch(of: never) == nil, "it stands before the paths: \(head)")
      #expect(!head.contains("was in the deleted folder, give"), "\(head)")
      #expect(!head.contains(Self.longWords))
      if [.logLostAndNotCopied, .codeOfADamagedFile, .codeOfAShortRead].contains(refusal) {
        #expect(rest.contains(Self.longWords), "SQLite's words are lacking in: \(words)")
      }
    }
  }

  /// The literal parts of the string of `source` around `link`, from its opening quote to its end, with the address of README's steps
  /// where it has them, and without what else is put in by `\(…)`.
  private func literals(ofTheStringAround link: Range<String.Index>, in source: String) -> [String]
  {
    let line = source.lineRange(for: link)
    var parts = [""]
    var putIn = ""
    var depth = 0
    var isInString = false
    var rest = source[line]
    while let next = rest.popFirst() {
      if depth > 0 {
        if next == "(" { depth += 1 } else if next == ")" { depth -= 1 }
        if depth > 0 {
          putIn.append(next)
        } else if let steps = ReadmeSteps.allCases.first(where: { "ReadmeSteps.\($0)" == putIn }) {
          parts[parts.count - 1] += steps.address
        } else {
          parts.append("")
        }
      } else if next == "\\", let escaped = rest.popFirst() {
        if escaped == "(" {
          (depth, putIn) = (1, "")
        } else {
          parts[parts.count - 1].append(escaped)
        }
      } else if next == "\"" {
        isInString.toggle()
        parts.append("")
      } else if isInString {
        parts[parts.count - 1].append(next)
      }
    }
    return parts.filter { $0.contains(Self.link) }
  }

  /// A new kind of refusal that is not among `Refusal` has words of its own around its link, which none of those here has.
  @Test func everyLinkInTheSourcesIsInTheWordsOfARefusalHeldHere() async throws {
    var said: [String] = []
    for refusal in Refusal.allCases {
      try await withScratch { folder in
        said.append(try await refused(refusal, in: folder).error.description)
      }
    }
    // of an open database, whose reader has the program's own log: FailureWordsTests and PathsOfTheStepsTests have these
    for code: Int32 in [SQLITE_ERROR, SQLITE_IOERR, SQLITE_CORRUPT, 267, 522] {
      said.append(SQLiteError.failed(failure(code, "M", .statement, at: "/app.db")).description)
      said.append(
        SQLiteError.cannotWriteCopy(
          path: "/copy.db", failure(code, "M", .writeCopy, at: "/app.db")
        ).description)
    }
    said.append(SQLiteError.filesAreLost([], log: "/app.db-wal").description)
    var found = 0
    let sources = packageRoot.appending(path: "Sources/OneSQLite")
    for file in try FileManager.default.contentsOfDirectory(
      at: sources, includingPropertiesForKeys: nil)
    where file.pathExtension == "swift" {
      let source = try String(contentsOf: file, encoding: .utf8)
      for link in source.ranges(of: "\\(ReadmeSteps.") {
        for part in literals(ofTheStringAround: link, in: source) {
          found += 1
          #expect(
            said.contains { $0.contains(part) },
            "\(file.lastPathComponent) leads to README's steps by words that no refusal in WordsInALogThatCutsThemTests has: \(part). Add the refusal to its enum Refusal, with what is not to be done now"
          )
        }
      }
    }
    #expect(found > 10, "look at how the words link now")
  }

  /// The first link that the words have, of an error outside of an open too; and none where a caller's text or SQLite's has one.
  @Test func theAddressIsTheOneInTheWordsAndNeverOneOutOfATextFromOutside() throws {
    var addresses: Set<String?> = []
    for code: Int32 in [1, 5, 7, 8, 10, 11, 13, 14, 15, 17, 19, 21, 26, 267, 522, 1546] {
      let failures: [(SQLiteStep, (SQLiteFailure) -> SQLiteError)] = [
        (.statement, { .failed($0) }), (.vacuumCheckpoint, { .failed($0) }),
        (.writeCopy, { .cannotWriteCopy(path: "/copy.db", $0) }),
        (.open, { .cannotOpen(path: "/app.db", log: "/app.db-wal", $0) }),
        (.statement, { .busy($0) }), (.statement, { .constraint($0) }),
      ]
      for (step, made) in failures {
        let error = made(failure(code, "M", step, at: "/app.db"))
        let words = error.description
        let first = words.firstRange(of: Self.link).map { link in
          String(words[link.lowerBound...].prefix { !" ;)".contains($0) })
        }
        #expect(error.addressOfTheSteps == first, "\(words)")
        addresses.insert(error.addressOfTheSteps)
      }
    }
    #expect(addresses.count > 2, "want errors with and without steps, found \(addresses)")
    let text = Self.link + "a-log-without-its-database"
    for error in [
      SQLiteError.cannotOpen(path: text, log: nil, failure(14, text, .open, at: text)),
      .fileExists(path: text), .failed(failure(1, text, .statement, at: text)),
      .noStatement(sql: text),
    ] {
      #expect(error.description.contains(text))
      #expect(error.addressOfTheSteps == nil)
    }
  }
}

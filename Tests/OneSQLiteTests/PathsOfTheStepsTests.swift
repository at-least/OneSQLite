import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// README's steps speak of the database's file as `F` and of its log as `L`. Who reads an error in a server's log has its words
/// alone, so they say which two files these are.
@Suite struct PathsOfTheStepsTests {
  /// Each error whose words link to steps that go by the two, where the program has a file open or SQLite makes a name of the
  /// path. Not among them: a path given to an open in a folder that was deleted, or through a file, by which SQLite names no
  /// file; and the words for a name that is too long where no empty file is, whose one link is to the steps by which a database is
  /// moved, where `F` is the path that the reader chooses.
  enum Refusal: String, CaseIterable, CustomTestStringConvertible {
    case logWithoutDatabase, emptyFile, emptyFileWithATooLongName, noFile, noDatabase
    case fileReplacedDuringTheOpen, linkPointedElsewhereDuringTheOpen, logLostDuringTheOpen
    case sharedMemoryLostDuringTheOpen, lostLog
    case openOfADamagedFile, openByAnIndexOfMoreThanTheLogHas, openOfWhatSQLiteFindsToBeNoDatabase
    case damagedFile, noDatabaseAnyMore, logCutUnderTheProgram, errorOfTheDisk
    case virtualTableThatDoesNotFit, logNotEmptied
    case copyNotDefinedAsRead, copyOfADamagedFile, copyOfWhatIsNoDatabase, copyOfAFileThatWasCut
    var testDescription: String { rawValue }

    /// Of a failure alone, which SQLite gives inside a call: the codes and the step of each.
    var failure: (extendedCode: Int32, step: SQLiteStep)? {
      switch self {
      case .openOfADamagedFile: (11, .open)
      case .openByAnIndexOfMoreThanTheLogHas: (522, .open)
      case .openOfWhatSQLiteFindsToBeNoDatabase: (26, .open)
      case .damagedFile: (11, .statement)
      case .noDatabaseAnyMore: (26, .statement)
      case .logCutUnderTheProgram: (522, .statement)
      case .errorOfTheDisk: (10, .statement)
      case .virtualTableThatDoesNotFit: (267, .statement)
      case .logNotEmptied: (1546, .emptyWriteAheadLog)
      case .copyNotDefinedAsRead: (1, .writeCopy)
      case .copyOfADamagedFile: (11, .writeCopy)
      case .copyOfWhatIsNoDatabase: (26, .writeCopy)
      case .copyOfAFileThatWasCut: (522, .writeCopy)
      case .logWithoutDatabase, .emptyFile, .emptyFileWithATooLongName, .noFile, .noDatabase,
        .fileReplacedDuringTheOpen, .linkPointedElsewhereDuringTheOpen, .logLostDuringTheOpen,
        .sharedMemoryLostDuringTheOpen,
        .lostLog:
        nil
      }
    }
  }

  /// The words, and the path of the file that the steps mean by `F`.
  private func refused(_ refusal: Refusal, in folder: URL) async throws -> (
    words: String, f: String
  ) {
    let own = try realPath(folder)
    let (path, target) = (folder.appending(path: "link.db").path, own + "/app.db")
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "app.db")
    func words(ofTheOpenOf path: String) throws -> String {
      try #require(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }.description
    }
    switch refusal {
    case .logWithoutDatabase:
      try Data("a log".utf8).write(to: URL(filePath: target + "-wal"))
      return (try words(ofTheOpenOf: path), target)
    case .emptyFile:
      try Data().write(to: URL(filePath: target))
      return (try words(ofTheOpenOf: path), target)
    case .emptyFileWithATooLongName:
      let target = own + "/" + String(repeating: "n", count: 248)
      try Data().write(to: URL(filePath: target))
      try FileManager.default.removeItem(atPath: path)
      try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
      let refused = try #require(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      return (refused.description, target)
    case .noFile: return (try words(ofTheOpenOf: path), target)
    case .noDatabase:
      try Data("a page of text".utf8).write(to: URL(filePath: target))
      return (try words(ofTheOpenOf: path), target)
    case .fileReplacedDuringTheOpen:
      let new = try await killedDatabase("new.db", holding: 2, in: folder)
      let failure = try await failure(ofTheOpenOf: path, lacking: nil, in: folder) {
        _ = try FileManager.default.replaceItemAt(
          URL(filePath: target), withItemAt: URL(filePath: new))
      }
      return (failure.message, target)
    case .linkPointedElsewhereDuringTheOpen:
      _ = try await killedDatabase("new.db", holding: 2, in: folder)
      let failure = try await failure(ofTheOpenOf: path, lacking: nil, in: folder) {
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "new.db")
      }
      return (failure.message, own + "/new.db")
    case .logLostDuringTheOpen, .lostLog:
      let failure = try await failure(ofTheOpenOf: path, lacking: .log, in: folder) {
        try FileManager.default.removeItem(atPath: target + "-wal")
      }
      let lostLog = try #require(failure.lostLog)
      return (refusal == .lostLog ? lostLog.description : failure.message, target)
    case .sharedMemoryLostDuringTheOpen:
      let failure = try await failure(ofTheOpenOf: path, lacking: .sharedMemory, in: folder) {
        try FileManager.default.removeItem(atPath: target + "-shm")
      }
      return (failure.message, target)
    case .openOfADamagedFile, .openByAnIndexOfMoreThanTheLogHas,
      .openOfWhatSQLiteFindsToBeNoDatabase, .damagedFile, .noDatabaseAnyMore,
      .logCutUnderTheProgram,
      .errorOfTheDisk, .virtualTableThatDoesNotFit, .logNotEmptied, .copyNotDefinedAsRead,
      .copyOfADamagedFile, .copyOfWhatIsNoDatabase, .copyOfAFileThatWasCut:
      let (extendedCode, step) = try #require(refusal.failure)
      let failure = SQLiteFailure(
        code: extendedCode & 0xff, extendedCode: extendedCode, message: "M", sql: "S", step: step,
        busyTimeout: .seconds(10), log: "/data/app.db-wal")
      let error: SQLiteError =
        switch step {
        case .open: .cannotOpen(path: "app.db", log: "/data/app.db-wal", failure)
        case .writeCopy: .cannotWriteCopy(path: "/copies/copy.db", failure)
        default: .failed(failure)
        }
      return (error.description, "/data/app.db")
    }
  }

  /// Of an open whose connections do not all have the same files, as `act` comes between them.
  private func failure(
    ofTheOpenOf path: String, lacking lost: Connection.LostBeside?, in folder: URL,
    once act: () throws -> Void
  ) async throws -> SQLiteFailure {
    _ = try await killedDatabase("app.db", holding: 1, in: folder)
    let wait = SQLiteDatabase.busyTimeoutLeftOut
    let writer = try Connection(writing: path, file: .mustExist, busyTimeout: wait)
    let reader = try Connection(reading: path, busyTimeout: wait)
    try reader.openLog()
    try act()
    let refusal = SQLiteDatabase.refusal(
      path, for: .asItWasReplaced(orWhatIsBeside: lost), closing: writer, and: [reader])
    guard case .cannotOpen(path, _, let failure) = refusal else { throw refusal }
    return failure
  }

  @Test(arguments: Refusal.allCases)
  func theWordsSayWhichFilesTheStepsMeanByFAndL(_ refusal: Refusal) async throws {
    try await withScratch { folder in
      let (words, f) = try await refused(refusal, in: folder)
      let paths = "; the path they call F is `\(f)`, and the path they call L is `\(f)-wal`"
      let (beforeThem, _) = try #require(
        words.firstRange(of: paths).map { (words[..<$0.lowerBound], $0) },
        "want \(paths) in: \(words)")
      #expect(beforeThem.contains("the steps of https://github.com/at-least/one-sqlite#"))
      #expect(!words.contains("\n"), "a log of a server takes them as one line")
    }
  }

  @Test func whereALinkWasChangedAndTheLogLostTheRefusalNamesTheNewFileAndTheLostLogItsOwn()
    async throws
  {
    try await withScratch { folder in
      let (own, path) = (try realPath(folder), folder.appending(path: "link.db").path)
      try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "app.db")
      _ = try await killedDatabase("new.db", holding: 2, in: folder)
      let failure = try await failure(ofTheOpenOf: path, lacking: .log, in: folder) {
        try FileManager.default.removeItem(atPath: own + "/app.db-wal")
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "new.db")
      }
      let lostLog = try #require(failure.lostLog)
      #expect(
        failure.message.contains(
          "a link in the path was pointed to another file; ")
      )
      #expect(failure.message.contains("the path they call F is `\(own)/new.db`,"))
      #expect(failure.message.contains(". The link led to `\(own)/app.db` before. "))
      #expect(lostLog.description.contains("the path they call F is `\(own)/app.db`,"))
    }
  }
}

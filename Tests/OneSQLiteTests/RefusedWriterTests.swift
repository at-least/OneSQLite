import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// An open that is refused by its writer's own checks, whose log another program took away once that writer had it open. The
/// row of each database here is in the log alone, and the writer is the last to have it.
@Suite struct RefusedWriterTests {
  private func failure(ofTheOpenOf path: String) throws -> SQLiteFailure {
    let refused = try #require(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: .mustExist)
    }
    guard case .cannotOpen(path, _, let failure) = refused else { throw refused }
    try #require(
      failure.filesChangedDuringTheOpen == (failure.lostLog != nil),
      "nothing but the log changes here, and it says: \(failure.message)")
    return failure
  }

  private func lost(_ path: String, _ writes: SQLiteLostLog.Writes) throws -> SQLiteLostLog {
    SQLiteLostLog(path: try realPath(URL(filePath: path)) + "-wal", writes: writes)
  }

  /// The PRAGMAs of the writer after its first statement that reads, by their number.
  enum RefusedAt: Int, CaseIterable, CustomTestStringConvertible {
    case journalModeSet = 2
    case firstReadOfTheLog = 3
    case journalModeAsked = 4
    var testDescription: String {
      switch self {
      case .journalModeSet: "as it puts the file into WAL"
      case .firstReadOfTheLog: "as it notes the log"
      case .journalModeAsked: "as it asks for the journal mode once more"
      }
    }
  }

  @Test(arguments: RefusedAt.allCases, [false, true])
  func theRowsOfALogThatIsLostUnderAWriterThatIsRefusedAreInTheFile(
    _ at: RefusedAt, _ isReplaced: Bool
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await killedDatabase("other.db", holding: 2, in: folder)
      let path = try await killedDatabase(
        VFSByFileName.actedOnAtEachPragma, holding: 1, in: folder)
      let othersLog = try Data(contentsOf: URL(filePath: other + "-wal"))
      let pragmas = Counter()
      VFSByFileName.once(in: folder) {
        pragmas.add()
        guard pragmas.now == at.rawValue else { return SQLITE_OK }
        let isLost =
          unsafe isReplaced
          ? rename(other + "-wal", path + "-wal") == 0 : unlink(path + "-wal") == 0
        return isLost ? SQLITE_IOERR : SQLITE_INTERNAL
      }
      let failure = try failure(ofTheOpenOf: path)
      #expect(failure.code == SQLITE_IOERR)
      #expect(try failure.lostLog == lost(path, .copied))
      #expect(failure.message == "disk I/O error; \(try lost(path, .copied))")
      #expect(pragmas.now == at.rawValue, "no statement ran after the one that was refused")
      if isReplaced {
        #expect(
          try Data(contentsOf: URL(filePath: path + "-wal")) == othersLog,
          "the other's log is left as it was")
        try FileManager.default.removeItem(atPath: path + "-wal")
      }
      VFSByFileName.once(in: folder) { SQLITE_OK }
      #expect(try await rows(ofDatabaseAt: path) == [1])
    }
  }
  /// The log goes as soon as SQLite has opened it, before anything could note which file it was. A file that may only be read
  /// takes no copy, and SQLite says so by its own code and words.
  @Test(arguments: [false, true])
  func aLogThatIsLostInTheWritersFirstReadIsSavedWhereTheFileMayBeWritten(_ mayBeWritten: Bool)
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnOnceItsLogIsOpen, holding: 1, in: folder)
      if !mayBeWritten {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
      }
      VFSByFileName.once(in: folder) {
        unsafe unlink(path + "-wal") == 0 ? SQLITE_OK : SQLITE_INTERNAL
      }
      let failure = try failure(ofTheOpenOf: path)
      #expect(failure.code == SQLITE_MISUSE)
      let saved = try lost(
        path, mayBeWritten ? .copied : .notCopied(code: 778, message: "disk I/O error"))
      #expect(failure.lostLog == saved)
      #expect(
        failure.message
          == (mayBeWritten
            ? "\(saved)"
            : "this process may read the file but not write it: make the file writable; \(saved)"))
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
      #expect(try await rows(ofDatabaseAt: path) == (mayBeWritten ? [1] : []))
    }
  }

  /// SQLite reads a file that begins as a database does, and finds by the next bytes that it is none.
  private func madeNoDatabaseBehindItsFirstBytes(_ path: String) throws {
    let file = try FileHandle(forWritingTo: URL(filePath: path))
    try file.seek(toOffset: 16)
    try file.write(contentsOf: Data(repeating: UInt8(ascii: "!"), count: 100))
    try file.close()
  }

  /// What stands at the path as a program is started, beside the log of another file or of this one.
  enum FoundWrong: String, CaseIterable, CustomTestStringConvertible {
    /// The log is of a database of fewer pages, whose program was killed, and has not its first page. The backup was put there, and
    /// the log is deleted next, as by a person who restores it.
    case longerThanTheLogSays = "a sound backup that has more pages than the log says"
    case noDatabase = "a file that is no database behind its first bytes"
    var testDescription: String { rawValue }

    var words: (code: Int32, message: String) {
      switch self {
      case .longerThanTheLogSays: (SQLITE_CORRUPT, "database disk image is malformed")
      case .noDatabase: (SQLITE_NOTADB, "file is not a database")
      }
    }
  }

  private func putThere(_ found: FoundWrong, at path: String, in folder: URL) async throws {
    switch found {
    case .noDatabase: try madeNoDatabaseBehindItsFirstBytes(path)
    case .longerThanTheLogSays:
      let backup = folder.appending(path: "backup.db").path
      let db = try SQLiteDatabase(path: backup, file: .mustBeNew)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL, \"data\" BLOB) STRICT")
        for x in 11...13 {
          try tx.execute("INSERT INTO \"t\" (\"x\", \"data\") VALUES (\(x), randomblob(9000))")
        }
      }
      await db.close()
      try #require(unsafe rename(backup, path) == 0)
    }
  }

  /// The writer reads the file with that log, and finds that the two are no database: a copy of the log would write over a file
  /// that may be the only one. Where the log is lost too the refusal is for that, and says what was found by `lostLog`; no
  /// program meets the two together, as the documentation of `SQLiteFailure.lostLog` says.
  @Test(arguments: FoundWrong.allCases)
  func nothingIsWrittenIntoAFileThatTheWriterFindsDamagedOrNoDatabaseByALogThatIsLost(
    _ found: FoundWrong
  ) async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killedDatabase(
        VFSByFileName.actedOnOnceItsLogIsOpen, holding: 1, in: folder)
      try await putThere(found, at: path, in: folder)
      let file = try Data(contentsOf: URL(filePath: path))
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      let ofTheFile = try failure(ofTheOpenOf: path)
      #expect(ofTheFile.code == found.words.code)
      #expect(ofTheFile.message == found.words.message)
      #expect(ofTheFile.lostLog == nil)
      #expect(try Data(contentsOf: URL(filePath: path)) == file)
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == log)

      VFSByFileName.once(in: folder) {
        unsafe unlink(path + "-wal") == 0 ? SQLITE_OK : SQLITE_INTERNAL
      }
      let ofTheLog = try failure(ofTheOpenOf: path)
      #expect(
        try Data(contentsOf: URL(filePath: path)) == file, "each byte of the file is as it was")
      #expect(ofTheLog.code == SQLITE_MISUSE)
      let lostLog = try lost(
        path, .notCopied(code: found.words.code, message: found.words.message))
      #expect(ofTheLog.lostLog == lostLog)
      #expect(ofTheLog.message == "\(lostLog)")
      #expect(
        ofTheLog.message.contains(
          "and the writes of the log from before were not copied into the file: \(found.words.message) (\(found.words.code)); they are lost where no other program has that log open. "
        ), "it says: \(ofTheLog.message)")
      if found == .longerThanTheLogSays {
        #expect(try await rows(ofDatabaseAt: path) == [11, 12, 13])
      }
    }
  }

  /// It never had that log, so it says nothing of one, and makes none lost: the file is refused for what it holds.
  @Test func aWriterWhoseLogWasGoneBeforeItOpenedTheFileSaysNothingOfALostLog() async throws {
    try await withScratch { folder in
      let path = try await killedDatabase("app.db", holding: 1, in: folder)
      try FileManager.default.removeItem(atPath: path + "-wal")
      try madeNoDatabaseBehindItsFirstBytes(path)
      let failure = try failure(ofTheOpenOf: path)
      #expect(failure.isNotADatabase, "the code is \(failure.code)")
      #expect(failure.message == "file is not a database")
      #expect(failure.lostLog == nil)
    }
  }
}

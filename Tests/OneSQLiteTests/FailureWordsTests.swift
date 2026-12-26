import TestSupport
import Testing

@testable import OneSQLite

@Suite struct FailureWordsTests {
  /// Failures no test can make SQLite give: what each says is told by its code.
  @Test(arguments: [
    (
      Int32(7),
      "read many rows with tx.forEachRow, which keeps none, in place of tx.rows or tx.values, or read fewer or smaller ones at a time, or give this process more memory"
    ),
    (
      13,
      "free space on the disk the file is on, and on that of the temporary folder, where a VACUUM or the sort of a large result writes"
    ),
    (8, "make the file and its folder writable for this process"),
    (
      11,
      "if something emptied, cut or wrote over the file or its -wal while it was open here, or if you do not know, this program may have the rows still: do not end it, put no copy at the path, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; if nothing did, the file is damaged on its disk: once no program has it open, go by the steps of https://github.com/at-least/one-sqlite#read-the-rows-out-of-a-damaged-file; the path they call F is `P`, and the path they call L is `P-wal`"
    ),
    (
      26,
      "if something emptied, cut or wrote over the file or its -wal while it was open here, or if you do not know, this program may have the rows still: do not end it, put no copy at the path, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; if nothing did, the file is damaged on its disk: once no program has it open, go by the steps of https://github.com/at-least/one-sqlite#read-the-rows-out-of-a-damaged-file; the path they call F is `P`, and the path they call L is `P-wal`"
    ),
    (
      15,
      "another process held the log's index (the file's -shm), or kept changing it, through SQLite's own tries of some ten seconds, longer where the system stretches a process's timers: let a process that was stopped while it changed the index run on, or end it; end a program that writes the files without SQLite's locks; then call again"
    ),
    (
      10,
      "look at the disk the file is on, and whether something moved or deleted the file or its -wal while it was open: this program may then have the rows still, so do not end it, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; the path they call F is `P`, and the path they call L is `P-wal`"
    ),
  ])
  func aFailureOfTheFileOrTheMemoryIsToldWhatToDoThere(_ code: Int32, _ way: String) {
    let failure = SQLiteFailure(
      code: code, extendedCode: code, message: "M", sql: "S", step: .statement,
      busyTimeout: .seconds(10), log: "P-wal")
    #expect(
      SQLiteError.failed(failure).description == "SQLite failed (\(code)): M, for `S`; \(way)")
  }

  /// SQLITE_IOERR_SHORT_READ: a log that was cut under the program gives it, and not a disk that fails.
  @Test func aReadOfALogThatWasCutIsToldWhatADamagedFileIs() {
    let failure = SQLiteFailure(
      code: 10, extendedCode: 522, message: "M", sql: "S", step: .statement,
      busyTimeout: .seconds(10), log: "P-wal")
    #expect(
      SQLiteError.failed(failure).description
        == "SQLite failed (522): M, for `S`; if something emptied, cut or wrote over the file or its -wal while it was open here, or if you do not know, this program may have the rows still: do not end it, put no copy at the path, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; if nothing did, the file is damaged on its disk: once no program has it open, go by the steps of https://github.com/at-least/one-sqlite#read-the-rows-out-of-a-damaged-file; the path they call F is `P`, and the path they call L is `P-wal`"
    )
  }

  @Test(arguments: [
    (
      Int32(5),
      "; another connection held the database's lock for the whole wait of 10.0 seconds: call again, or end that connection's transaction"
    ),
    (
      13,
      "; free space on the disk of the copy's folder, or give a path on another disk: a copy can be as large as the database"
    ),
    (10, "; look at the disks of the database and of the copy, and call again"),
    (21, ""),
  ])
  func aCopyNotWrittenIsToldWhatToDoAboutIt(_ code: Int32, _ way: String) {
    let failure = SQLiteFailure(
      code: code, extendedCode: code, message: "M", sql: "", step: .writeCopy,
      busyTimeout: .seconds(10), log: "P-wal")
    #expect(
      SQLiteError.cannotWriteCopy(path: "p", failure).description
        == "no copy of the database was written to `p` (\(code)): M\(way)")
  }

  /// No test can make SQLite refuse the second parse of a statement it has just run.
  @Test func aRefusedStatementThatDidNotParseAgainSaysThatAndNothingOfTheSchema() {
    let failure = SQLiteFailure(
      code: 19, extendedCode: 787, message: "FOREIGN KEY constraint failed", sql: "S",
      step: .statement, busyTimeout: .seconds(10), log: "P-wal"
    ).namingNoForeignKey(because: .statementNotParsed("out of memory (7)"))
    #expect(
      SQLiteError.constraint(failure).description
        == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `S`; a row would refer to a row that is not there, by a foreign key that is not known, as SQLite could not parse the statement again to tell what it writes: out of memory (7): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
    )
  }

  /// No statement is known that a foreign key refuses and for which the schema shows none.
  @Test func aRefusalForWhichTheSchemaShowsNoForeignKeySaysThatAndWhereToLook() {
    let failure = SQLiteFailure(
      code: 19, extendedCode: 787, message: "FOREIGN KEY constraint failed", sql: "S",
      step: .statement, busyTimeout: .seconds(10), log: "P-wal"
    ).naming(ofTheStatementsTable: [], reached: [])
    #expect(
      SQLiteError.constraint(failure).description
        == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `S`; a row would refer to a row that is not there, by a foreign key that is not known, as the schema shows none that the statement can break (tx.rows(\"PRAGMA foreign_key_check\") shows the rows that refer to nothing already): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
    )
  }

  /// The package makes none: a caller's own code can, of the failure of an error it caught.
  @Test func aBusyMadeOfAnotherErrorsFailureSaysThatItHoldsNoWait() {
    let failure = SQLiteFailure(
      code: 13, extendedCode: 13, message: "M", sql: "S", step: .statement,
      busyTimeout: .seconds(10), log: "P-wal")
    #expect(
      SQLiteError.busy(failure).description
        == "SQLite is busy (13): M, for `S`; another connection held the lock for a wait it does not hold, as its code is 13 and not SQLITE_BUSY (5): call again, or end that connection's transaction"
    )
  }

  @Test func aFailureOfAVacuumWithNoKnownCauseIsToldToLookAtTheFile() {
    let failure = SQLiteFailure(
      code: 1, extendedCode: 1, message: "M", sql: "", step: .vacuum, busyTimeout: .seconds(10),
      log: "P-wal")
    #expect(
      SQLiteError.failed(failure).description
        == "SQLite failed (1): M, in vacuum(); SQLite's words above are all that is known: check the file and what else has it open against them"
    )
  }

  @Test func aFailureToEmptyTheLogIsToldWhatTheFilesStillHold() {
    let failure = SQLiteFailure(
      code: 10, extendedCode: 1546, message: "disk I/O error", sql: "", step: .emptyWriteAheadLog,
      busyTimeout: .seconds(10), log: "P-wal")
    #expect(
      SQLiteError.failed(failure).description
        == "SQLite failed (1546): disk I/O error, in emptyWriteAheadLog(): the log and the file may still hold what writes removed; look at the disk the file is on, and whether something moved or deleted the file or its -wal while it was open: this program may then have the rows still, so do not end it, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; the path they call F is `P`, and the path they call L is `P-wal`"
    )
  }

  @Test func aDamagedFileIsToldAsDamagedOnOpeningToo() {
    let failure = SQLiteFailure(
      code: 11, extendedCode: 11, message: "M", sql: "", step: .open, busyTimeout: .seconds(10),
      log: "P-wal")
    #expect(
      SQLiteError.cannotOpen(path: "P", log: "P-wal", failure).description
        == "SQLite cannot open `P` (11): the file is damaged: if another program has it open, that one may have the rows still, so do not end it, put no copy at the path, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; if none has, go by the steps of https://github.com/at-least/one-sqlite#read-the-rows-out-of-a-damaged-file; the path they call F is `P`, and the path they call L is `P-wal`. SQLite's own words: M"
    )
  }

  @Test func anOpenThatFindsLessInTheLogThanARunningProgramWroteIsToldOfThatProgramFirst() {
    let failure = SQLiteFailure(
      code: 10, extendedCode: 522, message: "M", sql: "", step: .open, busyTimeout: .seconds(10),
      log: "P-wal")
    #expect(
      SQLiteError.cannotOpen(path: "P", log: "P-wal", failure).description
        == "SQLite cannot open `P` (522): if a running program has the database open, its file or its log (-wal) was deleted, moved, cut or written over, and it may have the rows still: do not end it, delete nothing, put nothing at the path, let no program start that opens it, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database in their order; the path they call F is `P`, and the path they call L is `P-wal`. They say too what is done with a log of no bytes and a new file without a table, which this open can have left there. If no program has the database open, look at the disk the file is on. SQLite's own words: M"
    )
  }

  @Test func aFileThatSQLiteFindsToBeNoDatabaseIsToldNotToEndAProgramThatHasItOpen() {
    let failure = SQLiteFailure(
      code: 26, extendedCode: 26, message: "M", sql: "", step: .open, busyTimeout: .seconds(10),
      log: "P-wal")
    #expect(
      SQLiteError.cannotOpen(path: "P", log: "P-wal", failure).description
        == "SQLite cannot open `P` (26): the file at the path is no SQLite database; if one was there, or if you do not know, a wrong step now can lose rows: delete nothing, put nothing at the path, end no program that may still have that database open, and go by the steps of https://github.com/at-least/one-sqlite#a-file-that-is-no-database; the path they call F is `P`, and the path they call L is `P-wal`. SQLite's own words: M"
    )
  }

  @Test func anIndexOfTheLogThatStaysLockedIsToldAsThatOnOpeningToo() {
    let failure = SQLiteFailure(
      code: 15, extendedCode: 15, message: "M", sql: "", step: .open, busyTimeout: .seconds(10),
      log: "P-wal")
    #expect(
      SQLiteError.cannotOpen(path: "P", log: "P-wal", failure).description
        == "SQLite cannot open `P` (15): M; another process held the log's index (the file's -shm), or kept changing it, through SQLite's own tries of some ten seconds, longer where the system stretches a process's timers: let a process that was stopped while it changed the index run on, or end it; end a program that writes the files without SQLite's locks; then call again"
    )
  }

  /// What the code alone would have a person do, as to end the program that has the file open, can cost the rows of that log.
  @Test(arguments: [
    (Int32(1), Int32(1), ""),
    (5, 5, ", as another connection held its lock for the whole wait of 10.0 seconds"),
    (5, 261, ", as another connection held its lock for the whole wait of 10.0 seconds"),
    (7, 7, ""), (8, 8, ""), (10, 10, ""), (10, 522, ""), (13, 13, ""), (14, 14, ""),
    (
      15, 15,
      ", as another process held the log's index (the file's -shm), or kept changing it, through SQLite's own tries of some ten seconds, longer where the system stretches a process's timers"
    ),
  ])
  func anOpenThatLostTheLogBeginsWithWhatIsSafeForItWhateverTheCode(
    _ code: Int32, _ extendedCode: Int32, _ reason: String
  ) {
    let lostLog = SQLiteLostLog(path: "P-wal", writes: .copied)
    let failure = SQLiteFailure(
      code: code, extendedCode: extendedCode, message: "M", sql: "", step: .open,
      busyTimeout: .seconds(10), log: "P-wal"
    ).adding(lostLog)
    #expect(
      SQLiteError.cannotOpen(path: "P", log: "P-wal", failure).description
        == "SQLite cannot open `P` (\(extendedCode)): while this open was under way the log beside the file was deleted, or another was put in its place. A wrong step now can lose rows: until the steps say so, let no program open the path, end none that has the database open, and move nothing there. Go by the steps of https://github.com/at-least/one-sqlite#a-file-that-was-replaced-during-the-open in their order; the path they call F is `P`, and the path they call L is `P-wal`. What became of the lost log: this open has copied the writes of the log from before into the file, which is a mix of two databases now where another had been written over it. What else refused the open, to be seen to once the steps are taken: M\(reason)"
    )
  }

  /// As the documentation of `addressOfTheSteps` and README say of the two: a program that showed the address alone would send its reader
  /// to the steps for lost files where an index alone is wrong, or a definition.
  @Test func whatIsToBeFoundOutOrMendedStandsBeforeTheAddressWhereTheFilesMayBeWhole() throws {
    func failure(_ code: Int32, _ step: SQLiteStep) -> SQLiteFailure {
      SQLiteFailure(
        code: code & 0xff, extendedCode: code, message: "M", sql: "", step: step,
        busyTimeout: .seconds(10), log: "P-wal")
    }
    for (error, first) in [
      (
        SQLiteError.failed(failure(267, .statement)),
        ["write nothing to it before you know which", "VALUES ('rebuild')"]
      ),
      (
        .cannotWriteCopy(path: "C", failure(1, .writeCopy)),
        ["drop or mend the definition that its words name", "where the database's files are lost"]
      ),
    ] {
      let address = try #require(error.addressOfTheSteps)
      let said = error.description
      let link = try #require(said.firstRange(of: address))
      for part in first {
        #expect(said[..<link.lowerBound].contains(part), "it says: \(said)")
      }
      #expect(
        words(of: error, setting: "--db", newOne: "init") == nil,
        "its own words are printed")
    }
  }

  /// Each error that is thrown once the statement has run and that a caller can meet inside the body.
  @Test(arguments: [
    (SQLiteError.notUTF8(column: "c", sql: Self.writing), Self.leaveTheBody),
    (.severalRows(sql: Self.writing), Self.leaveTheBody),
    (.noValue(column: "c", sql: Self.writing, wanted: "Int64"), Self.leaveTheBody),
    (
      .mismatch(column: "c", sql: Self.writing, wanted: "Int64", found: .null),
      Self.leaveTheBodyWhereItRuns
    ),
    (
      .mismatch(column: "c", sql: Self.writing, wanted: "Int64", found: .text("x")),
      Self.leaveTheBodyWhereItRuns
    ),
    (
      .noSuchColumn(column: "c", sql: Self.writing, columns: ["a"]), Self.leaveTheBodyWhereItRuns
    ),
    (.ambiguousColumn(column: "c", sql: Self.writing), Self.leaveTheBodyWhereItRuns),
  ])
  func anErrorThatComesOnceTheStatementHasWrittenSaysSo(_ error: SQLiteError, _ words: String) {
    #expect(error.description.hasSuffix(words), "\(error)")
  }

  private static let writing = "INSERT INTO \"t\" VALUES (NULL) RETURNING \"c\""
  private static let leaveTheBody =
    "; the statement has changed its rows by now: let this error leave the body, which rolls them back, as a body that catches it and goes on commits them"
  private static let leaveTheBodyWhereItRuns =
    "; the statement has changed its rows by now: where the body that ran it has not returned yet, let this error leave the body, which rolls them back, as a body that catches it and goes on commits them"
}

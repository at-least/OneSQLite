import Foundation
import OneSQLite
import TestSupport
import Testing

/// The steps of README's "Before you open a database that was moved", with files as a program that was killed leaves them. What
/// becomes of the log that is put beside the file too late, `LogWithoutDatabaseTests` shows.
@Suite struct MovedDatabaseTests {
  /// What a person did to `old/app.db`, whose file is `new/main.db` then, and README's command for it where it needs one.
  enum Move: CaseIterable {
    case withItsLog, withoutItsLog, andItsLogUnderItsOldName, afterTheProgramClosedIt

    var moves: String {
      switch self {
      case .withItsLog: "mv old/app.db new/main.db && mv old/app.db-wal new/main.db-wal"
      case .withoutItsLog, .afterTheProgramClosedIt: "mv old/app.db new/main.db"
      case .andItsLogUnderItsOldName: "mv old/app.db new/main.db && mv old/app.db-wal new/"
      }
    }
  }

  private static let putTheLogThere = "mv 'old/app.db-wal' 'new/main.db-wal'"

  /// `old/app.db` with the row 1 in its file and the row 2 in its log alone, or both in its file, and the empty folder `new`.
  private func makeTheOldFolder(in folder: URL, isClosed: Bool) async throws {
    for name in ["old", "new"] {
      try FileManager.default.createDirectory(
        at: folder.appending(path: name), withIntermediateDirectories: false)
    }
    let program = try await freshDatabase(folder)
    try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    try await program.emptyWriteAheadLog()
    try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
    let made = folder.appending(path: "test.db").path
    let old = folder.appending(path: "old/app.db").path
    if isClosed { try await program.closeWithEveryFileThere() }
    for end in isClosed ? [""] : ["", "-wal"] {
      try FileManager.default.copyItem(atPath: made + end, toPath: old + end)
    }
    try await program.closeWithEveryFileThere()
  }

  private func rows(in folder: URL) async throws -> [Int64] {
    let db = try SQLiteDatabase(
      path: folder.appending(path: "new/main.db").path, file: .mustExist)
    let rows: [Int64] = try await db.read { tx in
      try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
    }
    try await db.closeWithEveryFileThere()
    return rows
  }

  @Test(arguments: Move.allCases)
  func aMovedDatabaseHasEveryRowOnceTheStepsAreTaken(_ move: Move) async throws {
    let command = try commandOfREADME(Self.putTheLogThere)
    try await withScratch { folder in
      try await makeTheOldFolder(in: folder, isClosed: move == .afterTheProgramClosedIt)
      #expect(try await shell(move.moves, in: folder) == "")
      switch move {
      case .withItsLog, .afterTheProgramClosedIt: break
      case .withoutItsLog: #expect(try await shell(command, in: folder) == "")
      case .andItsLogUnderItsOldName:
        let inTheNewFolder = try commandOfREADME("mv 'new/app.db-wal' 'new/main.db-wal'")
        #expect(try await shell(inTheNewFolder, in: folder) == "")
      }
      #expect(try await rows(in: folder) == [1, 2])
    }
  }

  /// How the programs were given the path `app.db`: by a link in its place, or by one in that of its folder.
  enum Link: CaseIterable {
    case ofTheFile, ofTheFolder

    var path: String { self == .ofTheFile ? "app.db" : "current/app.db" }
    var ofTheOldFolder: String {
      self == .ofTheFile ? "ln -s old/app.db app.db" : "ln -s old current"
    }
    /// The path that the programs are given reads the same after it.
    var moves: String {
      self == .ofTheFile
        ? "mv old/app.db new/app.db && ln -sfn new/app.db app.db"
        : "mv old/app.db new/app.db && ln -sfn new current"
    }
  }

  /// So README's old path is that of the file, to which the link led then: beside the link no log ever stood, and the one that
  /// was left behind is found by the search of the whole machine, here of the test's folder.
  @Test(arguments: Link.allCases)
  func theLogOfADatabaseOpenedByALinkIsBesideTheFileToWhichThatLedThen(_ link: Link) async throws {
    let whereItLeads = try commandOfREADME("readlink -f '<path>'")
      .replacing("<path>", with: link.path)
    let search = try commandOfREADME("sudo find / -name '*-wal*' -size +0c")
      .replacing("sudo find /", with: "find .")
    let putTheLogThere = try commandOfREADME(Self.putTheLogThere)
      .replacing("main.db", with: "app.db")
    try await withScratch { folder in
      try await makeTheOldFolder(in: folder, isClosed: false)
      _ = try await shell(link.ofTheOldFolder, in: folder)
      let program = try SQLiteDatabase(
        path: folder.appending(path: link.path).path, file: .mustExist)
      try await program.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      #expect(try await shell(search, in: folder) == "./old/app.db-wal\n")
      _ = try await shell("mkdir killed && cp old/app.db old/app.db-wal killed", in: folder)
      try await program.closeWithEveryFileThere()
      _ = try await shell("cp killed/* old && rm -r killed test.db*", in: folder)

      #expect(try await shell(link.moves, in: folder) == "")
      #expect(try await shell(whereItLeads, in: folder).hasSuffix("/new/app.db\n"))
      #expect(try await shell(search, in: folder) == "./old/app.db-wal\n")
      _ = try await shell("cp -R new without", in: folder)
      #expect(try await shell("sqlite3 without/app.db 'SELECT x FROM t'", in: folder) == "1\n")
      #expect(try await shell(putTheLogThere, in: folder) == "")
      #expect(
        try await shell("sqlite3 \(link.path) 'SELECT x FROM t'", in: folder) == "1\n2\n3\n")
    }
  }

  /// A database that `sqlite3` writes in the journal mode DELETE, as it is while a transaction changes all its rows: the
  /// journal has the pages from before, and the file some of those from after.
  private static let killInATransaction = """
    sqlite3 made.db "PRAGMA journal_mode = DELETE" "CREATE TABLE t (x INTEGER PRIMARY KEY, y TEXT NOT NULL) STRICT" \
      "WITH n (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 2000) INSERT INTO t SELECT x, printf('%0100d', 1) FROM n" \
      "PRAGMA cache_size = 5" "BEGIN" "UPDATE t SET y = printf('%0100d', 2)" \
      ".shell cp made.db made.db-journal old/" "ROLLBACK"
    """
  /// 1 where every row is as it was before the transaction.
  private static let kindsOfRows = "sqlite3 new/main.db 'SELECT count(DISTINCT y) FROM t'"

  @Test(arguments: [false, true])
  func aFileOfATransactionThatDidNotEndIsWholeWithItsOwnJournalAlone(_ isPutThere: Bool)
    async throws
  {
    try await withScratch { folder in
      let said = try await shell(
        "mkdir old new && \(Self.killInATransaction) && mv old/made.db new/main.db", in: folder)
      #expect(said == "delete\n")
      if isPutThere {
        // README has it put there as the log
        let command = try commandOfREADME(Self.putTheLogThere)
          .replacing("app.db", with: "made.db").replacing("-wal", with: "-journal")
        #expect(try await shell(command, in: folder) == "")
      }
      #expect(try await shell(Self.kindsOfRows, in: folder) == (isPutThere ? "1\n" : "2\n"))
    }
  }

  /// So README has it moved away.
  @Test func aJournalOfAnotherDatabaseDamagesTheFileThatIsWholeWithoutIt() async throws {
    let make =
      "sqlite3 new/main.db 'PRAGMA journal_mode = WAL' 'CREATE TABLE t (x INTEGER NOT NULL) STRICT' 'WITH n (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 5000) INSERT INTO t SELECT x FROM n'"
    try await withScratch { folder in
      let said = try await shell(
        "mkdir old new && \(Self.killInATransaction) && \(make) && cp new/main.db new/alone.db && mv old/made.db-journal new/main.db-journal",
        in: folder)
      #expect(said == "delete\nwal\n")
      func check(_ name: String) async throws -> String {
        try await shell("sqlite3 new/\(name) 'PRAGMA integrity_check'", in: folder)
      }
      #expect(try await check("main.db") != "ok\n")
      #expect(try await check("alone.db") == "ok\n")
    }
  }
}

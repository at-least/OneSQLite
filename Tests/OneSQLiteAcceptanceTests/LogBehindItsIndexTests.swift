import Foundation
import OneSQLite
import TestSupport
import Testing

/// An open beside a program whose log is lost: the `-shm` file, which that program keeps, still tells of pages in a log that is not at the
/// path any more, and the open makes an empty one there.
@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct LogBehindItsIndexTests {
  enum Program: CaseIterable { case thisOne, another }
  enum Fate: CaseIterable { case deleted, anotherIsAtThePath, cut }

  /// The rows 1 and 2 of `t` and none of `u` in the file, with its first page; that the 2 became a 3 in the log alone.
  private func databaseWithAChangeInItsLogAlone(_ folder: URL) async throws -> (
    db: SQLiteDatabase, path: String
  ) {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2)")
      try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER NOT NULL) STRICT")
    }
    try await db.emptyWriteAheadLog()
    try await db.write { tx in try tx.execute("UPDATE \"t\" SET \"x\" = 3 WHERE \"x\" = 2") }
    return (db, try realPath(folder) + "/test.db")
  }

  private func meet(_ fate: Fate, at log: String) throws {
    switch fate {
    case .deleted: try FileManager.default.removeItem(atPath: log)
    case .anotherIsAtThePath:
      // as long as the first, with other salts
      var bytes = try #require(FileManager.default.contents(atPath: log))
      bytes[16] ^= 1
      try FileManager.default.removeItem(atPath: log)
      try bytes.write(to: URL(filePath: log))
    case .cut:
      let file = try FileHandle(forWritingTo: URL(filePath: log))
      try file.truncate(atOffset: 32)
      try file.close()
    }
  }

  private func isAsForALostLog(_ refused: SQLiteError?, path: String) -> Bool {
    guard case .cannotOpen(let itsPath, _, let failure) = refused else { return false }
    return itsPath == path && failure.code == 10 && failure.extendedCode == 522
      && failure.message == "disk I/O error" && failure.step == .open && failure.lostLog == nil
      && !failure.filesChangedDuringTheOpen
      && refused?.description.contains("#watch-the-files-of-an-open-database") == true
  }

  /// Page 1, which every open reads, is in the file and not among the pages of the log. An open that went on gave rows that are not
  /// the newest, and wrote to `u` behind pages that were not there, where no later open found the row.
  @Test(arguments: Program.allCases, Fate.allCases)
  func anOpenIsRefusedWhicheverPagesTheLostLogHad(_ program: Program, _ fate: Fate) async throws {
    try await withScratch { folder in
      let (db, path) = try await databaseWithAChangeInItsLogAlone(folder)
      var child: Child?
      if program == .another {
        try await db.closeWithEveryFileThere()
        child = try await shellWithAChangeInItsLogAlone(path, isCopied: false)
      }
      try meet(fate, at: path + "-wal")
      let logBefore = FileManager.default.contents(atPath: path + "-wal") ?? Data()
      let refused = await #expect(throws: SQLiteError.self) {
        let second = try SQLiteDatabase(path: path, file: .mustExist)
        try await second.write { tx in try tx.execute("INSERT INTO \"u\" (\"x\") VALUES (4)") }
      }
      #expect(isAsForALostLog(refused, path: path), "\(refused.map { "\($0)" } ?? "nothing")")
      #expect(FileManager.default.contents(atPath: path + "-wal") == logBefore, "none is written")
      if program == .thisOne, fate != .cut {
        #expect(try await rowsOfT(in: db) == [1, 3], "the first program has its rows still")
      }
      _ = try child?.kill()
      if program == .thisOne { await db.closeGivingUpLostFiles() }
    }
  }

  /// The file has every row then, and the first program would write on into a log that is at no path.
  @Test func anOpenIsRefusedWhereThePagesOfTheLostLogWereAllCopiedIntoTheFile() async throws {
    try await withScratch { folder in
      let (db, path) = try await databaseWithAChangeInItsLogAlone(folder)
      try await db.closeWithEveryFileThere()
      let child = try await shellWithAChangeInItsLogAlone(path, isCopied: true)
      try meet(.deleted, at: path + "-wal")
      let refused = #expect(throws: SQLiteError.self) {
        try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(isAsForALostLog(refused, path: path), "\(refused.map { "\($0)" } ?? "nothing")")
      _ = try child.kill()
      // nobody has the log any more, and SQLite makes the -shm file anew
      let alone = try SQLiteDatabase(path: path, file: .mustExist)
      #expect(try await rowsOfT(in: alone) == [1, 5])
      try await alone.closeWithEveryFileThere()
    }
  }

  /// SQLite's own program, which has the database open until it is killed. It says that it has written, and then
  /// gives rows without end, which push those words through its buffer and hold it as nobody takes them.
  private func shellWithAChangeInItsLogAlone(_ path: String, isCopied: Bool) async throws -> Child {
    let child = try Child(
      try productsFolder().appending(path: "sqlite3").path,
      arguments: [path, "UPDATE \"t\" SET \"x\" = 5 WHERE \"x\" = 3"]
        + (isCopied ? ["PRAGMA wal_checkpoint(PASSIVE)"] : []) + [
          "SELECT 'it has written'",
          "WITH RECURSIVE \"n\" (\"i\") AS (SELECT 1 UNION ALL SELECT \"i\" + 1 FROM \"n\") SELECT \"i\" FROM \"n\"",
        ])
    if isCopied {
      // the log's pages, and how many of them are in the file
      try #require(await child.nextLine() == "0|1|1")
    }
    try #require(await child.nextLine() == "it has written")
    return child
  }

  private func rowsOfT(in db: SQLiteDatabase) async throws -> [Int64] {
    try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"") }
  }

  /// The two sizes at the ends of what a database can have: 65536 has a word of its own in the `-shm` file.
  @Test(arguments: [512, 65536])
  func aSoundLogOfAnyPageSizeIsOpenedBesideTheProgramThatWroteIt(_ pageSize: Int) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let made = try Child(
        try productsFolder().appending(path: "sqlite3").path,
        arguments: [
          path, "PRAGMA page_size = \(pageSize)", "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL)",
        ]
      ).toItsEnd(within: patience, awaiting: "the end of the program that makes the database")
      #expect(made.status == 0)
      let first = try SQLiteDatabase(path: path, file: .mustExist)
      try await first.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let second = try SQLiteDatabase(path: path, file: .mustExist)
      let found: Int64? = try await second.read { tx in try tx.value("PRAGMA page_size") }
      #expect(found == Int64(pageSize))
      #expect(try await rowsOfT(in: second) == [1])
      try await second.closeWithEveryFileThere()
      try await first.closeWithEveryFileThere()
    }
  }
}

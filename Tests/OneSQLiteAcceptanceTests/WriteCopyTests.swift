import Dispatch
import Foundation
import OneSQLite
import TestSupport
import Testing

/// What became of the files of a database that is open.
private enum Fate: String, CaseIterable, CustomTestStringConvertible {
  case kept = "they are there still"
  case fileDeleted = "the file was deleted"
  case allDeleted = "the file, the log and the -shm file were deleted"
  case renamed = "the file was renamed"
  case replaced = "another database was put in the file's place"
  case emptied = "the file was emptied, and the log has every row"
  var testDescription: String { rawValue }

  func befall(_ path: String, other: String) throws {
    let files = FileManager.default
    switch self {
    case .kept: break
    case .fileDeleted: try files.removeItem(atPath: path)
    case .allDeleted:
      for end in ["", "-wal", "-shm"] { try files.removeItem(atPath: path + end) }
    case .renamed: try files.moveItem(atPath: path, toPath: path + ".renamed")
    case .replaced: try #require(unsafe rename(other, path) == 0)
    case .emptied: try #require(unsafe truncate(path, 0) == 0)
    }
  }
}

/// How a database's file loses pages that its log has not.
private enum Cut: String, CaseIterable, CustomTestStringConvertible {
  case emptied = "emptied, with no write since the log was"
  case emptiedUnderAWrite = "emptied, with a write in the log"
  case emptiedOnceOpened = "emptied right after the open, when the log had no byte yet"
  case withoutItsLastPage = "cut by its last page, the end of a long value"
  case withoutItsLastPageUnderAWrite =
    "cut by its last page, the end of a long value, with a write in the log"
  var testDescription: String { rawValue }

  var hasAWriteInTheLog: Bool {
    self == .emptiedUnderAWrite || self == .withoutItsLastPageUnderAWrite
  }

  func befall(_ path: String) throws {
    var found = stat()
    try #require(unsafe stat(path, &found) == 0)
    let left =
      switch self {
      case .emptied, .emptiedUnderAWrite, .emptiedOnceOpened: 0
      case .withoutItsLastPage, .withoutItsLastPageUnderAWrite: Int(found.st_size) - 4096
      }
    try #require(unsafe truncate(path, off_t(left)) == 0)
  }
}

@Suite struct WriteCopyTests {
  /// The rows 1 to 3 in the file and the log, and texts in a full-text index.
  private func made(_ folder: URL) async throws -> (SQLiteDatabase, path: String) {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      try tx.execute("CREATE VIRTUAL TABLE \"notes\" USING fts5(\"body\")")
      try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES ('a word to find'), ('another')")
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1), (2), (3)")
      try tx.execute("PRAGMA user_version = 7")
    }
    return (db, folder.appending(path: "test.db").path)
  }

  /// A database of one row, 99, closed again.
  private func other(_ folder: URL) async throws -> String {
    let path = folder.appending(path: "other.db").path
    let db = try SQLiteDatabase(path: path, file: .mustBeNew)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (99)")
    }
    try await db.closeWithEveryFileThere()
    return path
  }

  private func filesOf(_ path: String) -> [String] {
    ["", "-journal", "-wal", "-shm"].filter {
      var found = stat()
      return unsafe lstat(path + $0, &found) == 0
    }
  }

  @Test(arguments: Fate.allCases)
  fileprivate func aCopyHasEveryRowWhateverBecameOfTheFilesThatAreOpen(_ fate: Fate) async throws {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      // of an emptied file the log has to have all: the others have rows in the file alone too
      if fate != .emptied { try await db.emptyWriteAheadLog() }
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (4)") }
      try fate.befall(path, other: try await other(folder))
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (5)") }
      let there = FileManager.default.contents(atPath: path)
      let copy = folder.appending(path: "the copy's (1)?mode=memory.db").path
      try await db.writeCopy(to: copy)
      #expect(filesOf(copy) == [""], "the copy is the one file, with no journal and no log")
      #expect(FileManager.default.contents(atPath: path) == there, "what is at the path stays")
      let copied = try SQLiteDatabase(path: copy, file: .mustExist)
      let (rows, version, check, found): ([Int64], Int, [String], [String]) =
        try await copied.read { tx in
          (
            try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\""),
            try tx.oneValue("PRAGMA user_version"), try tx.values("PRAGMA integrity_check"),
            try tx.values("SELECT \"body\" FROM \"notes\" WHERE \"notes\" MATCH 'find'")
          )
        }
      #expect(rows == [1, 2, 3, 4, 5])
      #expect(version == 7)
      #expect(check == ["ok"])
      #expect(found == ["a word to find"])
      try await copied.closeWithEveryFileThere()
      // the database goes on: each of the four readers may have made the copy
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (6)") }
      #expect(try await rowCountOfT(in: db) == 6)
      await db.closeGivingUpLostFiles()
    }
  }

  /// SQLite reads a page that is gone as zeros: a copy would have no table, or a long value that ends in zeros, and no error.
  @Test(arguments: Cut.allCases)
  fileprivate func aCopyIsRefusedWherePagesAreGoneThatNoLogHas(_ cut: Cut) async throws {
    try await withScratch { folder in
      var (db, path) = try await made(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"long\" (\"data\" BLOB NOT NULL) STRICT")
        try tx.execute(
          "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 500) INSERT INTO \"long\" SELECT randomblob(9000) FROM \"c\""
        )
      }
      try await db.emptyWriteAheadLog()
      if cut == .emptiedOnceOpened || cut == .withoutItsLastPage {
        try await db.closeWithEveryFileThere()
        db = try SQLiteDatabase(path: path, file: .mustExist)
      }
      if cut.hasAWriteInTheLog {
        try await db.write { tx in try tx.execute("UPDATE \"t\" SET \"x\" = \"x\" + 1") }
      }
      try cut.befall(path)
      // reads that meet the pages of zeros, side by side so that each reader has them in its memory. They may fail, and need not
      try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<8 {
          group.addTask { [db] in
            _ = try? await db.read { tx in
              try tx.oneValue("SELECT total(length(hex(\"data\"))) FROM \"long\"") as Double
            }
          }
        }
        try await group.waitForAll()
      }
      let copy = folder.appending(path: "copy.db").path
      // each reader more than once: what a refused copy has read is in its memory too
      for _ in 0..<8 {
        await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      }
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      let file = try realPath(URL(filePath: path))
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (522): the database's file was emptied or cut short, and pages that are gone from it are in no log: a copy would lack them; if the database's file or its -wal was emptied, cut or written over, this program alone still has what is left of its rows: do not end it, and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; the path they call F is `\(file)`, and the path they call L is `\(file)-wal`; else look at the disks of the database and of the copy"
      )
      #expect(filesOf(copy) == [], "what the call made is taken away")
      await db.closeGivingUpLostFiles()
    }
  }

  /// What was done to a file whose pages one reader alone has in its memory, and to its log before.
  private enum Shortened: String, CaseIterable, CustomTestStringConvertible {
    case emptied = "emptied, with more writes in the log than the file had pages"
    case emptiedOnceTheLogWasCopied =
      "emptied, with every page in the log, which was copied into the file before"
    case cut = "cut by its last page, with writes in the log"
    case emptiedAndWrittenOver =
      "emptied with no write in the log, and an older copy written into it after the copy that failed"
    var testDescription: String { rawValue }
  }

  /// The copy is bound to fail, and what the reader has in its memory is in no other place. Three readers are held, so that the
  /// fourth reads the row and is the one that is asked for a copy.
  @Test(arguments: Shortened.allCases)
  private func aRowThatAReaderAloneHasInItsMemoryIsStillReadAfterACopyThatFailed(
    _ shortened: Shortened
  ) async throws {
    try await withScratch { folder in
      let (path, copy) = (
        folder.appending(path: "test.db").path, folder.appending(path: "copy.db").path
      )
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"last\" (\"note\" TEXT NOT NULL) STRICT")
      }
      try await db.emptyWriteAheadLog()
      let older = try Data(contentsOf: URL(filePath: path))
      try await db.write { tx in try tx.execute("INSERT INTO \"last\" VALUES ('the row')") }
      try await db.emptyWriteAheadLog()
      switch shortened {
      case .emptied, .cut:
        for x in 1...10 {
          try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
        }
      case .emptiedOnceTheLogWasCopied: try await db.vacuum()
      case .emptiedAndWrittenOver: break
      }
      try await withReadersHeld(db.readerCount - 1, of: db) {
        let row: SQL = "SELECT \"note\" FROM \"last\""
        #expect(try await db.read { tx in try tx.values(row) } == ["the row"])

        let left = shortened == .cut ? older.count - 4096 : 0
        try #require(unsafe truncate(path, off_t(left)) == 0)
        if shortened != .emptiedAndWrittenOver {
          #expect(try await db.read { tx in try tx.values(row) } == ["the row"], "before the copy")
        }
        let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
        guard case .cannotWriteCopy(copy, let failure) = refused else {
          Issue.record(
            "db.writeCopy(to: \(copy)) of a file that was \(shortened.rawValue) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotWriteCopy with that path"
          )
          return
        }
        #expect(failure.extendedCode == 522)
        if shortened == .emptiedAndWrittenOver { try older.write(to: URL(filePath: path)) }
        #expect(try await db.read { tx in try tx.values(row) } == ["the row"])
      }
      await db.closeGivingUpLostFiles()
    }
  }

  /// In its place: the file keeps its number, and has no bytes for the moment between the cut and the write, as by `cp`.
  private func writeOver(_ path: String, with bytes: Data, meanwhile act: () async throws -> Void)
    async throws
  {
    let file = try FileHandle(forWritingTo: URL(filePath: path))
    try file.truncate(atOffset: 0)
    try await act()
    try file.write(contentsOf: bytes)
    try file.close()
  }

  /// The reader that read as the file was empty has its first page as zeros in its memory, and can read no row by it. So it has
  /// nothing to lose by a copy, and the file is whole.
  @Test func aFileThatIsWholeAgainIsCopiedByAReaderThatMetItEmpty() async throws {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      try await db.emptyWriteAheadLog()
      let whole = try Data(contentsOf: URL(filePath: path))
      let copy = folder.appending(path: "copy.db").path
      try await withReadersHeld(db.readerCount - 1, of: db) {
        try await writeOver(path, with: whole) {
          _ = try? await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"t\"") as Int }
        }
        let met = await #expect(throws: SQLiteError.self) {
          _ = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"t\"") as Int }
        }
        guard case .failed(let failure) = met, failure.isNotADatabase else {
          Issue.record(
            "db.read of a file that is whole again, by the reader that met it empty, threw \(met.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with isNotADatabase, by the first page of zeros in that reader's memory"
          )
          return
        }
        try await db.writeCopy(to: copy)
      }
      #expect(try await rows(ofDatabaseAt: copy) == [1, 2, 3])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The file is a whole database, and the reader's first page is from before and tells of more pages than are there. A copy would
  /// lack them without a word, as the reader would have to let go of that page to make one: it is refused, as each read is then.
  @Test func aCopyIsRefusedByAReaderWhoseFirstPageTellsOfMoreThanTheShorterFileWrittenOverItsOwn()
    async throws
  {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      try await db.emptyWriteAheadLog()
      let shorter = try Data(contentsOf: URL(filePath: path))
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"last\" (\"note\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"last\" VALUES ('the row')")
      }
      try await db.emptyWriteAheadLog()
      try await db.closeWithEveryFileThere()
      let again = try SQLiteDatabase(path: path, file: .mustExist)
      let row: SQL = "SELECT \"note\" FROM \"last\""
      try await withReadersHeld(again.readerCount - 1, of: again) {
        #expect(try await again.read { tx in try tx.values(row) } == ["the row"])
        try await writeOver(path, with: shorter) {}
        let refused = await #expect(throws: SQLiteError.self) {
          try await again.writeCopy(to: folder.appending(path: "copy.db").path)
        }
        guard case .cannotWriteCopy(_, let failure) = refused else {
          Issue.record(
            "again.writeCopy(to:) of a file over which a shorter database was written threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotWriteCopy"
          )
          return
        }
        #expect(failure.extendedCode == 522)
        let read = await #expect(throws: SQLiteError.self) {
          _ = try await again.read { tx in try tx.values(row) as [String] }
        }
        guard case .failed(let ofTheRead) = read, ofTheRead.isCorrupt else {
          Issue.record(
            "again.read of a file over which a shorter database was written threw \(read.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with isCorrupt"
          )
          return
        }
      }
      try await again.closeWithEveryFileThere()
    }
  }

  /// A copy has no use for them, and SQLite asks for none: one that is gone is no row.
  @Test func aCopyIsWrittenWhereAFreePageAloneIsGone() async throws {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"long\" (\"data\" BLOB NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"long\" VALUES (randomblob(9000))")
      }
      try await db.write { tx in try tx.execute("DROP TABLE \"long\"") }
      try await db.emptyWriteAheadLog()
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (4)") }
      let free: Int = try await db.read { tx in try tx.oneValue("PRAGMA freelist_count") }
      try #require(free > 0)
      try Cut.withoutItsLastPageUnderAWrite.befall(path)
      let copy = folder.appending(path: "copy.db").path
      try await db.writeCopy(to: copy)
      #expect(try await rows(ofDatabaseAt: copy) == [1, 2, 3, 4])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aDamagedDatabaseGivesNoCopyAndSQLitesWords() async throws {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      let root: Int = try await db.read { tx in
        try tx.oneValue("SELECT \"rootpage\" FROM \"sqlite_schema\" WHERE \"name\" = 't'")
      }
      try await db.closeWithEveryFileThere()
      let file = try FileHandle(forUpdating: URL(filePath: path))
      try file.seek(toOffset: UInt64((root - 1) * 4096))
      try file.write(contentsOf: Data(repeating: 0xFF, count: 4096))
      try file.close()
      let damaged = try SQLiteDatabase(path: path, file: .mustExist)
      let copy = folder.appending(path: "copy.db").path
      let refused = await #expect(throws: SQLiteError.self) {
        try await damaged.writeCopy(to: copy)
      }
      guard case .cannotWriteCopy(copy, let failure) = refused else {
        Issue.record(
          "writeCopy of a damaged database threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotWriteCopy with the copy's path"
        )
        return
      }
      #expect(failure.isCorrupt)
      #expect(failure.message == "database disk image is malformed")
      #expect(failure.step == .writeCopy)
      #expect(filesOf(copy) == [])
      try await damaged.closeWithEveryFileThere()
    }
  }

  /// What becomes of a file whose schema has several pages.
  private enum SchemaLost: String, CaseIterable, CustomTestStringConvertible {
    case firstPageDamaged = "its first page is damaged, but for the header"
    case countOfPagesDamaged = "its first page tells of more pages than there are"
    case laterPageDamaged = "a later page of the schema is damaged"
    case cut = "it is cut, and a page of the schema is gone"
    case emptied = "it is emptied"
    var testDescription: String { rawValue }
    var isDamage: Bool { self != .cut && self != .emptied }
  }

  private enum InTheLog: String, CaseIterable, CustomTestStringConvertible {
    case nothing = "no write in the log"
    case aWrite = "a write in the log"
    case pagesPastTheEnd = "pages in the log that the file has no room for yet"
    var testDescription: String { rawValue }
  }

  /// Not among them: a first page that is damaged where the log has pages past the end of the file, as the log has the first page too
  /// then and no read meets the damage; and one that tells of more pages than there are with no write in the log, as that is a file
  /// that was cut, for all that can be seen.
  private static let schemasLost: [(SchemaLost, InTheLog)] =
    [.laterPageDamaged, .cut, .emptied].flatMap { lost in InTheLog.allCases.map { (lost, $0) } }
    + [
      (.firstPageDamaged, .nothing), (.firstPageDamaged, .aWrite), (.countOfPagesDamaged, .aWrite),
    ]

  /// By damage the rows are read out of the file, and by a cut out of this program: README has other steps for each.
  @Test(arguments: schemasLost)
  private func aCopyTellsDamageOfTheSchemaAsDamageAndAFileThatWasCutAsCut(
    _ lost: SchemaLost, _ inTheLog: InTheLog
  ) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in
        for n in 0..<60 {
          let name = "table \(n) " + String(repeating: "n", count: 200)
          try tx.execute("CREATE TABLE \(identifier: name) (\"x\" INTEGER NOT NULL) STRICT")
        }
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      try await made.closeWithEveryFileThere()
      let path = folder.appending(path: "test.db").path
      let whole = [UInt8](try Data(contentsOf: URL(filePath: path)))
      // https://sqlite.org/fileformat.html, 1.6: an inner page has its last child's number 8 bytes into its header
      try #require(whole[100] == 5, "the schema has one page alone")
      let last = whole[108..<112].reduce(0) { $0 << 8 | Int($1) }
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      switch inTheLog {
      case .nothing: break
      case .aWrite: try await db.write { tx in try tx.execute("UPDATE \"t\" SET \"x\" = 2") }
      case .pagesPastTheEnd:
        try await db.write { tx in
          try tx.execute(
            "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 5000) INSERT INTO \"t\" SELECT \"n\" FROM \"c\""
          )
        }
      }
      let file = try FileHandle(forUpdating: URL(filePath: path))
      func write(_ bytes: [UInt8], at offset: Int) throws {
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: Data(bytes))
      }
      switch lost {
      case .firstPageDamaged: try write([UInt8](repeating: 0xFF, count: 3996), at: 100)
      case .countOfPagesDamaged: try write([0, 1, 0, 0], at: 28)
      case .laterPageDamaged:
        try write([UInt8](repeating: 0xFF, count: 4096), at: (last - 1) * 4096)
      case .cut: try file.truncate(atOffset: UInt64((last - 1) * 4096))
      case .emptied: try file.truncate(atOffset: 0)
      }
      try file.close()
      let copy = folder.appending(path: "copy.db").path
      // by each reader, and by one that has met the damage before
      for number in 1...(2 * db.readerCount) {
        let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
        guard case .cannotWriteCopy(copy, let failure) = refused else {
          Issue.record(
            "writeCopy number \(number) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotWriteCopy with the copy's path"
          )
          return
        }
        #expect(failure.isCorrupt == lost.isDamage, "writeCopy number \(number) threw \(failure)")
        #expect(failure.extendedCode == (lost.isDamage ? 11 : 522))
        #expect(filesOf(copy) == [])
      }
      if lost.isDamage {
        let read = await #expect(throws: SQLiteError.self) {
          _ = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"t\"") as Int }
        }
        guard case .failed(let failure) = read, failure.isCorrupt else {
          Issue.record(
            "a read of the same database threw \(read.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed with isCorrupt"
          )
          return
        }
      }
      await db.closeGivingUpLostFiles()
    }
  }

  private enum There: String, CaseIterable, CustomTestStringConvertible {
    case bytes = "a file with bytes"
    case empty = "an empty file"
    case linkToNowhere = "a link to nowhere"
    case folder = "a folder"
    case journal = "a journal beside it"
    case log = "a log beside it"
    case index = "a -shm file beside it"
    var testDescription: String { rawValue }

    /// Returns the path that is taken.
    func leave(at path: String) throws -> String {
      let files = FileManager.default
      switch self {
      case .bytes: try Data("mine".utf8).write(to: URL(filePath: path))
      case .empty: try Data().write(to: URL(filePath: path))
      case .linkToNowhere:
        try files.createSymbolicLink(atPath: path, withDestinationPath: "nowhere.db")
      case .folder: try files.createDirectory(atPath: path, withIntermediateDirectories: false)
      case .journal, .log, .index:
        let end = self == .journal ? "-journal" : self == .log ? "-wal" : "-shm"
        try Data("mine".utf8).write(to: URL(filePath: path + end))
        return path + end
      }
      return path
    }
  }

  /// SQLite writes into an empty file that is there, and deletes a log or a journal beside it, which can be a lost database's.
  @Test(arguments: There.allCases)
  private func aPathThatIsTakenIsRefusedAndWhatIsThereStays(_ there: There) async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      let home = folder.appending(path: "home")
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
      let copy = home.appending(path: "copy.db").path
      let taken = try there.leave(at: copy)
      let before = FileManager.default.contents(atPath: taken)
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (21): something is at `\(taken)` already, and a copy is never written over a file: give a path where nothing is, nor at it with -journal, -wal or -shm after it"
      )
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: home.path)
          == [URL(filePath: taken).lastPathComponent])
      #expect(FileManager.default.contents(atPath: taken) == before)
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aCopyInAFolderThatIsNotThereOrMayNotBeUsedIsToldTheSystemsReason() async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      func words(_ path: String) async -> String? {
        let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: path) }
        return refused?.description
      }
      let advice =
        "; the folder must exist, and this process must be allowed to read it and to make files there"
      let missing = folder.appending(path: "missing").path
      #expect(
        await words(missing + "/copy.db")
          == "no copy of the database was written to `\(missing)/copy.db` (14): the folder `\(missing)` cannot be opened: No such file or directory\(advice)"
      )
      let shut = folder.appending(path: "shut").path
      try FileManager.default.createDirectory(
        atPath: shut, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
      #expect(
        await words(shut + "/copy.db")
          == "no copy of the database was written to `\(shut)/copy.db` (14): the file cannot be made: Permission denied\(advice)"
      )
      // a folder that may not be read cannot be synced
      let unread = folder.appending(path: "unread").path
      try FileManager.default.createDirectory(
        atPath: unread, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o300])
      #expect(
        await words(unread + "/copy.db")
          == "no copy of the database was written to `\(unread)/copy.db` (14): the folder `\(unread)` cannot be opened: Permission denied\(advice)"
      )
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unread)
      #expect(try FileManager.default.contentsOfDirectory(atPath: unread) == [])
      for noFile in ["", ":memory:"] {
        #expect(
          await words(noFile)
            == "no copy of the database was written to `\(noFile)` (21): the path names no file: give the path of a file on disk"
        )
      }
      #expect(
        await words("a\0b")
          == "no copy of the database was written to `a\0b` (21): the path holds a NUL character: give the path of a file on disk"
      )
      try await db.closeWithEveryFileThere()
    }
  }

  /// The system takes such a path, and SQLite does not: the file would be made for nothing.
  @Test(arguments: [505, 511, 700])
  func aPathThatIsTooLongForSQLiteIsRefusedAndNoFileIsMade(_ length: Int) async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      var home = try realPath(folder)
      while home.utf8.count < length - 240 { home += "/" + String(repeating: "d", count: 100) }
      try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
      let copy = home + "/" + String(repeating: "c", count: length - home.utf8.count - 1)
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (21): written out from `/`, with every link in it followed, the path has \(length) bytes, and SQLite takes no more than 504: give one that is shorter from `/` on"
      )
      #expect(try FileManager.default.contentsOfDirectory(atPath: home) == [])
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite makes a journal beside the copy as it writes it.
  @Test func aNameWithNoRoomForTheFilesBesideItIsRefusedAndNoFileIsMade() async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      let copy = folder.path + "/" + String(repeating: "c", count: 248)
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (21): the name of the file has 248 bytes, and SQLite makes files beside it with -journal, -wal and -shm after that name, which is then longer than the file system takes: give the file a shorter name, for which 8 bytes less are always enough"
      )
      #expect(filesOf(copy) == [])
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aPathThatSQLiteJustTakesGetsItsCopy() async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      var home = try realPath(folder)
      while home.utf8.count < 260 { home += "/" + String(repeating: "d", count: 100) }
      try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
      let copy = home + "/" + String(repeating: "c", count: 504 - home.utf8.count - 1)
      try await db.writeCopy(to: copy)
      #expect(filesOf(copy) == [""])
      let copied = try SQLiteDatabase(path: copy, file: .mustExist)
      try await copied.closeWithEveryFileThere()
      try await db.closeWithEveryFileThere()
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// A database that another program made with `auto_vacuum` has pages that say where the others belong, and one of them is among
    /// the free ones at the end. SQLite counts it as no free page, and a copy has no use for it.
    @Test func aCopyIsWrittenOfADatabaseWithAutoVacuumWhereNoPageOfARowIsGone() async throws {
      try await withScratch { folder in
        let path = folder.appending(path: "test.db").path
        let ended = try await onAThreadOfItsOwn {
          try Child(
            try productsFolder().appending(path: "sqlite3").path,
            arguments: [
              path, "PRAGMA page_size = 512", "PRAGMA auto_vacuum = INCREMENTAL",
              "CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT",
              "CREATE TABLE \"long\" (\"data\" BLOB NOT NULL) STRICT",
              "INSERT INTO \"t\" VALUES (1)",
              "INSERT INTO \"long\" VALUES (randomblob(40000)), (randomblob(20000))",
              "DELETE FROM \"long\" WHERE \"rowid\" = 2",
            ], joiningErrors: true
          ).toItsEnd(within: patience, awaiting: "the end of sqlite3")
        }
        #expect(ended.status == 0, "sqlite3 printed \(ended.printed)")
        let db = try SQLiteDatabase(path: path, file: .mustExist)
        try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
        let (pages, free): (Int, Int) = try await db.read { tx in
          (try tx.oneValue("PRAGMA page_count"), try tx.oneValue("PRAGMA freelist_count"))
        }
        // the page of 512 bytes that tells of 102 others is every 103rd, from page 2 on
        let left = pages - free - 1
        try #require(pages > 105, "the database has no second page of that kind")
        try #require(left < 105, "\(free) of the \(pages) pages are free, and too few to reach it")
        try #require(unsafe truncate(path, off_t(left * 512)) == 0)
        let copy = folder.appending(path: "copy.db").path
        try await db.writeCopy(to: copy)
        #expect(try await rows(ofDatabaseAt: copy) == [1, 2])
        try await db.closeWithEveryFileThere()
        let copied = try SQLiteDatabase(path: copy, file: .mustExist)
        let (check, long): ([String], [Int]) = try await copied.read { tx in
          (
            try tx.values("PRAGMA integrity_check"),
            try tx.values("SELECT length(\"data\") FROM \"long\"")
          )
        }
        #expect(check == ["ok"])
        #expect(long == [40000])
        try await copied.closeWithEveryFileThere()
      }
    }

    /// An index that a program with SQLite's older reading of quotes made: the package's own SQLite reads the rows, and
    /// refuses the definition.
    @Test func aDatabaseWhoseIndexSQLiteCannotMakeAgainIsRefusedWithSQLitesWordsAndItsRowsAreRead()
      async throws
    {
      try await withScratch { folder in
        let (db, path) = try await made(folder)
        try await db.closeWithEveryFileThere()
        let ended = try await onAThreadOfItsOwn {
          try Child(
            try productsFolder().appending(path: "sqlite3").path,
            arguments: [
              path, ".dbconfig dqs_ddl on",
              "CREATE INDEX \"i\" ON \"t\" (\"x\") WHERE \"x\" <> \"abc\"",
            ], joiningErrors: true
          ).toItsEnd(within: patience, awaiting: "the end of sqlite3")
        }
        #expect(ended.status == 0, "sqlite3 printed \(ended.printed)")
        let again = try SQLiteDatabase(path: path, file: .mustExist)
        #expect(try await rowCountOfT(in: again) == 3)
        let copy = folder.appending(path: "copy.db").path
        let refused = await #expect(throws: SQLiteError.self) {
          try await again.writeCopy(to: copy)
        }
        let file = try realPath(URL(filePath: path))
        #expect(
          refused?.description
            == "no copy of the database was written to `\(copy)` (1): no such column: \"abc\" - should this be a string literal in single-quotes?; SQLite can read this database and not make its tables and indexes again as they are defined, so no copy can be made: drop or mend the definition that its words name, or, where the database's files are lost, do not end this program and go by the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database; the path they call F is `\(file)`, and the path they call L is `\(file)-wal`"
        )
        #expect(filesOf(copy) == [])
        try await again.closeWithEveryFileThere()
      }
    }
  #endif

  @Test func aCopyIsForItsOwnerAloneAndTheDatabasesFileIsAsItWas() async throws {
    try await withScratch { folder in
      let (db, path) = try await made(folder)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
      let copy = folder.appending(path: "copy.db").path
      try await db.writeCopy(to: copy)
      func permissions(_ path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
      }
      #expect(try permissions(copy) == 0o600)
      #expect(try permissions(path) == 0o644)
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aCopyCancelledWhileItWaitsForAReaderMakesNoFile() async throws {
    try await withScratch { folder in
      let (db, _) = try await made(folder)
      let latches = (0..<db.readerCount).map { _ in Latch() }
      let reads = latches.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      defer { for latch in latches { latch.release() } }
      for latch in latches { try await latch.waitEntered() }
      let copy = folder.appending(path: "copy.db").path
      let order = CallOrder()
      let ended = DispatchSemaphore(value: 0)
      let cancelled = Task(executorPreference: order) {
        defer { ended.signal() }
        try await db.writeCopy(to: copy)
      }
      await order.allCalled()
      cancelled.cancel()
      // the caller is told at once, while every reader is still held
      try await waitOffPool(
        for: ended, awaiting: "the end of the db.writeCopy cancelled while it waited for a reader")
      await #expect(throws: CancellationError.self) { try await cancelled.value }
      for latch in latches { latch.release() }
      for read in reads { try await read.value }
      // the readers have ended every call before it by then
      try await db.closeWithEveryFileThere()
      #expect(filesOf(copy) == [])
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// In a process of its own, as it changes the working folder. As a program that saves its rows after its folder was
    /// deleted and another put in its place.
    @Test func aRelativePathWhereTheWorkingFolderWasDeletedIsRefusedForThat() async {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          let app = folder.appending(path: "app")
          let make = {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
          }
          try make()
          let db = try await freshDatabase(app)
          try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
          #expect(FileManager.default.changeCurrentDirectoryPath(app.path))
          try FileManager.default.removeItem(at: app)
          try make()
          for relative in ["copy.db", "backups/copy.db", "../copy.db"] {
            let refused = await #expect(throws: SQLiteError.self) {
              try await db.writeCopy(to: relative)
            }
            #expect(
              refused?.description
                == "no copy of the database was written to `\(relative)` (21): the path is relative, and the folder that this process runs in was deleted, so the path leads to no file, also where another folder has that name now: give an absolute path"
            )
          }
          let copy = app.path + "/copy.db"
          try await db.writeCopy(to: copy)
          await db.closeGivingUpLostFiles()
          let copied = try SQLiteDatabase(path: copy, file: .mustExist)
          #expect(try await rowCountOfT(in: copied) == 1)
          try await copied.closeWithEveryFileThere()
        }
      }
    }

    /// In a process of its own, as it changes the working folder. As a URI it would name a database in memory.
    @Test func aPathThatBeginsWithFileIsAPathAndNoURI() async {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          let db = try await freshDatabase(folder)
          #expect(FileManager.default.changeCurrentDirectoryPath(folder.path))
          try await db.writeCopy(to: "file:copy.db?mode=memory")
          try await db.closeWithEveryFileThere()
          let copied = try SQLiteDatabase(
            path: folder.appending(path: "file:copy.db?mode=memory").path, file: .mustExist)
          #expect(try await rowCountOfT(in: copied) == 0)
          try await copied.closeWithEveryFileThere()
        }
      }
    }
  #endif

  /// The table has 96 MB, and the bound is a sixth of it.
  @Test(.timeLimit(.minutes(10))) func aCopyOfADatabaseFarLargerThanItsMemoryIsWritten()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let (rows, size) = (12_000, 8000)
      try await db.write { tx in
        try tx.execute("DROP TABLE \"t\"")
        try tx.execute("CREATE TABLE \"t\" (\"data\" BLOB NOT NULL) STRICT")
        try tx.execute(
          "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < \(rows)) INSERT INTO \"t\" SELECT randomblob(\(size)) FROM \"c\""
        )
      }
      try await db.closeWithEveryFileThere()
      let measured = try await MeasuredRead(
        "writeCopy", of: folder.appending(path: "test.db").path)
      #expect(measured.count > rows * size, "the bytes of the copy")
      #expect(measured.kilobytesGrown < rows * size / 1024 / 6)
    }
  }
}

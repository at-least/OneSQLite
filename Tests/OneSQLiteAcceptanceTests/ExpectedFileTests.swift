import Foundation
import OneSQLite
import TestSupport
import Testing

private let notADatabase =
  "file is not a database: give the path the database is at, or open a path where nothing is as .madeIfMissing to make one there"

/// What stands at a database's path in place of its file.
enum WrongFile: String, CaseIterable {
  case text = "6000 bytes of text"
  case zeros = "4096 zero bytes"
  case startOfTheDatabase = "the first 511 bytes of the database's own file"
  /// SQLite takes one byte for an empty file, and deletes the log beside an empty file at its first statement.
  case oneByte = "one byte"

  func bytes(inPlaceOf database: Data) -> Data {
    switch self {
    case .text: Data(repeating: UInt8(ascii: "a"), count: 6000)
    case .zeros: Data(repeating: 0, count: 4096)
    case .startOfTheDatabase: database.prefix(511)
    case .oneByte: Data("\n".utf8)
    }
  }
}

/// What an open does with what it finds at the path, by what its caller expects there.
@Suite struct ExpectedFileTests {
  @Test(arguments: ["absent.db", "no-such-folder/absent.db"])
  func aPathWithNoFileIsRefusedWhereOneMustExistAndNoneIsMade(_ name: String) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: name).path
      let refused = #expect(throws: SQLiteError.noFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "no file is at `\(path)`, which was opened as .mustExist: give the path the database is at; if a database was there, a log (-wal) left beside the path may hold its last writes: copy it to another folder before an open makes a database there, as that open deletes it; to make one, in a folder that is there, call SQLiteDatabase(path: \"\(path)\", file: .mustBeNew)"
      )
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(left == [])
    }
  }

  @Test func aPathThroughAFileIsRefusedAsOneWithNoFileWhereOneMustExist() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "a-file")
      try Data("no folder".utf8).write(to: file)
      let path = file.appending(path: "absent.db").path
      #expect(throws: SQLiteError.noFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
    }
  }

  /// The system finds no file by any of these, but where the superuser asks it of the folder that nobody may look into.
  @Test(arguments: [
    "test.db/", "link.db/", "missing/../test.db", "a-file/../test.db", "closed/../test.db",
  ])
  func aDatabaseThatSQLiteFindsByAPathTheSystemDoesNotFollowIsOpenedWithItsRows(_ name: String)
    async throws
  {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      await made.close()
      let fileManager = FileManager.default
      try fileManager.createSymbolicLink(
        atPath: folder.appending(path: "link.db").path, withDestinationPath: "test.db")
      try Data("no folder".utf8).write(to: folder.appending(path: "a-file"))
      let closed = folder.appending(path: "closed").path
      try fileManager.createDirectory(
        atPath: closed, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
      // withScratch cannot delete it closed
      defer {
        #expect(throws: Never.self) {
          try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed)
        }
      }
      let db = try SQLiteDatabase(path: folder.path + "/" + name, file: .mustExist)
      #expect(try await rowCountOfT(in: db) == 1)
      await db.close()
    }
  }

  /// Something may be there, so "no file is there, make one" would be untrue. A link to itself, as the superuser too is
  /// refused it. Behind a file the system says so of the file, which is not why SQLite cannot open the link.
  @Test(arguments: ["loop.db", "a-file/../loop.db"])
  func aLinkToItselfIsNotToldAsNoFileWhereADatabaseMustExist(_ name: String) async throws {
    try await withScratch { folder in
      let link = folder.appending(path: "loop.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: link)
      try Data("no folder".utf8).write(to: folder.appending(path: "a-file"))
      let path = folder.path + "/" + name
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (14): unable to open database file; its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
      )
    }
  }

  /// SQLite takes a device for an empty file, and fails at a pipe as at a broken disk. The path is what is wrong.
  @Test func whatIsNoFileOnDiskIsToldByWhatItIsWhereADatabaseMustExist() async throws {
    try await withScratch { folder in
      let pipe = folder.appending(path: "pipe").path
      let made = unsafe mkfifo(pipe, 0o600)
      try #require(made == 0, "mkfifo(\(pipe)) ended with \(made), want 0")
      // held open at both ends: an open of a pipe for reading alone or writing alone waits for its other end
      let held = unsafe open(pipe, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      try #require(held >= 0, "\(pipe) opened gave \(held), want a descriptor")
      defer { close(held) }
      for (path, there) in [
        (pipe, "a pipe"), ("/dev/null", "a device"), (folder.path, "a folder"),
      ] {
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: .mustExist)
        }
        #expect(
          refused?.description
            == "cannot open `\(path)`: \(there) is there, which holds no database: give the path of a file on disk"
        )
        guard case .cannotOpen(path, let failure) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: .mustExist) of \(there) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
          )
          continue
        }
        #expect(!failure.isNotADatabase, "of \(there) the code is \(failure.code)")
        #expect(failure.code == 21, "of \(there)")
      }
    }
  }

  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aDatabaseThatIsThereIsOpenedWithItsRows(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      await made.close()
      let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: file)
      #expect(try await rowCountOfT(in: db) == 1)
      await db.close()
    }
  }

  @Test func aFileThatMustBeNewIsRefusedWhereOneIsWhichIsNotTouched() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let bytes = Data("no database".utf8)
      try bytes.write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.fileExists(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(
        refused?.description
          == "something is at `\(path)` already, where .mustBeNew makes a file: give a path where nothing is, or open the database there with SQLiteDatabase(path: \"\(path)\", file: .mustExist)"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == bytes)
    }
  }

  @Test(arguments: [SQLiteFile.mustBeNew, .madeIfMissing])
  func aFileIsMadeWhereNoneIsAndTakesWrites(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "new.db").path
      let db = try SQLiteDatabase(path: path, file: file)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      #expect(try await rowCountOfT(in: db) == 0)
      await db.close()
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["new.db"])
    }
  }

  @Test func aNewFileInNoFolderIsToldTheSystemsReason() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "no-such-folder/new.db").path
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (14): No such file or directory; its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
      )
    }
  }

  /// The log of a database deleted without its side files: its rows are of no file made after it.
  @Test func aNewFileTakesNoRowsFromALogLeftAtItsPath() async throws {
    try await withScratch { folder in
      let old = try await freshDatabase(folder)
      try await old.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      let path = folder.appending(path: "new.db").path
      try FileManager.default.copyItem(
        atPath: folder.appending(path: "test.db-wal").path, toPath: path + "-wal")
      let db = try SQLiteDatabase(path: path, file: .mustBeNew)
      let tables: Int64? = try await db.read { tx in
        try tx.value("SELECT count(*) FROM sqlite_schema")
      }
      #expect(tables == 0)
      await db.close()
      await old.close()
    }
  }

  @Test(arguments: [
    (SQLiteFile.mustExist, "!", notADatabase),
    (.madeIfMissing, "!", notADatabase),
    (.madeIfMissing, "a note of one line\n", "file is not a database"),
  ])
  func aFileOfAnotherKindIsRefusedAsNoDatabaseAndKeptAsItIs(
    _ file: SQLiteFile, _ holding: String, _ words: String
  ) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "other.txt").path
      try Data(holding.utf8).write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .\(file)) of a file that holds \(holding.debugDescription) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.isNotADatabase, "the code is \(failure.code)")
      #expect(failure.message.hasPrefix(words), "it says: \(failure.message)")
      #expect(try Data(contentsOf: URL(filePath: path)) == Data(holding.utf8))
    }
  }

  /// SQLite finds the file by this path and the system does not: taken for a missing one, it would be written over.
  @Test func aFileOfAnotherKindIsKeptAsItIsWhereItsPathEndsInASlash() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "other.txt")
      try Data("!".utf8).write(to: file)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: file.path + "/", file: .madeIfMissing)
      }
      #expect(refused?.description == "cannot open `\(file.path)/`: \(notADatabase)")
      #expect(try Data(contentsOf: file) == Data("!".utf8))
    }
  }

  /// By an error of its own: a caller tells an empty file, which may be a database's that was emptied, from a file of another
  /// kind.
  @Test func anEmptyFileIsRefusedByItsOwnErrorWhereADatabaseMustExistAndStaysEmpty() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.emptyFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "an empty file is at `\(path)`, which was opened as .mustExist: if the path is wrong, give the path the database is at; if a database was there, its file was emptied: before anything opens the file as .madeIfMissing, copy the log (-wal) and the journal (-journal) that stand beside it to another folder, as that open deletes both and the log may hold the database's last writes; if no database was there yet, make one with SQLiteDatabase(path: \"\(path)\", file: .madeIfMissing)"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.db"])
    }
  }

  /// The file may be a database's that was emptied, and the log may then hold its last writes.
  @Test(arguments: ["emptied.db", "emptied.db/"])
  func anEmptyFileIsRefusedWithTheLogAndTheJournalBesideItKeptAsTheyAre(_ name: String)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let path = folder.appending(path: "emptied.db").path
      try Data().write(to: URL(filePath: path))
      try FileManager.default.copyItem(
        atPath: folder.appending(path: "test.db-wal").path, toPath: path + "-wal")
      await db.close()
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      #expect(log.count > 0)
      let journal = Data("a journal".utf8)
      try journal.write(to: URL(filePath: path + "-journal"))
      let given = folder.path + "/" + name
      #expect(throws: SQLiteError.emptyFile(path: given)) {
        _ = try SQLiteDatabase(path: given, file: .mustExist)
      }
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(left.sorted() == ["emptied.db", "emptied.db-journal", "emptied.db-wal", "test.db"])
      #expect(FileManager.default.contents(atPath: path + "-wal") == log)
      #expect(FileManager.default.contents(atPath: path + "-journal") == journal)
    }
  }

  /// The file may have been put over a database's by mistake, and the log then holds the database's last writes, which are
  /// in no other file.
  @Test(arguments: WrongFile.allCases, [SQLiteFile.mustExist, .madeIfMissing])
  func aFileRefusedForWhatItHoldsIsKeptAsItIsWithTheLogBesideIt(
    _ wrong: WrongFile, _ file: SQLiteFile
  ) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      await made.close()
      let own = folder.appending(path: "test.db")
      let db = try SQLiteDatabase(path: own.path, file: .mustExist)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      let right = try Data(contentsOf: own)
      let log = try Data(contentsOf: URL(filePath: own.path + "-wal"))
      await db.close()

      let path = folder.appending(path: "replaced.db").path
      let bytes = wrong.bytes(inPlaceOf: right)
      try bytes.write(to: URL(filePath: path))
      try log.write(to: URL(filePath: path + "-wal"))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .\(file)) of \(wrong.rawValue) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(
        wrong == .startOfTheDatabase ? failure.isCorrupt : failure.isNotADatabase,
        "the code is \(failure.code)")
      let fileAfter = FileManager.default.contents(atPath: path)
      #expect(
        fileAfter == bytes,
        "the refusal left \(fileAfter.map { "\($0.count) bytes" } ?? "no file") at the path, want the \(bytes.count) bytes that were there"
      )
      let logAfter = FileManager.default.contents(atPath: path + "-wal")
      #expect(
        logAfter == log,
        "the refusal left \(logAfter.map { "a log of \($0.count) bytes" } ?? "no log") beside the file, want the \(log.count) bytes that were there"
      )

      try right.write(to: URL(filePath: path))
      let putBack = try SQLiteDatabase(path: path, file: .mustExist)
      let rows: [Int64] = try await putBack.read { tx in
        try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
      }
      #expect(rows == [1, 2], "1 was in the file and 2 in the log alone")
      await putBack.close()
    }
  }

  /// As the documentation of `cannotOpen` says: SQLite makes a log beside a file whose first bytes are those of a database
  /// in WAL.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func theStartOfADatabaseIsRefusedAndKeptAsItIsWithAnEmptyLogWhereNoneWas(_ file: SQLiteFile)
    async throws
  {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      await made.close()
      let url = folder.appending(path: "test.db")
      let start = try Data(contentsOf: url).prefix(511)
      try start.write(to: url)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: url.path, file: file)
      }
      guard case .cannotOpen(url.path, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(url.path), file: .\(file)) of the first 511 bytes of a database threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.isCorrupt, "the code is \(failure.code)")
      #expect(try Data(contentsOf: url) == start)
      #expect(FileManager.default.contents(atPath: url.path + "-wal") == Data())
    }
  }

  /// What README says is deleted, which SQLite does.
  @Test(arguments: [
    (SQLiteFile.mustBeNew, false), (.madeIfMissing, false), (.madeIfMissing, true),
  ])
  func theLogAndTheJournalOfADatabaseThatIsGoneAreDeletedWhereOneIsMade(
    _ file: SQLiteFile, besideAnEmptyFile: Bool
  ) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "new.db").path
      let left = Data("of a database that is gone".utf8)
      for suffix in ["-wal", "-journal"] { try left.write(to: URL(filePath: path + suffix)) }
      if besideAnEmptyFile { try Data().write(to: URL(filePath: path)) }
      let db = try SQLiteDatabase(path: path, file: file)
      #expect(!FileManager.default.fileExists(atPath: path + "-journal"))
      // the new database has a log of its own there
      #expect(FileManager.default.contents(atPath: path + "-wal")?.starts(with: left) != true)
      await db.close()
    }
  }

  @Test func anEmptyFileIsMadeADatabaseWhereOneMayBeMade() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path))
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      }
      #expect(try await rowCountOfT(in: db) == 0)
      await db.close()
    }
  }
}

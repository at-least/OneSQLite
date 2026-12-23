import Foundation
import OneSQLite
import TestSupport
import Testing

private let notADatabase =
  "file is not a database: give the path the database is at, or open a path where nothing is as .madeIfMissing to make one there"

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
          == "no file is at `\(path)`, which was opened as .mustExist: give the path the database is at, or make one there, in a folder that is there, with SQLiteDatabase(path: \"\(path)\", file: .mustBeNew)"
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

  /// Something may be there, so "no file is there, make one" would be untrue. A link to itself, as the superuser too is
  /// refused it.
  @Test func aPathTheSystemCannotFollowIsToldTheSystemsReasonWhereADatabaseMustExist() async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "loop.db").path
      try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      let reason = unsafe String(cString: strerror(ELOOP))
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (14): \(reason); its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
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

  /// By an error of its own: a caller tells a file that a program made and wrote nothing into from a file of another kind.
  @Test func anEmptyFileIsRefusedByItsOwnErrorWhereADatabaseMustExistAndStaysEmpty() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.emptyFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "an empty file is at `\(path)`, which was opened as .mustExist, and that makes no database in it: give the path the database is at, or make one in this file with SQLiteDatabase(path: \"\(path)\", file: .madeIfMissing), which deletes a log (-wal) and a journal (-journal) beside it: where a database's file was emptied by accident, copy them first"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.db"])
    }
  }

  /// The file of a database may have been emptied by accident, and its log then holds what is left of it.
  @Test func anEmptyFileIsRefusedWithTheLogAndTheJournalBesideItKeptAsTheyAre() async throws {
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
      #expect(throws: SQLiteError.emptyFile(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(left.sorted() == ["emptied.db", "emptied.db-journal", "emptied.db-wal", "test.db"])
      #expect(FileManager.default.contents(atPath: path + "-wal") == log)
      #expect(FileManager.default.contents(atPath: path + "-journal") == journal)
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

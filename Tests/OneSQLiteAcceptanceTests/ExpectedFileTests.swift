import Foundation
import OneSQLite
import TestSupport
import Testing

/// `file`: where it is, with no link in its path.
private func notADatabase(_ file: String) -> String {
  "file is not a database: if one was ever at this path, or if you do not know, a wrong step now can lose rows. Delete nothing, put nothing at the path, let no program start that opens it, end none that may still have that database open, and look at it with no other tool (sqlite3 can write a journal beside it into the file). Then go by the steps of https://github.com/at-least/one-sqlite#a-file-that-is-no-database in their order; the path they call F is `\(file)`, and the path they call L is `\(file)-wal`, and the journal's is `\(file)-journal`. If no database was ever at this path, give the path the database is at, by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved where it was moved or renamed, or open a path where nothing is as .madeIfMissing to make one there"
}

/// What an open does with what it finds at the path, by what its caller expects there.
@Suite struct ExpectedFileTests {
  @Test(arguments: ["absent.db", "no-such-folder/absent.db"])
  func aPathWithNoFileIsRefusedWhereOneMustExistAndNoneIsMade(_ name: String) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: name).path
      let log = try realPath(folder) + "/" + name + "-wal"
      let refused = #expect(throws: SQLiteError.noFile(path: path, log: log)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "no file is at `\(path)`, which was opened as .mustExist. If a database was at this path, or if you do not know, a program may still have it open, and a wrong step now loses rows: make no file there, let no program start that opens this path, end none that may still have that database open, and go by the steps of https://github.com/at-least/one-sqlite#an-empty-file-without-a-log in their order, which hold where no file is too; the path they call F is `\(log.dropLast(4))`, and the path they call L is `\(log)`. If the path is a link, no file is at the link's target, and all of this is said of that target. If no database was ever at this path, give the path the database is at, by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved where it was moved or renamed, or make one, in a folder that is there, with SQLiteDatabase(path: \"\(path)\", file: .mustBeNew), which takes the path of the target where this one is a link"
      )
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(left == [])
    }
  }

  /// The words of the one open named the other, and those of the other the first. Each now says what holds of a link.
  @Test func theWordsAtALinkToNothingLeadToItsTargetWhereADatabaseIsMade() async throws {
    try await withScratch { folder in
      let link = folder.appending(path: "link.db").path
      let target = folder.appending(path: "target.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
      let log = try realPath(folder) + "/target.db-wal"
      let missing = #expect(throws: SQLiteError.noFile(path: link, log: log)) {
        _ = try SQLiteDatabase(path: link, file: .mustExist)
      }
      #expect(
        missing?.description.contains("If the path is a link, no file is at the link's target")
          == true)
      #expect(missing?.description.contains("the path they call L is `\(log)`") == true)
      let there = #expect(throws: SQLiteError.fileExists(path: link)) {
        _ = try SQLiteDatabase(path: link, file: .mustBeNew)
      }
      #expect(
        there?.description.hasSuffix(
          "where no file is at its target, give the path of the target") == true)
      try await SQLiteDatabase(path: target, file: .mustBeNew).closeWithEveryFileThere()
      try await SQLiteDatabase(path: link, file: .mustExist).closeWithEveryFileThere()
    }
  }

  @Test func aPathThroughAFileIsRefusedAsOneWithNoFileWhereOneMustExist() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "a-file")
      try Data("no folder".utf8).write(to: file)
      let path = file.appending(path: "absent.db").path
      let refused = #expect(throws: SQLiteError.noFile(path: path, log: nil)) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description.contains(
          "; no path is what they call L, as this one leads through a file where a folder has to be. If the path is a link,"
        ) == true)
      #expect(
        refused?.description.hasSuffix(
          "where it was moved or renamed, or another path for a new one, in a folder that is there, and open that one as .mustBeNew: none can be made at this path while it leads through a file"
        ) == true)
    }
  }

  /// Behind a folder that is not there the system says that no file is, which is not why SQLite refuses the path: a new file
  /// by that path, as `noFile` says to make one, could not be opened.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aPathThatSQLiteTakesNotIsToldSoAlsoBehindAMissingFolder(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let link = folder.appending(path: "loop.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: link)
      let long = String(repeating: "/" + String(repeating: "a", count: 99), count: 6)
      for name in ["missing" + long, "missing/../loop.db"] {
        let path = folder.path + "/" + name
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
        guard case .cannotOpen(path, nil, _) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: .\(file)) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path and no log"
          )
          continue
        }
      }
    }
  }

  /// A path of the length wanted in `folder`, which is made longer by folders that are made.
  private func path(of length: Int, in folder: URL) throws -> String {
    var home = try realPath(folder)
    while home.utf8.count < length - 104 { home += "/" + String(repeating: "a", count: 49) }
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    home += "/"
    return home + String(repeating: "b", count: length - home.utf8.count)
  }

  @Test(arguments: [SQLiteFile.mustBeNew, .madeIfMissing])
  func aPathOf504BytesIsOpened(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let path = try path(of: 504, in: folder)
      try await SQLiteDatabase(path: path, file: file).closeWithEveryFileThere()
      try await SQLiteDatabase(path: path, file: .mustExist).closeWithEveryFileThere()
    }
  }

  /// SQLite writes out a path of 511 bytes and refuses to open it, and does not write out one of 512. No error may say to
  /// make a file there, and none is made.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing, .mustBeNew], [505, 511, 512])
  func aLongerPathIsRefusedForItsLengthAndNoFileIsMade(_ file: SQLiteFile, _ length: Int)
    async throws
  {
    try await withScratch { folder in
      let path = try path(of: length, in: folder)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      #expect(
        refused?.description
          == "cannot open `\(path)`: written out from `/`, with every link in it followed, the path has \(length) bytes, and SQLite takes no more than 504: give one that is shorter from `/` on. Where a database is there already, move or rename it by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved"
      )
      guard case .cannotOpen(path, nil, _) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .\(file)) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path and no log"
        )
        return
      }
      let home = URL(filePath: path).deletingLastPathComponent().path
      #expect(try FileManager.default.contentsOfDirectory(atPath: home) == [])
    }
  }

  /// The longest name of a new file is one with room for `-journal` in the 255 bytes that the file systems of these machines
  /// take of a name.
  @Test(arguments: [SQLiteFile.madeIfMissing, .mustBeNew], [248, 255])
  func aNameWithNoRoomForTheFilesBesideItIsRefusedForThatAndNoFileIsMade(
    _ file: SQLiteFile, _ length: Int
  ) async throws {
    try await withScratch { folder in
      let home = try realPath(folder)
      let fits = home + "/" + String(repeating: "n", count: 247)
      try await SQLiteDatabase(path: fits, file: .mustBeNew).closeWithEveryFileThere()
      try FileManager.default.removeItem(atPath: fits)
      let path = home + "/" + String(repeating: "n", count: length)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      #expect(refused?.description == wordsOfTheName(path, of: length))
      #expect(try FileManager.default.contentsOfDirectory(atPath: home) == [])
    }
  }

  /// A program can still have the database open whose file was deleted, as at any other name.
  @Test(arguments: [248, 251, 255])
  func aMissingFileWithALongNameIsToldAsOneWhereADatabaseMustExist(_ length: Int) async throws {
    try await withScratch { folder in
      let path = try realPath(folder) + "/" + String(repeating: "n", count: length)
      #expect(throws: SQLiteError.noFile(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
    }
  }

  private func wordsOfTheName(_ path: String, of length: Int) -> String {
    "cannot open `\(path)`: the name of the file has \(length) bytes, and SQLite makes files beside it with -journal, -wal and -shm after that name, which is then longer than the file system takes: give the file a shorter name, for which 8 bytes less are always enough. Where a database is there already, move or rename it by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved"
  }

  /// It can be what is left of a database that a program still has open, whose file had room for its log: the length of the name is
  /// not what its reader has to know first.
  @Test(arguments: [248, 251, 255])
  func anEmptyFileWithALongNameIsToldAsOneWhereADatabaseMustExist(_ length: Int) async throws {
    try await withScratch { folder in
      let path = try realPath(folder) + "/" + String(repeating: "n", count: length)
      try Data().write(to: URL(filePath: path))
      #expect(throws: SQLiteError.emptyFile(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(FileManager.default.contents(atPath: path) == Data())
    }
  }

  /// No database can be made there, and the words are not to have the file deleted, a program ended, or the file renamed before the
  /// steps are taken: a program that opens it by the new name writes one file beside a program that has it open still, each with
  /// a log of its own. So what the length asks for comes last.
  @Test(arguments: [248, 251, 255])
  func anEmptyFileWithALongNameIsRefusedForTheNameWithTheStepsOfAnEmptyFileWhereOneIsToBeMade(
    _ length: Int
  ) async throws {
    try await withScratch { folder in
      let path = try realPath(folder) + "/" + String(repeating: "n", count: length)
      try Data().write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      #expect(
        refused?.description
          == "cannot open `\(path)`: an empty file is at the path, and can be what is left of a database: if one was there, or if you do not know, a program may still have it open, and a wrong step now loses rows. Delete nothing, do not rename the file before the steps have been taken, let no program start that opens this path, end none that may still have that database open, and go by the steps of https://github.com/at-least/one-sqlite#an-empty-file-without-a-log in their order; the path they call F is `\(path)`, and the path they call L is `\(path)-wal`. Once they are taken, or where no database ever was at this path, give a path whose last name is shorter, for which 8 bytes less are always enough: no database can be made at this one, as the name of the file has \(length) bytes, and SQLite makes files beside it with -journal, -wal and -shm after that name, which is then longer than the file system takes"
      )
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
          == [URL(filePath: path).lastPathComponent])
      #expect(FileManager.default.contents(atPath: path) == Data())
    }
  }

  private enum WhyTheLogCannotBeOpened: String, CaseIterable, CustomTestStringConvertible {
    case folder = "a folder is there"
    case link = "a link is there"
    case mayNotBeRead = "this process may not read it"
    var testDescription: String { rawValue }

    /// What the open says of `log`.
    func words(of log: String) -> String {
      switch self {
      case .folder:
        "a folder is at `\(log)`, where SQLite has a file: move the folder to another place"
      case .link:
        "a link is at `\(log)`, and SQLite follows none there: the file itself has to be at that path"
      case .mayNotBeRead:
        "this process may not read `\(log)` (Permission denied): it belongs to the user \(ownUser()) and has the permissions 00, and this process runs as the user \(ownUser()): give this process the right to read and write it"
      }
    }

    func befall(_ log: String) throws {
      switch self {
      case .folder:
        try FileManager.default.createDirectory(atPath: log, withIntermediateDirectories: false)
      case .link:
        try Data().write(
          to: URL(filePath: log).deletingLastPathComponent().appending(path: "other"))
        try FileManager.default.createSymbolicLink(atPath: log, withDestinationPath: "other")
      case .mayNotBeRead:
        try Data("a log".utf8).write(to: URL(filePath: log))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: log)
      }
    }
  }

  /// The words of a refused open where a file beside the database could not be opened: `why`, and what is safe. None is of the
  /// database's own file, which is there and sound: no advice for one that is missing or no database comes after them.
  private static func wordsOfAnOpen(of path: String, refusedAs why: String) -> String {
    "SQLite cannot open `\(path)` (14): unable to open database file: SQLite has the database's own file open, and could not open or make a file beside it. Put no other file at the path, and delete none beside it: the -wal can have rows that are in no other file, and the -journal what a database that is not in WAL needs to be whole again. What hinders it: \(why)"
  }

  /// A name of 251 bytes has room for the log, and none for a journal, of which a database in WAL mode has no need.
  @Test(arguments: WhyTheLogCannotBeOpened.allCases, [7, 248, 251])
  private func aLogThatCannotBeOpenedIsNamedWithWhatHindersItWhateverTheLengthOfTheName(
    _ why: WhyTheLogCannotBeOpened, _ length: Int
  ) async throws {
    try await withScratch { folder in
      try await freshDatabase(folder).closeWithEveryFileThere()
      let path = try realPath(folder) + "/" + String(repeating: "n", count: length)
      try FileManager.default.moveItem(atPath: folder.appending(path: "test.db").path, toPath: path)
      try why.befall(path + "-wal")
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == Self.wordsOfAnOpen(of: path, refusedAs: why.words(of: path + "-wal"))
      )
      guard case .cannotOpen(path, let log, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .mustExist) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(log == path + "-wal")
      #expect(failure.code == 14)
    }
  }

  /// A program was killed, its `-shm` file is gone, and the folder may not be written. SQLite tries that file a second time without
  /// making it, and the system's reason is then that no file is there: of a database that is there it would read as if it were
  /// not. The superuser may write in the folder all the same, so his open has the row.
  @Test func aFileBesideTheDatabaseThatCannotBeMadeIsNotToldAsADatabaseThatIsNotThere()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      let shut = folder.appending(path: "shut").path
      try FileManager.default.createDirectory(atPath: shut, withIntermediateDirectories: false)
      let path = try realPath(URL(filePath: shut)) + "/test.db"
      for end in ["", "-wal"] {
        try FileManager.default.copyItem(
          atPath: folder.appending(path: "test.db" + end).path, toPath: path + end)
      }
      try await db.closeWithEveryFileThere()
      try #require(unsafe chmod(shut, 0o500) == 0)
      // withScratch cannot delete it shut
      defer { #expect(unsafe chmod(shut, 0o700) == 0) }
      if geteuid() == 0 {
        #expect(try await rows(ofDatabaseAt: path) == [7])
        return
      }
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == Self.wordsOfAnOpen(
            of: path,
            refusedAs:
              "no file is at `\(path)-shm`, and this process may not make one in that folder (Permission denied): give it the right to write in the folder"
          )
      )
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// In a process of its own, as it limits what files that may have open: to the database's own.
    @Test func aDatabaseWithALongNameSaysThatTheProcessHasTooManyFilesOpen() async {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          try await freshDatabase(folder).closeWithEveryFileThere()
          let path = try realPath(folder) + "/" + String(repeating: "n", count: 251)
          try FileManager.default.moveItem(
            atPath: folder.appending(path: "test.db").path, toPath: path)
          // the lowest number that is free, which the next file has
          let next = unsafe open("/dev/null", O_RDONLY | O_CLOEXEC)
          close(next)
          var limit = rlimit()
          #if os(Linux)
            let files = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
          #else
            let files = RLIMIT_NOFILE
          #endif
          try #require(unsafe getrlimit(files, &limit) == 0)
          let before = limit.rlim_cur
          limit.rlim_cur = rlim_t(next) + 1
          try #require(unsafe setrlimit(files, &limit) == 0)
          let refused = #expect(throws: SQLiteError.self) {
            _ = try SQLiteDatabase(path: path, file: .mustExist)
          }
          limit.rlim_cur = before
          try #require(unsafe setrlimit(files, &limit) == 0)
          #expect(
            refused?.description
              == Self.wordsOfAnOpen(
                of: path,
                refusedAs:
                  "this process has as many files open as it may: have it close some, or give it a higher limit (ulimit -n)"
              ))
        }
      }
    }
  #endif

  /// One that was renamed. With 251 bytes there is room for `-wal`, and SQLite makes no journal for a database in WAL mode.
  @Test func aDatabaseWithALongNameIsOpenedWhereItsLogHasRoomAndElseRefusedForTheName()
    async throws
  {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      try await made.closeWithEveryFileThere()
      let home = try realPath(folder)
      let fits = home + "/" + String(repeating: "n", count: 251)
      try FileManager.default.moveItem(atPath: home + "/test.db", toPath: fits)
      let db = try SQLiteDatabase(path: fits, file: .mustExist)
      #expect(try await rowCountOfT(in: db) == 1)
      try await db.closeWithEveryFileThere()
      let path = fits + "n"
      try FileManager.default.moveItem(atPath: fits, toPath: path)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(refused?.description == wordsOfTheName(path, of: 252))
    }
  }

  @Test func aNameThatNoFileCanHaveIsRefusedForItsLength() async throws {
    try await withScratch { folder in
      let path = folder.path + "/" + String(repeating: "n", count: 256)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "cannot open `\(path)`: the path, or one name in it, is longer than the system takes: give a shorter one. Where a database is there already, move or rename it by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved"
      )
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// In a process of its own, as it changes the working folder. As a service that was started in a folder which was then
    /// deleted, and another put in its place.
    @Test
    func aRelativePathWhereTheWorkingFolderWasDeletedIsRefusedForThatAndAnAbsoluteOneIsOpened()
      async
    {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          let app = folder.appending(path: "app")
          let make = {
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
          }
          try make()
          #expect(FileManager.default.changeCurrentDirectoryPath(app.path))
          try FileManager.default.removeItem(at: app)
          try make()
          try await SQLiteDatabase(path: app.path + "/app.db", file: .mustBeNew).closeWithEveryFileThere()
          for file in [SQLiteFile.mustExist, .madeIfMissing, .mustBeNew] {
            let refused = #expect(throws: SQLiteError.self) {
              _ = try SQLiteDatabase(path: "app.db", file: file)
            }
            #expect(
              refused?.description
                == "cannot open `app.db`: the path is relative, and the folder that this process runs in was deleted, so the path leads to no file, also where another folder has that name now. If a database was in the deleted folder, or if you do not know, a program may still have it open, and a wrong step now loses rows: make no file in its place, end no program that may still have it open, go by the steps of https://github.com/at-least/one-sqlite#an-empty-file-without-a-log in their order, and give an absolute path once they are taken. If no database was in the deleted folder, give an absolute path, by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved where the database was moved or renamed"
            )
            guard case .cannotOpen("app.db", nil, let failure) = refused else {
              Issue.record(
                "SQLiteDatabase(path: \"app.db\", file: .\(file)) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path and no log"
              )
              continue
            }
            #expect(failure.step == .openCheck)
          }
          try await SQLiteDatabase(path: app.path + "/app.db", file: .mustExist).closeWithEveryFileThere()
        }
      }
    }
  #endif

  // iOS starts no other program.
  #if !os(iOS)
    /// In a process of its own, as it changes the working folder.
    @Test func aShortPathInADeepWorkingFolderIsToldHowLongItIsWrittenOut() async {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          var home = try realPath(folder)
          while home.utf8.count < 410 { home += "/" + String(repeating: "a", count: 49) }
          home += "/"
          home += String(repeating: "a", count: 516 - home.utf8.count)
          try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
          #expect(FileManager.default.changeCurrentDirectoryPath(home))
          let refused = #expect(throws: SQLiteError.self) {
            _ = try SQLiteDatabase(path: "app.db", file: .mustBeNew)
          }
          #expect(
            refused?.description.hasPrefix(
              "cannot open `app.db`: written out from `/`, with every link in it followed, the path has 523 bytes, and SQLite takes no more than 504: "
            ) == true)
          #expect(try FileManager.default.contentsOfDirectory(atPath: home) == [])
        }
      }
    }
  #endif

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
      try await made.closeWithEveryFileThere()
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
      try await db.closeWithEveryFileThere()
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

  /// SQLite takes a device for an empty file, and fails at a pipe as at a broken disk. The path is what is wrong. Of `/` SQLite
  /// makes the name of no file.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func whatIsNoFileOnDiskIsToldByWhatItIs(_ file: SQLiteFile) async throws {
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
        ("/", "a folder"),
      ] {
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
        #expect(
          refused?.description
            == "cannot open `\(path)`: \(there) is there, which holds no database: give the path of a file on disk"
        )
        guard case .cannotOpen(path, let log, let failure) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: .\(file)) of \(there) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
          )
          continue
        }
        #expect(!failure.isNotADatabase, "of \(there) the code is \(failure.code)")
        #expect(failure.code == 21, "of \(there)")
        #expect(!failure.filesChangedDuringTheOpen, "of \(there)")
        #expect(log == (path == "/" ? nil : try logPath(besideFileAt: path)), "of \(there)")
      }
    }
  }

  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aDatabaseThatIsThereIsOpenedWithItsRows(_ file: SQLiteFile) async throws {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      try await made.closeWithEveryFileThere()
      let db = try SQLiteDatabase(path: folder.appending(path: "test.db").path, file: file)
      #expect(try await rowCountOfT(in: db) == 1)
      try await db.closeWithEveryFileThere()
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
          == "something is at `\(path)` already, where .mustBeNew makes a file: give a path where nothing is, or open the database there with SQLiteDatabase(path: \"\(path)\", file: .mustExist); a link counts as something, and where no file is at its target, give the path of the target"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == bytes)
    }
  }

  /// Whatever it is, and whether or not this process may read it.
  @Test(arguments: ["folder", "link-to-nothing", "link-to-itself", "of-no-permissions"])
  func aFileThatMustBeNewIsRefusedWhereAnythingIs(_ name: String) async throws {
    try await withScratch { folder in
      let fileManager = FileManager.default
      func path(_ name: String) -> String { folder.appending(path: name).path }
      try fileManager.createDirectory(
        atPath: path("folder"), withIntermediateDirectories: false)
      try fileManager.createSymbolicLink(
        atPath: path("link-to-nothing"), withDestinationPath: "nothing")
      try fileManager.createSymbolicLink(
        atPath: path("link-to-itself"), withDestinationPath: "link-to-itself")
      try Data().write(to: URL(filePath: path("of-no-permissions")))
      try fileManager.setAttributes(
        [.posixPermissions: 0], ofItemAtPath: path("of-no-permissions"))
      let before = try fileManager.contentsOfDirectory(atPath: folder.path).sorted()
      #expect(throws: SQLiteError.fileExists(path: path(name))) {
        _ = try SQLiteDatabase(path: path(name), file: .mustBeNew)
      }
      #expect(try fileManager.contentsOfDirectory(atPath: folder.path).sorted() == before)
    }
  }

  /// Such a name has no room for the files beside it, and such a path is longer than SQLite takes: a new file is refused for that alone.
  /// `isALink`: what is there is a short name that leads to a missing file of that name or path. Otherwise it is an empty file of it.
  @Test(arguments: [false, true], ["a long name", "a long path"])
  func aFileThatMustBeNewIsRefusedAsOneThatIsThereWhateverTheLength(_ isALink: Bool, _ what: String)
    async throws
  {
    try await withScratch { folder in
      let long =
        what == "a long name"
        ? try realPath(folder) + "/" + String(repeating: "n", count: 248)
        : try path(of: 505, in: folder)
      let path = isALink ? folder.appending(path: "link").path : long
      if isALink {
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: long)
      } else {
        try Data().write(to: URL(filePath: path))
      }
      let before = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
      #expect(throws: SQLiteError.fileExists(path: path)) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      let after = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
      #expect(after == before)
    }
  }

  /// The log of a name of 248 bytes has room, and can have the last writes of a database.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing, .mustBeNew])
  func anEmptyFileWithALongNameBesideALogWithBytesIsALogWithoutItsDatabase(_ file: SQLiteFile)
    async throws
  {
    try await withScratch { folder in
      let path = try realPath(folder) + "/" + String(repeating: "n", count: 248)
      try Data().write(to: URL(filePath: path))
      try Data("a log".utf8).write(to: URL(filePath: path + "-wal"))
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      #expect(try Data(contentsOf: URL(filePath: path + "-wal")) == Data("a log".utf8))
    }
  }

  /// An open of a pipe for reading waits until another program writes to it.
  @Test func aPipeWhereAFileMustBeNewIsRefusedWithNoWait() async throws {
    try await withScratch { folder in
      let pipe = folder.appending(path: "pipe").path
      let made = unsafe mkfifo(pipe, 0o600)
      try #require(made == 0, "mkfifo(\(pipe)) ended with \(made), want 0")
      let refused = Events()
      let ended = DispatchSemaphore(value: 0)
      Thread {
        do {
          _ = try SQLiteDatabase(path: pipe, file: .mustBeNew)
          refused.add("nothing thrown")
        } catch { refused.add("\(error)") }
        ended.signal()
      }.start()
      // lets an open that waits go on, so that no thread stays behind
      defer { close(unsafe open(pipe, O_RDWR | O_NONBLOCK | O_CLOEXEC)) }
      try await waitOffPool(for: ended, awaiting: "the end of an open of a pipe as .mustBeNew")
      #expect(refused.list == ["\(SQLiteError.fileExists(path: pipe))"])
    }
  }

  /// On Linux such a path is a link whose text names no file, so by the path that SQLite makes of it nothing is found, and the
  /// system finds the pipe by the caller's.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing])
  func aPipeGivenByItsDescriptorsPathIsToldByWhatItIs(_ file: SQLiteFile) throws {
    var ends: [Int32] = [-1, -1]
    try #require(unsafe pipe(&ends) == 0)
    defer { for end in ends { close(end) } }
    let path = "/dev/fd/\(ends[0])"
    let refused = #expect(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: file)
    }
    #expect(
      refused?.description
        == "cannot open `\(path)`: a pipe is there, which holds no database: give the path of a file on disk"
    )
  }

  /// What the documentation of `.mustBeNew` and README say of such a path. The system's words are Linux's.
  @Test(arguments: ["folder", "pipe", "file"])
  func aFileThatMustBeNewIsRefusedByAPathWithASlashAtItsEndAsTheSystemRefusesIt(_ name: String)
    async throws
  {
    try await withScratch { folder in
      let there = folder.appending(path: name).path
      switch name {
      case "folder":
        try FileManager.default.createDirectory(
          atPath: there, withIntermediateDirectories: false)
      case "pipe": try #require(unsafe mkfifo(there, 0o600) == 0)
      default: try Data("mine".utf8).write(to: URL(filePath: there))
      }
      let path = there + "/"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #if os(Linux)
        guard case .cannotOpen(path, _, let failure) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: .mustBeNew) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
          )
          return
        }
        #expect(failure.code == 14)
        #expect(failure.message == "Is a directory")
      #endif
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
    }
  }

  /// SQLite opens a pipe that this process may only read for reading, and that open waits until another program writes to it. The
  /// superuser may write to each, so for him SQLite's open would not wait. The system finds nothing by a path that has a `/`
  /// after the pipe's name, and SQLite drops that `/`.
  @Test(arguments: [SQLiteFile.mustExist, .madeIfMissing], ["pipe", "pipe/"])
  func aPipeThatMayOnlyBeReadIsRefusedWithNoWait(_ file: SQLiteFile, _ name: String) async throws {
    try await withScratch { folder in
      let pipe = folder.appending(path: "pipe").path
      let path = folder.path + "/" + name
      let made = unsafe mkfifo(pipe, 0o400)
      try #require(made == 0, "mkfifo(\(pipe)) ended with \(made), want 0")
      let refused = Events()
      let ended = DispatchSemaphore(value: 0)
      Thread {
        do {
          _ = try SQLiteDatabase(path: path, file: file)
          refused.add("nothing thrown")
        } catch { refused.add("\(error)") }
        ended.signal()
      }.start()
      // lets an open that waits go on, so that no thread stays behind
      defer {
        #expect(unsafe chmod(pipe, 0o600) == 0)
        close(unsafe open(pipe, O_RDWR | O_NONBLOCK | O_CLOEXEC))
      }
      try await waitOffPool(for: ended, awaiting: "the end of an open of a pipe as .\(file)")
      #expect(
        refused.list == [
          "cannot open `\(path)`: a pipe is there, which holds no database: give the path of a file on disk"
        ])
    }
  }

  @Test func aNewFileInAFolderThatMayNotBeWrittenIsToldTheSystemsReason() async throws {
    try await withScratch { folder in
      let shut = folder.appending(path: "shut").path
      try FileManager.default.createDirectory(
        atPath: shut, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
      let path = shut + "/new.db"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .mustBeNew)
      }
      #expect(
        refused?.description
          == "SQLite cannot open `\(path)` (14): Permission denied; its folder must exist, this process must be allowed to read and write there, and a file already there must be a SQLite database"
      )
      guard case .cannotOpen(path, let log, _) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: .mustBeNew) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(log == (try realPath(URL(filePath: shut)) + "/new.db-wal"))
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
      try await db.closeWithEveryFileThere()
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

  @Test(arguments: [
    (SQLiteFile.mustExist, "!", true),
    (.madeIfMissing, "!", true),
    (.mustExist, "hello\n", true),
    (.madeIfMissing, "a note of one line\n", true),
    (.madeIfMissing, String(repeating: "\0", count: 4096), false),
  ])
  func aFileOfAnotherKindIsRefusedAsNoDatabaseAndKeptAsItIs(
    _ file: SQLiteFile, _ holding: String, _ isToldInThePackagesWords: Bool
  ) async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "other.txt").path
      try Data(holding.utf8).write(to: URL(filePath: path))
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: file)
      }
      guard case .cannotOpen(path, _, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path), file: \(file)) of a file that holds \(holding.debugDescription) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.isNotADatabase, "the code is \(failure.code)")
      let words =
        isToldInThePackagesWords
        ? notADatabase(try realPath(URL(filePath: path))) : "file is not a database"
      #expect(failure.message.hasPrefix(words), "it says: \(failure.message)")
      #expect(!failure.filesChangedDuringTheOpen)
      #expect(try Data(contentsOf: URL(filePath: path)) == Data(holding.utf8))
    }
  }

  /// As the documentation of `cannotOpen` says: SQLite takes the count of the pages from the log.
  @Test(arguments: [4096, 12288, 12388])
  func aCopyCutShortOpensBesideALogOfARowAndTheReadOfAMissingPageSaysItIsCorrupt(_ size: Int)
    async throws
  {
    try await withScratch { folder in
      let made = try await freshDatabase(folder)
      try await made.write { tx in
        for number in 1...10_000 { try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(number))") }
      }
      try await made.closeWithEveryFileThere()
      let own = folder.appending(path: "test.db").path
      let db = try SQLiteDatabase(path: own, file: .mustExist)
      try await db.write { tx in try tx.execute("UPDATE \"t\" SET \"x\" = 0 WHERE \"x\" = 10000") }
      let whole = try Data(contentsOf: URL(filePath: own))
      let log = try Data(contentsOf: URL(filePath: own + "-wal"))
      try await db.closeWithEveryFileThere()
      try #require(whole.count > 2 * size)
      // a header of 32 bytes, and one page behind its own of 24, which begins with the page's number
      try #require(log.count == 32 + 24 + 4096)
      try #require(Array(log[32..<36]) != [0, 0, 0, 1], "the log holds the first page")

      let path = folder.appending(path: "cut.db").path
      try whole.prefix(size).write(to: URL(filePath: path))
      try log.write(to: URL(filePath: path + "-wal"))
      let cut = try SQLiteDatabase(path: path, file: .mustExist)
      let refused = await #expect(throws: SQLiteError.self) { _ = try await rowCountOfT(in: cut) }
      try await cut.closeWithEveryFileThere()
      guard case .failed(let failure) = refused else {
        Issue.record(
          "SELECT count(*) of t in a copy of \(size) bytes of \(whole.count) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.failed"
        )
        return
      }
      #expect(failure.isCorrupt, "the code is \(failure.code)")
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
      #expect(
        refused?.description == "cannot open `\(file.path)/`: \(notADatabase(try realPath(file)))")
      #expect(try Data(contentsOf: file) == Data("!".utf8))
    }
  }

  /// Beside the link nothing stands.
  @Test func theRefusalOfAFileOfAnotherKindBehindALinkNamesTheLogBesideTheFile() async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "other.txt")
      try Data("!".utf8).write(to: file)
      let link = folder.appending(path: "link.db").path
      try FileManager.default.createSymbolicLink(
        atPath: link, withDestinationPath: "other.txt")
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: link, file: .mustExist)
      }
      #expect(refused?.description == "cannot open `\(link)`: \(notADatabase(try realPath(file)))")
    }
  }

  /// By an error of its own: a caller tells an empty file, which may be a database's that was emptied, from a file of another
  /// kind.
  @Test func anEmptyFileIsRefusedByItsOwnErrorWhereADatabaseMustExistAndStaysEmpty() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      try Data().write(to: URL(filePath: path))
      let refused = #expect(
        throws: SQLiteError.emptyFile(path: path, log: try logPath(besideFileAt: path))
      ) {
        _ = try SQLiteDatabase(path: path, file: .mustExist)
      }
      #expect(
        refused?.description
          == "an empty file is at `\(path)`, which was opened as .mustExist. It can be what is left of a database, and nothing tells whether it is. If one was at this path, or if you do not know, a wrong step now loses rows. Delete nothing, let no program start that opens this path, end none that may still have that database open, and look at it with no other tool (sqlite3 would delete a journal beside it). Then go by the steps of https://github.com/at-least/one-sqlite#an-empty-file-without-a-log in their order; the path they call F is `\(try realPath(URL(filePath: path)))`, and the path they call L is `\(try logPath(besideFileAt: path))`. What else an empty file can be is listed above those steps. If no database ever was at this path, give the path the database is at, by the steps of https://github.com/at-least/one-sqlite#before-you-open-a-database-that-was-moved where it was moved or renamed, or make one here with SQLiteDatabase(path: \"\(path)\", file: .madeIfMissing)"
      )
      #expect(try Data(contentsOf: URL(filePath: path)) == Data())
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["test.db"])
    }
  }

  /// README's steps go by the path of the log, which stands beside the target. None is there in either of the two.
  @Test(arguments: ["", "no database"])
  func aRefusedFileBehindALinkIsToldWithWhereItsLogWouldStand(_ holding: String) async throws {
    try await withScratch { folder in
      let file = folder.appending(path: "target.db")
      try Data(holding.utf8).write(to: file)
      let link = folder.appending(path: "link.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "target.db")
      let log = try realPath(file) + "-wal"
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: link, file: .mustExist)
      }
      switch refused {
      case .emptyFile(link, log) where holding.isEmpty: break
      case .cannotOpen(link, log, let failure) where failure.isNotADatabase && !holding.isEmpty:
        break
      default:
        Issue.record(
          "a link to a file that holds \(holding.debugDescription) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), with other values than the link and \(log)"
        )
      }
      #expect(!FileManager.default.fileExists(atPath: log))
    }
  }

  /// SQLite can open no file by any of these, but where the superuser asks it for one in the folder that nobody may look into.
  @Test(arguments: [
    "", ":memory:", "a\0.db", "loop.db", "missing/new.db", "file.txt/new.db", "shut/new.db",
  ])
  func aPathOfNoFileIsToldWithNoLogAndOneInAMissingFolderWithWhereItWouldStand(_ name: String)
    async throws
  {
    try await withScratch { folder in
      let loop = folder.appending(path: "loop.db").path
      try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: loop)
      try Data("a text".utf8).write(to: folder.appending(path: "file.txt"))
      // its names can be listed, and nothing in it be looked at
      try FileManager.default.createDirectory(
        atPath: folder.appending(path: "shut").path, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o600])
      let isInTheFolder = name == "loop.db" || name.hasSuffix("/new.db")
      let path = isInTheFolder ? try realPath(folder) + "/" + name : name
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: path, file: .madeIfMissing)
      }
      guard case .cannotOpen(path, let log, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(path.debugDescription), file: .madeIfMissing) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(log == (name == "missing/new.db" ? path + "-wal" : nil))
      #expect(!failure.filesChangedDuringTheOpen)
      #expect(!failure.isNotADatabase, "the code is \(failure.code)")
      #expect(!failure.isCorrupt, "the code is \(failure.code)")
    }
  }

  private enum NoSoundDatabase: String, CaseIterable, CustomTestStringConvertible {
    case text = "a text"
    case zeros = "a page of zeros"
    case cutShort = "the first 511 bytes of a database"
    var testDescription: String { rawValue }
  }

  /// A program that tells a person of such a file names the log without a case for none.
  @Test(arguments: NoSoundDatabase.allCases, [SQLiteFile.mustExist, .madeIfMissing])
  private func aRefusalForWhatTheFileHoldsSaysAlwaysWhereItsLogWouldStand(
    _ held: NoSoundDatabase, _ file: SQLiteFile
  ) async throws {
    try await withScratch { folder in
      try await freshDatabase(folder).closeWithEveryFileThere()
      let url = folder.appending(path: "test.db")
      let holding =
        switch held {
        case .text: Data("no database".utf8)
        case .zeros: Data(count: 4096)
        case .cutShort: try Data(contentsOf: url).prefix(511)
        }
      try holding.write(to: url)
      let link = folder.appending(path: "link.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "test.db")
      let itsLog = try logPath(besideFileAt: url.path)
      for path in [url.path, link, url.path + "/"] {
        let refused = #expect(throws: SQLiteError.self) {
          _ = try SQLiteDatabase(path: path, file: file)
        }
        guard case .cannotOpen(path, let log, let failure) = refused else {
          Issue.record(
            "SQLiteDatabase(path: \(path), file: \(file)) of \(held.rawValue) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
          )
          continue
        }
        #expect(failure.isNotADatabase == (held != .cutShort), "the code is \(failure.code)")
        #expect(failure.isCorrupt == (held == .cutShort), "the code is \(failure.code)")
        #expect(log == itsLog, "opened by \(path)")
      }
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
      try await made.closeWithEveryFileThere()
      let url = folder.appending(path: "test.db")
      let start = try Data(contentsOf: url).prefix(511)
      try start.write(to: url)
      let refused = #expect(throws: SQLiteError.self) {
        _ = try SQLiteDatabase(path: url.path, file: file)
      }
      guard case .cannotOpen(url.path, _, let failure) = refused else {
        Issue.record(
          "SQLiteDatabase(path: \(url.path), file: \(file)) of the first 511 bytes of a database threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.cannotOpen with that path"
        )
        return
      }
      #expect(failure.isCorrupt, "the code is \(failure.code)")
      #expect(try Data(contentsOf: url) == start)
      #expect(FileManager.default.contents(atPath: url.path + "-wal") == Data())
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
      try await db.closeWithEveryFileThere()
    }
  }
}

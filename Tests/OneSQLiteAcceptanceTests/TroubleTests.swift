import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// README's "Show an error to a person": its function, over errors that the package throws. TroubleOfCodesTests, in the other suite, has
/// the codes that no test here makes SQLite give.
@Suite struct TroubleTests {
  private func kind(ofTheOpenOf path: String, _ file: SQLiteFile = .mustExist) throws -> Trouble {
    let refused = try #require(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: file, busyTimeout: .milliseconds(20))
    }
    return trouble(of: refused)
  }

  @Test func eachKindOfARefusedOpenIsToldApart() async throws {
    try await withScratch { folder in
      func at(_ name: String) -> String { folder.appending(path: name).path }
      #expect(try kind(ofTheOpenOf: at("missing.db")) == .lost)
      try Data().write(to: folder.appending(path: "empty.db"))
      #expect(try kind(ofTheOpenOf: at("empty.db")) == .lost)
      try Data("a log".utf8).write(to: folder.appending(path: "empty.db-wal"))
      #expect(try kind(ofTheOpenOf: at("empty.db"), .madeIfMissing) == .lost)
      try Data("words, and no database".utf8).write(to: folder.appending(path: "words.db"))
      #expect(try kind(ofTheOpenOf: at("words.db")) == .noDatabase)
      #expect(try kind(ofTheOpenOf: folder.path) == .notOpened)
      #expect(try kind(ofTheOpenOf: at("none/test.db"), .madeIfMissing) == .notOpened)

      let db = try await freshDatabase(folder)
      try await db.closeWithEveryFileThere()
      for file in [SQLiteFileBeside.log, .sharedMemory] {
        let met = try await losing(file, duringTheOpenOf: at("test.db")) {
          try kind(ofTheOpenOf: at("test.db"))
        }
        #expect(met == .filesChangedDuringTheOpen, "without \(file)")
      }
      try await SQLiteDatabase(path: at("shut.db"), file: .mustBeNew).closeWithEveryFileThere()
      try FileManager.default.createDirectory(
        atPath: at("shut.db-wal"), withIntermediateDirectories: false)
      #expect(try kind(ofTheOpenOf: at("shut.db")) == .notOpened)
    }
  }

  @Test func eachKindOfACallThatFailsIsToldApart() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE VIRTUAL TABLE \"f\" USING fts5(\"x\", content=\"t\", content_rowid=\"x\")")
        try tx.execute("INSERT INTO \"f\" (\"rowid\", \"x\") VALUES (1, 'whale')")
      }
      let search = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in _ = try tx.rows("SELECT * FROM \"f\" WHERE \"f\" MATCH 'whale'") }
      }
      #expect(trouble(of: try #require(search)) == .indexDoesNotFit)

      let other = try SQLiteDatabase(
        path: path, file: .mustExist, busyTimeout: .milliseconds(20))
      let latch = Latch()
      let holding = Task { try await db.write { _ in try latch.hold() } }
      try await latch.waitEntered()
      let busy = await #expect(throws: SQLiteError.self) { try await other.write { _ in } }
      #expect(trouble(of: try #require(busy)) == .heldByAnother)
      latch.release()
      try await holding.value
      try await other.closeWithEveryFileThere()

      let wrong = await #expect(throws: SQLiteError.self) {
        try await db.read { tx in _ = try tx.rows("SELECT \"x\" FROM \"none\"") }
      }
      #expect(trouble(of: try #require(wrong)) == .other)

      try #require(unsafe truncate(path + "-wal", 0) == 0)
      let cut = await #expect(throws: SQLiteError.self) {
        for _ in 0..<db.readerCount {
          try await db.read { tx in _ = try tx.rows("SELECT * FROM \"t\"") }
        }
        try await db.writeCopy(to: folder.appending(path: "copy.db").path)
      }
      #expect(trouble(of: try #require(cut)) == .damaged)
    }
  }

  @Test func whoStartsACommandIsToldOfItsOwnSettingAndNotToMakeANewDatabaseWhereOneMayHaveBeen()
    throws
  {
    func said(of error: SQLiteError) throws -> String {
      try #require(words(of: error, setting: "--database", newOne: "`app init`"))
    }
    for error in [
      SQLiteError.noFile(path: "P", log: "P-wal"), .emptyFile(path: "P", log: "P-wal"),
      .logWithoutDatabase(path: "P", log: "P-wal"),
    ] {
      let words = try said(of: error)
      let steps = try #require(error.addressOfTheSteps)
      #expect(words.hasPrefix("--database names P, where "))
      let untilTheSteps = try #require(words.firstRange(of: steps)).lowerBound
      for prohibition in [
        "Delete nothing", "make no file there", "start nothing that opens this path",
        "end nothing that may have the database open",
      ] {
        #expect(words[..<untilTheSteps].contains(prohibition), "\(words)")
      }
      #expect(!words[..<untilTheSteps].contains("app init"), "\(words)")
      if case .logWithoutDatabase = error {
        #expect(!words.contains("app init"), "a database was there: \(words)")
      } else {
        #expect(words.contains("Only if no database ever was at this path"), "\(words)")
      }
    }
    #expect(
      try said(of: .fileExists(path: "P"))
        == "--database names P, where something is already: name a path where nothing is.")
    #expect(words(of: .closed, setting: "--database", newOne: "`app init`") == nil)
  }

  // iOS starts no other program, and so has no exit test.
  #if !os(iOS)
    /// In a process of its own, as it changes the working folder. A program with the database open can have its rows still, and the
    /// words of the error forbid to end one: so the person is not told to start the app again, as of a mistake in the program.
    @Test func aRelativePathWhereTheWorkingFolderWasDeletedIsAnOpenThatWasRefused() async {
      await #expect(processExitsWith: .success) {
        try await withScratch { folder in
          let app = folder.appending(path: "app")
          try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
          try #require(FileManager.default.changeCurrentDirectoryPath(app.path))
          try FileManager.default.removeItem(at: app)
          let refused = try #require(throws: SQLiteError.self) {
            _ = try SQLiteDatabase(path: "app.db", file: .mustExist)
          }
          #expect(refused.description.contains("end no program that may still have it open"))
          #expect(trouble(of: refused) == .notOpened)
        }
      }
    }

    /// In a process of its own, whose files may have no more than 64 KiB, as on a disk that takes no more.
    @Test func aDiskThatTakesNoMoreIsToldApart() async throws {
      try await withScratch { folder in
        _ = await #expect(processExitsWith: .success) { [folder = folder as URL] in
          let db = try await freshDatabase(folder)
          signal(SIGXFSZ, SIG_IGN)
          var limit = rlimit(rlim_cur: 65536, rlim_max: 65536)
          #if canImport(Glibc)
            let ofAFile = __rlimit_resource_t(RLIMIT_FSIZE.rawValue)
          #else
            let ofAFile = RLIMIT_FSIZE
          #endif
          try #require(unsafe setrlimit(ofAFile, &limit) == 0)
          let refused = await #expect(throws: SQLiteError.self) {
            try await db.write { tx in
              try tx.execute("CREATE TABLE \"long\" (\"x\" BLOB NOT NULL) STRICT")
              try tx.execute("INSERT INTO \"long\" (\"x\") VALUES (zeroblob(1000000))")
            }
          }
          let error = try #require(refused)
          try #require(trouble(of: error) == .disk, "\(error)")
        }
      }
    }
  #endif

  @Test(arguments: [
    "enum Trouble {", "/// The first kind that is so, in this order",
    "/// What a command or a server prints where",
  ])
  func theFunctionOfREADMEIsTheOneTestedHere(_ firstWords: String) throws {
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let tested = try String(
      contentsOf: packageRoot.appending(path: "Tests/TestSupport/Trouble.swift"), encoding: .utf8
    ).replacing("public ", with: "")
    #expect(
      try function(in: readme, beginningWith: firstWords)
        == function(in: tested, beginningWith: firstWords),
      "README's function under \"Show an error to a person\" is not the one of Tests/TestSupport/Trouble.swift: write there what stands here"
    )
  }
}

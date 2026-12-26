import Foundation
import OneSQLite
import TestSupport
import Testing

/// README's "Tell a first start from a lost database": its function, at each start that it speaks of.
@Suite struct FirstStartOfAnAppTests {
  private struct Places {
    let path: String
    let note: URL

    init(in folder: URL) {
      path = folder.appending(path: "app.db").path
      note = folder.appending(path: "app.db-was-made")
    }

    func start() async throws -> SQLiteDatabase { try await openStore(at: path, notedAt: note) }
    var isNoted: Bool { FileManager.default.fileExists(atPath: note.path) }
  }

  private func texts(in db: SQLiteDatabase) async throws -> [String] {
    try await db.read { tx in try tx.values("SELECT \"text\" FROM \"notes\" ORDER BY \"id\"") }
  }

  /// What a start finds in its database, which a person then writes into, if `writing`.
  private func textsAtAStart(_ places: Places, writing: Bool = false) async throws -> [String] {
    let db = try await places.start()
    let found = try await texts(in: db)
    if writing {
      try await db.write { tx in
        try tx.execute("INSERT INTO \"notes\" (\"text\") VALUES ('kept')")
      }
    }
    try await db.closeWithEveryFileThere()
    return found
  }

  @Test func theFirstStartMakesTheDatabaseAndTheNoteAndTheSecondOpensIt() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      let first = try await textsAtAStart(places, writing: true)
      #expect(first == [])
      #expect(places.isNoted)
      let next = try await textsAtAStart(places)
      #expect(next == ["kept"])
      #expect(places.isNoted)
    }
  }

  @Test func aFirstStartThatEndedBeforeItsTablesIsTakenToItsEndByTheNext() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      try await SQLiteDatabase(path: places.path, file: .madeIfMissing).closeWithEveryFileThere()
      let first = try await textsAtAStart(places, writing: true)
      #expect(first == [])
      let next = try await textsAtAStart(places)
      #expect(next == ["kept"])
      #expect(places.isNoted)
    }
  }

  /// The note cannot be written, as its folder is not there yet, so the start ends with the tables made and no note.
  @Test func aFirstStartThatEndedBeforeItsNoteIsTakenToItsEndByTheNext() async throws {
    try await withScratch { folder in
      let state = folder.appending(path: "state")
      let path = folder.appending(path: "app.db").path
      let note = state.appending(path: "was-made")
      await #expect(throws: CocoaError.self) { _ = try await openStore(at: path, notedAt: note) }
      let made = try SQLiteDatabase(path: path, file: .mustExist)
      try await made.write { tx in
        try tx.execute("INSERT INTO \"notes\" (\"text\") VALUES ('kept')")
      }
      try await made.closeWithEveryFileThere()
      try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
      let db = try await openStore(at: path, notedAt: note)
      #expect(try await texts(in: db) == ["kept"])
      #expect(FileManager.default.fileExists(atPath: note.path))
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aDatabaseThatIsGoneOrEmptiedAfterTheFirstStartIsLostAndNoneIsMade() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      let first = try await textsAtAStart(places, writing: true)
      #expect(first == [])
      try FileManager.default.removeItem(atPath: places.path)
      let gone = await #expect(throws: SQLiteError.self) { _ = try await places.start() }
      guard case .noFile(places.path, _) = gone else {
        Issue.record("want SQLiteError.noFile, found \(String(describing: gone))")
        return
      }
      #expect(!FileManager.default.fileExists(atPath: places.path))

      try Data().write(to: URL(filePath: places.path))
      let emptied = await #expect(throws: SQLiteError.self) { _ = try await places.start() }
      guard case .emptyFile(places.path, _) = emptied else {
        Issue.record("want SQLiteError.emptyFile, found \(String(describing: emptied))")
        return
      }
      #expect(try Data(contentsOf: URL(filePath: places.path)) == Data())
    }
  }

  /// As README says of the first start of the version that brings the note: the database that is there is opened, and one that was
  /// lost before is not told.
  @Test func anAppInUseWithoutANoteOpensItsDatabaseAndTellsNoLossAtThatOneStart() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      let first = try await textsAtAStart(places, writing: true)
      #expect(first == [])
      try FileManager.default.removeItem(at: places.note)
      let next = try await textsAtAStart(places)
      #expect(next == ["kept"])
      #expect(places.isNoted)

      try FileManager.default.removeItem(at: places.note)
      try FileManager.default.removeItem(atPath: places.path)
      let afterTheLoss = try await textsAtAStart(places)
      #expect(afterTheLoss == [], "a new one was made")
    }
  }

  @Test func afterALossEachStartThrowsUntilTheNoteIsRemovedOrTheDatabaseIsPutBack() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      let first = try await textsAtAStart(places, writing: true)
      #expect(first == [])
      let kept = folder.appending(path: "kept.db").path
      try FileManager.default.moveItem(atPath: places.path, toPath: kept)
      for _ in 1...2 {
        await #expect(throws: SQLiteError.self) { _ = try await places.start() }
        #expect(!FileManager.default.fileExists(atPath: places.path))
      }
      try FileManager.default.copyItem(atPath: kept, toPath: places.path)
      let putBack = try await textsAtAStart(places)
      #expect(putBack == ["kept"])

      try FileManager.default.removeItem(atPath: places.path)
      try FileManager.default.removeItem(at: places.note)
      let made = try await textsAtAStart(places)
      #expect(made == [], "a new one with its tables")
      #expect(places.isNoted)
    }
  }

  /// As a power cut can leave it on an Apple system: the note is there, and the commit of the tables is gone.
  @Test func aDatabaseWithoutItsTablesBesideTheNoteOpensAndIsMadeWholeOnceTheNoteIsRemoved()
    async throws
  {
    try await withScratch { folder in
      let places = Places(in: folder)
      try await SQLiteDatabase(path: places.path, file: .mustBeNew).closeWithEveryFileThere()
      try Data().write(to: places.note)
      let refused = await #expect(throws: SQLiteError.self) { _ = try await textsAtAStart(places) }
      guard case .failed(let failure) = refused else { throw try #require(refused) }
      #expect(failure.message == "no such table: notes")
      try FileManager.default.removeItem(at: places.note)
      let made = try await textsAtAStart(places)
      #expect(made == [])
    }
  }

  @Test func aNoteThatCannotBeReadIsNoFirstStart() async throws {
    try await withScratch { folder in
      let places = Places(in: folder)
      try FileManager.default.createDirectory(at: places.note, withIntermediateDirectories: false)
      await #expect(throws: CocoaError.self) { _ = try await places.start() }
      #expect(!FileManager.default.fileExists(atPath: places.path))
    }
  }

  @Test func theFunctionOfREADMEIsTheOneTestedHere() throws {
    let firstWords = "/// Opens the database of an app, and makes it"
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let tested = try String(
      contentsOf: packageRoot.appending(path: "Tests/TestSupport/Store.swift"), encoding: .utf8
    ).replacing("public ", with: "")
    #expect(
      try function(in: readme, beginningWith: firstWords)
        == function(in: tested, beginningWith: firstWords),
      "README's function under \"Tell a first start from a lost database\" is not the one of Tests/TestSupport/Store.swift: write there what stands here"
    )
  }
}

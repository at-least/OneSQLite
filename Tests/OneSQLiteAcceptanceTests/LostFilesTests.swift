import Dispatch
import Foundation
import OneSQLite
import TestSupport
import Testing

/// What a program that runs has of a database whose files were lost at the path, and how it learns that they were.
@Suite struct LostFilesTests {
  /// SQLite opens the log by its path at a connection's first read. These four are the first of the four readers, side by
  /// side, so that each reader has one.
  @Test func eachReaderHasTheRowsOfADatabaseWhoseFilesWereDeletedBeforeItsFirstRead() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "test.db").path
      let db = try await freshDatabase(folder)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      for end in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: path + end) }
      let latches = (0..<db.readerCount).map { _ in Latch() }
      let counts = try await withThrowingTaskGroup(of: Int64.self) { group in
        for latch in latches {
          group.addTask {
            try await db.read { tx in
              try latch.hold()
              return try tx.oneValue("SELECT count(*) FROM \"t\"")
            }
          }
        }
        defer { for latch in latches { latch.release() } }
        for latch in latches { try await latch.waitEntered() }
        for latch in latches { latch.release() }
        return try await group.reduce(into: []) { $0.append($1) }
      }
      #expect(counts == [1, 1, 1, 1])
      await db.closeGivingUpLostFiles()
    }
  }

  private func database(_ folder: URL) async throws -> (SQLiteDatabase, path: String) {
    let db = try await freshDatabase(folder)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    return (db, try realPath(folder) + "/test.db")
  }

  /// Four calls side by side, so that each reader may be asked.
  @Test(arguments: FateOfTheFiles.allCases)
  func eachFileThatIsLostIsToldWithItsPathAndHow(_ fate: FateOfTheFiles) async throws {
    try await withScratch { folder in
      let (db, path) = try await database(folder)
      #expect(try await db.lostFiles() == [])
      let lost = try fate.befall(path)
      async let told = [db.lostFiles(), db.lostFiles(), db.lostFiles(), db.lostFiles()]
      #expect(try await told == [lost, lost, lost, lost])
      await db.closeGivingUpLostFiles()
    }
  }

  /// On the writer before the body has written and after it, and on a reader.
  @Test(arguments: FateOfTheFiles.allCases)
  func aBodyIsToldTheSameOnItsOwnConnection(_ fate: FateOfTheFiles) async throws {
    try await withScratch { folder in
      let (db, path) = try await database(folder)
      let whole = try await db.write { tx in
        let before = try tx.lostFiles()
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
        return try [before, tx.lostFiles()]
      }
      #expect(whole == [[], []])
      #expect(try await db.read { tx in try tx.lostFiles() } == [])
      let lost = try fate.befall(path)
      let told = try await db.write { tx in
        let before = try tx.lostFiles()
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)")
        return try [before, tx.lostFiles()]
      }
      #expect(told == [lost, lost])
      #expect(try await db.read { tx in try tx.lostFiles() } == lost)
      await db.closeGivingUpLostFiles()
    }
  }

  /// A server that looks before it confirms a write, while slow reads have every reader.
  @Test func aWriteThatThrowsForALostFileWritesNothingAndWaitsForNoReader() async throws {
    struct FilesAreLost: Error { let files: [SQLiteLostFile] }
    try await withScratch { folder in
      let (db, path) = try await database(folder)
      let latches = (0..<db.readerCount).map { _ in Latch() }
      let reads = latches.map { latch in Task { try await db.read { _ in try latch.hold() } } }
      defer { for latch in latches { latch.release() } }
      for latch in latches { try await latch.waitEntered() }
      try FileManager.default.removeItem(atPath: path + "-wal")
      let ended = DispatchSemaphore(value: 0)
      let write = Task {
        defer { ended.signal() }
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
          let lost = try tx.lostFiles()
          if !lost.isEmpty { throw FilesAreLost(files: lost) }
        }
      }
      try await waitOffPool(
        for: ended,
        awaiting: "the end of a write that asks tx.lostFiles() while four reads are held")
      let refused = await #expect(throws: FilesAreLost.self) { try await write.value }
      #expect(refused?.files == [SQLiteLostFile(path: path + "-wal", loss: .missing)])
      for latch in latches { latch.release() }
      for read in reads { try await read.value }
      #expect(try await rowCountOfT(in: db) == 1)
      await db.closeGivingUpLostFiles()
    }
  }

  @Test func nothingIsLostByWhatThePackageAndOtherConnectionsDo() async throws {
    try await withScratch { folder in
      let path = try realPath(folder) + "/test.db"
      let db = try SQLiteDatabase(path: path, file: .mustBeNew)
      #expect(try await db.lostFiles() == [], "of a file just made")
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      #expect(try await db.lostFiles() == [], "with the first write in the log alone")
      try await db.vacuum()
      #expect(try await db.lostFiles() == [], "after vacuum()")
      try await db.emptyWriteAheadLog()
      #expect(try await db.lostFiles() == [], "after emptyWriteAheadLog()")
      let other = try SQLiteDatabase(path: path, file: .mustExist)
      try await other.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
      try await other.closeWithEveryFileThere()
      #expect(try await db.lostFiles() == [], "after another connection wrote and closed")
      try FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
      #expect(try await db.lostFiles() == [SQLiteLostFile(path: path, loss: .missing)])
      try FileManager.default.moveItem(atPath: path + ".moved", toPath: path)
      #expect(try await db.lostFiles() == [], "after the file was moved and put back")
      try await db.closeWithEveryFileThere()
    }
  }

  // iOS starts no other program.
  #if !os(iOS)
    /// Its close is the last of its process, which removes the log where no other has the database open.
    @Test func theCloseOfAnotherProgramLosesNothing() async throws {
      try await withScratch { folder in
        let (db, path) = try await database(folder)
        let ended = try await onAThreadOfItsOwn {
          try Child(
            try productsFolder().appending(path: "sqlite3").path,
            arguments: [path, "INSERT INTO \"t\" (\"x\") VALUES (2)"], joiningErrors: true
          ).toItsEnd(within: patience, awaiting: "the end of sqlite3")
        }
        #expect(ended.status == 0, "sqlite3 printed \(ended.printed)")
        #expect(try await db.lostFiles() == [])
        #expect(try await rowCountOfT(in: db) == 2)
        try await db.closeWithEveryFileThere()
      }
    }
  #endif

  @Test func theFilesAreAskedForWhileAWriteIsUnderWay() async throws {
    try await withScratch { folder in
      let (db, path) = try await database(folder)
      let latch = Latch()
      let write = Task { try await db.write { _ in try latch.hold() } }
      defer { latch.release() }
      try await latch.waitEntered()
      try FileManager.default.removeItem(atPath: path)
      #expect(try await db.lostFiles() == [SQLiteLostFile(path: path, loss: .missing)])
      latch.release()
      try await write.value
      await db.closeGivingUpLostFiles()
    }
  }

  @Test func aLostFileIsToldByThePathThatALinkLeadsTo() async throws {
    try await withScratch { folder in
      let (db, path) = try await database(folder)
      try await db.closeWithEveryFileThere()
      let link = folder.appending(path: "link.db").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "test.db")
      let linked = try SQLiteDatabase(path: link, file: .mustExist)
      #expect(try await linked.lostFiles() == [])
      try FileManager.default.removeItem(atPath: path)
      #expect(try await linked.lostFiles() == [SQLiteLostFile(path: path, loss: .missing)])
      await linked.closeGivingUpLostFiles()
    }
  }

  @Test(arguments: [
    (SQLiteLostFile.Loss.missing, "nothing is at `/p` any more"),
    (.replaced, "another file is at `/p`"),
    (.emptied, "the file at `/p` was emptied"),
  ])
  func aLostFileSaysWhatWasMetAndWhatComesOfIt(_ loss: SQLiteLostFile.Loss, _ met: String) {
    #expect(
      SQLiteLostFile(path: "/p", loss: loss).description
        == "\(met), which this program has open as a part of its database: what it writes can be gone, with its end or before"
    )
  }
}

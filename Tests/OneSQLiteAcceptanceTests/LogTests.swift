import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

extension FileTests {
  /// SQLite runs no checkpoint before 1000 pages: the table reaches the file only through `close()`.
  @Test func aCopyOfTheFileWithoutItsLogLacksACommittedTableUntilClose() async throws {
    try await withScratch { folder in
      let path = folder.appending(path: "whole.db").path
      let db = try SQLiteDatabase(path: path, file: .madeIfMissing)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"made\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"made\" (\"x\") VALUES (7)")
      }
      @Sendable func tablesOfACopy(_ name: String) async throws -> [String] {
        let copy = folder.appending(path: name).path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        let copied = try SQLiteDatabase(path: copy, file: .madeIfMissing)
        let tables: [String] = try await copied.read { tx in
          try tx.values("SELECT \"name\" FROM \"sqlite_schema\" WHERE \"type\" = 'table'")
        }
        try await copied.closeWithEveryFileThere()
        return tables
      }
      let before = try await tablesOfACopy("before.db")
      #expect(
        before == [],
        "a copy of the file without its log, taken before close(), has the tables \(before), want none: the write is in the log alone"
      )
      try await db.closeWithEveryFileThere()
      #expect(
        !FileManager.default.fileExists(atPath: path + "-wal"),
        "the log file is still beside the database after close(), want it gone")
      let after = try await tablesOfACopy("after.db")
      #expect(
        after == ["made"],
        "a copy of the file taken after close() has the tables \(after), want [\"made\"]")
    }
  }

  /// README's order before a copy of the file alone. SQLite copies the log into the file at the last close of all, and here
  /// another has the file open, as another program may.
  @Test(arguments: [false, true])
  func aCopyOfTheFileAloneAfterCloseHasTheLastWriteWhereTheLogWasEmptiedFirst(
    _ emptiesTheLogFirst: Bool
  ) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      let path = folder.appending(path: "test.db").path
      try await db.emptyWriteAheadLog()
      let other = try SQLiteDatabase(path: path, file: .mustExist)
      try #require(try await rowCountOfT(in: other) == 0)
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (7)") }
      if emptiesTheLogFirst { try await db.emptyWriteAheadLog() }
      try await db.closeWithEveryFileThere()
      let log = try Data(contentsOf: URL(filePath: path + "-wal"))
      #expect(log.isEmpty == emptiesTheLogFirst, "close() left a log of \(log.count) bytes")
      let copy = folder.appending(path: "copy.db").path
      try FileManager.default.copyItem(atPath: path, toPath: copy)
      let copied = try SQLiteDatabase(path: copy, file: .mustExist)
      #expect(try await rowCountOfT(in: copied) == (emptiesTheLogFirst ? 1 : 0))
      try await copied.closeWithEveryFileThere()
      try await other.closeWithEveryFileThere()
    }
  }

  /// SQLite's log keeps the pages written before the delete until it is emptied into the file.
  @Test func aDeletedRowsTextStaysInTheLogUntilCloseAndIsInNoFileAfter() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
      }
      try await db.write { tx in
        try tx.execute("DELETE FROM \"notes\" WHERE \"body\" = \(textToForget)")
      }
      let before = try filesHolding(
        textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
      #expect(
        before == ["test.db-wal"],
        "before close() the deleted text is in \(before), want the log file alone")
      try await db.closeWithEveryFileThere()
      let after = try filesHolding(
        textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
      #expect(after == [], "after close() the deleted text is still in \(after), want no file")
    }
  }
}

/// How a text leaves its row, and where else than in the row's own page it stood.
struct Removal: Sendable, CustomTestStringConvertible {
  let testDescription: String
  /// How many times the text to forget is written after itself: 400 make it longer than five pages.
  let times: Int
  let index: SQL?
  let statement: SQL

  static let all: [Removal] = {
    let replaced: SQL =
      "UPDATE \"notes\" SET \"body\" = NULL, \"sealed\" = zeroblob(length(\"body\") + 28) WHERE \"id\" = 1"
    let deleted: SQL = "DELETE FROM \"notes\" WHERE \"id\" = 1"
    let index: SQL = "CREATE INDEX \"notes_body\" ON \"notes\" (\"body\")"
    return [
      Removal(testDescription: "a short text replaced", times: 1, index: nil, statement: replaced),
      Removal(testDescription: "a long text replaced", times: 400, index: nil, statement: replaced),
      Removal(testDescription: "a long text deleted", times: 400, index: nil, statement: deleted),
      Removal(
        testDescription: "a short indexed text replaced", times: 1, index: index,
        statement: replaced),
      Removal(
        testDescription: "a long indexed text deleted", times: 400, index: index, statement: deleted
      ),
    ]
  }()
}

extension FileTests {
  @Test(arguments: Removal.all)
  func aRemovedTextIsInNoFileOnceTheLogIsEmptiedWithTheDatabaseOpen(_ removal: Removal)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"body\" TEXT, \"sealed\" BLOB) STRICT"
        )
        if let index = removal.index { try tx.execute(index) }
        let body = String(repeating: textToForget, count: removal.times)
        try tx.execute("INSERT INTO \"notes\" (\"id\", \"body\") VALUES (1, \(body)), (2, 'other')")
      }
      try await db.emptyWriteAheadLog()
      // the page the text begins in is written again, so the log holds it too
      try await db.write { tx in
        try tx.execute("UPDATE \"notes\" SET \"body\" = 'kept' WHERE \"id\" = 2")
      }
      try await db.write { tx in try tx.execute(removal.statement) }
      let before = try filesHolding(
        textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
      #expect(
        before == ["test.db", "test.db-wal"],
        "after the write that removed the text, it is in \(before), want both the file and its log: else the emptying below shows nothing"
      )
      // each reader has read, and none reads now
      try await withThrowingTaskGroup { group in
        for _ in 0..<8 { group.addTask { _ = try await rowCountOfT(in: db) } }
        try await group.waitForAll()
      }

      try await db.emptyWriteAheadLog()

      let after = try filesHolding(
        textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
      #expect(after == [], "after emptyWriteAheadLog() the text is still in \(after), want no file")
      let log = try Data(contentsOf: folder.appending(path: "test.db-wal"))
      #expect(log.isEmpty, "the log has \(log.count) bytes after emptyWriteAheadLog(), want none")
      let kept: [String] = try await db.read { tx in
        try tx.values("SELECT \"body\" FROM \"notes\" WHERE \"body\" IS NOT NULL")
      }
      #expect(kept == ["kept"])
      try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
      #expect(try await rowCountOfT(in: db) == 1, "the rows of t after a write into the empty log")
      try await db.closeWithEveryFileThere()
    }
  }

  /// Copied while it is open, the file and its log are what a program that is killed leaves.
  @Test func theLogAProgramLeftIsEmptiedAfterTheNextOpen() async throws {
    try await withScratch { folder in
      let left = folder.appending(path: "left")
      try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
      let running = try await freshDatabase(folder)
      try await running.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT) STRICT")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
      }
      try await running.write { tx in try tx.execute("UPDATE \"notes\" SET \"body\" = NULL") }
      for name in ["test.db", "test.db-wal"] {
        try FileManager.default.copyItem(
          at: folder.appending(path: name), to: left.appending(path: name))
      }
      try await running.closeWithEveryFileThere()

      let db = try SQLiteDatabase(path: left.appending(path: "test.db").path, file: .mustExist)
      let opened = try filesHolding(
        textToForget, ofDatabaseAt: left.appending(path: "test.db").path)
      #expect(
        opened == ["test.db-wal"], "after the open the text is in \(opened), want the log alone")
      try await db.emptyWriteAheadLog()
      let after = try filesHolding(textToForget, ofDatabaseAt: left.appending(path: "test.db").path)
      #expect(after == [], "after emptyWriteAheadLog() the text is still in \(after), want no file")
      let rows: Int = try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"notes\"") }
      #expect(rows == 1, "the rows of notes, whose write was in the log alone")
      try await db.closeWithEveryFileThere()
    }
  }

  /// The read has the newest rows, so the log is copied at once and only its cut waits.
  @Test(.timeLimit(.minutes(testLimitInMinutes)))
  func emptyingTheLogWaitsForAReadUnderWayAndTheNextWriteWaitsForItWhileReadsGoOn() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder, busyTimeout: longerThanPatience)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"notes\" (\"body\" TEXT) STRICT")
        try tx.execute("INSERT INTO \"notes\" (\"body\") VALUES (\(textToForget))")
      }
      try await db.write { tx in try tx.execute("UPDATE \"notes\" SET \"body\" = 'copied-by-now'") }
      let reading = Latch()
      let read = Task { try await db.read { _ in try reading.hold() } }
      try await reading.waitEntered()

      let emptying = try await callWaitingForALock { try await db.emptyWriteAheadLog() }
      #expect(
        try filesHolding("copied-by-now", ofDatabaseAt: folder.appending(path: "test.db").path)
          .contains("test.db"),
        "emptyWriteAheadLog() waits for the read and has not copied the log into test.db before")
      let logPath = folder.appending(path: "test.db-wal")
      let logAtTheWrite = Task {
        try await db.write { tx in
          let bytes = try Data(contentsOf: logPath).count
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          return bytes
        }
      }
      #expect(try await rowCountOfT(in: db) == 0, "a read while emptyWriteAheadLog() waits")
      #expect(
        try filesHolding(textToForget, ofDatabaseAt: folder.appending(path: "test.db").path) == [
          "test.db-wal"
        ],
        "the files holding the text while a read holds the log")
      reading.release()
      try await read.value
      try await emptying.value
      let bytes = try await logAtTheWrite.value
      #expect(
        bytes == 0,
        "the log had \(bytes) bytes when the write called after emptyWriteAheadLog() began, want none"
      )
      let after = try filesHolding(
        textToForget, ofDatabaseAt: folder.appending(path: "test.db").path)
      #expect(after == [], "after emptyWriteAheadLog() the text is still in \(after), want no file")
      try await db.closeWithEveryFileThere()
    }
  }
}

extension FileTests {
  /// A statement SQLite still holds keeps its connection's file open past `close()`.
  @Test(arguments: ["more statements than a connection keeps", "a prepare", "a refused statement"])
  func closeLeavesNoFileOpenAfter(_ what: String) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        switch what {
        case "more statements than a connection keeps":
          for n in 0..<200 {
            let found: Int = try tx.oneValue("SELECT \(literal: n)")
            #expect(found == n)
          }
        case "a prepare": try tx.prepare("SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1)")
        default:
          let byHand: SQL = "SELECT \"x\" FROM \"t\" WHERE \"x\" = \(1) OR \"x\" = ?"
          #expect(throws: SQLiteError.handParameter(sql: byHand.text)) { try tx.rows(byHand) }
        }
      }
      try await db.closeWithEveryFileThere()
      let open = try openPaths().filter { $0.contains(folder.lastPathComponent) }
      #expect(open == [], "after \(what) and close() these files are still open: \(open)")
    }
  }
}

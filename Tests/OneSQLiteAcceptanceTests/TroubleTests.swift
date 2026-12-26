import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// README's "Show an error to a person": its function, over errors that the package throws.
@Suite struct TroubleTests {
  enum Trouble {
    case filesChangedDuringTheOpen, lost, noDatabase, damaged, indexDoesNotFit, heldByAnother, disk
    case other
  }

  /// The first kind that is so, in this order: an open whose files changed can have the code of another kind beside that.
  func trouble(of error: SQLiteError) -> Trouble {
    switch error {
    case .noFile, .emptyFile, .logWithoutDatabase: return .lost
    case .busy: return .heldByAnother
    case .cannotOpen(_, _, let failure), .failed(let failure), .cannotWriteCopy(_, let failure):
      if failure.filesChangedDuringTheOpen { return .filesChangedDuringTheOpen }
      if failure.isNotADatabase { return .noDatabase }
      if failure.extendedCode == 267 { return .indexDoesNotFit }
      // 522: the log or the file is shorter than it has to be, as where something deleted, moved or cut it
      if failure.isCorrupt || failure.extendedCode == 522 { return .damaged }
      switch failure.code {
      case 5, 15: return .heldByAnother
      // may not be written, failed as it was read or written, and full
      case 8, 10, 13: return .disk
      default: return .other
      }
    default: return .other
    }
  }

  private func trouble(ofTheOpenOf path: String, _ file: SQLiteFile = .mustExist) throws -> Trouble
  {
    let refused = try #require(throws: SQLiteError.self) {
      _ = try SQLiteDatabase(path: path, file: file, busyTimeout: .milliseconds(20))
    }
    return trouble(of: refused)
  }

  @Test func eachKindOfARefusedOpenIsToldApart() async throws {
    try await withScratch { folder in
      func at(_ name: String) -> String { folder.appending(path: name).path }
      #expect(try trouble(ofTheOpenOf: at("missing.db")) == .lost)
      try Data().write(to: folder.appending(path: "empty.db"))
      #expect(try trouble(ofTheOpenOf: at("empty.db")) == .lost)
      try Data("a log".utf8).write(to: folder.appending(path: "empty.db-wal"))
      #expect(try trouble(ofTheOpenOf: at("empty.db"), .madeIfMissing) == .lost)
      try Data("words, and no database".utf8).write(to: folder.appending(path: "words.db"))
      #expect(try trouble(ofTheOpenOf: at("words.db")) == .noDatabase)
      #expect(try trouble(ofTheOpenOf: folder.path) == .other)

      let db = try await freshDatabase(folder)
      await db.close()
      for file in [SQLiteFileBeside.log, .sharedMemory] {
        let met = try await losing(file, duringTheOpenOf: at("test.db")) {
          try trouble(ofTheOpenOf: at("test.db"))
        }
        #expect(met == .filesChangedDuringTheOpen, "without \(file)")
      }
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
      await other.close()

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

  // iOS starts no other program, and so has no exit test.
  #if !os(iOS)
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
          try #require(TroubleTests().trouble(of: error) == .disk, "\(error)")
        }
      }
    }
  #endif

  @Test func theFunctionOfREADMEIsTheOneTestedHere() throws {
    let readme = try String(contentsOf: packageRoot.appending(path: "README.md"), encoding: .utf8)
    let firstWords = "/// The first kind that is so, in this order"
    #expect(
      try function(in: readme, beginningWith: firstWords)
        == function(
          in: String(contentsOfFile: #filePath, encoding: .utf8), beginningWith: firstWords),
      "README's function under \"Show an error to a person\" is not the one of this file: write there what stands here"
    )
  }
}

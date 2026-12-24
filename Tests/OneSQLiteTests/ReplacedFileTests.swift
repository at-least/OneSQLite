import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

/// The writer opens the file, and then each reader does, all by the path: another program may put another file there in between.
@Suite struct ReplacedFileTests {
  /// A database of one row, `x`, closed again.
  private func made(_ name: String, holding x: Int, in folder: URL) async throws -> String {
    let path = folder.appending(path: name).path
    let db = try SQLiteDatabase(path: path, file: .mustBeNew)
    try await db.write { tx in
      try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
      try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))")
    }
    await db.close()
    return path
  }

  /// The package's words for the open it refused: nil where it opened.
  private func refusal(of path: String) -> String? {
    do throws(SQLiteError) {
      _ = try SQLiteDatabase(path: path, file: .mustExist)
      return nil
    } catch {
      guard case .cannotOpen(path, _, let failure) = error else { return "\(error)" }
      return failure.message
    }
  }

  private func replaced(_ path: String) -> String {
    "while this open was under way another file was put at the path, or the file was moved or deleted, so that not all of its connections would have the file at the path: let the program that does so end, and before you open the path again look for a log (\(path)-wal) or a journal (-journal) beside it: one that the program did not put there with the new file is the old one's, and SQLite would write it into the new file, whose rows are lost by that: move it to another folder first"
  }

  private func rows(at path: String) async throws -> [Int64] {
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    let found: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
    await db.close()
    return found
  }

  @Test func anOpenWhoseFileIsReplacedBeforeItsReadersOpenItIsRefusedAndTheNewFileStaysWhole()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await made("new.db", holding: 2, in: folder)
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsSecondOpen).path
      try FileManager.default.moveItem(
        atPath: try await made("old.db", holding: 1, in: folder), toPath: path)
      VFSByFileName.once(in: folder) { unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(refusal(of: path) == replaced(path))
      #expect(
        try openPaths().filter { $0.contains(folder.lastPathComponent) } == [],
        "what the refused open had opened is closed again")
      #expect(try await rows(at: path) == [2])
    }
  }

  /// The old file's last writes are in its log, as where the program that had it open was killed. The words are followed to
  /// the letter: with the log left there the next open writes it into the new file, whose row is then gone.
  @Test func theNewFileKeepsItsRowsOnceTheOldOnesLogIsMovedAwayAsTheWordsSay() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await made("new.db", holding: 2, in: folder)
      let old = folder.appending(path: "old.db").path
      let path = folder.appending(path: VFSByFileName.actedOnBeforeItsSecondOpen).path
      let db = try SQLiteDatabase(path: old, file: .mustBeNew)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
      }
      try FileManager.default.copyItem(atPath: old, toPath: path)
      try FileManager.default.copyItem(atPath: old + "-wal", toPath: path + "-wal")
      await db.close()
      VFSByFileName.once(in: folder) { unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(refusal(of: path) == replaced(path))
      let away = folder.appending(path: "away").path
      try FileManager.default.createDirectory(atPath: away, withIntermediateDirectories: false)
      try FileManager.default.moveItem(atPath: path + "-wal", toPath: away + "/old-wal")
      #expect(try await rows(at: path) == [2])
    }
  }

  /// Each file is at its own path still, and the path leads to another.
  @Test func anOpenByALinkThatIsPointedElsewhereBeforeItsReadersOpenItIsRefused() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      // the name that SQLite opens is the target's: one in each of two folders
      let name = VFSByFileName.actedOnBeforeItsSecondOpen
      func home(_ which: String, holding x: Int) async throws -> URL {
        let home = folder.appending(path: which)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.moveItem(
          atPath: try await made("\(which).db", holding: x, in: folder),
          toPath: home.appending(path: name).path)
        return home
      }
      let old = try await home("old", holding: 1)
      _ = try await home("new", holding: 2)
      let link = folder.appending(path: "current").path
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "old")
      let path = link + "/" + name
      VFSByFileName.once(in: old) {
        // SQLite follows the link before it opens the file: this open is the old file's, and the next is the new one's
        let isMoved = unsafe unlink(link) == 0 && symlink("new", link) == 0
        return isMoved ? SQLITE_OK : SQLITE_IOERR
      }
      // the log it names is the one beside the file that the link leads to now
      #expect(refusal(of: path) == replaced(folder.appending(path: "new/" + name).path))
      #expect(try await rows(at: path) == [2])
    }
  }
}

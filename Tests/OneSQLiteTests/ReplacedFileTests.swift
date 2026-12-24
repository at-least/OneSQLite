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

  /// A database of one row, `x`, as a program that was killed leaves it: the row is in its log alone.
  private func killed(_ name: String, holding x: Int, in folder: URL) async throws -> String {
    let (open, path) = (
      folder.appending(path: name + ".open").path, folder.appending(path: name).path
    )
    let db = try SQLiteDatabase(path: open, file: .mustBeNew)
    try await db.write { tx in try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
    }
    try await db.emptyWriteAheadLog()
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (\(x))") }
    for end in ["", "-wal"] {
      try FileManager.default.copyItem(atPath: open + end, toPath: path + end)
    }
    await db.close()
    return path
  }

  /// The package's words for the open it refused: nil where it opened. With one reader an act around the second open is the
  /// last before the look at the files.
  private func refusal(of path: String, readers: Int = 4) -> String? {
    do throws(SQLiteError) {
      _ = try SQLiteDatabase(
        path: path, file: .mustExist, readers: readers,
        busyTimeout: SQLiteDatabase.busyTimeoutLeftOut)
      return nil
    } catch {
      guard case .cannotOpen(path, _, let failure) = error else { return "\(error)" }
      return failure.message
    }
  }

  private func words(_ what: String) -> String {
    "while this open was under way \(what). The steps for each case are at https://github.com/at-least/one-sqlite#a-file-that-was-replaced-during-the-open"
  }

  private func replaced(_ path: String) -> String {
    words(
      "another file was put at the path. A wrong step now loses rows. Let no program open the path. Look for a log (`\(path)-wal`) and a journal (-journal) beside the new file. One that was put there together with the new file belongs to it and stays. Any other is the old file's, and SQLite would write it into the new file. Where you do not know whose it is, move nothing and end nothing, and go by the steps, which tell how to find out by the programs that still have the old file open. Then take what you still need out of the old file, end every program that has it open, and move a log or a journal of the old file to a new folder, where you keep it, as it may hold the last writes. Then open again"
    )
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
      let path = try await killed(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) { unsafe rename(new, path) == 0 ? SQLITE_OK : SQLITE_IOERR }
      #expect(refusal(of: path) == replaced(path))
      let away = folder.appending(path: "away").path
      try FileManager.default.createDirectory(atPath: away, withIntermediateDirectories: false)
      try FileManager.default.moveItem(atPath: path + "-wal", toPath: away + "/old-wal")
      #expect(try await rows(at: path) == [2])
    }
  }

  /// Its last writes are in the log that came with it: moved away as the old file's, it would take them along.
  @Test func aLogThatWasPutThereWithTheNewFileStaysAsTheWordsSayAndItsRowsAreRead() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let new = try await killed("new.db", holding: 2, in: folder)
      let path = try await killed(
        VFSByFileName.actedOnBeforeItsSecondOpen, holding: 1, in: folder)
      VFSByFileName.once(in: folder) {
        let areMoved = unsafe rename(new + "-wal", path + "-wal") == 0 && rename(new, path) == 0
        return areMoved ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(refusal(of: path) == replaced(path))
      #expect(try await rows(at: path) == [2])
    }
  }

  /// README has every program that still has the old file open ended while the new one is at the path already.
  @Test func theEndOfAProgramWithTheOldFileOpenChangesNeitherTheNewFileNorItsLog() async throws {
    try await withScratch { folder in
      let new = try await killed("new.db", holding: 2, in: folder)
      let path = try await killed("app.db", holding: 1, in: folder)
      let old = try SQLiteDatabase(path: path, file: .mustExist)
      try await old.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (3)") }
      let bytes = { (end: String) in try Data(contentsOf: URL(filePath: path + end)) }
      let ofTheNew = [
        try Data(contentsOf: URL(filePath: new)), try Data(contentsOf: URL(filePath: new + "-wal")),
      ]
      for end in ["-wal", ""] { try #require(unsafe rename(new + end, path + end) == 0) }
      await old.close()
      #expect(try [bytes(""), bytes("-wal")] == ofTheNew)
      #expect(try await rows(at: path) == [2])
    }
  }

  @Test func anOpenWhoseFileIsMovedAwayIsRefusedAndTheNextNamesTheLogThatIsLeft() async throws {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = try await killed(
        VFSByFileName.actedOnAroundItsSecondOpen, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        return unsafe acts.now == 1 || rename(path, away) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        refusal(of: path, readers: 1)
          == words(
            "the file was moved or deleted, and none was at the path as the open was refused. A wrong step now loses rows. End no program that has the file open, and leave the log (`\(path)-wal`) where it is, as it may hold the last writes. Look whether a file is at the path by now. Where none is, open again as .mustExist: where the log has bytes, SQLiteError.logWithoutDatabase then says what to do. Where one is, it is another file or the one from before, and the steps tell what to do with the log for each"
          ))
      #expect(throws: SQLiteError.logWithoutDatabase(path: path, log: path + "-wal")) {
        try SQLiteDatabase(path: path, file: .mustExist)
      }
      // by the steps that its words name: the very file goes back beside its log
      try FileManager.default.moveItem(atPath: away, toPath: path)
      #expect(try await rows(at: path) == [1])
    }
  }

  @Test func anOpenThatMetAnotherFileForATimeIsRefusedAndTheOneFromBeforeKeepsItsLog()
    async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let other = try await made("other.db", holding: 2, in: folder)
      let path = try await killed(
        VFSByFileName.actedOnAroundItsSecondOpen, holding: 1, in: folder)
      let away = folder.appending(path: "away.db").path
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        let areMoved =
          unsafe acts.now == 1
          ? rename(path, away) == 0 && rename(other, path) == 0
          : rename(path, other) == 0 && rename(away, path) == 0
        return areMoved ? SQLITE_OK : SQLITE_IOERR
      }
      #expect(
        refusal(of: path, readers: 1)
          == words(
            "another file was at the path for a time, and the one from before is there again. A log or a journal beside it is its own: leave both there, see that no program puts files at the path, and open again"
          ))
      #expect(try await rows(at: path) == [1])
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
          atPath: try await killed("\(which).db", holding: x, in: folder),
          toPath: home.appending(path: name).path)
        try FileManager.default.moveItem(
          atPath: folder.appending(path: "\(which).db-wal").path,
          toPath: home.appending(path: name + "-wal").path)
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
      #expect(
        refusal(of: path)
          == words(
            "a link in the path was pointed to another file. A log or a journal beside that file is its own: leave both there, and open again"
          ))
      #expect(try await rows(at: path) == [2])
    }
  }
}

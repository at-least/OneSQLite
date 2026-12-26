import CSQLite
import Dispatch
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import OneSQLite

/// What comes between the beginning of `db.writeCopy(to:)` and its end.
@Suite struct CopyUnderWayTests {
  private func database(_ folder: URL) async throws -> (SQLiteDatabase, copy: String) {
    try requireVFSByFileName()
    let db = try await freshDatabase(folder, readers: 1)
    try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)") }
    return (db, folder.appending(path: VFSByFileName.actedOnBeforeItsFirstWrite).path)
  }

  private func rows(at path: String) async throws -> [Int64] {
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    let rows: [Int64] = try await db.read { tx in try tx.values("SELECT \"x\" FROM \"t\"") }
    try await db.closeWithEveryFileThere()
    return rows
  }

  @Test func aWriteGoesOnWhileACopyIsWrittenAndIsNotInTheCopy() async throws {
    try await withScratch { folder in
      let (db, copy) = try await database(folder)
      let failure = Mutex<String?>("the act of the first write to the copy never ran")
      VFSByFileName.once(in: folder) {
        let ended = DispatchSemaphore(value: 0)
        Task {
          defer { ended.signal() }
          do {
            try await db.write { tx in try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)") }
            failure.withLock { $0 = nil }
          } catch {
            failure.withLock { $0 = "\(error)" }
          }
        }
        do { try waitFor(ended, awaiting: "the end of a write while a copy is written") } catch {
          failure.withLock { $0 = "\(error)" }
        }
        return SQLITE_OK
      }
      try await db.writeCopy(to: copy)
      #expect(failure.withLock { $0 } == nil)
      #expect(try await rows(at: copy) == [1])
      #expect(try await rowCountOfT(in: db) == 2)
      try await db.closeWithEveryFileThere()
    }
  }

  /// Where the log has no write, as after an open, SQLite takes an emptied file for a database of no table, copies that and says
  /// nothing. The one that `database(_:)` made is opened again for it.
  private func reopened(_ folder: URL) async throws -> (SQLiteDatabase, path: String) {
    let (db, _) = try await database(folder)
    try await db.closeWithEveryFileThere()
    let path = folder.appending(path: "test.db").path
    return (
      try SQLiteDatabase(path: path, file: .mustExist, readers: 1, busyTimeout: .seconds(5)), path
    )
  }

  /// The code with which SQLite tells pages that are gone, where the copy is refused so and no file is left.
  private func refusal(ofACopyOf db: SQLiteDatabase, at copy: String) async throws -> Int32? {
    do { try await db.writeCopy(to: copy) } catch SQLiteError.cannotWriteCopy(copy, let failure) {
      return FileManager.default.fileExists(atPath: copy) ? nil : failure.extendedCode
    }
    return nil
  }

  /// The write read the file before that, and is committed as soon as a copy has begun: the log says then how many pages the
  /// database has, and nothing shows afterwards that the copy began without that.
  @Test func aCopyOfAnEmptiedFileIsRefusedAlsoWhereAWriteWouldBeCommittedMeanwhile() async throws {
    try await withScratch { folder in
      let (db, path) = try await reopened(folder)
      let (latch, ended) = (Latch(), DispatchSemaphore(value: 0))
      let write = Task {
        defer { ended.signal() }
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (2)")
          // which writes the file's first page: no later question then meets the empty file
          try tx.execute("CREATE TABLE \"u\" (\"x\" INTEGER NOT NULL) STRICT")
          try latch.hold()
        }
      }
      defer { latch.release() }
      try await latch.waitEntered()
      try #require(unsafe truncate(path, 0) == 0)
      VFSByFileName.once(in: folder) {
        latch.release()
        let isCommitted = (try? waitFor(ended, awaiting: "the commit of the write")) != nil
        return isCommitted ? SQLITE_OK : SQLITE_IOERR
      }
      let copy = folder.appending(path: VFSByFileName.actedOnBeforeItsFirstWrite).path
      #expect(try await refusal(ofACopyOf: db, at: copy) == 522)
      latch.release()
      try await write.value
      await db.closeGivingUpLostFiles()
    }
  }

  /// The write began before the cut, and is committed right after SQLite has found the file shorter than its first page says. The
  /// log has a write from then on, beside which such a first page is told as damage.
  @Test func aCopyOfAFileThatWasCutIsToldSoWhereAWriteIsCommittedAsItsPagesAreCounted() async throws
  {
    try await withScratch { folder in
      try requireVFSByFileName()
      let path = folder.appending(path: VFSByFileName.actedOnOnceItsSizeIsAsked).path
      let made = try SQLiteDatabase(path: path, file: .mustBeNew)
      try await made.write { tx in
        for name in ["t", "last"] {
          try tx.execute("CREATE TABLE \(identifier: name) (\"x\" INTEGER NOT NULL) STRICT")
        }
      }
      try await made.closeWithEveryFileThere()
      let db = try SQLiteDatabase(path: path, file: .mustExist)
      let (latch, ended) = (Latch(), DispatchSemaphore(value: 0))
      let write = Task {
        defer { ended.signal() }
        try await db.write { tx in
          try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
          try latch.hold()
        }
      }
      defer { latch.release() }
      try await latch.waitEntered()
      try #require(unsafe truncate(path, 2 * 4096) == 0)
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        latch.release()
        let isCommitted = (try? waitFor(ended, awaiting: "the commit of the write")) != nil
        return isCommitted ? SQLITE_OK : SQLITE_IOERR
      }
      let copy = folder.appending(path: "copy.db").path
      #expect(try await refusal(ofACopyOf: db, at: copy) == 522)
      #expect(acts.now == 1, "the write was committed as the pages were counted")
      latch.release()
      try await write.value
      try await db.closeWithEveryFileThere()
    }
  }

  /// SQLite opens the copy before it looks at the database.
  @Test func aCopyIsRefusedWhereTheFileIsEmptiedAsTheCopyIsOpened() async throws {
    try await withScratch { folder in
      let (db, path) = try await reopened(folder)
      let acts = Counter()
      VFSByFileName.once(in: folder) {
        acts.add()
        return unsafe truncate(path, 0) == 0 ? SQLITE_OK : SQLITE_IOERR
      }
      let copy = folder.appending(path: VFSByFileName.actedOnBeforeItsFirstLock).path
      #expect(try await refusal(ofACopyOf: db, at: copy) == 522)
      #expect(acts.now == 1, "the file was emptied once the copy was opened")
      await db.closeGivingUpLostFiles()
    }
  }

  @Test func aCopyCancelledOnceItIsUnderWayIsWrittenToItsEnd() async throws {
    try await withScratch { folder in
      let (db, copy) = try await database(folder)
      let call = Mutex<Task<Void, any Error>?>(nil)
      let isKnown = DispatchSemaphore(value: 0)
      VFSByFileName.once(in: folder) {
        guard (try? waitFor(isKnown, awaiting: "the task of the copy")) != nil else {
          return SQLITE_IOERR
        }
        call.withLock { $0?.cancel() }
        return SQLITE_OK
      }
      let task = Task { try await db.writeCopy(to: copy) }
      call.withLock { $0 = task }
      isKnown.signal()
      await #expect(throws: Never.self) { try await task.value }
      #expect(task.isCancelled)
      #expect(try await rows(at: copy) == [1])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The copy would be reported whole at a path where it is not, and what is there is another's.
  @Test func aCopyWhoseFileIsReplacedMeanwhileIsRefusedAndTheOtherFileStays() async throws {
    try await withScratch { folder in
      let (db, copy) = try await database(folder)
      VFSByFileName.once(in: folder) {
        guard unsafe rename(copy, copy + ".moved") == 0,
          FileManager.default.createFile(atPath: copy, contents: Data("mine".utf8))
        else { return SQLITE_IOERR }
        return SQLITE_OK
      }
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (21): the file was moved, deleted or replaced while the copy was written, and what is at the path now was left: see that nothing else uses the path, and call again"
      )
      #expect(FileManager.default.contents(atPath: copy) == Data("mine".utf8))
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aCopyThatFailsWhereItsFileWasReplacedSaysThatItLeftTheOther() async throws {
    try await withScratch { folder in
      let (db, copy) = try await database(folder)
      VFSByFileName.once(in: folder) {
        guard unsafe rename(copy, copy + ".moved") == 0,
          FileManager.default.createFile(atPath: copy, contents: Data("mine".utf8))
        else { return SQLITE_IOERR }
        return SQLITE_FULL
      }
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (13): database or disk is full; another file was put at the path meanwhile, and was left there; free space on the disk of the copy's folder, or give a path on another disk: a copy can be as large as the database"
      )
      #expect(FileManager.default.contents(atPath: copy) == Data("mine".utf8))
      try await db.closeWithEveryFileThere()
    }
  }

  @Test func aCopyThatFillsTheDiskIsToldSoAndTakenAway() async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let copy = folder.appending(path: VFSByFileName.refusesTheCopyOfItsLog).path
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (13): database or disk is full; free space on the disk of the copy's folder, or give a path on another disk: a copy can be as large as the database"
      )
      for end in ["", "-journal"] {
        #expect(!FileManager.default.fileExists(atPath: copy + end), "\(end) is left")
      }
      try await db.closeWithEveryFileThere()
    }
  }

  /// Nothing but these words keeps the part from being taken for a copy. The folder is made read-only right before the first
  /// write, as SQLite's journal is there already: the superuser alone is refused no deletion there, and has nothing left.
  @Test func aCopyThatFailsWhereItsPartCannotBeDeletedNamesWhatIsLeftAndThatItIsNoDatabaseToUse()
    async throws
  {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let home = try home(in: folder)
      let copy = home.appending(path: VFSByFileName.actedOnBeforeItsFirstWrite).path
      VFSByFileName.once(in: home) {
        unsafe chmod(home.path, 0o500) == 0 ? SQLITE_FULL : SQLITE_IOERR
      }
      // withScratch cannot delete what is in it otherwise
      defer { #expect(unsafe chmod(home.path, 0o700) == 0) }
      let refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      let left = try FileManager.default.contentsOfDirectory(atPath: home.path).sorted()
      #expect(
        refused?.description
          == "no copy of the database was written to `\(copy)` (13): database or disk is full; a part of the copy is left, which cannot be deleted and is no database to use: `\(copy)-journal` (Permission denied), `\(copy)` (Permission denied); free space on the disk of the copy's folder, or give a path on another disk: a copy can be as large as the database"
      )
      let name = VFSByFileName.actedOnBeforeItsFirstWrite
      #expect(left == [name, name + "-journal"])
      try await db.closeWithEveryFileThere()
    }
  }

  private func home(in folder: URL) throws -> URL {
    let home = folder.appending(path: "home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    return home
  }

  /// SQLite syncs the folder with the copy's journal in it, and not the deletion of that: one brought back by a power cut takes
  /// the copy to no bytes at its next open.
  @Test func theFolderIsSyncedOnceTheCopysJournalIsGone() async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let home = try home(in: folder)
      let found = try await FolderSyncs.names(foundAtEachSyncOf: home) {
        try await db.writeCopy(to: home.appending(path: "copy.db").path)
      }
      #expect(found.last == ["copy.db"], "found at each sync: \(found)")
      try await db.closeWithEveryFileThere()
    }
  }

  /// Some file systems, as of a network, sync no folder, and SQLite goes on by them: each commit's own journal is no safer.
  @Test(arguments: [EINVAL, ENOTSUP])
  func aCopyInAFolderThatItsFileSystemDoesNotSyncIsWritten(_ reason: Int32) async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let home = try home(in: folder)
      let copy = home.appending(path: "copy.db").path
      let found = try await FolderSyncs.names(foundAtEachSyncOf: home, refusing: reason) {
        try await db.writeCopy(to: copy)
      }
      #expect(found.last == ["copy.db"])
      #expect(try await rows(at: copy) == [1])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The file is made empty, and has another number there once SQLite has written it: it is not another file for that.
  @Test func aCopyIsWrittenWhereAFileGetsAnotherNumberWithItsFirstByte() async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let home = try home(in: folder)
      let copy = home.appending(path: "copy.db").path
      try await FileNumbers.asOnFAT(in: home) {
        let probe = home.appending(path: "probe").path
        var (empty, written) = (stat(), stat())
        try Data().write(to: URL(filePath: probe))
        try #require(unsafe lstat(probe, &empty) == 0)
        let file = try FileHandle(forWritingTo: URL(filePath: probe))
        try file.write(contentsOf: Data([1]))
        try #require(unsafe fstat(file.fileDescriptor, &written) == 0)
        try file.close()
        try #require(empty.st_ino != written.st_ino, "the numbers are not those of such a volume")
        try await db.writeCopy(to: copy)
      }
      #expect(try await rows(at: copy) == [1])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The program may be the last to have the rows, and its caller may end it.
  @Test func aWholeCopyStaysWhereItsFolderCannotBeSyncedAndTheWordsSayBoth() async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let home = try home(in: folder)
      let copy = home.appending(path: "copy.db").path
      var refused: SQLiteError?
      _ = try await FolderSyncs.names(foundAtEachSyncOf: home, refusing: EIO) {
        refused = await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: copy) }
      }
      #expect(
        refused?.description
          == "a whole copy of the database is at `\(copy)`, and may be gone after a power cut (1290): the system could not sync its folder: Input/output error; look at the disk of that folder, and write another copy to another disk before you count on this one"
      )
      #expect(try await rows(at: copy) == [1])
      try await db.closeWithEveryFileThere()
    }
  }

  /// The one reader makes the copy, and has to refuse writes again after it.
  @Test func theReaderThatMadeACopyMayNotWriteAgainWhetherItWasMadeOrNot() async throws {
    try await withScratch { folder in
      let (db, _) = try await database(folder)
      let copy = folder.appending(path: "copy.db").path
      func mayOnlyRead() async throws -> Bool {
        try await db.read { tx in try tx.oneValue("PRAGMA query_only") }
      }
      #expect(try await mayOnlyRead())
      try await db.writeCopy(to: copy)
      #expect(try await mayOnlyRead())
      let full = folder.appending(path: VFSByFileName.refusesTheCopyOfItsLog).path
      await #expect(throws: SQLiteError.self) { try await db.writeCopy(to: full) }
      #expect(try await mayOnlyRead())
      try await db.closeWithEveryFileThere()
    }
  }
}

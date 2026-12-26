import CSQLite
import Foundation
import Synchronization
import TestSupport

/// A VFS (SQLite's layer over the file system) that treats the files named below apart and opens every other through
/// "unix". `Connection.init` names no VFS, so this one is made the process's default.
enum VFSByFileName {
  /// Opened through "unix-dotfile", which has no shared memory: SQLite keeps a file out of WAL only where it was opened
  /// without it.
  static let withoutSharedMemory = "no-shared-memory.db"
  /// Opened three times, and refused after.
  static let refusedFromItsFourthOpen = "refused-from-its-fourth-open.db"
  /// The opens of `refusedFromItsFourthOpen`, those refused included, by the name of its folder: SQLite follows the links
  /// in the path it is given.
  private static let opensOfTheRefused = Mutex<[String: Int]>([:])

  static func opensOfTheRefused(in folder: URL) -> Int {
    opensOfTheRefused.withLock { $0[folder.lastPathComponent, default: 0] }
  }

  private static func countAnOpenOfTheRefused(_ path: String) -> Int {
    let folder = folderName(path)
    return opensOfTheRefused.withLock {
      $0[folder, default: 0] += 1
      return $0[folder, default: 0]
    }
  }

  /// Deleted once SQLite has opened it, as by another process at that moment.
  static let deletedOnceOpened = "deleted-once-opened.db"

  /// Once SQLite has opened it, its folder is renamed away and a link to itself put in the folder's place: the system then
  /// answers ELOOP for the path, to every user, while the file is there still. The folder is one of the test's own.
  static let behindALoopOnceOpened = "behind-a-loop-once-opened.db"

  /// What SQLite asks of its log's file, a cut or a sync, is noted in `askedOfTheLog` and done: for one test alone.
  static let notedLog = "noted-log.db"
  static let askedOfTheLog = Events()

  /// A first start is one database made where none was. As SQLite deletes its journal, page 1 is in the file: what the
  /// file and the journal then hold is kept, by the name of the folder, as an end of the process at that call leaves both.
  static let firstStart = "first-start.db"
  private static let firstStarts = Mutex<[String: FirstStart]>([:])

  struct FirstStart {
    let file: Data
    let journal: Data
  }

  static func firstStart(in folder: URL) -> FirstStart? {
    firstStarts.withLock { $0[folder.lastPathComponent] }
  }

  /// On the next file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right
  /// after the read of the file's first 16 bytes, or right before the first lock, whichever comes first. SQLite locks the
  /// file at its first statement, and reads at the open itself more bytes than 16.
  static let actedOnBeforeItsFirstLock = "acted-on-before-its-first-lock.db"
  private static let acts = Mutex<[String: Act]>([:])
  fileprivate static let actsByOpenFile = Mutex<[UInt: ActOnFile]>([:])

  /// A code other than SQLITE_OK is what the read or the lock then answers.
  typealias Act = @Sendable () -> Int32

  @safe fileprivate struct ActOnFile: Sendable {
    let act: Act
    nonisolated(unsafe) let methods: UnsafePointer<sqlite3_io_methods>
  }

  static func once(in folder: URL, _ act: @escaping Act) {
    _ = foldersWhoseJournalIsDeleted.withLock { $0.remove(folder.lastPathComponent) }
    acts.withLock { $0[folder.lastPathComponent] = act }
  }

  /// The same, right before the first write to it: of a copy that SQLite makes, once it has begun to read the database.
  static let actedOnBeforeItsFirstWrite = "acted-on-before-its-first-write.db"

  /// On an open by one of these two names in a folder given to `once(in:_:)`, what was given there is run once: right before
  /// SQLite's layer is asked for the first time whether the file is there, or right after. A question for its log is none.
  static let actedOnBeforeTheFirstLookAtTheFile = "acted-on-before-the-first-look-at-the-file.db"
  static let actedOnAfterTheFirstLookAtTheFile = "acted-on-after-the-first-look-at-the-file.db"

  /// On a file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right before SQLite
  /// opens a file by this name there for the second time, which `SQLiteDatabase` does for its first reader.
  static let actedOnBeforeItsSecondOpen = "acted-on-before-its-second-open.db"
  /// The same, but run twice: right before that second open, and right after it.
  static let actedOnAroundItsSecondOpen = "acted-on-around-its-second-open.db"
  /// The same, run twice too, in an open with one reader: right before SQLite's layer is asked whether the file was moved for the
  /// first time after both connections are open, and right after it was asked for the second time then. `SQLiteDatabase` asks it
  /// once for each connection as the last of them is open. What each asks as it opens the file is not counted.
  static let actedOnAroundTheQuestionsWhetherItMoved =
    "acted-on-around-the-questions-whether-it-moved.db"
  /// The same, but right before the first of these questions and right after that one. A refused open asks it for the writer alone:
  /// first as a lost log is to be saved, and last for the words.
  static let actedOnAroundTheFirstQuestionWhetherItMoved =
    "acted-on-around-the-first-question-whether-it-moved.db"
  private static let questionsWhetherItMoved = Mutex<[String: Int]>([:])
  /// Of the writer and one reader, before and after each looks at the file that it has opened.
  private static let questionsOfTheOpens = 4

  /// Answers with what `ask` does. The act stays given until it was run twice.
  fileprivate static func aroundAQuestionWhetherItMoved(_ path: String, _ ask: () -> Int32) -> Int32
  {
    let folder = folderName(path)
    let number = questionsWhetherItMoved.withLock {
      $0[folder, default: 0] += 1
      return $0[folder, default: 0] - questionsOfTheOpens
    }
    if number == 1, let act = acts.withLock({ $0[folder] }) {
      let answer = act()
      guard answer == SQLITE_OK else { return answer }
    }
    let code = ask()
    let last = path.hasSuffix(actedOnAroundTheFirstQuestionWhetherItMoved) ? 1 : 2
    if number == last, let act = takeAct(for: path) {
      let answer = act()
      guard answer == SQLITE_OK else { return answer }
    }
    return code
  }

  /// On a file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right after SQLite has
  /// opened the log beside it for the first time, which is in the first statement that reads the database.
  static let actedOnOnceItsLogIsOpen = "acted-on-once-its-log-is-open.db"
  /// The same, but right after SQLite has the `-shm` file open for the first time, which is in that same statement and after its open
  /// of the log.
  static let actedOnOnceItsSharedMemoryIsOpen = "acted-on-once-its-shared-memory-is-open.db"
  /// The same, but right after a connection has the write lock of the log for the first time.
  static let actedOnOnceItHoldsTheWriteLock = "acted-on-once-it-holds-the-write-lock.db"
  /// The same as the first of the three, but run before each PRAGMA that SQLite runs on the file, for as long as the test lasts. The writer of an open
  /// has the log open at the second. A code other than SQLITE_OK is what that PRAGMA then fails with.
  static let actedOnAtEachPragma = "acted-on-at-each-pragma.db"
  /// The same, and also run each time right after SQLite has opened the file: the first time before the package looks at what is
  /// at the path then.
  static let actedOnOnceOpenedAndAtEachPragma = "acted-on-once-opened-and-" + actedOnAtEachPragma

  fileprivate static func actAtAPragma(_ path: String) -> Int32 {
    acts.withLock { $0[folderName(path)] }?() ?? SQLITE_OK
  }

  private static let foldersOpenedOnce = Mutex<Set<String>>([])

  private static func isSecondOpen(of path: String) -> Bool {
    foldersOpenedOnce.withLock { !$0.insert(folderName(path)).inserted }
  }

  fileprivate static func takeAct(for path: String) -> Act? {
    acts.withLock { $0.removeValue(forKey: folderName(path)) }
  }

  /// On a file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right before SQLite asks
  /// for the first lock on the file after it has deleted its journal. As a file is put into WAL its journal is deleted last.
  static let actedOnOnceItIsInWAL = "acted-on-once-it-is-in-wal.db"
  private static let foldersWhoseJournalIsDeleted = Mutex<Set<String>>([])

  fileprivate static func actOnceItIsInWAL(_ path: String) -> Int32 {
    let isInWAL = foldersWhoseJournalIsDeleted.withLock { $0.contains(folderName(path)) }
    return isInWAL ? takeAct(for: path)?() ?? SQLITE_OK : SQLITE_OK
  }

  /// On a file opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right after the system has
  /// said for the next time how long the file is, which SQLite asks where the log does not tell how many pages there are.
  static let actedOnOnceItsSizeIsAsked = "acted-on-once-its-size-is-asked.db"

  /// On a database opened by this name in a folder given to `once(in:_:)`, what was given there is run once: right before the next
  /// question how long its log is, which an open asks once it has read in the `-shm` file how long it has to be.
  static let actedOnBeforeTheSizeOfItsLogIsAsked = "acted-on-before-the-size-of-its-log-is-asked.db"
  /// The same, but right before a connection asks for the first piece of the `-shm` file again, which SQLite asks for once and keeps: an
  /// open asks as it looks how long the log has to be.
  static let actedOnBeforeItsSharedMemoryIsAskedForAgain =
    "acted-on-before-its-shared-memory-is-asked-for-again.db"
  private static let filesWhoseSharedMemoryWasAskedFor = Mutex<Set<UInt>>([])

  fileprivate static func isAskedForAgain(theSharedMemoryOf file: UInt) -> Bool {
    filesWhoseSharedMemoryWasAskedFor.withLock { !$0.insert(file).inserted }
  }

  /// SQLite may give a file it opens the memory of one that it closed.
  private static func forgetTheSharedMemory(of file: UInt) {
    _ = filesWhoseSharedMemoryWasAskedFor.withLock { $0.remove(file) }
  }

  /// Given the one byte "S" where it is empty once SQLite has opened it, as SQLite gives it itself on a FAT or exFAT
  /// volume on an Apple system.
  static let onFAT = "on-fat.db"

  /// Its file takes no write, as on a full disk: in WAL SQLite writes there as it copies the log into it.
  static let refusesTheCopyOfItsLog = "refuses-the-copy-of-its-log.db"

  /// Both: acted on before its second open, and its file takes no write.
  static let actedOnBeforeItsSecondOpenAndRefusesTheCopyOfItsLog =
    "acted-on-before-its-second-open-and-" + refusesTheCopyOfItsLog

  /// The sizes of the file and of its log after each call that changed one of the two or its journal, for one test alone.
  static let watchedStart = "watched-start.db"
  private static let moments = Mutex<[Moment]>([])

  struct Moment: CustomStringConvertible {
    let call: String
    /// Nil where there is none.
    let file: Int?
    let log: Int?
    var description: String {
      func said(_ size: Int?) -> String { size.map { "\($0) bytes" } ?? "none" }
      return "after \(call): file \(said(file)), log \(said(log))"
    }
  }

  static var momentsOfTheWatchedStart: [Moment] { moments.withLock { $0 } }

  /// `path`: that of the file changed. By the system's stat, which opens no file: a close would drop SQLite's locks.
  fileprivate static func noteAMoment(after call: String, of path: String) {
    guard let end = path.range(of: watchedStart, options: .backwards)?.upperBound else { return }
    func size(_ path: String) -> Int? {
      var found = stat()
      return unsafe stat(path, &found) == 0 ? Int(found.st_size) : nil
    }
    let database = String(path[..<end])
    let moment = Moment(
      call: "\(call) \(path.split(separator: "/").last ?? "")", file: size(database),
      log: size(database + "-wal"))
    moments.withLock { $0.append(moment) }
  }

  fileprivate static let watchedOpenFiles = Mutex<[UInt: WatchedFile]>([:])

  @safe fileprivate struct WatchedFile: Sendable {
    let path: String
    nonisolated(unsafe) let methods: UnsafePointer<sqlite3_io_methods>
  }

  private static func folderName(_ path: String) -> String {
    URL(filePath: path).deletingLastPathComponent().lastPathComponent
  }

  /// The first read registers the VFS as the default of the whole test process, for good. False where SQLite has no VFS
  /// named "unix", or refused to register this one.
  static let isInstalledByFirstRead: Bool = {
    guard let standard = unsafe posix else { return false }
    let byName = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
    unsafe byName.initialize(to: standard.pointee)
    unsafe byName.pointee.pNext = nil
    unsafe byName.pointee.zName = unsafe UnsafePointer(strdup("unix-by-file-name"))
    unsafe byName.pointee.xOpen = { _, name, file, flags, flagsOpened in
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      if path.hasSuffix(VFSByFileName.refusedFromItsFourthOpen),
        VFSByFileName.countAnOpenOfTheRefused(path) > 3
      {
        // SQLite closes a file whose methods are set, though its open failed
        unsafe file?.pointee.pMethods = nil
        // as where the process may open no more files: the package tells a missing file by this number
        errno = EMFILE
        return SQLITE_CANTOPEN
      }
      let isActedOnAfterItToo = path.hasSuffix(VFSByFileName.actedOnAroundItsSecondOpen)
      var actAfterTheOpen: Act?
      if isActedOnAfterItToo || path.hasSuffix(VFSByFileName.actedOnBeforeItsSecondOpen)
        || path.hasSuffix(VFSByFileName.actedOnBeforeItsSecondOpenAndRefusesTheCopyOfItsLog),
        VFSByFileName.isSecondOpen(of: path), let act = VFSByFileName.takeAct(for: path)
      {
        if isActedOnAfterItToo { actAfterTheOpen = act }
        let answer = act()
        guard answer == SQLITE_OK else {
          unsafe file?.pointee.pMethods = nil
          return answer
        }
      }
      let isWithoutSharedMemory = path.hasSuffix(VFSByFileName.withoutSharedMemory)
      guard let vfs = unsafe isWithoutSharedMemory ? dotfile : posix,
        let open = unsafe vfs.pointee.xOpen
      else { return SQLITE_CANTOPEN }
      let code = unsafe open(vfs, name, file, flags, flagsOpened)
      if code == SQLITE_OK, let act = actAfterTheOpen {
        let answer = act()
        guard answer == SQLITE_OK else { return answer }
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItsLogIsOpen + "-wal"),
        let act = VFSByFileName.takeAct(for: path)
      {
        let answer = act()
        guard answer == SQLITE_OK else { return answer }
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.onFAT), let file = unsafe file,
        let methods = unsafe file.pointee.pMethods
      {
        var found = stat()
        if unsafe stat(path, &found) == 0, found.st_size == 0 {
          let written = unsafe methods.pointee.xWrite(file, "S", 1, 0)
          guard written == SQLITE_OK else { return written }
        }
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.deletedOnceOpened) {
        _ = unsafe unlink(path)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.behindALoopOnceOpened) {
        let folder = URL(filePath: path).deletingLastPathComponent().path
        _ = unsafe rename(folder, folder + "-moved")
        _ = unsafe symlink(folder, folder)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.refusesTheCopyOfItsLog),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        let refusing = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
        unsafe refusing.initialize(to: methods.pointee)
        unsafe refusing.pointee.xWrite = { _, _, _, _ in SQLITE_FULL }
        unsafe file.pointee.pMethods = unsafe UnsafePointer(refusing)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.notedLog + "-wal"), let file = unsafe file
      {
        unsafe file.pointee.pMethods = unsafe notingMethods(as: file.pointee.pMethods)
      }
      if code == SQLITE_OK, path.contains("/" + VFSByFileName.watchedStart), let file = unsafe file,
        let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe watchingMethods(as: methods)
        VFSByFileName.noteAMoment(after: "the open of", of: path)
      }
      if code == SQLITE_OK,
        path.hasSuffix(VFSByFileName.actedOnAroundTheQuestionsWhetherItMoved)
          || path.hasSuffix(VFSByFileName.actedOnAroundTheFirstQuestionWhetherItMoved),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingAroundTheQuestionsWhetherItMoved(
          as: methods)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItIsInWAL),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingOnceItIsInWAL(as: methods)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItsSharedMemoryIsOpen),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingOnceItsSharedMemoryIsOpen(as: methods)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItHoldsTheWriteLock),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingOnceItHoldsTheWriteLock(as: methods)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItsSizeIsAsked),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingOnceItsSizeIsAsked(as: methods)
      }
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnAtEachPragma),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingAtEachPragma(as: methods)
        if path.hasSuffix(VFSByFileName.actedOnOnceOpenedAndAtEachPragma) {
          let answer = VFSByFileName.actAtAPragma(path)
          guard answer == SQLITE_OK else { return answer }
        }
      }
      if code == SQLITE_OK,
        path.hasSuffix(VFSByFileName.actedOnBeforeTheSizeOfItsLogIsAsked + "-wal")
          || path.hasSuffix(VFSByFileName.actedOnBeforeItsSharedMemoryIsAskedForAgain),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods
      {
        VFSByFileName.forgetTheSharedMemory(of: UInt(bitPattern: file))
        VFSByFileName.watchedOpenFiles.withLock {
          $0[UInt(bitPattern: file)] = unsafe WatchedFile(path: path, methods: methods)
        }
        unsafe file.pointee.pMethods = unsafe methodsActingBeforeTheLogIsLookedAt(as: methods)
      }
      let isActedOnAtAWrite = path.hasSuffix(VFSByFileName.actedOnBeforeItsFirstWrite)
      if code == SQLITE_OK,
        isActedOnAtAWrite || path.hasSuffix(VFSByFileName.actedOnBeforeItsFirstLock),
        let file = unsafe file, let methods = unsafe file.pointee.pMethods,
        let act = VFSByFileName.takeAct(for: path)
      {
        VFSByFileName.actsByOpenFile.withLock {
          $0[UInt(bitPattern: file)] = unsafe ActOnFile(act: act, methods: methods)
        }
        unsafe file.pointee.pMethods =
          unsafe isActedOnAtAWrite
          ? methodsActingAtAWrite(as: methods) : actingMethods(as: methods)
      }
      return code
    }
    unsafe byName.pointee.xDelete = { _, name, syncsFolder in
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      if path.hasSuffix(VFSByFileName.firstStart + "-journal"),
        let journal = FileManager.default.contents(atPath: path),
        // its close drops the locks of this process on the file, which no other connection has open
        let file = FileManager.default.contents(atPath: String(path.dropLast("-journal".count)))
      {
        VFSByFileName.firstStarts.withLock {
          $0[folderName(path)] = FirstStart(file: file, journal: journal)
        }
      }
      guard let vfs = unsafe posix, let delete = unsafe vfs.pointee.xDelete else {
        return SQLITE_IOERR
      }
      let code = unsafe delete(vfs, name, syncsFolder)
      VFSByFileName.noteAMoment(after: "the deletion of", of: path)
      if code == SQLITE_OK, path.hasSuffix(VFSByFileName.actedOnOnceItIsInWAL + "-journal") {
        _ = VFSByFileName.foldersWhoseJournalIsDeleted.withLock { $0.insert(folderName(path)) }
      }
      return code
    }
    unsafe byName.pointee.xAccess = { _, name, question, answer in
      guard let vfs = unsafe posix, let ask = unsafe vfs.pointee.xAccess else {
        return SQLITE_IOERR
      }
      let path = unsafe name.map { unsafe String(cString: $0) } ?? ""
      func act(on acted: String) -> Int32 {
        guard question == SQLITE_ACCESS_EXISTS, path.hasSuffix(acted) else { return SQLITE_OK }
        return VFSByFileName.takeAct(for: path)?() ?? SQLITE_OK
      }
      let before = act(on: VFSByFileName.actedOnBeforeTheFirstLookAtTheFile)
      guard before == SQLITE_OK else { return before }
      let code = unsafe ask(vfs, name, question, answer)
      let after = act(on: VFSByFileName.actedOnAfterTheFirstLookAtTheFile)
      return after == SQLITE_OK ? code : after
    }
    return unsafe sqlite3_vfs_register(byName, 1) == SQLITE_OK
  }()
}

/// Where `notingMethods(as:)` keeps the methods it was given, for one connection alone.
nonisolated(unsafe) private let methodsNoted: UnsafeMutablePointer<sqlite3_io_methods> =
  .allocate(capacity: 1)

private func notingMethods(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  unsafe methodsNoted.initialize(to: methods.pointee)
  let noting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe noting.initialize(to: methods.pointee)
  unsafe noting.pointee.xTruncate = { file, size in
    VFSByFileName.askedOfTheLog.add("cut to \(size) bytes")
    return unsafe methodsNoted.pointee.xTruncate(file, size)
  }
  unsafe noting.pointee.xSync = { file, flags in
    VFSByFileName.askedOfTheLog.add("sync")
    return unsafe methodsNoted.pointee.xSync(file, flags)
  }
  return unsafe UnsafePointer(noting)
}

/// `methods`, but for the calls that change a file, each noted by `VFSByFileName.noteAMoment(after:of:)` once it is done.
private func watchingMethods(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let watching = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe watching.initialize(to: methods.pointee)
  unsafe watching.pointee.xWrite = { file, bytes, count, offset in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let code = unsafe watched.methods.pointee.xWrite(file, bytes, count, offset)
    VFSByFileName.noteAMoment(after: "a write to", of: watched.path)
    return code
  }
  unsafe watching.pointee.xTruncate = { file, size in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let code = unsafe watched.methods.pointee.xTruncate(file, size)
    VFSByFileName.noteAMoment(after: "a cut of", of: watched.path)
    return code
  }
  return unsafe UnsafePointer(watching)
}

/// `methods`, but for the question whether the file was moved, around which an act of `VFSByFileName.once(in:_:)` is run.
private func methodsActingAroundTheQuestionsWhetherItMoved(
  as methods: UnsafePointer<sqlite3_io_methods>
) -> UnsafePointer<sqlite3_io_methods> {
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xFileControl = { file, question, answer in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    guard question == SQLITE_FCNTL_HAS_MOVED else {
      return unsafe watched.methods.pointee.xFileControl(file, question, answer)
    }
    return VFSByFileName.aroundAQuestionWhetherItMoved(watched.path) {
      unsafe watched.methods.pointee.xFileControl(file, question, answer)
    }
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the word of a PRAGMA, before which an act of `VFSByFileName.once(in:_:)` is run.
private func methodsActingAtEachPragma(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xFileControl = { file, question, answer in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    if question == SQLITE_FCNTL_PRAGMA {
      let acted = VFSByFileName.actAtAPragma(watched.path)
      guard acted == SQLITE_OK else { return acted }
    }
    return unsafe watched.methods.pointee.xFileControl(file, question, answer)
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the first piece of the `-shm` file, after which an act of `VFSByFileName.once(in:_:)` is run: SQLite opens the
/// file as it asks for that.
private func methodsActingOnceItsSharedMemoryIsOpen(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xShmMap = { file, piece, size, isMade, memory in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let code = unsafe watched.methods.pointee.xShmMap(file, piece, size, isMade, memory)
    guard code == SQLITE_OK, let act = VFSByFileName.takeAct(for: watched.path) else { return code }
    return act()
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the write lock of the log, the first of the locks in the `-shm` file, after which an act of
/// `VFSByFileName.once(in:_:)` is run.
private func methodsActingOnceItHoldsTheWriteLock(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xShmLock = { file, first, count, flags in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let code = unsafe watched.methods.pointee.xShmLock(file, first, count, flags)
    guard code == SQLITE_OK, first == 0, flags == SQLITE_SHM_LOCK | SQLITE_SHM_EXCLUSIVE,
      let act = VFSByFileName.takeAct(for: watched.path)
    else { return code }
    return act()
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the file's size, after which an act of `VFSByFileName.once(in:_:)` is run.
private func methodsActingOnceItsSizeIsAsked(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xFileSize = { file, size in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let code = unsafe watched.methods.pointee.xFileSize(file, size)
    guard code == SQLITE_OK, let act = VFSByFileName.takeAct(for: watched.path) else { return code }
    return act()
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the size of a log, and for the first piece of the `-shm` file where it was asked for before: an act of
/// `VFSByFileName.once(in:_:)` is run before each.
private func methodsActingBeforeTheLogIsLookedAt(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xFileSize = { file, size in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    if watched.path.hasSuffix("-wal"), let act = VFSByFileName.takeAct(for: watched.path) {
      let answer = act()
      guard answer == SQLITE_OK else { return answer }
    }
    return unsafe watched.methods.pointee.xFileSize(file, size)
  }
  unsafe acting.pointee.xShmMap = { file, piece, size, isMade, memory in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    if piece == 0, VFSByFileName.isAskedForAgain(theSharedMemoryOf: UInt(bitPattern: file)),
      let act = VFSByFileName.takeAct(for: watched.path)
    {
      let answer = act()
      guard answer == SQLITE_OK else { return answer }
    }
    return unsafe watched.methods.pointee.xShmMap(file, piece, size, isMade, memory)
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the lock before which an act of `VFSByFileName.once(in:_:)` is run.
private func methodsActingOnceItIsInWAL(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xLock = { file, level in
    guard let watched = unsafe watched(file) else { return SQLITE_IOERR }
    let answer = VFSByFileName.actOnceItIsInWAL(watched.path)
    return answer == SQLITE_OK ? unsafe watched.methods.pointee.xLock(file, level) : answer
  }
  return unsafe UnsafePointer(acting)
}

private func watched(_ file: UnsafeMutablePointer<sqlite3_file>?) -> VFSByFileName.WatchedFile? {
  VFSByFileName.watchedOpenFiles.withLock { $0[UInt(bitPattern: file)] }
}

/// `methods`, but for the read and the lock at which an act of `VFSByFileName.once(in:_:)` is run.
private func actingMethods(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xRead = { file, buffer, count, offset in
    guard let file = unsafe file,
      let methods = unsafe VFSByFileName.actsByOpenFile.withLock({
        unsafe $0[UInt(bitPattern: file)]?.methods
      })
    else { return SQLITE_IOERR }
    let code = unsafe methods.pointee.xRead(file, buffer, count, offset)
    guard count == 16, offset == 0 else { return code }
    let answer = unsafe actOnce(on: file)
    return answer == SQLITE_OK ? code : answer
  }
  unsafe acting.pointee.xLock = { file, level in
    guard let file = unsafe file else { return SQLITE_IOERR }
    let answer = unsafe actOnce(on: file)
    return answer == SQLITE_OK ? unsafe file.pointee.pMethods.pointee.xLock(file, level) : answer
  }
  return unsafe UnsafePointer(acting)
}

/// `methods`, but for the write before which an act of `VFSByFileName.once(in:_:)` is run.
private func methodsActingAtAWrite(as methods: UnsafePointer<sqlite3_io_methods>)
  -> UnsafePointer<sqlite3_io_methods>
{
  let acting = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
  unsafe acting.initialize(to: methods.pointee)
  unsafe acting.pointee.xWrite = { file, bytes, count, offset in
    guard let file = unsafe file else { return SQLITE_IOERR }
    let answer = unsafe actOnce(on: file)
    return answer == SQLITE_OK
      ? unsafe file.pointee.pMethods.pointee.xWrite(file, bytes, count, offset) : answer
  }
  return unsafe UnsafePointer(acting)
}

/// The file has its own methods again before the act runs.
private func actOnce(on file: UnsafeMutablePointer<sqlite3_file>) -> Int32 {
  let taken = VFSByFileName.actsByOpenFile.withLock {
    $0.removeValue(forKey: UInt(bitPattern: file))
  }
  guard let taken else { return SQLITE_IOERR }
  unsafe file.pointee.pMethods = unsafe taken.methods
  return taken.act()
}

nonisolated(unsafe) private let posix: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix")
nonisolated(unsafe) private let dotfile: UnsafeMutablePointer<sqlite3_vfs>? =
  unsafe sqlite3_vfs_find("unix-dotfile")

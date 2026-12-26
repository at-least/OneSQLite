public import Dispatch
public import Foundation
public import OneSQLite
import Synchronization

public let packageRoot = URL(filePath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent()
  .deletingLastPathComponent()

public func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
  let folder = packageRoot.appending(path: ".build/test-scratch/\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await body(folder)
}

public func freshDatabase(_ folder: URL) async throws -> SQLiteDatabase {
  try await withTableT(
    SQLiteDatabase(path: folder.appending(path: "test.db").path, file: .mustBeNew))
}

/// For a database whose call is to wait for a lock until the test ends that wait: give `longerThanPatience`. An open that
/// names none waits ten seconds, and the call would be refused where one step of the test lasts longer.
public func freshDatabase(_ folder: URL, busyTimeout: Duration) async throws -> SQLiteDatabase {
  try await withTableT(
    SQLiteDatabase(
      path: folder.appending(path: "test.db").path, file: .mustBeNew, busyTimeout: busyTimeout))
}

private func withTableT(_ db: SQLiteDatabase) async throws -> SQLiteDatabase {
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"t\" (\"x\" INTEGER NOT NULL) STRICT")
  }
  return db
}

public func rowCountOfT(in db: SQLiteDatabase) async throws -> Int64 {
  try await db.read { tx in try tx.oneValue("SELECT count(*) FROM \"t\"") }
}

/// The numbers in the table of `freshDatabase(_:)`, read by an open of its own as `.mustExist`, which is closed again.
public func rows(ofDatabaseAt path: String) async throws -> [Int64] {
  let db = try SQLiteDatabase(path: path, file: .mustExist)
  let rows: [Int64] = try await db.read { tx in
    try tx.values("SELECT \"x\" FROM \"t\" ORDER BY \"x\"")
  }
  try await db.closeWithEveryFileThere()
  return rows
}

/// A statement that counts to 10,000,000,000, which takes some minutes on a fast machine and more than `patience` on any: a
/// limit that stops it only once the system gives its timer a turn, long after it passed, still finds it running. It ends by
/// itself all the same, so one that nothing stops blocks no thread for good.
public let longCount: SQL =
  "WITH RECURSIVE \"c\" (\"n\") AS (SELECT 1 UNION ALL SELECT \"n\" + 1 FROM \"c\" WHERE \"n\" < 10000000000) SELECT count(*) AS \"n\" FROM \"c\""

/// The one length that every wait of the tests goes by. It is there to end a wait for what never comes, and has to be longer
/// than anything that is only slow: other programs may load the machine with many times the work that it has processors for,
/// and a few short programs, one after the other, have then lasted longer than 20 seconds. A long one costs nothing in a
/// run that passes, as no test there waits to its end: one that has to see a wait run out gives a short time of its own.
public let patienceInSeconds = 120

/// The longest a wait of this file lasts before it throws `NeverHappened`.
public let patience = DispatchTimeInterval.seconds(patienceInSeconds)

/// In place of `patience` for a program whose own work is long, as a compiler that many others run beside.
public let patienceForLongWork = DispatchTimeInterval.seconds(2 * patienceInSeconds)

/// For the wait of a database that a test holds to be ended by something else: a caller told only at its end is, by
/// `patience`, one that is never told.
public let longerThanPatience = Duration.seconds(2 * patienceInSeconds)

/// For `.timeLimit(.minutes(_:))`: a wait that never ends says by `patience` what it waited for and where, before the limit
/// stops its test with neither.
public let testLimitInMinutes = (2 * patienceInSeconds + 59) / 60

public func waitFor(
  _ semaphore: DispatchSemaphore, awaiting event: String,
  file: String = #fileID, line: Int = #line
) throws {
  if semaphore.wait(timeout: .now() + patience) != .success {
    throw NeverHappened(event, file: file, line: line)
  }
}

public final class Latch: Sendable {
  private let entered = DispatchSemaphore(value: 0)
  private let released = DispatchSemaphore(value: 0)

  public init() {}

  public func hold(file: String = #fileID, line: Int = #line) throws {
    entered.signal()
    try waitFor(released, awaiting: "release() of the Latch held here", file: file, line: line)
  }

  public func waitEntered(file: String = #fileID, line: Int = #line) async throws {
    try await waitOffPool(
      for: entered, awaiting: "a call of hold() on this Latch", file: file, line: line)
  }

  public func release() { released.signal() }

  /// Waits for each of `latches` to be held, then releases them all, on one thread of its own: from the first hold to the
  /// release nothing waits for a turn on the tests' threads, however many latches there are. Released where one is never held
  /// too, so that the others do not keep their threads.
  public static func releaseOnceAllAreHeld(
    _ latches: [Latch], file: String = #fileID, line: Int = #line
  ) async throws {
    try await onAThreadOfItsOwn {
      defer { for latch in latches { latch.release() } }
      for latch in latches {
        try waitFor(
          latch.entered, awaiting: "a call of hold() on each of these Latches", file: file,
          line: line)
      }
    }
  }
}

/// Thrown by a wait whose time ran out before what it waited for. Carries its own file and line: a
/// test's thrown error is reported with no line of its own.
public struct NeverHappened: Error, CustomStringConvertible {
  public let event: String
  public let waited: DispatchTimeInterval
  public let file: String
  public let line: Int
  public init(
    _ event: String, waited: DispatchTimeInterval = patience, file: String = #fileID,
    line: Int = #line
  ) {
    self.event = event
    self.waited = waited
    self.file = file
    self.line = line
  }
  public var description: String {
    "the wait at \(file):\(line) waited \(waited) for \(event), which did not happen: the fix cannot be known from here; "
      + "look at the code that should make it happen, whether it ran, threw or is itself blocked"
  }
}

/// Thrown when a helper of this file cannot give what it is for. `description` is the whole of what it says.
public struct TestSupportFailure: Error, CustomStringConvertible {
  public let description: String
  public init(_ description: String) { self.description = description }
}

public func until(
  _ happened: () throws -> Bool, awaiting event: String, file: String = #fileID, line: Int = #line
) async throws {
  let deadline = DispatchTime.now() + patience
  while try !happened() {
    if DispatchTime.now() > deadline { throw NeverHappened(event, file: file, line: line) }
    await Task.yield()
  }
}

public func until(
  _ happened: () -> Bool, after step: () async throws -> Void,
  awaiting event: String, file: String = #fileID, line: Int = #line
) async throws {
  let deadline = DispatchTime.now() + patience
  while true {
    try await step()
    if happened() { return }
    if DispatchTime.now() > deadline { throw NeverHappened(event, file: file, line: line) }
    await Task.yield()
  }
}

extension SQLiteDatabase {
  /// `close()` in a test that has lost no file of the database, or has each back. One that has uses `closeGivingUpLostFiles()`.
  public func closeWithEveryFileThere(file: String = #fileID, line: Int = #line) async throws {
    let met = await close()
    guard met == .closed else {
      throw TestSupportFailure(
        "db.closeWithEveryFileThere() at \(file):\(line) met \(met), wanted .closed: where the test has lost a file of the database, call db.closeGivingUpLostFiles() there; else look for what took the file"
      )
    }
  }
}

public func untilCloseBegan(
  refusing call: () async throws -> Void, file: String = #fileID, line: Int = #line
) async throws {
  let refusals = Counter()
  try await until(
    { refusals.now > 0 },
    after: {
      do { try await call() } catch SQLiteError.closed { refusals.add() }
    },
    awaiting:
      "the call given to untilCloseBegan to throw SQLiteError.closed, as it does once close() began",
    file: file, line: line)
}

public func waitOffPool(
  for semaphore: DispatchSemaphore, awaiting event: String,
  file: String = #fileID, line: Int = #line
) async throws {
  try await onAThreadOfItsOwn { try waitFor(semaphore, awaiting: event, file: file, line: line) }
}

/// What `work` gives, run on a thread made for it: for work that holds its thread until something else happens. The tests
/// have one thread for each core among them all, on Linux the same that DispatchQueue.global() gives, and one held is
/// missing to every other test meanwhile.
public func onAThreadOfItsOwn<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws
  -> T
{
  try await withCheckedThrowingContinuation { continuation in
    Thread { continuation.resume(with: Result { try work() }) }.start()
  }
}

/// Runs the tasks started on it one at a time, each to its first wait, in the order started: without it no test could
/// say which of two tasks called first.
public final class CallOrder: TaskExecutor {
  private let queue = DispatchQueue(label: "calls in order")
  public init() {}

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }

  public func allCalled() async {
    await Task(executorPreference: self) {}.value
  }
}

/// How a read that was given a limit ended, and that limit.
public struct LimitedRead<T: Sendable>: Sendable {
  public let limit: Duration
  public let result: Result<T, any Error>
}

/// Calls `db.read(within:)` with a body that has to come to a point before its limit is over: there it calls `reached`, and what
/// the limit does after that is the test's to see. Where the limit had passed before, as where the system gave the thread of the
/// read no turn for so long, the read has shown nothing: it is made again, each time with twice the limit, until `patience` is
/// over. One that is told so before its limit has passed is given back as it ended. A read that has not ended by `patience` is one
/// that its limit does not stop.
public func limitedRead<T: Sendable>(
  of db: SQLiteDatabase, file: String = #fileID, line: Int = #line,
  _ body:
    @escaping @Sendable (SQLiteReadTx, _ limit: Duration, _ reached: () -> Void) throws -> T
) async throws -> LimitedRead<T> {
  let deadline = DispatchTime.now() + patience
  var next = Duration.seconds(1)
  while true {
    let limit = next
    let (reached, ended) = (Counter(), DispatchSemaphore(value: 0))
    let began = ContinuousClock.now
    let read = Task {
      defer { ended.signal() }
      return try await db.read(within: limit) { tx in try body(tx, limit, reached.add) }
    }
    try await waitOffPool(
      for: ended, awaiting: "the end of a db.read(within: \(limit))", file: file, line: line)
    let result = await read.result
    guard case .failure(SQLiteError.timedOut) = result, reached.now == 0,
      ContinuousClock.now - began >= limit
    else {
      return LimitedRead(limit: limit, result: result)
    }
    if DispatchTime.now() > deadline {
      throw NeverHappened(
        "the body of a db.read(within:) to come to where it calls reached() before its limit, the last of \(limit)",
        file: file, line: line)
    }
    next = limit * 2
  }
}

public final class Events: Sendable {
  private let all = Mutex<[String]>([])
  public init() {}
  public func add(_ event: String) { all.withLock { $0.append(event) } }
  public var list: [String] { all.withLock { $0 } }
}

public final class Counter: Sendable {
  private let value = Mutex(0)
  public init() {}
  public func add() { value.withLock { $0 += 1 } }
  public var now: Int { value.withLock { $0 } }
}

/// The paths of the files this process holds open. Throws where they cannot be listed, as an empty list would say that
/// none is open.
public func openPaths(file: String = #fileID, line: Int = #line) throws -> [String] {
  #if canImport(Darwin)
    return (0..<getdtablesize()).compactMap { descriptor in
      var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
      guard unsafe fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
      return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
  #else
    let folder = "/proc/self/fd/"
    let descriptors: [String]
    do {
      descriptors = try FileManager.default.contentsOfDirectory(atPath: folder)
    } catch {
      throw TestSupportFailure(
        "openPaths(), called at \(file):\(line), could not list \(folder): \(error); wanted one entry there for each file this process holds open: "
          + "the fix cannot be known from here; look whether /proc is mounted where the tests run, and how many files this process holds open"
      )
    }
    return descriptors.compactMap {
      // nil: a descriptor closed since the listing
      try? FileManager.default.destinationOfSymbolicLink(atPath: folder + $0)
    }
  #endif
}

public let textToForget = "a-text-to-forget-" + String(repeating: "q", count: 40)

public func family(_ folder: URL) async throws -> SQLiteDatabase {
  let db = try await freshDatabase(folder)
  try await db.write { tx in
    try tx.execute("CREATE TABLE \"parents\" (\"id\" INTEGER PRIMARY KEY) STRICT")
    try tx.execute(
      "CREATE TABLE \"children\" (\"id\" INTEGER PRIMARY KEY, \"parent\" INTEGER NOT NULL REFERENCES \"parents\"(\"id\") ON DELETE CASCADE) STRICT"
    )
    try tx.execute("INSERT INTO \"parents\" (\"id\") VALUES (1)")
    try tx.execute("INSERT INTO \"children\" (\"id\", \"parent\") VALUES (10, 1)")
  }
  return db
}

public func rebuildParents(_ tx: SQLiteWriteTx, copying: Bool) throws {
  try tx.execute(
    "CREATE TABLE \"parents_new\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT) STRICT")
  if copying {
    try tx.execute("INSERT INTO \"parents_new\" (\"id\") SELECT \"id\" FROM \"parents\"")
  }
  try tx.execute("DROP TABLE \"parents\"")
  try tx.execute("ALTER TABLE \"parents_new\" RENAME TO \"parents\"")
}

public func childIDs(in db: SQLiteDatabase) async throws -> [Int64] {
  try await db.read { tx in
    try tx.rows("SELECT \"id\" FROM \"children\" ORDER BY \"id\"").map { try $0["id"] }
  }
}

public struct GoldenDate: Sendable {
  public let date: Date
  public let text: String
  public let readBack: UInt64
}

public func goldenDates() throws -> [GoldenDate] {
  let file = "Tests/TestSupport/Goldens/grdb-dates.tsv"
  let restore =
    "restore it with git checkout HEAD -- \(file), or from the commit that last held it whole (git log -- \(file)), then run swift build --build-tests"
  guard let url = Bundle.module.url(forResource: "Goldens/grdb-dates", withExtension: "tsv") else {
    throw TestSupportFailure(
      "goldenDates() found no Goldens/grdb-dates.tsv in \(Bundle.module.bundlePath), wanted the copy the build makes of \(file): "
        + restore)
  }
  return try String(contentsOf: url, encoding: .utf8).split(
    separator: "\n", omittingEmptySubsequences: false
  ).enumerated().filter { !$0.element.isEmpty }.map { index, line in
    let fields = line.split(separator: "\t").map(String.init)
    guard fields.count == 3, let bits = UInt64(fields[0], radix: 16),
      let back = UInt64(fields[2], radix: 16)
    else {
      throw TestSupportFailure(
        "\(file):\(index + 1): found \"\(line)\", wanted three fields parted by tabs: a date's seconds since 2001 as the hexadecimal bits of a Double, "
          + "the text stored for it, and the bits of the date read back from that text: \(restore)")
    }
    return GoldenDate(
      date: Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)), text: fields[1],
      readBack: back)
  }
}

/// The path of what is there, with no link in it, as SQLite names the files of a database in that folder.
public func realPath(_ there: URL) throws -> String {
  guard let real = unsafe realpath(there.path, nil) else {
    throw TestSupportFailure(
      "realpath(\(there.path)) gave no path, errno \(errno), wanted that of a file or a folder that is there"
    )
  }
  defer { unsafe free(real) }
  return unsafe String(cString: real)
}

/// Where the log of a database whose file is at `path` stands or would stand, as SQLite names it.
public func logPath(besideFileAt path: String) throws -> String {
  try realPath(URL(filePath: path)) + "-wal"
}

/// What `body` gives on each reader of `db`, with a number of its own from 1 on: each is held until all have a read.
public func onEveryReader<T: Sendable>(
  of db: SQLiteDatabase, _ body: @escaping @Sendable (SQLiteReadTx, _ reader: Int) throws -> T
) async throws -> [T] {
  let latches = (0..<db.readerCount).map { _ in Latch() }
  let reads = latches.enumerated().map { n, latch in
    Task {
      try await db.read { tx in
        try latch.hold()
        return try body(tx, n + 1)
      }
    }
  }
  for latch in latches { try await latch.waitEntered() }
  for latch in latches { latch.release() }
  var values: [T] = []
  for read in reads { values.append(try await read.value) }
  return values
}

/// Runs `body` while `count` readers of `db` are held, each by a read of its own that has done `first`. Whichever way it ends, also
/// where a reader never came to be held, they are let go and their reads have ended before this returns or throws, so that a
/// caller may delete the folder. An error of `body` goes before one of theirs.
public func withReadersHeld<T>(
  _ count: Int, of db: SQLiteDatabase,
  eachAfter first: @escaping @Sendable (SQLiteReadTx) throws -> Void = { _ in },
  file: String = #fileID, line: Int = #line, _ body: () async throws -> T
) async throws -> T {
  let latches = (0..<count).map { _ in Latch() }
  let reads = latches.map { latch in
    Task {
      try await db.read { tx in
        try first(tx)
        try latch.hold(file: file, line: line)
      }
    }
  }
  func letGo() async -> [any Error] {
    for latch in latches { latch.release() }
    var errors: [any Error] = []
    for read in reads {
      if case .failure(let error) = await read.result { errors.append(error) }
    }
    return errors
  }
  do {
    for latch in latches { try await latch.waitEntered(file: file, line: line) }
  } catch {
    // that of `first`, where it threw, says why its reader was never held
    throw await letGo().first ?? error
  }
  let value: T
  do { value = try await body() } catch {
    _ = await letGo()
    throw error
  }
  if let error = await letGo().first { throw error }
  return value
}

public import OneSQLite

/// For a test: begins `call` as a task, and returns that task once the writer of `db` waits for a lock that another
/// connection holds. So a test of what a program does while a write waits, or of a write that is cancelled then, neither
/// sleeps nor guesses.
///
/// `call` is or leads to one of what `db`'s writer does: `write`, `writeWithoutForeignKeys`, `vacuum`, `emptyWriteAheadLog`. The
/// test takes the lock first, as by a `write` of a second `SQLiteDatabase` at the same path, whose body is held:
///
///     let write = try await callWaitingForALock(onTheWriterOf: db) { try await program.save(note) }
///     // … here the write waits …
///     endTheOtherWrite()
///     try await write.value
///
/// An `emptyWriteAheadLog` waits for reads of what is in the log too, those of `db` itself among them: one `db.read` whose body is
/// held is enough for it, after a write.
///
/// Throws `SQLiteTestingError` where `call` ends and has waited for none, and `CancellationError` where the test is cancelled,
/// which cancels `call` too. It returns also where the lock was given in the moment since. The first wait of the writer after
/// this was called is taken for that of `call`, so the test has no other write of `db` begin beside it. The calls of `db`'s writer
/// made before run first.
public func callWaitingForALock<T: Sendable>(
  onTheWriterOf db: SQLiteDatabase, _ call: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
  try await callWaitingForALock(on: .writer, of: db, call)
}

/// For a test: as `callWaitingForALock(onTheWriterOf:_:)`, for a call that a reader of `db` does: `read` or `writeCopy(to:)`.
///
/// Such a call waits for a lock in one case, where another program is reading the log of a killed one anew, and holds its locks
/// for that; no write makes a read wait. Every reader has to be told first, so the reads of `db` under way end before `call` begins:
/// a test that holds one meanwhile waits here for good.
public func callWaitingForALock<T: Sendable>(
  onAReaderOf db: SQLiteDatabase, _ call: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
  try await callWaitingForALock(on: .readers, of: db, call)
}

private func callWaitingForALock<T: Sendable>(
  on connections: SQLiteDatabase.Connections, of db: SQLiteDatabase,
  _ call: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
  // the first wait alone counts, and is kept where it came before it is asked for
  let (waits, told) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
  try await db.tellWaits(for: connections) { told.yield() }
  let task = Task {
    defer { told.finish() }
    return try await call()
  }
  for await _ in waits { return task }
  if Task.isCancelled {
    task.cancel()
    throw CancellationError()
  }
  let (asked, holder, other, calls) =
    connections == .writer
    ? (
      "onTheWriterOf",
      "another connection hold the lock before, and until this has returned (for an emptyWriteAheadLog() a read begun after a write does so too, one of the same database)",
      "onAReaderOf", "a read or a writeCopy(to:)"
    )
    : (
      "onAReaderOf", "another connection hold the lock before, and until this has returned",
      "onTheWriterOf", "a write, a vacuum() or an emptyWriteAheadLog()"
    )
  let end =
    switch await task.result {
    case .success: "It returned"
    case .failure(let error): "It threw: \(error)"
    }
  throw SQLiteTestingError(
    description:
      "the call given to callWaitingForALock(\(asked):) ended and waited for no lock: have \(holder); open the database with a busyTimeout above zero, where it is \(db.busyTimeout); and give \(calls) to callWaitingForALock(\(other):). \(end)"
  )
}

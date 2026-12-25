import OneSQLite

/// For a test: begins `call` as a task, and returns that task once a call of a `SQLiteDatabase` that is made in it waits for a
/// lock that another connection holds. So a test of what a program does while a write waits, or of a write that is cancelled
/// then, neither sleeps nor guesses. It needs no database, so a type of the program's own keeps its one private.
///
/// The test takes the lock first, as by a `write` of a second `SQLiteDatabase` at the same path, whose body is held:
///
///     let saving = try await callWaitingForALock { try await program.save(note) }
///     // … here the write of save(_:) waits …
///     endTheOtherWrite()
///     try await saving.value
///
/// What waits for what:
/// - `write`, `writeWithoutForeignKeys`, `vacuum` and `emptyWriteAheadLog` wait for a write of another connection.
/// - An `emptyWriteAheadLog` waits for reads of what is in the log too, those of the same `SQLiteDatabase` among them: one `db.read`
///   whose body is held is enough for it, after a write.
/// - `read` and `writeCopy(to:)` wait in one case, where another program is reading the log of a killed one anew, and holds its
///   locks for that. No write makes a read wait.
///
/// The wait is that of a call made in `call`, and no other's: one that waits beside it, of the same database too, is not taken for
/// it. A call that stands behind others of its database has its turn first, which is no wait for a lock, and this returns once
/// it waits itself.
///
/// Seen are the calls made in the task of `call` and in each that is begun there, by `async let`, a task group or `Task { … }`. Not
/// seen are a call made by `Task.detached`, one made by a task that began before, as one that serves a queue of the program's
/// own, one made in a callback that runs in no task, and the wait of an open, that of `executeWithoutSecureDelete` too. Nor is a
/// wait seen that begins once `call` has ended: a task that is begun inside it is awaited inside it.
///
/// Throws `SQLiteTestingError` where `call` ends and no call seen in it has waited: the words say how it ended, and whether a call
/// was seen at all. Throws `CancellationError` where the test is cancelled, which cancels `call` too. It returns also where the lock
/// was given in the moment since.
public func callWaitingForALock<T: Sendable>(
  _ call: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
  // of each the first alone counts, and is kept where it came before it is asked for
  let (waits, waited) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
  let (calls, called) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
  let listener = LockWaitListener(aCallIsMade: { called.yield() }, itWaits: { waited.yield() })
  let task = Task {
    defer {
      called.finish()
      waited.finish()
    }
    return try await LockWaitListener.$ofThisTask.withValue(listener) { try await call() }
  }
  for await _ in waits { return task }
  if Task.isCancelled {
    task.cancel()
    throw CancellationError()
  }
  let end =
    switch await task.result {
    case .success: "It returned"
    case .failure(let error): "It threw: \(error)"
    }
  for await _ in calls {
    throw SQLiteTestingError(
      description:
        "the call given to callWaitingForALock ended, and no call of a SQLiteDatabase seen in it waited for a lock: have another connection hold the lock before, and until this has returned (for an emptyWriteAheadLog() a read begun after a write does so too, one of the same database; no write makes a read wait), and open the database with a busyTimeout above zero, which db.busyTimeout reads. Not seen is the wait of a call made by Task.detached, or by a task that began before, as one that serves a queue of the program's own, nor of one that still runs as the call given ends, so await each inside it, nor that of an open. \(end)"
    )
  }
  throw SQLiteTestingError(
    description:
      "the call given to callWaitingForALock ended, and no call of a SQLiteDatabase was seen in it: have it await one that is made in its own task, or in a task begun inside it. Not seen is one made by Task.detached, or by a task that began before, as one that serves a queue of the program's own, nor one that still is to come as the call given ends, nor an open. \(end)"
  )
}

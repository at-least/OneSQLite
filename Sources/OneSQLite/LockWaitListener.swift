/// Who is told of the calls of a database that are made in the task where it is bound, or in one begun there, and of their waits
/// for another connection's lock: OneSQLiteTesting's `callWaitingForALock` alone binds one, so that every program has none.
package struct LockWaitListener: Sendable {
  @TaskLocal package static var ofThisTask: LockWaitListener?

  /// Called as a call of a database is made, in its caller's task.
  let aCallIsMade: @Sendable () -> Void
  /// Called from the thread of that call's connection, as the first pause that this very call makes for a lock begins.
  let itWaits: @Sendable () -> Void

  package init(
    aCallIsMade: @escaping @Sendable () -> Void, itWaits: @escaping @Sendable () -> Void
  ) {
    self.aCallIsMade = aCallIsMade
    self.itWaits = itWaits
  }
}

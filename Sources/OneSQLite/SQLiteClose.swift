/// What `db.close()` did. It is no error, as a `try` would only pass it on and the program end over it, and the compiler tells a call that
/// drops it.
public enum SQLiteClose: Hashable, Sendable {
  /// Nothing of the database is open here any more.
  case closed
  /// **The database is open as before, and nothing was copied or deleted**, as `db.lostFiles()` would say these of it: this program may be the last
  /// to have the rows. It does not end, and goes by README's "Watch the files of an open database". Once that has saved the rows,
  /// `db.closeGivingUpLostFiles()` closes it.
  case stillOpen(lostFiles: [SQLiteLostFile])
  /// The database is open as before too, as the system did not say whether a file is lost: the error is what `db.lostFiles()` threw.
  /// Call `db.close()` again.
  case stillOpenAsTheLookFailed(SQLiteError)
}

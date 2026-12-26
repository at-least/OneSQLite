public import Foundation
public import OneSQLite

// README's "Tell a first start from a lost database" has this one, without the word `public`: FirstStartOfAnAppTests compares them.

/// Opens the database of an app, and makes it at the app's first start alone. `note` is a file outside the database that says that it
/// was made once: where that is there, no file or an empty one at `path` is a lost database, and is thrown.
public func openStore(at path: String, notedAt note: URL) async throws -> SQLiteDatabase {
  let wasMade: Bool
  // a note that is there and cannot be read is thrown: it is no first start
  do {
    _ = try Data(contentsOf: note)
    wasMade = true
  } catch CocoaError.fileReadNoSuchFile { wasMade = false }
  let db = try SQLiteDatabase(path: path, file: wasMade ? .mustExist : .madeIfMissing)
  if wasMade { return db }
  do {
    try await db.write { tx in
      let made: Int = try tx.oneValue("SELECT count(*) FROM \"sqlite_schema\"")
      if made > 0 { return }
      try tx.execute(
        "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"text\" TEXT NOT NULL) STRICT")
    }
    // once the write has returned, and not before: a note of a database that was never made tells a loss at each start
    try Data().write(to: note)
  } catch {
    try await db.closeWithEveryFileThere()
    throw error
  }
  return db
}

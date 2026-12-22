import Foundation
public import OneSQLite

/// For a test: the names of the database's files whose bytes hold `text`, of the file at `path` and of its `-wal`,
/// `-shm` and `-journal` beside it. None: a program that reads the files finds the text in none of them.
///
/// It looks for the UTF-8 of `text` in one piece, and SQLite writes a row too long for its page in several: look for some
/// words that stand at the start of the row's text, and first see them found before they are removed.
/// A full-text index (FTS5) keeps each word apart, and only the end of one that begins as the word before it: a text not
/// found may still have its words there, unless the index was told `secure-delete` or `optimize`.
///
/// Not for a program: a process that reads a file and closes it gives up the locks its own SQLite holds on that file, so
/// no other process may have the database open.
public func filesHolding(_ text: String, ofDatabaseAt path: String) throws -> [String] {
  guard !text.isEmpty else {
    throw SQLiteTestingError(
      description:
        "filesHolding(_:ofDatabaseAt:) was given an empty text, which no search finds: give the words to look for"
    )
  }
  guard FileManager.default.fileExists(atPath: path) else {
    throw SQLiteTestingError(
      description:
        "filesHolding(_:ofDatabaseAt:) found no file at `\(path)`: give the path the database was opened with"
    )
  }
  return try ["", "-wal", "-shm", "-journal"].map { URL(filePath: path + $0) }.filter { file in
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    return try Data(contentsOf: file).range(of: Data(text.utf8)) != nil
  }.map(\.lastPathComponent)
}

/// For a test: runs one statement on the database at `path`, in a transaction of its own, as a program does whose SQLite
/// overwrites nothing it removes (`secure_delete` off, SQLite's own default). A text that a DELETE or an UPDATE removes so
/// stays in the free space of the file, which `db.vacuum()` and then `db.emptyWriteAheadLog()` take it out of.
///
/// The database may be open in this process. Returns the count of rows the statement changed, as `tx.execute` does.
@discardableResult
public func executeWithoutSecureDelete(_ sql: SQL, onDatabaseAt path: String) throws(SQLiteError)
  -> Int
{
  try SQLiteDatabase.execute(sql, withoutSecureDeleteOnDatabaseAt: path)
}

@available(
  *, unavailable,
  message:
    "SQL is a string literal at the call, each value written in it as \\(value): a statement kept in a constant is declared `let q: SQL = \"…\"`, and a part shared by several is joined with \\(sql:)"
)
@discardableResult
public func executeWithoutSecureDelete(_ sql: String, onDatabaseAt path: String)
  throws(SQLiteError) -> Int
{
  fatalError("unavailable")
}

/// What a call of OneSQLiteTesting refuses. `description` is the whole of what it says.
public struct SQLiteTestingError: Error, CustomStringConvertible {
  public let description: String
}

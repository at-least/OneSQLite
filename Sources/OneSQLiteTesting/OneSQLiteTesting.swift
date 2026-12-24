import Foundation
public import OneSQLite

/// For a test: the names of the database's files whose bytes hold `text`, of the file that SQLite opens for `path` and of the
/// `-wal`, `-shm` and `-journal` beside it. None: a program that reads the files finds the text in none of them.
///
/// Where `path` is a link, SQLite keeps those three beside the file the link names, so that file and its three are searched,
/// and the names are theirs: `test.db-wal`, and not `link.db-wal`, for a `link.db` to `test.db`. So it is too for a path that
/// ends in `/` or holds a `..`, which SQLite takes off by the text. Of a name that is not UTF-8, which a link or the working
/// folder may lead to, the file is searched too, and the name returned has U+FFFD where its bytes are none.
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
  // C would end the path at a NUL, and search the file named by what stands before it
  guard !path.isEmpty, !path.utf8.contains(0), let file = FileLayer.resolved(path) else {
    throw SQLiteTestingError(
      description:
        "filesHolding(_:ofDatabaseAt:) was given the path \(path.debugDescription), of which SQLite makes the name of no file, as it is empty, holds a NUL or is too long, as a link on the way leads back to itself, as a folder on the way is a file or one this process may not search, or as the path is relative and the folder this process runs in was deleted: give the path the database was opened with, mend such a link, and let this process search the folders"
    )
  }
  let found = try ["", "-wal", "-shm", "-journal"].map { suffix in
    let path = Array(file.dropLast()) + suffix.utf8CString
    return (path: path, holdsIt: try fileHolds(Data(text.utf8), at: path))
  }
  guard found[0].holdsIt != nil else {
    throw SQLiteTestingError(
      description:
        "filesHolding(_:ofDatabaseAt:) found no file at `\(path)`: give the path the database was opened with"
    )
  }
  return found.filter { $0.holdsIt == true }.map {
    said($0.path.split(separator: CChar(UInt8(ascii: "/"))).last ?? [])
  }
}

/// How much of a file is read at a time, so that a search takes this much memory and a text more, whatever the file's size.
let bytesReadAtATime = 1 << 20

/// Nil where no file is. `path` is the bytes of the path and the 0 that ends them: a String, as Foundation takes it, would name
/// another file where they are not UTF-8.
private func fileHolds(_ text: Data, at path: [CChar]) throws -> Bool? {
  let descriptor = unsafe open(path, O_RDONLY | O_CLOEXEC)
  let reason = errno
  guard descriptor >= 0 else {
    if reason == ENOENT || reason == ENOTDIR { return nil }
    throw SQLiteTestingError(
      description:
        "filesHolding(_:ofDatabaseAt:) cannot open `\(said(path[...]))`: \(unsafe String(cString: strerror(reason))): mend what the system says there, so that this process can read the file"
    )
  }
  defer { close(descriptor) }
  var piece = [UInt8](repeating: 0, count: bytesReadAtATime)
  // the piece, after as many of the bytes before it as a text can have there that ends in it
  var searched = Data()
  while true {
    let count = unsafe read(descriptor, &piece, piece.count)
    let reason = errno
    if count == 0 { return false }
    if count < 0 {
      if reason == EINTR { continue }
      throw SQLiteTestingError(
        description:
          "filesHolding(_:ofDatabaseAt:) cannot read `\(said(path[...]))`: \(unsafe String(cString: strerror(reason))): a database's file and the three beside it are files on disk, so look at what is there"
      )
    }
    searched.append(contentsOf: piece[..<count])
    if searched.range(of: text) != nil { return true }
    searched = Data(searched.suffix(text.count - 1))
  }
}

private func said(_ path: ArraySlice<CChar>) -> String {
  String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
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

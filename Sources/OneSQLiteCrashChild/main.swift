import Foundation
import OneSQLite

// ends this process by SIGALRM after 600 seconds, should the test that started it not kill it: BoundTests holds that no test lasts so long
alarm(600)
func end(_ status: Int32, saying words: String) -> Never {
  FileHandle.standardError.write(Data("\(words)\n".utf8))
  exit(status)
}
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
  end(
    2,
    saying:
      "OneSQLiteCrashChild got \(arguments.count - 1) arguments, wanted one, the path of a database file to make where none is: run OneSQLiteCrashChild <path>"
  )
}
// an error that left this file would end the program by a trap, which the system may write a core file for
do {
  let db = try SQLiteDatabase(path: arguments[1], file: .mustBeNew)
  try await db.write { tx in
    try tx.execute(
      "CREATE TABLE \"t\" (\"id\" INTEGER PRIMARY KEY, \"mark\" TEXT NOT NULL, \"data\" BLOB NOT NULL) STRICT"
    )
    try tx.execute("INSERT INTO \"t\" (\"mark\", \"data\") VALUES ('committed', zeroblob(10))")
  }
  try await db.write { tx in
    for _ in 0..<200 {
      try tx.execute("INSERT INTO \"t\" (\"mark\", \"data\") VALUES ('half', randomblob(65536))")
    }
    FileHandle.standardOutput.write(Data("inside the second write transaction\n".utf8))
    while true { pause() }
  }
} catch {
  end(3, saying: "\(error)")
}

import Foundation
import OneSQLite
import OneSQLiteTesting

// ends this process by SIGALRM after 600 seconds, should the test that started it not kill it: BoundTests holds that no wait for it lasts so long
alarm(600)

func end(saying words: String) -> Never {
  FileHandle.standardError.write(Data("OneSQLiteMemoryChild \(words)\n".utf8))
  exit(2)
}

/// The most memory this process has had at one time, in kilobytes.
func highestMemory() throws -> Int {
  #if os(Linux)
    // not getrusage, which counts from the program that started this one
    let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
    guard let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmHWM:") }),
      let kilobytes = line.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
    else { end(saying: "found no line VmHWM with a number in /proc/self/status, wanted one") }
    return kilobytes
  #else
    var usage = rusage()
    guard unsafe getrusage(RUSAGE_SELF, &usage) == 0 else {
      end(saying: "got no answer to getrusage: \(unsafe String(cString: strerror(errno)))")
    }
    return usage.ru_maxrss / 1024
  #endif
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
  end(
    saying:
      "got \(arguments.count - 1) arguments, wanted two, how to read and the path of a database whose table t has the column data, or of any file for filesHolding: run OneSQLiteMemoryChild <rows|forEachRow|forEachRowReturned|writeCopy|filesHolding> <path>"
  )
}
if arguments[1] == "filesHolding" {
  let before = try highestMemory()
  let found = try filesHolding("a text that is not there", ofDatabaseAt: arguments[2])
  print("\(found.count) \(try highestMemory() - before)")
  exit(0)
}
let db = try SQLiteDatabase(path: arguments[2], file: .mustExist)
let all: SQL = "SELECT \"data\" FROM \"t\""
// what a first statement needs once is no part of what the rows cost
try await db.write { tx in _ = try tx.rows("SELECT \"data\" FROM \"t\" LIMIT 1") }
func copiedBytes() async throws -> Int {
  let copy = arguments[2] + ".copy"
  try await db.writeCopy(to: copy)
  return try FileManager.default.attributesOfItem(atPath: copy)[.size] as? Int ?? 0
}
let before = try highestMemory()
let bytes: Int =
  switch arguments[1] {
  case "rows":
    try await db.write { tx in
      try tx.rows(all).reduce(0) { $0 + (try $1["data"] as Data).count }
    }
  case "forEachRow":
    try await db.write { tx in
      var bytes = 0
      try tx.forEachRow(all) { row in bytes += (try row["data"] as Data).count }
      return bytes
    }
  case "forEachRowReturned":
    try await db.write { tx in
      var bytes = 0
      try tx.forEachRow("DELETE FROM \"t\" RETURNING \"data\"") { row in
        bytes += (try row["data"] as Data).count
      }
      return bytes
    }
  case "writeCopy":
    try await copiedBytes()
  default:
    end(
      saying:
        "got \(arguments[1]), wanted rows, forEachRow, forEachRowReturned, writeCopy or filesHolding"
    )
  }
print("\(bytes) \(try highestMemory() - before)")

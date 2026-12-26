import Foundation
import OneSQLite
import Testing

/// What befalls the files of a database while a program has it open.
enum FateOfTheFiles: String, CaseIterable, CustomTestStringConvertible {
  case fileDeleted = "the file was deleted"
  case logDeleted = "the log was deleted"
  case allDeleted = "the file, the log and the -shm file were deleted"
  case sharedMemoryDeleted = "the -shm file was deleted"
  case sharedMemoryReplaced = "another file was put in the -shm file's place"
  case renamed = "the file was renamed"
  case fileReplaced = "another file was put in the file's place"
  case logReplaced = "another file was put in the log's place"
  case emptied = "the file was emptied"
  case emptiedAndTheLogDeleted = "the file was emptied and the log deleted"
  var testDescription: String { rawValue }

  /// Returns what is lost by it.
  func befall(_ path: String) throws -> [SQLiteLostFile] {
    let (files, log) = (FileManager.default, path + "-wal")
    func replace(_ path: String) throws {
      try Data("another".utf8).write(to: URL(filePath: path + ".new"))
      try #require(unsafe rename(path + ".new", path) == 0)
    }
    switch self {
    case .fileDeleted:
      try files.removeItem(atPath: path)
      return [SQLiteLostFile(path: path, loss: .missing)]
    case .logDeleted:
      try files.removeItem(atPath: log)
      return [SQLiteLostFile(path: log, loss: .missing)]
    case .allDeleted:
      for end in ["", "-wal", "-shm"] { try files.removeItem(atPath: path + end) }
      return [
        SQLiteLostFile(path: path, loss: .missing), SQLiteLostFile(path: log, loss: .missing),
        SQLiteLostFile(path: path + "-shm", loss: .missing),
      ]
    case .sharedMemoryDeleted:
      try files.removeItem(atPath: path + "-shm")
      return [SQLiteLostFile(path: path + "-shm", loss: .missing)]
    case .sharedMemoryReplaced:
      try replace(path + "-shm")
      return [SQLiteLostFile(path: path + "-shm", loss: .replaced)]
    case .renamed:
      try files.moveItem(atPath: path, toPath: path + ".renamed")
      return [SQLiteLostFile(path: path, loss: .missing)]
    case .fileReplaced:
      try replace(path)
      return [SQLiteLostFile(path: path, loss: .replaced)]
    case .logReplaced:
      try replace(log)
      return [SQLiteLostFile(path: log, loss: .replaced)]
    case .emptied:
      try #require(unsafe truncate(path, 0) == 0)
      return [SQLiteLostFile(path: path, loss: .emptied)]
    case .emptiedAndTheLogDeleted:
      try #require(unsafe truncate(path, 0) == 0)
      try files.removeItem(atPath: log)
      return [
        SQLiteLostFile(path: path, loss: .emptied), SQLiteLostFile(path: log, loss: .missing),
      ]
    }
  }
}

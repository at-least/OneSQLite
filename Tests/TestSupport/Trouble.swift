public import OneSQLite

// README's "Show an error to a person" has these three, without the word `public`: TroubleTests compares them.

public enum Trouble {
  case filesChangedDuringTheOpen, lost, noDatabase, damaged, indexDoesNotFit, heldByAnother, disk
  case notOpened, other
}

/// The first kind that is so, in this order: an open whose files changed can have the code of another kind beside that.
public func trouble(of error: SQLiteError) -> Trouble {
  switch error {
  case .noFile, .emptyFile, .logWithoutDatabase: return .lost
  case .busy: return .heldByAnother
  case .cannotOpen(_, _, let failure), .failed(let failure), .cannotWriteCopy(_, let failure):
    if failure.filesChangedDuringTheOpen { return .filesChangedDuringTheOpen }
    if failure.isNotADatabase { return .noDatabase }
    if failure.extendedCode == 267 { return .indexDoesNotFit }
    // 522: the log or the file is shorter than it has to be, as where something deleted, moved or cut it
    if failure.isCorrupt || failure.extendedCode == 522 { return .damaged }
    switch failure.code {
    case 5, 15: return .heldByAnother
    // may not be written, failed as it was read or written, and full
    case 8, 10, 13: return .disk
    default:
      if case .cannotOpen = error { return .notOpened }
      return .other
    }
  default: return .other
  }
}

/// What a command or a server prints where its database is not opened, for whoever started it. `setting` is what they gave the path
/// by, and `newOne` the command that makes a database. Nil: the error's own words are printed.
public func words(of error: SQLiteError, setting: String, newOne: String) -> String? {
  let found: String
  var ifNoneEverWas =
    " Only if no database ever was at this path: correct \(setting), or make one with \(newOne)."
  switch error {
  case .fileExists(let path):
    return "\(setting) names \(path), where something is already: name a path where nothing is."
  case .noFile(let path, _): found = "\(setting) names \(path), where no file is."
  case .emptyFile(let path, _): found = "\(setting) names \(path), where an empty file is."
  case .logWithoutDatabase(let path, _):
    found =
      "\(setting) names \(path), where a log (-wal) may hold the last writes of a lost database."
    ifNoneEverWas = ""
  default: return nil
  }
  guard let steps = error.addressOfTheSteps else { return nil }
  return
    "\(found) Delete nothing, make no file there, start nothing that opens this path, end nothing that may have the database open, and look at it with no other tool, before you have taken these steps: \(steps) .\(ifNoneEverWas)"
}

// Swift infers it of the enum in an app, which is not public
extension Trouble: Sendable {}

public import OneSQLite

// README's "Show an error to a person" has these two, without the word `public`: TroubleTests compares them.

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

// Swift infers it of the enum in an app, which is not public
extension Trouble: Sendable {}

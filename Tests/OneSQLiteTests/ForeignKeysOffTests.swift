import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite struct ForeignKeysOffTests {
  /// SQLite says nothing where it leaves them enforced, and does so inside a transaction. The DROP of a table that others
  /// refer to then deletes their rows, which `theSameRebuildInAnOrdinaryWriteDeletesTheChildren` shows.
  @Test func foreignKeysThatStayEnforcedStopTheProgramBeforeABodyThatCountsOnThemBeingOff()
    async throws
  {
    try await withScratch { folder in
      let path = folder.appending(path: "keys.db").path
      let stopped = try await #require(
        processExitsWith: .failure, observing: [\.standardErrorContent]
      ) { [path = path as String] in
        let connection = try Connection(
          writing: path, file: .mustBeNew, busyTimeout: .seconds(1))
        try connection.control("BEGIN IMMEDIATE", during: .beginWrite)
        try connection.stopEnforcingForeignKeys()
      }
      let said = String(decoding: stopped.standardErrorContent, as: UTF8.self)
      #expect(
        said.contains(
          "PRAGMA foreign_keys answers 1 after it was set OFF, wanted 0: stopped here, before its body ran"
        ), "it says: \(said)")
    }
  }
}

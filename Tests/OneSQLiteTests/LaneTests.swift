import Foundation
import TestSupport
import Testing

@testable import OneSQLite

@Suite(.timeLimit(.minutes(testLimitInMinutes))) struct LaneTests {
  private func connections(_ count: Int, in folder: URL) throws -> [Connection] {
    let path = folder.appending(path: "test.db").path
    return try (0..<count).map { _ in
      try Connection(writing: path, file: .madeIfMissing, busyTimeout: .seconds(1))
    }
  }

  /// SQLite's connection is used by one thread at a time, and the compiler does not see a lane give the same one to two.
  @Test func callsThatRunSideBySideEachHaveAConnectionOfTheirOwn() async throws {
    try await withScratch { folder in
      let lane = Lane(try connections(4, in: folder))
      try lane.start(named: "sqlite test")
      let latches = (0..<4).map { _ in Latch() }
      let calls = latches.map { latch in
        Task {
          try await lane.perform { connection in
            try latch.hold()
            return ObjectIdentifier(connection)
          }
        }
      }
      for latch in latches { try await latch.waitEntered() }
      for latch in latches { latch.release() }
      var had: Set<ObjectIdentifier> = []
      for call in calls { had.insert(try await call.value) }
      #expect(had.count == 4, "four calls side by side ran on \(had.count) connections, want 4")
      await lane.closeAndWait()
    }
  }

  /// A lane whose open goes no further: its threads look for a connection as they are woken, and find none.
  @Test func theConnectionsTakenBackAreAllThereAndNoThreadHasOne() async throws {
    try await withScratch { folder in
      let lane = Lane(try connections(4, in: folder))
      try lane.start(named: "sqlite test")
      let back = lane.takeBack()
      #expect(Set(back.map(ObjectIdentifier.init)).count == 4)
      for connection in back {
        #expect(try connection.pragma("PRAGMA schema_version", during: .open) == "0")
        connection.close()
      }
      #expect(try openPaths().filter { $0.contains(folder.lastPathComponent) } == [])
    }
  }
}

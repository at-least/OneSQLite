import CSQLite
import Foundation
import TestSupport
import Testing

@testable import OneSQLite

// Apple's systems hold no process to RLIMIT_AS, and give a process of its own no other limit of its threads.
#if os(Linux)
  /// The names of this process's threads that a database started, as the system has them.
  private func connectionThreads() throws -> [String] {
    let folder = "/proc/self/task/"
    return try FileManager.default.contentsOfDirectory(atPath: folder).compactMap {
      // nil: a thread that ended since the listing
      try? String(contentsOfFile: folder + $0 + "/comm", encoding: .utf8)
    }.map { String($0.dropLast()) }.filter { $0.hasPrefix("sqlite ") }.sorted()
  }

  private let addressSpace = __rlimit_resource_t(RLIMIT_AS.rawValue)

  private func limitTheAddressSpace(toWhatItHasAnd megabytes: Int) -> Bool {
    var limit = rlimit()
    guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
      let pages = statm.split(separator: " ").first.flatMap({ rlim_t($0) }),
      unsafe getrlimit(addressSpace, &limit) == 0
    else { return false }
    limit.rlim_cur = pages * rlim_t(sysconf(Int32(_SC_PAGESIZE))) + rlim_t(megabytes) << 20
    return unsafe setrlimit(addressSpace, &limit) == 0
  }

  /// In a process of its own, whose address space is limited to what it has and `megabytes` more. A connection's thread asks
  /// for 8 MB of it for its stack: so the first is refused, or one after others have started. The limit is set in the middle
  /// of the open, once each connection has the database's file open, and the writer its log and `-shm` file: set before,
  /// whatever else took the room in this process had the system refuse SQLite the memory of the `-shm` file, and no thread.
  /// A limit of the count of threads (RLIMIT_NPROC) counts those of the user's other programs too, and binds no superuser.
  @Suite(.timeLimit(.minutes(testLimitInMinutes))) struct ThreadRefusedTests {
    @Test(arguments: [6, 14, 30])
    func anOpenThatTheSystemGivesNoThreadIsRefusedWithItsReasonAndLeavesNothingOpen(
      _ megabytes: Int
    ) async throws {
      try await withScratch { folder in
        let path = folder.appending(path: VFSByFileName.actedOnAroundTheQuestionsWhetherItMoved)
          .path
        let name = folder.lastPathComponent
        await #expect(processExitsWith: .success) {
          [path = path as String, folder = name as String, megabytes = megabytes as Int] in
          try requireVFSByFileName()
          let acts = Counter()
          VFSByFileName.once(in: URL(filePath: path).deletingLastPathComponent()) {
            acts.add()
            return acts.now == 1 || limitTheAddressSpace(toWhatItHasAnd: megabytes)
              ? SQLITE_OK : SQLITE_IOERR
          }
          let refused = #expect(throws: SQLiteError.self) {
            _ = try SQLiteDatabase(path: path, file: .mustBeNew)
          }
          #expect(
            refused?.description
              == "cannot open `\(path)`: the system did not start one of the 5 threads that an open database has: Resource temporarily unavailable (errno 11): close the databases that are no longer used, end threads of this program, or raise what limits its threads or its address space (ulimit -u and ulimit -v, which a systemd service has as LimitNPROC and LimitAS, and its TasksMax)"
          )
          if case .cannotOpen(_, _, let failure) = refused {
            #expect(!failure.filesChangedDuringTheOpen)
          }
          // by its folder, as this process also has what tests beside this one had open when it was started
          let stillOpen = try openPaths().filter { $0.contains(folder) }
          #expect(stillOpen == [])
          try await until(
            { try connectionThreads().isEmpty },
            awaiting: "the end of the threads that had started before one was refused")
          // with its limit gone the same process opens it, and a write runs
          var limit = rlimit()
          try #require(unsafe getrlimit(addressSpace, &limit) == 0)
          limit.rlim_cur = limit.rlim_max
          try #require(unsafe setrlimit(addressSpace, &limit) == 0)
          let db = try SQLiteDatabase(path: path, file: .mustExist)
          let one: Int = try await db.write { tx in try tx.oneValue("SELECT 1") }
          #expect(one == 1)
          // each thread takes its name as it first runs, which the open does not wait for
          let all = (0..<4).map { "sqlite reader \($0)" } + ["sqlite writer 0"]
          try await until(
            { try connectionThreads() == all },
            awaiting: "the names of the 5 threads of an open database")
          try await db.closeWithEveryFileThere()
        }
      }
    }
  }
#endif

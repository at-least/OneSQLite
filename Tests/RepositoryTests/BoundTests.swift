import Foundation
import TestSupport
import Testing

#if !os(iOS)
  /// one-gate.json is no Swift, and the programs that tests start do not have TestSupport: neither can make its numbers from
  /// `patience`.
  @Suite struct BoundTests {
    private struct Gate: Decodable {
      struct Part: Decodable {
        let checks: [Run]
        let steps: [Run]
      }
      struct Run: Decodable {
        struct Tests: Decodable {}
        let check: String?
        let step: String?
        let tests: Tests?
        let stopsAfter: Int?
        enum CodingKeys: String, CodingKey {
          case check, step
          case tests = "swift-test"
          case stopsAfter = "stops-after"
        }
      }
      let parts: [Part]
    }

    @Test func theGateStopsNoTestsBeforeAWaitThatNeverEndsHasSaidSo() throws {
      let gate = try JSONDecoder().decode(
        Gate.self, from: Data(try text(of: "one-gate.json", in: packageRoot).utf8))
      let runs = gate.parts.flatMap { $0.checks + $0.steps }.filter { $0.tests != nil }
      try #require(!runs.isEmpty, "one-gate.json has no swift-test, which this test reads")
      let limit = testLimitInMinutes * 60
      for run in runs {
        let name = run.step ?? run.check ?? "without a name"
        let bound = try #require(
          run.stopsAfter,
          "one-gate.json: \(name) runs tests and has no stops-after: write one of more than \(limit) seconds"
        )
        #expect(
          bound > limit,
          "one-gate.json: \(name) is stopped after \(bound) seconds, and one test may last \(limit) (testLimitInMinutes of TestSupport): write a longer stops-after"
        )
      }
    }

    /// One that ends itself while its test still waits for it looks as one that a fault ended.
    @Test(arguments: ["OneSQLiteCrashChild", "OneSQLiteMemoryChild"])
    func aProgramThatEndsItselfDoesSoAfterItsTestHasGivenItUp(_ program: String) throws {
      let file = "Sources/\(program)/main.swift"
      let alarms = try text(of: file, in: packageRoot).matches(of: #/(?m)^alarm\(([0-9]+)\)$/#)
      let seconds = try #require(
        alarms.count == 1 ? alarms.first.flatMap { Int($0.1) } : nil,
        "\(file) has \(alarms.count) lines alarm(n), wanted one, as a program whose test was killed would stay for good"
      )
      let limit = testLimitInMinutes * 60
      #expect(
        seconds > limit,
        "\(file) ends itself after \(seconds) seconds, and its test may wait for \(limit) (testLimitInMinutes of TestSupport): write alarm(n) with more, there and in the comment above it"
      )
    }
  }
#endif

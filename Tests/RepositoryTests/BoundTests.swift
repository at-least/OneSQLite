import Foundation
import TestSupport
import Testing

#if !os(iOS)
  /// one-gate.json is no Swift and cannot make its numbers from `patience`.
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
  }
#endif

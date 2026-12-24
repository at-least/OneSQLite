import Testing

@testable import OneSQLite

@Suite struct FirstInFirstOutTests {
  @Test func elementsComeBackInTheOrderTheyCameAlsoWhereSomeAreTakenInBetween() {
    var queue = FirstInFirstOut<Int>()
    var taken: [Int?] = []
    queue.append(1)
    queue.append(2)
    queue.append(3)
    taken.append(queue.takeFirst())
    queue.append(4)
    for _ in 0..<3 { taken.append(queue.takeFirst()) }
    #expect(taken == [1, 2, 3, 4])
  }

  @Test func oneThatWasEmptiedGivesNoneAndThenWhatIsAppendedToIt() {
    var queue = FirstInFirstOut<Int>()
    #expect(queue.takeFirst() == nil)
    queue.append(1)
    #expect(queue.takeFirst() == 1)
    #expect(queue.takeFirst() == nil)
    queue.append(2)
    #expect(queue.takeFirst() == 2)
    #expect(queue.takeFirst() == nil)
  }

  /// What an element holds goes with it: a call that was run must not keep its body until the next one comes.
  @Test func anElementTakenIsHeldNoLonger() {
    final class Held {}
    var queue = FirstInFirstOut<Held>()
    weak var last: Held?
    do {
      let held = Held()
      last = held
      queue.append(held)
    }
    #expect(last != nil)
    _ = queue.takeFirst()
    #expect(last == nil)
    #expect(queue.takeFirst() == nil)
  }
}

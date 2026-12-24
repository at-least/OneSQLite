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

  @Test func aCopyThatIsAppendedToLeavesTheOneItCameFromAsItWas() {
    var queue = FirstInFirstOut<Int>()
    queue.append(1)
    var copy = queue
    copy.append(2)
    #expect(queue.takeFirst() == 1)
    #expect(queue.takeFirst() == nil)
    #expect(copy.takeFirst() == 1)
    #expect(copy.takeFirst() == 2)
  }

  /// Freed one inside another, a million elements take more stack than a thread has, and the program ends there. Nodes that
  /// hold each other do so unless the compiler sees the chain, as it does where the link is a plain `Node?`.
  @Test func aLongOneIsLetGoWithoutAStackThatGrowsWithIt() {
    var queue = FirstInFirstOut<Int>()
    for element in 0..<1_000_000 { queue.append(element) }
    #expect(queue.takeFirst() == 0)
    queue = FirstInFirstOut()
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

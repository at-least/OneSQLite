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

  /// A burst of waiting calls gives its memory back, and not only what the calls held.
  @Test func oneThatWasEmptiedHoldsNoMemory() {
    var queue = FirstInFirstOut<Int>()
    for element in 0..<10_000 { queue.append(element) }
    for _ in 0..<9_000 { _ = queue.takeFirst() }
    #expect(queue.places.capacity < 4_000, "1000 elements are left")
    while queue.takeFirst() != nil {}
    #expect(queue.places.capacity == 0)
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

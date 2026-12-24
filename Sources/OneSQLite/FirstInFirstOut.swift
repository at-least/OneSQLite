/// Elements given back in the order they came. Taking one moves no other but where the taken places are half of the array:
/// what is left moves to its front then, which is one move for each element taken since the last time. `removeFirst()` of an
/// Array moves all that follow at every call. It has no bound of its own: who appends says what bounds it.
struct FirstInFirstOut<Element> {
  /// Nil in the places before `front`, whose elements were taken.
  private var places: [Element?] = []
  private var front = 0

  mutating func append(_ element: Element) { places.append(element) }

  /// Nil where none is left.
  mutating func takeFirst() -> Element? {
    guard front < places.count else { return nil }
    let taken = places[front]
    places[front] = nil
    front += 1
    if front * 2 >= places.count {
      places.removeFirst(front)
      front = 0
    }
    return taken
  }
}

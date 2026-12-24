/// Elements given back in the order they came. Each stands in a node of its own, so that taking the first moves no other:
/// `removeFirst()` of an Array moves all that follow. It has no bound of its own: who appends says what bounds it.
struct FirstInFirstOut<Element> {
  private final class Node {
    let element: Element
    var next: Node?
    init(_ element: Element) { self.element = element }
  }

  private var first: Node?
  private var last: Node?

  mutating func append(_ element: Element) {
    let node = Node(element)
    if let last { last.next = node } else { first = node }
    last = node
  }

  /// Nil where none is left.
  mutating func takeFirst() -> Element? {
    guard let taken = first else { return nil }
    first = taken.next
    if first == nil { last = nil }
    return taken.element
  }
}

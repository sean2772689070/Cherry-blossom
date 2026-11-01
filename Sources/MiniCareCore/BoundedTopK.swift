/// A worst-first heap: O(log k) insertion, O(k) retained elements.
public struct BoundedTopK<Element> {
    private var heap: [Element] = []
    private let limit: Int
    private let preferred: (Element, Element) -> Bool
    public init(limit: Int, preferred: @escaping (Element, Element) -> Bool) {
        self.limit = max(0, limit); self.preferred = preferred
        heap.reserveCapacity(max(0, limit))
    }
    public var count: Int { heap.count }
    public var worst: Element? { heap.first }
    public mutating func insert(_ value: Element) {
        guard limit > 0 else { return }
        if heap.count < limit {
            heap.append(value); var index = heap.count - 1
            while index > 0 {
                let parent = (index - 1) / 2
                guard preferred(heap[parent], heap[index]) else { break }
                heap.swapAt(parent, index); index = parent
            }
        } else if preferred(value, heap[0]) {
            heap[0] = value; var index = 0
            while index * 2 + 1 < heap.count {
                var child = index * 2 + 1
                if child + 1 < heap.count && preferred(heap[child], heap[child + 1]) { child += 1 }
                guard preferred(heap[index], heap[child]) else { break }
                heap.swapAt(index, child); index = child
            }
        }
    }
    public func sorted() -> [Element] { heap.sorted(by: preferred) }
}

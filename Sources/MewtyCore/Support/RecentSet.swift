/// A set of limited size. Adding to a full one drops the element that was last added the longest ago.
struct RecentSet<Element: Hashable> {
    let capacity: Int
    private(set) var elements: Set<Element> = []
    private var oldestFirst: [Element] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    func contains(_ element: Element) -> Bool {
        elements.contains(element)
    }

    mutating func insert(_ element: Element) {
        if !elements.insert(element).inserted {
            oldestFirst.removeAll { $0 == element }
        }
        oldestFirst.append(element)
        if oldestFirst.count > capacity {
            elements.remove(oldestFirst.removeFirst())
        }
    }
}

extension RecentSet: Sendable where Element: Sendable {}

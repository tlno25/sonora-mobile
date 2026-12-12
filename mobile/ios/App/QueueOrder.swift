import Foundation

enum RepeatMode: Int, CaseIterable {
    case off, all, one

    var label: String {
        switch self {
        case .off: return "Repeat off"
        case .all: return "Repeat all"
        case .one: return "Repeat one"
        }
    }

    var next: RepeatMode { RepeatMode(rawValue: (rawValue + 1) % Self.allCases.count) ?? .off }
}

/// Keep the played prefix and current song stable when enabling shuffle.
enum QueueOrder {
    static func shuffled<T>(_ entries: [T], selected: Int, preservePrefix: Bool) -> ([T], Int) {
        guard entries.indices.contains(selected) else { return (entries, selected) }
        if preservePrefix {
            return (Array(entries[...selected]) + entries.dropFirst(selected + 1).shuffled(), selected)
        }
        var remaining = entries
        let current = remaining.remove(at: selected)
        return ([current] + remaining.shuffled(), 0)
    }

    static func nextIndex(index: Int, count: Int, repeatMode: RepeatMode, automatic: Bool) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        if automatic && repeatMode == .one { return index }
        if index + 1 < count { return index + 1 }
        return repeatMode == .all ? 0 : nil
    }
}

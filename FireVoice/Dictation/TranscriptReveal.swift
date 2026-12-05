import Foundation

struct TranscriptReveal {
    struct Word {
        let text: String
        let range: NSRange
        var start: TimeInterval

        func opacity(at time: TimeInterval) -> Double {
            let progress = min(1, max(0, (time - start) / 0.19))
            let remaining = 1 - progress
            return 1 - remaining * remaining * remaining
        }
    }

    private(set) var words: [Word] = []

    mutating func update(_ text: String, at time: TimeInterval) {
        var offset = 0
        var end = text.startIndex
        var next = text.split(whereSeparator: \.isWhitespace).map { part in
            offset += text[end..<part.startIndex].utf16.count
            let range = NSRange(location: offset, length: part.utf16.count)
            offset = NSMaxRange(range)
            end = part.endIndex
            return Word(text: String(part), range: range, start: time)
        }
        let common = min(words.count, next.count)
        var prefix = 0
        while prefix < common, words[prefix].text == next[prefix].text {
            next[prefix].start = words[prefix].start
            prefix += 1
        }
        var oldEnd = words.count
        var newEnd = next.count
        while oldEnd > prefix, newEnd > prefix, words[oldEnd - 1].text == next[newEnd - 1].text {
            oldEnd -= 1
            newEnd -= 1
            next[newEnd].start = words[oldEnd].start
        }
        reconcile(&next, oldRange: prefix..<oldEnd, newRange: prefix..<newEnd, at: time)
        words = next
    }

    private func reconcile(
        _ next: inout [Word], oldRange: Range<Int>, newRange: Range<Int>, at time: TimeInterval
    ) {
        var positions: [String: [Int]] = [:]
        for index in oldRange.reversed() {
            positions[words[index].text, default: []].append(index)
        }
        var matched = Set<Int>()
        var additions: [Int] = []
        for index in newRange {
            if let prior = positions[next[index].text]?.popLast() {
                next[index].start = words[prior].start
                matched.insert(prior)
            } else {
                additions.append(index)
            }
        }
        var stagger: TimeInterval = 0
        for index in additions {
            if oldRange.contains(index), !matched.contains(index),
                next[index].text.hasPrefix(words[index].text)
                    || words[index].text.hasPrefix(next[index].text)
            {
                next[index].start = words[index].start
            } else {
                next[index].start = time + stagger
                stagger = min(stagger + 0.035, 0.105)
            }
        }
    }
}

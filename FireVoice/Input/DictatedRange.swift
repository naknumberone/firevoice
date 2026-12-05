import Foundation

struct FieldState: Equatable {
    let value: String
    let range: NSRange

    func hasExactValue(_ text: String) -> Bool {
        value.utf16.elementsEqual(text.utf16)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range && lhs.hasExactValue(rhs.value)
    }
}

struct FieldEdit {
    let range: NSRange
    let replacement: String
    let after: FieldState
}

struct DictatedRange {
    private(set) var expected: FieldState
    private var owned: NSRange
    private let deferUntilFinal: Bool

    init(start: FieldState) {
        expected = start
        owned = start.range
        deferUntilFinal = owned.length > 0
    }

    mutating func edit(field: FieldState, text: String, final: Bool) -> FieldEdit? {
        guard field == expected, final || !deferUntilFinal,
            !(deferUntilFinal && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
            Range(owned, in: field.value) != nil
        else { return nil }

        let oldRange = owned
        let value = (field.value as NSString).replacingCharacters(in: oldRange, with: text)
        owned.length = text.utf16.count
        expected = FieldState(value: value, range: NSRange(location: NSMaxRange(owned), length: 0))
        return FieldEdit(range: oldRange, replacement: text, after: expected)
    }
}

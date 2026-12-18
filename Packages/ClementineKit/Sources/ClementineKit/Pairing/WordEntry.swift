/// The boxes a pairing code is typed into, one word to a box, and the box being typed in. Only
/// ASCII letters are kept, lower-cased; anything else between letters ends a word, so a space goes
/// to the next box, and pasting the whole code fills every box.
public struct WordEntry: Sendable, Equatable {
    public private(set) var slots: [String]
    public var focus: Int

    /// How many words are suggested at once.
    public static let maxSuggestions = 4

    /// No words yet, typing in the first box.
    public init() {
        slots = Array(repeating: "", count: RemoteKeys.pairingCodeWords)
        focus = 0
    }

    private var last: Int { slots.count - 1 }

    /// `text` is what box `index` holds now, as the keyboard left it.
    public mutating func typed(_ text: String, at index: Int) {
        let words = Self.splitWords(text)
        if words.count <= 1 {
            let word = words.first ?? ""
            slots[index] = word
            let ended = !word.isEmpty && !(text.last.map(Self.isASCIILetter) ?? true)
            focus = ended ? min(index + 1, last) : index
            return
        }
        // Pasted: the whole code fills every box, part of it the boxes from this one on.
        let start = words.count >= slots.count ? 0 : index
        for (offset, word) in words.prefix(slots.count - start).enumerated() {
            slots[start + offset] = word
        }
        focus = min(start + words.count, last)
    }

    /// `word` picked from the suggestions for box `index`: it goes in, and typing moves on.
    public mutating func picked(_ word: String, at index: Int) {
        slots[index] = word
        focus = min(index + 1, last)
    }

    /// The code to pair with, once every box holds one of `words`; nil until then.
    public func code(words: Set<String> = RemoteKeys.pairingWords) -> String? {
        RemoteKeys.canonicalPairingCode(slots.joined(separator: " "), words: words)
    }

    /// The `words` that start with what's in a box, in order, unless it's empty.
    public static func suggestions(for prefix: String, in words: [String]) -> [String] {
        guard !prefix.isEmpty else { return [] }
        return Array(words.lazy.filter { $0.hasPrefix(prefix) }.prefix(maxSuggestions))
    }

    /// The words pairing codes are made of, in order, to suggest from.
    public static let sortedPairingWords: [String] = RemoteKeys.pairingWords.sorted()

    private static func isASCIILetter(_ c: Character) -> Bool {
        c.isASCII && c.isLetter
    }

    private static func splitWords(_ text: String) -> [String] {
        var words: [String] = []
        var word = ""
        for c in text {
            if isASCIILetter(c) {
                word.append(Character(c.lowercased()))
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty {
            words.append(word)
        }
        return words
    }
}

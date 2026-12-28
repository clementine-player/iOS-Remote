import Foundation

/// What a name is sorted by, as Clementine sorts its library (LibraryModel::SortTextForArtist), so
/// both list it in the same order.
public enum SortName {
    /// [name] in lower case without punctuation, and with a leading "The", "A" or "An" moved to its
    /// end: "The Beatles" is with the Bs. Those with no name start with a space, so they're before
    /// the others, then Various artists.
    public static func key(for name: String) -> String {
        if name.isEmpty {
            return " unknown"
        }
        if name == BrowseItem.variousArtists {
            return " various"
        }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.lowercased().unicodeScalars.filter(isKept))
        // Trimmed, as what's left of "? and the Mysterians" starts with a space.
        let key = String(scalars).trimmingCharacters(in: .whitespaces)
        for article in ["the", "a", "an"] where key.hasPrefix(article + " ") {
            return key.dropFirst(article.count + 1).trimmingCharacters(in: .whitespaces) + ", " + article
        }
        return key
    }

    private static func isKept(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == " " || scalar == "_" {
            return true
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }
}

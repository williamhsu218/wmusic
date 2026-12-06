import Foundation
import Synchronization

/// Pinyin helpers for a library that holds Chinese titles and names.
///
/// The search index tokenises with SQLite's unicode61, which treats a run of
/// Chinese characters as one word, so "杰伦" never finds "周杰伦" and nothing
/// finds it by pinyin. Sorting with the system collation orders Chinese by
/// code point unless the Mac's language is Chinese. These helpers back the
/// pinyin search and the A to Z sort; they read macOS's own Mandarin to Latin
/// transform, so readings of rare polyphones follow the system's choice.
public enum ChineseText {
    // MARK: - Detection

    /// Whether `text` holds at least one Han character.
    public static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { Self.isHan($0) }
    }

    static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF, 0x20000 ... 0x2FA1F:
            true
        default:
            false
        }
    }

    // MARK: - Pinyin

    /// Lowercased, toneless syllables of `text`, one per Han character, with
    /// any Latin words kept as their own tokens: "Jay周杰伦" gives
    /// ["jay", "zhou", "jie", "lun"]. Cached: a large library repeats the same
    /// artist and album names, and each transform costs tens of microseconds.
    public static func pinyinSyllables(_ text: String) -> [String] {
        if let cached = Self.syllableCache.withLock({ $0[text] }) {
            return cached
        }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let syllables = (mutable as String).lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            .map(String.init)
        Self.syllableCache.withLock { cache in
            if cache.count >= Self.cacheLimit {
                cache.removeAll(keepingCapacity: true)
            }
            cache[text] = syllables
        }
        return syllables
    }

    /// The query as pinyin letters, or nil when it cannot be pinyin: it holds
    /// something other than ASCII letters and spaces, or fewer than two
    /// letters (one letter would match almost every Chinese name).
    public static func pinyinQuery(_ raw: String) -> String? {
        var letters = ""
        for character in raw {
            if character == " " { continue }
            guard character.isASCII, character.isLetter else { return nil }
            letters.append(contentsOf: character.lowercased())
        }
        return letters.count >= 2 ? letters : nil
    }

    /// Whether `query` (from `pinyinQuery`) spells part of `text` in pinyin,
    /// starting at any syllable: full syllables ("zhoujielun", "jielun"),
    /// initials ("zjl", "jl"), or a mix ("zhoujl"), with the last syllable
    /// allowed to be cut short ("zhoujiel"). Text without Han never matches;
    /// full-text search already covers it.
    public static func matchesPinyin(query: String, in text: String) -> Bool {
        guard !query.isEmpty, Self.containsHan(text) else { return false }
        let syllables = Self.pinyinSyllables(text).map { Array($0.utf8) }
        let letters = Array(query.utf8)
        for start in syllables.indices where Self.match(letters, 0, syllables, start) {
            return true
        }
        return false
    }

    /// Consumes `query[at...]` from `syllables[index...]`: each syllable either
    /// whole or by its first letter, the final one possibly by a prefix.
    private static func match(_ query: [UInt8], _ at: Int, _ syllables: [[UInt8]], _ index: Int) -> Bool {
        if at == query.count { return true }
        guard index < syllables.count else { return false }
        let syllable = syllables[index]
        guard let first = syllable.first, first == query[at] else { return false }
        // The rest of the query is a prefix of this syllable: done.
        let remaining = query.count - at
        if remaining <= syllable.count, Array(syllable.prefix(remaining)) == Array(query[at...]) {
            return true
        }
        // The whole syllable, then the next.
        if remaining > syllable.count, Array(query[at ..< at + syllable.count]) == syllable,
           Self.match(query, at + syllable.count, syllables, index + 1) {
            return true
        }
        // Its initial only, then the next.
        return syllable.count > 1 && Self.match(query, at + 1, syllables, index + 1)
    }

    // MARK: - Sorting

    /// The A to Z group `text` sorts under: its first letter, with a Chinese
    /// first character read as the initial of its pinyin, so 阿杜 files with
    /// Adele under A. Digits and symbols come first (0), as the system sort
    /// already put them; other scripts (kana, hangul) come after Z (27).
    public static func sortBucket(_ text: String) -> UInt8 {
        guard let scalar = text.unicodeScalars.first(where: { !$0.properties.isWhitespace }) else { return 0 }
        // Fast path for plain ASCII, the bulk of most libraries' names.
        switch scalar.value {
        case 0x41 ... 0x5A:
            return UInt8(scalar.value - 0x40)

        case 0x61 ... 0x7A:
            return UInt8(scalar.value - 0x60)

        case 0x00 ... 0x7F:
            return 0

        default:
            break
        }
        if Self.isHan(scalar) {
            let initial = Self.pinyinInitial(of: scalar)
            return initial.map { $0 - 96 } ?? 27 // "a" is 97
        }
        let folded = String(scalar).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        if let letter = folded.unicodeScalars.first, ("a" ... "z").contains(letter) {
            return UInt8(letter.value - 96)
        }
        if scalar.properties.isAlphabetic {
            return 27
        }
        return 0
    }

    /// Compares for an A to Z list: by `sortBucket`, then within a group with
    /// Chinese collation (pinyin order for Han), ignoring case and width and
    /// comparing digit runs as numbers, as the Finder-style sort did.
    public static func compareForSorting(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = Self.sortBucket(lhs)
        let right = Self.sortBucket(rhs)
        if left != right {
            return left < right ? .orderedAscending : .orderedDescending
        }
        return lhs.compare(
            rhs,
            options: [.caseInsensitive, .numeric, .widthInsensitive],
            range: nil,
            locale: Self.collationLocale
        )
    }

    private static func pinyinInitial(of scalar: Unicode.Scalar) -> UInt8? {
        if let cached = Self.initialCache.withLock({ $0[scalar] }) {
            return cached
        }
        let initial = Self.pinyinSyllables(String(scalar)).first?.utf8.first.flatMap { byte -> UInt8? in
            (97 ... 122).contains(byte) ? byte : nil
        }
        Self.initialCache.withLock { $0[scalar] = initial }
        return initial
    }

    // MARK: - Storage

    private static let collationLocale = Locale(identifier: "zh-Hans")
    /// Bounded so a very large library cannot grow it without end; a full
    /// cache is dropped and refilled as names are seen again.
    private static let cacheLimit = 200_000
    private static let syllableCache = Mutex<[String: [String]]>([:])
    private static let initialCache = Mutex<[Unicode.Scalar: UInt8?]>([:])
}

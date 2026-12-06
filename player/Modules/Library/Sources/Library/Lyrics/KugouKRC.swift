import Foundation
import Metadata

/// Kugou's KRC lyric format: per-word timing, and often a translation, in an
/// obfuscated, compressed payload.
///
/// The download's base64 content starts with the four bytes `krc1`; the rest
/// is XOR-ed with a fixed 16-byte key and then zlib-compressed. The text has
/// one timed line per lyric line:
///
///     [29269,2884]<0,354,0>故<354,401,0>事
///
/// where the bracket holds the line's start and length in milliseconds and
/// each `<offset,length,0>` is a word's start relative to the line. A
/// `[language:…]` tag holds base64 JSON whose type-1 entry is a translation,
/// one entry per timed line.
enum KugouKRC {
    private static let key: [UInt8] = [
        0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
        0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69,
    ]

    /// The KRC text inside a download's base64 `content`, or nil when it is
    /// not a KRC payload.
    static func decode(base64 content: String) -> String? {
        guard let raw = Data(base64Encoded: content), raw.count > 6,
              raw.prefix(4) == Data("krc1".utf8) else { return nil }
        var bytes = [UInt8](raw.dropFirst(4))
        for index in bytes.indices {
            bytes[index] ^= Self.key[index % Self.key.count]
        }
        // zlib stream: a two-byte header, raw DEFLATE, a four-byte checksum.
        // Apple's zlib codec reads the raw DEFLATE part only.
        guard bytes.count > 6, bytes[0] == 0x78 else { return nil }
        let deflate = Data(bytes[2 ..< bytes.count - 4])
        do {
            let inflated = try (deflate as NSData).decompressed(using: .zlib) as Data
            guard var text = String(data: inflated, encoding: .utf8) else { return nil }
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
            return text
        } catch {
            return nil
        }
    }

    /// The lyrics in KRC `text`, with word timings and any translation, or nil
    /// when it holds no timed lines.
    static func document(from text: String) -> LyricsDocument? {
        var offsetMS = 0
        var translations: [String] = []
        var lines: [LyricsDocument.LyricsLine] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[offset:") {
                offsetMS = Int(line.dropFirst(8).dropLast().trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("[language:"), line.hasSuffix("]") {
                translations = Self.translations(fromLanguageTag: String(line.dropFirst(10).dropLast()))
            } else if let timed = Self.timedLine(line) {
                lines.append(timed)
            }
        }
        guard !lines.isEmpty else { return nil }
        // A translation entry per timed line, in order.
        if translations.count == lines.count {
            for index in lines.indices {
                let translation = translations[index].trimmingCharacters(in: .whitespaces)
                if !translation.isEmpty, translation != lines[index].text {
                    lines[index].translation = translation
                }
            }
        }
        lines.sort { $0.start < $1.start }
        for index in lines.indices.dropLast() {
            lines[index].end = lines[index + 1].start - 0.05
        }
        return .synced(lines: lines, offsetMS: offsetMS)
    }

    private nonisolated(unsafe) static let linePattern = #/^\[(\d+),(\d+)\](.*)$/#
    private nonisolated(unsafe) static let wordPattern = #/<(\d+),(\d+),\d+>([^<]*)/#

    private static func timedLine(_ line: String) -> LyricsDocument.LyricsLine? {
        guard let match = line.wholeMatch(of: Self.linePattern),
              let startMS = Int(match.output.1), let lengthMS = Int(match.output.2) else { return nil }
        let body = String(match.output.3)
        let start = TimeInterval(startMS) / 1000
        var words: [LyricsDocument.WordTime] = []
        for word in body.matches(of: Self.wordPattern) {
            guard let offset = Int(word.output.1), !word.output.3.isEmpty else { continue }
            words.append(LyricsDocument.WordTime(start: TimeInterval(startMS + offset) / 1000, word: String(word.output.3)))
        }
        let text = words.isEmpty ? body : words.map(\.word).joined()
        return LyricsDocument.LyricsLine(
            start: start,
            end: TimeInterval(startMS + lengthMS) / 1000,
            text: text.trimmingCharacters(in: .whitespaces),
            words: words.isEmpty ? nil : words
        )
    }

    private struct Language: Decodable {
        struct Content: Decodable {
            let type: Int
            let lyricContent: [[String]]?
        }

        let content: [Content]?
    }

    private static func translations(fromLanguageTag base64: String) -> [String] {
        guard let data = Data(base64Encoded: base64) else { return [] }
        do {
            let language = try JSONDecoder().decode(Language.self, from: data)
            let translation = language.content?.first { $0.type == 1 }
            return translation?.lyricContent?.map { $0.joined() } ?? []
        } catch {
            return []
        }
    }
}

/// Puts a separately fetched translation under the lines it belongs to.
enum LyricsTranslation {
    /// `document` with each line's translation taken from the line of
    /// `translation` nearest in time (within half a second). Lines already
    /// translated, blank lines and blank translations are left alone.
    static func attach(_ translation: LyricsDocument, to document: LyricsDocument) -> LyricsDocument {
        guard case var .synced(lines, offsetMS) = document,
              case let .synced(translated, _) = translation else { return document }
        let candidates = translated.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !candidates.isEmpty else { return document }
        var used = Set<Int>()
        for index in lines.indices where lines[index].translation == nil {
            let text = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let nearest = candidates.indices
                .filter { !used.contains($0) }
                .min { abs(candidates[$0].start - lines[index].start) < abs(candidates[$1].start - lines[index].start) }
            guard let match = nearest, abs(candidates[match].start - lines[index].start) <= 0.5,
                  candidates[match].text != lines[index].text else { continue }
            lines[index].translation = candidates[match].text
            used.insert(match)
        }
        return .synced(lines: lines, offsetMS: offsetMS)
    }
}

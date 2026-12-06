import Foundation

/// Repairs Chinese tag text that was written in GBK and read back as Latin-1.
///
/// Older Windows taggers stored Chinese titles as GBK bytes in ID3 frames
/// that declare Latin-1. Every reader then shows each byte as an accented
/// Latin letter: "周杰伦" arrives as "ÖÜ½ÜÂ×". Reading those characters back
/// as bytes and decoding them as GB18030 restores the original.
///
/// The check is strict, so real European text is never touched:
///
/// - the text holds only Latin-1 (or Windows-1252) characters, at least one
///   above ASCII, and no Chinese already;
/// - every byte above ASCII pairs into a GB2312 character (lead byte
///   A1 to F7, trail byte A1 to FE), the table these taggers wrote, so
///   "Björk", "Sigur Rós" or "Motörhead" fail at once;
/// - the result holds at least two Chinese characters, or one with no ASCII
///   letters around it, so a single accented pair in a Latin word
///   ("Canção") is left alone.
public enum TagTextRepair {
    /// The repaired text, or nil when `text` is not GBK mojibake.
    public static func repaired(_ text: String) -> String? {
        guard let bytes = Self.singleByteEncoding(of: text), bytes.contains(where: { $0 >= 0x80 }) else { return nil }
        guard Self.pairsAsGB2312(bytes) else { return nil }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        guard let decoded = String(data: Data(bytes), encoding: encoding) else { return nil }
        let hanCount = decoded.unicodeScalars.count(where: Self.isHan)
        let hasLatinLetters = decoded.unicodeScalars.contains { $0.isASCII && $0.properties.isAlphabetic }
        guard hanCount >= 2 || (hanCount == 1 && !hasLatinLetters) else { return nil }
        return decoded
    }

    /// `repaired(text)` when it applies, otherwise `text` unchanged.
    public static func repairing(_ text: String?) -> String? {
        guard let text else { return nil }
        return Self.repaired(text) ?? text
    }

    /// The bytes behind `text` if every character is one byte in Latin-1 or
    /// Windows-1252 (which some readers use for the same frames).
    private static func singleByteEncoding(of text: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar.value <= 0xFF {
                bytes.append(UInt8(scalar.value))
            } else if let byte = Self.windows1252[scalar.value] {
                bytes.append(byte)
            } else {
                return nil
            }
        }
        return bytes
    }

    /// Whether every byte above ASCII is half of a GB2312 double-byte character.
    private static func pairsAsGB2312(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index < bytes.count {
            let lead = bytes[index]
            if lead < 0x80 {
                index += 1
                continue
            }
            guard (0xA1 ... 0xF7).contains(lead), index + 1 < bytes.count,
                  (0xA1 ... 0xFE).contains(bytes[index + 1]) else { return false }
            index += 2
        }
        return true
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400 ... 0x4DBF).contains(scalar.value) || (0x4E00 ... 0x9FFF).contains(scalar.value)
    }

    /// The characters Windows-1252 puts at 0x80 to 0x9F, where Latin-1 has controls.
    private static let windows1252: [UInt32: UInt8] = [
        0x20AC: 0x80, 0x201A: 0x82, 0x0192: 0x83, 0x201E: 0x84, 0x2026: 0x85, 0x2020: 0x86, 0x2021: 0x87,
        0x02C6: 0x88, 0x2030: 0x89, 0x0160: 0x8A, 0x2039: 0x8B, 0x0152: 0x8C, 0x017D: 0x8E, 0x2018: 0x91,
        0x2019: 0x92, 0x201C: 0x93, 0x201D: 0x94, 0x2022: 0x95, 0x2013: 0x96, 0x2014: 0x97, 0x02DC: 0x98,
        0x2122: 0x99, 0x0161: 0x9A, 0x203A: 0x9B, 0x0153: 0x9C, 0x017E: 0x9E, 0x0178: 0x9F,
    ]
}

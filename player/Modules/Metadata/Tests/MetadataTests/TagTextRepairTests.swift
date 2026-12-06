import Foundation
import Testing
@testable import Metadata

@Suite("GBK tag mojibake repair")
struct TagTextRepairTests {
    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    /// What a Latin-1 reader shows for `text` saved as GBK bytes.
    private static func garbled(_ text: String, as encoding: String.Encoding = .isoLatin1) -> String {
        String(data: text.data(using: Self.gb18030)!, encoding: encoding)!
    }

    @Test("Chinese saved as GBK and read as Latin-1 comes back")
    func repairsLatin1() {
        #expect(Self.garbled("周杰伦") == "ÖÜ½ÜÂ×")
        for text in ["周杰伦", "晴天", "叶惠美", "Jay周杰伦", "七里香 (Live)", "爱"] {
            #expect(TagTextRepair.repaired(Self.garbled(text)) == text, "\(text)")
        }
    }

    @Test("Chinese read through Windows-1252 comes back too")
    func repairsWindows1252() {
        let text = "陈奕迅 浮夸"
        let garbled = Self.garbled(text, as: .windowsCP1252)
        #expect(TagTextRepair.repaired(garbled) == text)
    }

    @Test("European accents, plain ASCII and real Chinese stay as they are")
    func leavesRealText() {
        for text in ["Björk", "Sigur Rós", "Motörhead", "Beyoncé", "Canção", "Ações", "Café del Mar", "Hello", "周杰伦", "", "Ñandú"] {
            #expect(TagTextRepair.repaired(text) == nil, "\(text)")
        }
        #expect(TagTextRepair.repairing("Björk") == "Björk")
        #expect(TagTextRepair.repairing(nil) == nil)
    }

    @Test("A tag read from a file is repaired field by field")
    func readerRepairs() {
        var tags = TrackTags(title: Self.garbled("晴天"), artist: "Björk", album: Self.garbled("叶惠美"))
        tags.lyrics = "[00:01.00]" + Self.garbled("故事的小黄花")
        tags.extendedTags = ["ARTIST": [Self.garbled("周杰伦"), "Björk"]]
        TagReader.repairGarbledText(in: &tags)
        #expect(tags.extendedTags["ARTIST"] == ["周杰伦", "Björk"])
        #expect(tags.title == "晴天")
        #expect(tags.artist == "Björk")
        #expect(tags.album == "叶惠美")
        #expect(tags.lyrics == "[00:01.00]故事的小黄花")
    }
}

import Foundation
import GRDB
import Metadata
import Persistence
import Testing
@testable import Library

@Suite("Garbled Chinese tag repair")
struct GarbledTagRepairTests {
    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    private static func garbled(_ text: String) -> String {
        String(data: text.data(using: Self.gb18030)!, encoding: .isoLatin1)!
    }

    /// The sample MP3 with its tags replaced by an ID3v1 tag holding GBK
    /// bytes, as an old Windows tagger wrote them.
    private static func gbkTaggedMP3(in folder: URL) throws -> URL {
        let fixture = try #require(Bundle.module.url(forResource: "sample-library", withExtension: nil, subdirectory: "Fixtures"))
        var bytes = try [UInt8](Data(contentsOf: fixture.appendingPathComponent("Artist A/Album One/01 - First Track.mp3")))
        if bytes.starts(with: Array("ID3".utf8)) {
            let size = bytes[6 ..< 10].reduce(0) { ($0 << 7) | Int($1 & 0x7F) }
            let footer = bytes[5] & 0x10 != 0 ? 10 : 0
            bytes.removeFirst(10 + size + footer)
        }
        if bytes.count > 128, Array(bytes[(bytes.count - 128)...].prefix(3)) == Array("TAG".utf8) {
            bytes.removeLast(128)
        }
        func field(_ text: String, _ length: Int) -> [UInt8] {
            let data = [UInt8](text.data(using: Self.gb18030)!)
            return Array((data + [UInt8](repeating: 0, count: length)).prefix(length))
        }
        let tag = Array("TAG".utf8) + field("晴天", 30) + field("周杰伦", 30) + field("叶惠美", 30)
            + field("2003", 4) + field("", 30) + [255]
        let url = folder.appendingPathComponent("gbk.mp3")
        try Data(bytes + tag).write(to: url)
        return url
    }

    @Test("Reading a GBK tag gives the Chinese names")
    func readerRepairsGBK() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tags = try TagReader().read(from: Self.gbkTaggedMP3(in: folder))
        #expect(tags.title == "晴天")
        #expect(tags.artist == "周杰伦")
        #expect(tags.album == "叶惠美")
    }

    @Test("A garbled song already in the library is read again in place")
    func repairsExistingRow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = try Self.gbkTaggedMP3(in: folder)
        let db = try await Database(location: .inMemory)
        let scanner = LibraryScanner(database: db)
        _ = try await scanner.scanSingleFile(url: audio)
        let tracks = TrackRepository(database: db)
        let original = try #require(try await tracks.fetchAll().first)
        let id = try #require(original.id)

        // Make the row look the way an older WMusic imported it.
        let garbledArtist = try await ArtistRepository(database: db).insert(Artist(name: Self.garbled("周杰伦")))
        try await db.write { grdb in
            try grdb.execute(
                sql: "UPDATE tracks SET title = ?, artist_id = ?, play_count = 7 WHERE id = ?",
                arguments: [Self.garbled("晴天"), garbledArtist, id]
            )
        }
        #expect(try await tracks.latinTextCandidates().map(\.id) == [id])

        let summary = try await scanner.repairGarbledTags()
        #expect(summary == GarbledTagRepairSummary(repaired: 1, failed: 0))
        let fixed = try await tracks.fetch(id: id)
        #expect(fixed.title == "晴天")
        #expect(fixed.playCount == 7)
        let artists = try await ArtistRepository(database: db).fetchAll().map(\.name)
        #expect(artists.contains("周杰伦"))
        #expect(!artists.contains(Self.garbled("周杰伦")))
        #expect(try await tracks.latinTextCandidates().isEmpty)
    }

    @Test("European names with accents are not touched")
    func leavesAccents() async throws {
        let db = try await Database(location: .inMemory)
        let artist = try await ArtistRepository(database: db).insert(Artist(name: "Björk"))
        let now = Int64(Date().timeIntervalSince1970)
        _ = try await TrackRepository(database: db).insert(Track(
            fileURL: "file:///Music/missing.flac", fileFormat: "flac", title: "Jóga", artistID: artist, addedAt: now, updatedAt: now
        ))
        // A candidate by its letters, but not garbled, so nothing is rescanned.
        #expect(try await TrackRepository(database: db).latinTextCandidates().count == 1)
        let summary = try await LibraryScanner(database: db).repairGarbledTags()
        #expect(summary == GarbledTagRepairSummary(repaired: 0, failed: 0))
    }
}

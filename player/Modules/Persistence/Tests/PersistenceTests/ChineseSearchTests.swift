import Foundation
import Testing
@testable import Persistence

@Suite("Chinese text helpers")
struct ChineseTextTests {
    @Test("Pinyin matches full syllables, initials, a mix and a cut-short last syllable")
    func pinyinMatchForms() {
        for query in ["zhoujielun", "zjl", "jielun", "jl", "zhoujl", "zhoujiel", "zhou"] {
            #expect(ChineseText.matchesPinyin(query: query, in: "周杰伦"), "\(query)")
        }
    }

    @Test("Pinyin rejects letters that do not spell the name in order")
    func pinyinRejects() {
        for query in ["ljz", "zhoujielunx", "zjm", "hou"] {
            #expect(!ChineseText.matchesPinyin(query: query, in: "周杰伦"), "\(query)")
        }
    }

    @Test("Pinyin never matches text without Chinese characters")
    func pinyinNeedsHan() {
        #expect(!ChineseText.matchesPinyin(query: "jay", in: "Jay"))
        #expect(ChineseText.matchesPinyin(query: "qingtian", in: "Jay - 晴天"))
    }

    @Test("Only letters and spaces of two or more letters read as pinyin")
    func pinyinQueryShape() {
        #expect(ChineseText.pinyinQuery("Zhou Jie Lun") == "zhoujielun")
        #expect(ChineseText.pinyinQuery("z") == nil)
        #expect(ChineseText.pinyinQuery("1984") == nil)
        #expect(ChineseText.pinyinQuery("周杰伦") == nil)
    }

    @Test("A Chinese name files under the initial of its pinyin, next to Latin names")
    func sortBuckets() {
        #expect(ChineseText.sortBucket("阿杜") == ChineseText.sortBucket("Adele"))
        #expect(ChineseText.sortBucket("周杰伦") == ChineseText.sortBucket("Zappa"))
        #expect(ChineseText.sortBucket("Émilie") == ChineseText.sortBucket("Eagles"))
        #expect(ChineseText.sortBucket("1989") == 0)
        #expect(ChineseText.sortBucket("あいみょん") == 27)
    }

    @Test("A to Z order interleaves Chinese and Latin names by pinyin")
    func sortOrder() {
        let names = ["周杰伦", "Zappa", "Beyond", "阿杜", "陈奕迅", "Adele", "2Pac", "Track 10", "Track 9"]
        let sorted = names.sorted { ChineseText.compareForSorting($0, $1) == .orderedAscending }
        #expect(sorted.first == "2Pac")
        #expect(sorted.firstIndex(of: "阿杜")! < sorted.firstIndex(of: "Beyond")!)
        #expect(sorted.firstIndex(of: "Adele")! < sorted.firstIndex(of: "Beyond")!)
        #expect(sorted.firstIndex(of: "Beyond")! < sorted.firstIndex(of: "陈奕迅")!)
        #expect(sorted.firstIndex(of: "陈奕迅")! < sorted.firstIndex(of: "Track 9")!)
        #expect(sorted.firstIndex(of: "Track 9")! < sorted.firstIndex(of: "Track 10")!)
        #expect(Array(sorted.suffix(2)).contains("周杰伦"))
    }
}

@Suite("Chinese search")
struct ChineseSearchTests {
    private struct Library {
        let db: Database
        let tracks: TrackRepository
        let artists: ArtistRepository
        let albums: AlbumRepository
    }

    private func makeLibrary() async throws -> Library {
        let db = try await Database(location: .inMemory)
        let library = Library(
            db: db,
            tracks: TrackRepository(database: db),
            artists: ArtistRepository(database: db),
            albums: AlbumRepository(database: db)
        )
        let jay = try await library.artists.insert(Artist(name: "周杰伦"))
        let eason = try await library.artists.insert(Artist(name: "陈奕迅"))
        let queen = try await library.artists.insert(Artist(name: "Queen"))
        let yeHuiMei = try await library.albums.insert(Album(title: "叶惠美", albumArtistID: jay))
        let u87 = try await library.albums.insert(Album(title: "U87", albumArtistID: eason))
        let opera = try await library.albums.insert(Album(title: "A Night at the Opera", albumArtistID: queen))
        try await self.insert(library, "晴天", artist: jay, album: yeHuiMei)
        try await self.insert(library, "以父之名", artist: jay, album: yeHuiMei)
        try await self.insert(library, "浮夸", artist: eason, album: u87)
        try await self.insert(library, "Bohemian Rhapsody", artist: queen, album: opera)
        return library
    }

    private func insert(_ library: Library, _ title: String, artist: Int64, album: Int64) async throws {
        let now = Int64(Date().timeIntervalSince1970)
        _ = try await library.tracks.insert(Track(
            fileURL: "file:///Music/\(UUID().uuidString).flac",
            fileFormat: "flac",
            title: title,
            artistID: artist,
            albumID: album,
            addedAt: now,
            updatedAt: now
        ))
    }

    @Test("Part of a Chinese name finds its songs, artist and album")
    func substring() async throws {
        let library = try await self.makeLibrary()
        let songs = try await library.tracks.search(query: "杰伦").compactMap(\.title)
        #expect(Set(songs) == ["晴天", "以父之名"])
        #expect(try await library.artists.search(query: "奕迅").map(\.name) == ["陈奕迅"])
        #expect(try await library.albums.search(query: "惠美").map(\.title) == ["叶惠美"])
        #expect(try await library.albums.search(query: "杰伦").map(\.title) == ["叶惠美"])
    }

    @Test("Each Chinese word must match somewhere: artist plus song title")
    func multiWord() async throws {
        let library = try await self.makeLibrary()
        let hits = try await library.tracks.searchRich(query: "杰伦 晴")
        #expect(hits.map(\.track.title) == ["晴天"])
        #expect(hits.first?.artistName == "周杰伦")
    }

    @Test("Pinyin initials and syllables find Chinese songs, artists and albums")
    func pinyin() async throws {
        let library = try await self.makeLibrary()
        #expect(Set(try await library.tracks.search(query: "zjl").compactMap(\.title)) == ["晴天", "以父之名"])
        #expect(try await library.tracks.search(query: "qingtian").compactMap(\.title) == ["晴天"])
        #expect(try await library.tracks.search(query: "fk").compactMap(\.title) == ["浮夸"])
        #expect(try await library.artists.search(query: "cyx").map(\.name) == ["陈奕迅"])
        #expect(try await library.albums.search(query: "yhm").map(\.title) == ["叶惠美"])
    }

    @Test("Full-text results stay first and are not repeated")
    func fullTextFirst() async throws {
        let library = try await self.makeLibrary()
        let results = try await library.tracks.search(query: "bohemian")
        #expect(results.compactMap(\.title) == ["Bohemian Rhapsody"])
        let exact = try await library.tracks.search(query: "晴天")
        #expect(exact.compactMap(\.title) == ["晴天"])
    }

    @Test("LIKE wildcards in a Chinese query are literal")
    func wildcardsLiteral() async throws {
        let library = try await self.makeLibrary()
        // "天" only ends a title, so full-text prefix search cannot match;
        // a wildcard here would make the substring pass match everything.
        #expect(try await library.tracks.search(query: "天%").isEmpty)
        #expect(try await library.tracks.search(query: "_天").isEmpty)
    }
}

import AppKit
import Foundation
import Persistence
import Testing
@testable import UI

@Suite("Pinyin A to Z sort")
@MainActor
struct PinyinSortTests {
    private func row(_ id: Int64, title: String, artist: String) -> TrackRow {
        let now = Int64(Date().timeIntervalSince1970)
        let track = Track(
            id: id,
            fileURL: "file:///Music/\(id).flac",
            fileFormat: "flac",
            title: title,
            addedAt: now,
            updatedAt: now
        )
        return TrackRow(track: track, artistName: artist, albumName: "Album")
    }

    @Test("The artist column files Chinese names under their pinyin initial")
    func artistColumn() throws {
        let rows = [
            self.row(1, title: "晴天", artist: "周杰伦"),
            self.row(2, title: "Hello", artist: "Adele"),
            self.row(3, title: "浮夸", artist: "陈奕迅"),
            self.row(4, title: "海阔天空", artist: "Beyond"),
            self.row(5, title: "天黑黑", artist: "孙燕姿"),
        ]
        let comparator = try #require(TrackTable.comparator(from: NSSortDescriptor(key: "artistName", ascending: true)))
        #expect(rows.sorted(using: comparator).map(\.artistName) == ["Adele", "Beyond", "陈奕迅", "孙燕姿", "周杰伦"])
        let reversed = try #require(TrackTable.comparator(from: NSSortDescriptor(key: "artistName", ascending: false)))
        #expect(rows.sorted(using: reversed).map(\.artistName) == ["周杰伦", "孙燕姿", "陈奕迅", "Beyond", "Adele"])
    }

    @Test("A pinyin column still maps back to its header key")
    func roundTrip() throws {
        for key in ["title", "artistName", "albumName", "genre", "composer"] {
            for ascending in [true, false] {
                let comparator = try #require(TrackTable.comparator(from: NSSortDescriptor(key: key, ascending: ascending)))
                #expect(TrackTable.sortKey(for: comparator) == key)
            }
        }
    }

    @Test("Genres and composers sort the same way by name")
    func collectionLists() {
        let sorted = CollectionSort.apply(["流行", "Rock", "爵士", "Blues"], byName: true, counts: [:])
        #expect(sorted == ["Blues", "爵士", "流行", "Rock"])
    }
}

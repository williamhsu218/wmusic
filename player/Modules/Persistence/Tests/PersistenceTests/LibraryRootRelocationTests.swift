import Foundation
import Testing
@testable import Persistence

/// A NAS share remounted at a new path ("Music" becomes "Music-1") moves the
/// source folder and its songs in place, so their history stays with them.
@Suite("LibraryRootRepository - relocation")
struct LibraryRootRelocationTests {
    private func makeDB() async throws -> Database {
        try await Database(location: .inMemory)
    }

    private func url(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: false).absoluteString
    }

    private func track(_ path: String, title: String, playCount: Int = 0) -> Track {
        Track(
            fileURL: self.url(path), title: title, playCount: playCount,
            filePathDisplay: path, addedAt: 1, updatedAt: 1
        )
    }

    @Test("Songs under the root move to the new mount and keep their IDs and play counts")
    func movesSongsUnderRoot() async throws {
        let db = try await makeDB()
        let roots = LibraryRootRepository(database: db)
        let tracks = TrackRepository(database: db)
        let root = try await roots.upsert(LibraryRoot(
            path: "/Volumes/Music", bookmark: Data([1]), addedAt: 1, isInaccessible: true
        ))
        let rootID = try #require(root.id)
        let inside = try await tracks.upsert(self.track("/Volumes/Music/周杰伦/晴天 01.flac", title: "晴天", playCount: 12))
        let nested = try await tracks.upsert(self.track("/Volumes/Music/A/B/c.mp3", title: "C"))
        let sibling = try await tracks.upsert(self.track("/Volumes/Music Archive/x.mp3", title: "Sibling"))
        let elsewhere = try await tracks.upsert(self.track("/Users/me/Music/y.mp3", title: "Local"))

        let result = try await roots.relocate(rootID: rootID, to: "/Volumes/Music-1", bookmark: Data([2]))

        #expect(result == LibraryRootRelocation(movedTracks: 2, conflictingTracks: 0))
        let moved = try await tracks.fetch(id: inside)
        #expect(moved.fileURL == self.url("/Volumes/Music-1/周杰伦/晴天 01.flac"))
        #expect(moved.filePathDisplay == "/Volumes/Music-1/周杰伦/晴天 01.flac")
        #expect(moved.playCount == 12)
        #expect(try await tracks.fetch(id: nested).fileURL == self.url("/Volumes/Music-1/A/B/c.mp3"))
        #expect(try await tracks.fetch(id: sibling).fileURL == self.url("/Volumes/Music Archive/x.mp3"),
                "a folder that only shares the name prefix stays")
        #expect(try await tracks.fetch(id: elsewhere).fileURL == self.url("/Users/me/Music/y.mp3"))
        let updated = try await roots.fetch(id: rootID)
        #expect(updated.path == "/Volumes/Music-1")
        #expect(updated.bookmark == Data([2]))
        #expect(!updated.isInaccessible)
    }

    @Test("A song already imported from the new mount is a conflict and its old row stays")
    func conflictLeavesOldRow() async throws {
        let db = try await makeDB()
        let roots = LibraryRootRepository(database: db)
        let tracks = TrackRepository(database: db)
        let rootID = try #require(try await roots.upsert(LibraryRoot(
            path: "/Volumes/Music", bookmark: Data([1]), addedAt: 1
        )).id)
        let old = try await tracks.upsert(self.track("/Volumes/Music/song.mp3", title: "Old"))
        _ = try await tracks.upsert(self.track("/Volumes/Music-1/song.mp3", title: "Duplicate"))
        let other = try await tracks.upsert(self.track("/Volumes/Music/other.mp3", title: "Other"))

        let result = try await roots.relocate(rootID: rootID, to: "/Volumes/Music-1/", bookmark: Data([2]))

        #expect(result == LibraryRootRelocation(movedTracks: 1, conflictingTracks: 1))
        #expect(try await tracks.fetch(id: old).fileURL == self.url("/Volumes/Music/song.mp3"))
        #expect(try await tracks.fetch(id: other).fileURL == self.url("/Volumes/Music-1/other.mp3"))
        #expect(try await roots.fetch(id: rootID).path == "/Volumes/Music-1", "trailing slash trimmed")
    }

    @Test("Songs saved with a decomposed folder name move too")
    func decomposedSpellingMoves() async throws {
        let db = try await makeDB()
        let roots = LibraryRootRepository(database: db)
        let tracks = TrackRepository(database: db)
        let composed = "/Volumes/Música"
        let rootID = try #require(try await roots.upsert(LibraryRoot(
            path: composed, bookmark: Data([1]), addedAt: 1
        )).id)
        let decomposedPath = composed.decomposedStringWithCanonicalMapping + "/a.mp3"
        let id = try await tracks.upsert(self.track(decomposedPath, title: "A"))

        let result = try await roots.relocate(rootID: rootID, to: "/Volumes/Música-1", bookmark: Data([2]))

        #expect(result.movedTracks == 1)
        let moved = try await tracks.fetch(id: id).fileURL
        #expect(moved.hasPrefix(URL(fileURLWithPath: "/Volumes/Música-1", isDirectory: true).absoluteString))
    }

    @Test("A new path another source already uses changes nothing")
    func takenPathThrows() async throws {
        let db = try await makeDB()
        let roots = LibraryRootRepository(database: db)
        let tracks = TrackRepository(database: db)
        let rootID = try #require(try await roots.upsert(LibraryRoot(
            path: "/Volumes/Music", bookmark: Data([1]), addedAt: 1
        )).id)
        _ = try await roots.upsert(LibraryRoot(path: "/Volumes/Music-1", bookmark: Data([3]), addedAt: 2))
        let id = try await tracks.upsert(self.track("/Volumes/Music/song.mp3", title: "Song"))

        await #expect(throws: (any Error).self) {
            try await roots.relocate(rootID: rootID, to: "/Volumes/Music-1", bookmark: Data([2]))
        }
        #expect(try await roots.fetch(id: rootID).path == "/Volumes/Music")
        #expect(try await tracks.fetch(id: id).fileURL == self.url("/Volumes/Music/song.mp3"))
    }
}

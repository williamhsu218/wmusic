import AudioEngine
import Foundation
import Persistence
import Testing
@testable import Playback

@Suite("Restored file access")
struct RestoredFileAccessTests {
    @Test("restored queue recovers a renewed file grant from the library")
    func rehydratesFileBookmark() async throws {
        let db = try await Database(location: .inMemory)
        let repo = TrackRepository(database: db)
        let oldGrant = Data("old-file-grant".utf8)
        let freshGrant = Data("renewed-file-grant".utf8)
        let id = try await repo.insert(Track(
            fileURL: "file:///Volumes/QA/Music/song.wav", fileBookmark: oldGrant,
            fileSize: 100, fileMtime: 1, fileFormat: "wav", duration: 30, addedAt: 1, updatedAt: 1
        ))
        let item = QueueItem.make(from: try await repo.fetch(id: id))
        await QueuePersistence(database: db).saveImmediately(
            items: [item], currentIndex: 0, repeatMode: .all, shuffleState: .on(seed: 42)
        )
        try await repo.setFileBookmark(freshGrant, for: id)
        let player = QueuePlayer(engine: AudioEngine(), database: db)
        await player.waitUntilActivated()
        let restored = try #require(await player.queue.currentItem)
        #expect(restored.id == item.id)
        #expect(restored.bookmark == nil)
        #expect(await player.localBookmark(for: restored)?.data == freshGrant)
        #expect(await player.queue.repeatMode == .all)
        #expect(await player.queue.shuffleState == .on(seed: 42))
    }

    @Test("older queue can use its embedded grant when its library row is absent")
    func embeddedBookmarkFallback() async throws {
        let db = try await Database(location: .inMemory)
        let grant = Data("saved-file-grant".utf8)
        let item = QueueItem.make(from: Track(
            id: 900, fileURL: "file:///Volumes/QA/Music/song.wav", fileBookmark: grant,
            fileSize: 100, fileMtime: 1, fileFormat: "wav", duration: 30, addedAt: 1, updatedAt: 1
        ))
        await QueuePersistence(database: db).saveImmediately(
            items: [item], currentIndex: 0, repeatMode: .off, shuffleState: .off
        )
        let player = QueuePlayer(engine: AudioEngine(), database: db)
        await player.waitUntilActivated()
        let restored = try #require(await player.queue.currentItem)
        #expect(restored.bookmark == nil)
        #expect(await player.localBookmark(for: restored)?.data == grant)
    }

    @Test("file roots and folder roots match without accepting similarly named siblings", arguments: [
        ("/Volumes/QA/song.wav", "/Volumes/QA/song.wav", true),
        ("/Volumes/QA/Music", "/Volumes/QA/Music/song.wav", true),
        ("/Volumes/QA/Music/", "/Volumes/QA/Music/song.wav", true),
        ("/Volumes/QA/Music", "/Volumes/QA/Music2/song.wav", false),
        ("/Volumes/QA/song.wav", "/Volumes/QA/song.wav.bak", false),
        ("/", "/Volumes/QA/song.wav", true),
        ("", "/Volumes/QA/song.wav", false),
    ])
    func rootMatching(root: String, file: String, expected: Bool) {
        #expect(QueuePlayer.rootPath(root, contains: file) == expected)
    }

    @Test("a restored song opens at the path a rescan moved its NAS folder to")
    func currentFileURLFollowsRelocation() async throws {
        let db = try await Database(location: .inMemory)
        let repo = TrackRepository(database: db)
        let roots = LibraryRootRepository(database: db)
        let rootID = try #require(try await roots.upsert(LibraryRoot(
            path: "/Volumes/Music", bookmark: Data([1]), addedAt: 1
        )).id)
        let id = try await repo.insert(Track(
            fileURL: "file:///Volumes/Music/song.wav", fileSize: 100, fileMtime: 1,
            fileFormat: "wav", duration: 30, addedAt: 1, updatedAt: 1
        ))
        let item = QueueItem.make(from: try await repo.fetch(id: id))
        await QueuePersistence(database: db).saveImmediately(
            items: [item], currentIndex: 0, repeatMode: .off, shuffleState: .off
        )
        let player = QueuePlayer(engine: AudioEngine(), database: db)
        await player.waitUntilActivated()
        let restored = try #require(await player.queue.currentItem)

        try await roots.relocate(rootID: rootID, to: "/Volumes/Music-1", bookmark: Data([2]))

        #expect(restored.fileURL == "file:///Volumes/Music/song.wav", "the queue's copy is stale")
        #expect(await player.currentFileURL(for: restored) == "file:///Volumes/Music-1/song.wav")
    }

    @Test("a song whose row is gone keeps the queue's path")
    func currentFileURLWithoutRow() async throws {
        let db = try await Database(location: .inMemory)
        let item = QueueItem.make(from: Track(
            id: 901, fileURL: "file:///Volumes/QA/Music/gone.wav", fileSize: 100, fileMtime: 1,
            fileFormat: "wav", duration: 30, addedAt: 1, updatedAt: 1
        ))
        let player = QueuePlayer(engine: AudioEngine(), database: db)
        await player.waitUntilActivated()
        #expect(await player.currentFileURL(for: item) == "file:///Volumes/QA/Music/gone.wav")
    }
}

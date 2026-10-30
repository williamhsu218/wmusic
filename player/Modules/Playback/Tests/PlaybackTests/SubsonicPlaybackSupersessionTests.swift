import AudioEngine
import Foundation
import Persistence
import Testing
@testable import Playback

private actor DelayedSubsonicResolver: SubsonicStreamResolving {
    private var waiting: CheckedContinuation<URL, Error>?
    var didStart = false
    func localFileURL(serverID: UUID, songID: String) async throws -> URL {
        guard songID == "slow" else { throw URLError(.cannotLoadFromNetwork) }
        self.didStart = true
        return try await withCheckedThrowingContinuation { self.waiting = $0 }
    }
    func release() {
        self.waiting?.resume(returning: URL(fileURLWithPath: "/nonexistent/wmusic-synthetic-superseded.wav"))
        self.waiting = nil
    }
    func precache(serverID: UUID, songID: String) async {}
}

@Suite("Subsonic latest click wins")
struct SubsonicPlaybackSupersessionTests {
    @Test("a late remote load is cancelled before it can replace a newer click")
    func supersededDownload() async throws {
        let resolver = DelayedSubsonicResolver()
        let db = try await Database(location: .inMemory)
        let player = QueuePlayer(engine: AudioEngine(), database: db, subsonicResolver: resolver)
        let serverID = UUID()
        func item(_ id: String) -> QueueItem {
            QueueItem(trackID: -1, bookmark: nil, fileURL: "subsonic://fixture/\(id)", duration: 2,
                      sourceFormat: AudioSourceFormat(sampleRate: 44100, bitDepth: 16, channelCount: 2, isInterleaved: false, codec: "wav"),
                      title: id, playableSource: .subsonic(serverID: serverID, songID: id))
        }
        let slow = item("slow")
        let latest = item("latest")
        let older = Task {
            do { try await player.play(items: [slow]); return false }
            catch is CancellationError { return true }
            catch { return false }
        }
        for _ in 0..<200 {
            if await resolver.didStart { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await resolver.didStart)
        do { try await player.play(items: [latest]); Issue.record("Fixture should fail") }
        catch {}
        await resolver.release()
        #expect(await older.value)
        #expect(await player.queue.currentItem?.id == latest.id)
    }
}

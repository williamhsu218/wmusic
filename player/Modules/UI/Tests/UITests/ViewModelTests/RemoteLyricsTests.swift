import Foundation
import Library
import Metadata
import Persistence
import SwiftSonic
import Testing
@testable import UI

@Suite("Remote song lyrics", .serialized)
@MainActor
struct RemoteLyricsTests {
    private func track(_ id: String = "song", server: UUID = UUID()) -> RemoteLyricsTrack {
        RemoteLyricsTrack(serverID: server, songID: id, artist: "QA Artist", title: "QA Title", album: "QA Album", duration: 30)
    }

    @Test("Structured lyrics prefer sync, convert milliseconds and offset direction")
    func structured() {
        let list = LyricsList(structuredLyrics: [
            StructuredLyrics(synced: false, line: [Line(value: "plain")]),
            StructuredLyrics(synced: true, line: [Line(value: "second", start: 2500), Line(value: "first", start: 1000)], offset: 200),
        ])
        #expect(RemoteLyricsProvider.document(from: list) == .synced(lines: [
            .init(start: 1, text: "first"), .init(start: 2.5, text: "second"),
        ], offsetMS: -200))
        #expect(RemoteLyricsProvider.document(from: LyricsList(structuredLyrics: [
            StructuredLyrics(synced: true, line: [Line(value: "no timing")]),
        ])) == .unsynced("no timing"))
        #expect(RemoteLyricsProvider.document(from: LyricsList()) == nil)
    }

    @Test("Server lyrics work without online consent; persisted cache is scoped by server/song")
    func serverAndCache() async throws {
        let server = LyricsServerStub()
        let online = RemoteOnlineStub()
        let cache = LyricsCacheStub()
        let provider = RemoteLyricsProvider(server: server, cache: cache, online: online)
        let a = self.track()
        #expect(try await provider.fetch(a, onlineEnabled: false)?.document == .unsynced("server song"))
        let restarted = RemoteLyricsProvider(server: server, cache: cache, online: online)
        _ = try await restarted.fetch(a, onlineEnabled: false)
        #expect(await server.calls == 1)
        _ = try await restarted.fetch(self.track(server: UUID()), onlineEnabled: false)
        _ = try await restarted.fetch(self.track("another", server: a.serverID), onlineEnabled: false)
        #expect(await server.calls == 3)
        #expect(await online.calls == 0)
    }

    @Test("Empty and unsupported servers fall back to legacy text, then consented online lookup")
    func fallbackAndConsent() async throws {
        let server = LyricsServerStub()
        await server.configure(empty: true, legacy: "[00:01.00]legacy fixture")
        let online = RemoteOnlineStub()
        let provider = RemoteLyricsProvider(server: server, online: online)
        #expect(try await provider.fetch(self.track(), onlineEnabled: false)?.document == LRCParser.parseDocument("[00:01.00]legacy fixture"))
        await server.configure(empty: true)
        #expect(try await provider.fetch(self.track(), onlineEnabled: false) == nil)
        #expect(await online.calls == 0)
        #expect(try await provider.fetch(self.track(), onlineEnabled: true)?.source == "lrclib")
        #expect(await online.lastTitle == "QA Title")
        let before = await server.calls
        _ = try await provider.fetch(self.track(), onlineEnabled: true, forceOnline: true)
        #expect(await server.calls == before)
    }

    @Test("Failures are distinct from absent lyrics and do not become negative cache")
    func failureRetry() async throws {
        let server = LyricsServerStub()
        await server.configure(fail: true)
        let provider = RemoteLyricsProvider(server: server, cache: LyricsCacheStub(), online: RemoteOnlineStub())
        let t = self.track()
        await #expect(throws: URLError.self) { _ = try await provider.fetch(t, onlineEnabled: false) }
        await server.configure()
        #expect(try await provider.fetch(t, onlineEnabled: false)?.source == "server")
    }

    @Test("A remote song without server lyrics uses the actual consented online chain", .enabled(if: ProcessInfo.processInfo.environment["WMUSIC_LYRICS_LIVE"] == "1"))
    func liveOnlineFallback() async throws {
        let server = LyricsServerStub()
        await server.configure(empty: true)
        let provider = RemoteLyricsProvider(server: server, online: OnlineLyricsClient(fallbackEnabled: { true }))
        let track = RemoteLyricsTrack(serverID: UUID(), songID: "public-metadata-fixture",
                                      artist: "G.E.M.邓紫棋", title: "自由的你", album: "自由的你", duration: 296)
        let result = try await provider.fetch(track, onlineEnabled: true)
        guard case let .synced(lines, _) = result?.document else {
            Issue.record("Expected actual synced online lyrics for remote song metadata")
            return
        }
        #expect(lines.count > 5)
    }

    @Test("Remote to remote changes cancel stale results; local transition clears remote state")
    func switching() async throws {
        let server = LyricsServerStub()
        let provider = RemoteLyricsProvider(server: server, online: RemoteOnlineStub())
        let vm = LyricsViewModel(service: LyricsService(database: try await Database(location: .inMemory), fetcher: nil), remoteFetcher: provider)
        let a = self.track("slow"), b = self.track("new")
        vm.trackDidChange(trackID: nil, remoteTrack: a)
        for _ in 0..<100 where await server.calls == 0 { try await Task.sleep(for: .milliseconds(5)) }
        vm.trackDidChange(trackID: nil, remoteTrack: b)
        for _ in 0..<100 where vm.isFetching { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(vm.document == .unsynced("server new"))
        #expect(vm.documentSourceLabel == L10n.string("Music Server"))
        #expect(!vm.canEditLyrics)
        vm.trackDidChange(trackID: nil)
        #expect(vm.document == nil && vm.remoteTrack == nil)
        #expect(!vm.isFetching && vm.fetchMessage == nil)
    }
}

private actor LyricsServerStub: ServerLyricsFetching {
    var calls = 0
    var empty = false
    var legacy: String?
    var fail = false
    func configure(empty: Bool = false, legacy: String? = nil, fail: Bool = false) {
        self.empty = empty; self.legacy = legacy; self.fail = fail
    }
    func getLyricsBySongId(serverID: UUID, id: String) async throws -> LyricsList {
        self.calls += 1
        if id == "slow" { try? await Task.sleep(for: .milliseconds(150)) }
        if self.fail { throw URLError(.notConnectedToInternet) }
        return LyricsList(structuredLyrics: self.empty ? [] : [StructuredLyrics(synced: false, line: [Line(value: "server \(id)")])])
    }
    func getLyrics(serverID: UUID, artist: String, title: String) async throws -> SwiftSonic.Lyrics? {
        if self.fail { throw URLError(.notConnectedToInternet) }
        guard let legacy else { return nil }
        return try JSONDecoder().decode(SwiftSonic.Lyrics.self, from: JSONSerialization.data(withJSONObject: ["value": legacy]))
    }
}
private actor RemoteOnlineStub: LRClibClientProtocol {
    var calls = 0
    var lastTitle: String?
    func fetch(artist: String, title: String, album: String?, duration: TimeInterval) async throws -> FetchedLyrics? {
        self.calls += 1; self.lastTitle = title
        return FetchedLyrics(document: .unsynced("online fixture"), source: "lrclib")
    }
    func get(artist: String, title: String, album: String?, duration: TimeInterval) async throws -> LyricsDocument? { nil }
    func search(artist: String?, title: String?, album: String?) async throws -> [LyricsDocument] { [] }
}
private actor LyricsCacheStub: SubsonicMetadataCaching {
    var values: [String: Data] = [:]
    func loadCache(serverID: UUID, entityKind: String, entityID: String) async -> Data? { self.values["\(serverID)/\(entityKind)/\(entityID)"] }
    func saveCache(serverID: UUID, entityKind: String, entityID: String, payload: Data) async { self.values["\(serverID)/\(entityKind)/\(entityID)"] = payload }
}

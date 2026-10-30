import Foundation
import Library
import Metadata
import Subsonic
import SwiftSonic

/// A server song has its own identity; it need not exist in the local tracks table.
public struct RemoteLyricsTrack: Sendable, Equatable {
    public let serverID: UUID
    public let songID: String
    public let artist: String
    public let title: String
    public let album: String
    public let duration: TimeInterval

    public init(serverID: UUID, songID: String, artist: String, title: String, album: String, duration: TimeInterval) {
        self.serverID = serverID
        self.songID = songID
        self.artist = artist
        self.title = title
        self.album = album
        self.duration = duration
    }
}

public protocol RemoteLyricsFetching: Sendable {
    func fetch(_ track: RemoteLyricsTrack, onlineEnabled: Bool, forceOnline: Bool) async throws -> FetchedLyrics?
}

public protocol ServerLyricsFetching: Sendable {
    func getLyricsBySongId(serverID: UUID, id: String) async throws -> LyricsList
    func getLyrics(serverID: UUID, artist: String, title: String) async throws -> SwiftSonic.Lyrics?
}

extension SubsonicService: ServerLyricsFetching {}

/// Server lyrics require no third-party opt-in. Online fallbacks use the same
/// consent and matching rules as local songs. Cache keys include server and song.
public actor RemoteLyricsProvider: RemoteLyricsFetching {
    private let server: any ServerLyricsFetching
    private let cache: (any SubsonicMetadataCaching)?
    private let online: any LRClibClientProtocol
    private static let cacheKind = "lyrics.song.v1"

    private struct Cached: Codable {
        let document: LyricsDocument
        let source: String
    }

    public init(server: any ServerLyricsFetching, cache: (any SubsonicMetadataCaching)? = nil,
                online: any LRClibClientProtocol = OnlineLyricsClient()) {
        self.server = server
        self.cache = cache
        self.online = online
    }

    public func fetch(_ track: RemoteLyricsTrack, onlineEnabled: Bool, forceOnline: Bool = false) async throws -> FetchedLyrics? {
        try Task.checkCancellation()
        if !forceOnline, let data = await self.cache?.loadCache(
            serverID: track.serverID, entityKind: Self.cacheKind, entityID: track.songID
        ), let cached = try? JSONDecoder().decode(Cached.self, from: data), !cached.document.isEmpty {
            try Task.checkCancellation()
            return FetchedLyrics(document: cached.document, source: cached.source)
        }

        var serverError: (any Error)?
        if !forceOnline {
            do {
                let list = try await self.server.getLyricsBySongId(serverID: track.serverID, id: track.songID)
                try Task.checkCancellation()
                if let doc = Self.document(from: list) {
                    return try await self.save(doc, source: "server", track: track)
                }
            } catch {
                try Self.checkCancellation(error)
                serverError = error
            }
            // Legacy servers expose plain text by artist/title instead of song ID.
            if !track.artist.isEmpty, !track.title.isEmpty {
                do {
                    if let text = try await self.server.getLyrics(
                        serverID: track.serverID, artist: track.artist, title: track.title
                    )?.value {
                        let doc = LRCParser.parseDocument(text)
                        if !doc.isEmpty { return try await self.save(doc, source: "server", track: track) }
                    }
                } catch {
                    try Self.checkCancellation(error)
                    serverError = error
                }
            }
        }
        if onlineEnabled {
            if let result = try await self.online.fetch(artist: track.artist, title: track.title,
                                                       album: track.album, duration: track.duration) {
                return try await self.save(result.document, source: result.source, track: track)
            }
        }
        try Task.checkCancellation()
        if let serverError { throw serverError }
        return nil
    }

    private func save(_ document: LyricsDocument, source: String, track: RemoteLyricsTrack) async throws -> FetchedLyrics {
        try Task.checkCancellation()
        if let data = try? JSONEncoder().encode(Cached(document: document, source: source)) {
            await self.cache?.saveCache(serverID: track.serverID, entityKind: Self.cacheKind,
                                       entityID: track.songID, payload: data)
        }
        try Task.checkCancellation()
        return FetchedLyrics(document: document, source: source)
    }

    private static func checkCancellation(_ error: any Error) throws {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
        try Task.checkCancellation()
    }

    static func document(from list: LyricsList) -> LyricsDocument? {
        let entries = list.structuredLyrics.filter { $0.line.contains { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
        // Prefer usable synced lyrics, preserving server order within each kind.
        for entry in entries where entry.synced {
            guard entry.line.allSatisfy({ $0.start != nil }) else { continue }
            let lines = entry.line.map {
                LyricsDocument.LyricsLine(start: Double($0.start!) / 1000, text: $0.value)
            }.sorted { $0.start < $1.start }
            // OpenSubsonic positive offsets mean earlier; the player's offset
            // convention means later. Convert once at the boundary.
            let offset = entry.offset == Int.min ? Int.max : -entry.offset
            return .synced(lines: lines, offsetMS: offset)
        }
        guard let entry = entries.first else { return nil }
        return .unsynced(entry.line.map(\.value).joined(separator: "\n"))
    }
}

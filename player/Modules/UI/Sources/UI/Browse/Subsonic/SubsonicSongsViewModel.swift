import Foundation
import Observability
import Subsonic
import SwiftSonic
import SwiftUI

// MARK: - SubsonicSongsViewModel

/// Drives the per-server Songs destination (ADR-035 step 10).
///
/// Songs enumerates the complete OpenSubsonic catalog and persists its paging
/// checkpoint. Random retains its independent shuffled sample and cache.
@MainActor
public final class SubsonicSongsViewModel: ObservableObject, SubsonicAnnotationObserving {
    public enum Mode: Sendable { case catalog, random }
    public static let pageSize = 100
    public static let catalogPageSize = 500

    public let serverID: UUID
    public let mode: Mode

    @Published public private(set) var songs: [Song] = [] {
        didSet { self.rebuildRows() }
    }

    /// Decorated rows for `SubsonicSongTable`, owned here rather than mapped
    /// in the view's body, so the O(n) decoration runs once per change of the
    /// song list, the annotation overrides or the server name instead of once
    /// per re-render (#475).
    @Published private(set) var rows: [SubsonicSongTableRow] = [] {
        didSet { self.rowsVersion &+= 1 }
    }

    /// Moves on every write to `rows` via `didSet`, so no path can forget it;
    /// `SubsonicSongTable` skips its per-row walks while it holds (#455).
    private(set) var rowsVersion = 0

    /// Display name of this server, carried on every row. Set by the view,
    /// which reads it from the sidebar server list; a rename rebuilds the rows.
    public var serverName: String {
        didSet {
            guard self.serverName != oldValue else { return }
            self.rebuildRows()
        }
    }

    @Published public private(set) var isLoading = false
    @Published public private(set) var hasMorePages = true
    @Published public var errorMessage: String?

    private let dataSource: any SubsonicBrowseDataSource
    private let cache: (any SubsonicMetadataCaching)?
    /// Held strongly: the coordinator outlives this view model, and its own
    /// reference back to here is weak.
    private let annotations: SubsonicAnnotationCoordinator?
    private let log = AppLogger.make(.ui)

    private var cacheKind: String {
        self.mode == .random ? "songs.randomSample" : "songs.catalog.v1"
    }
    private static let cacheEntityID = "default"
    private var nextOffset = 0
    private var hasCatalogSnapshot = false

    private struct CatalogSnapshot: Codable {
        var songs: [Song]
        var nextOffset: Int
        var hasMorePages: Bool
    }

    public init(
        serverID: UUID,
        dataSource: any SubsonicBrowseDataSource,
        cache: (any SubsonicMetadataCaching)? = nil,
        annotations: SubsonicAnnotationCoordinator? = nil,
        serverName: String = "",
        mode: Mode = .catalog
    ) {
        self.serverID = serverID
        self.dataSource = dataSource
        self.cache = cache
        self.annotations = annotations
        self.serverName = serverName
        self.mode = mode
        annotations?.addObserver(self)
    }

    // MARK: - Rows

    /// Rebuilds every row from the current song list and overrides.
    private func rebuildRows() {
        let serverID = self.serverID
        let serverName = self.serverName
        let annotations = self.annotations
        self.rows = self.songs.map {
            SubsonicSongTableRow.make(
                song: $0, serverID: serverID, serverName: serverName, annotations: annotations
            )
        }
    }

    /// A star or rating moved: the stored rows are now stale (#475).
    public func annotationOverridesDidChange() {
        self.rebuildRows()
    }

    /// Reuses a complete cached catalog, or resumes an interrupted enumeration.
    /// Pages appear progressively; reopening a completed list makes no request.
    public func load() async {
        guard !self.isLoading else { return }
        if self.songs.isEmpty, !self.hasCatalogSnapshot {
            await self.hydrateFromCache()
        }
        if self.mode == .random {
            if self.songs.isEmpty {
                await self.loadMore(replacingSample: true)
            }
            return
        }
        self.errorMessage = nil
        await self.loadCatalog(replacingFirstPage: !self.hasCatalogSnapshot)
    }

    /// Keep the existing list if the refresh fails, rather than blanking it.
    public func refresh() async {
        guard !self.isLoading else { return }
        self.errorMessage = nil
        if self.mode == .random {
            await self.loadMore(replacingSample: true)
        } else {
            await self.refreshCatalog()
        }
    }

    /// A refresh is transactional from the user's point of view: collect all
    /// pages first, retain surviving songs in their original order, then publish
    /// once. Unchanged catalogs do not rebuild rows or disturb the selection.
    private func refreshCatalog() async {
        self.isLoading = true
        defer { self.isLoading = false }
        var incoming: [Song] = []
        var ids = Set<String>()
        var offset = 0
        do {
            while !Task.isCancelled {
                let batch = try await self.dataSource.getSongs(
                    serverID: self.serverID, count: Self.catalogPageSize, offset: offset
                )
                guard !Task.isCancelled else { return }
                let unique = batch.filter { ids.insert($0.id).inserted }
                if offset > 0, !batch.isEmpty, unique.isEmpty {
                    self.errorMessage = L10n.string("The server repeated a song page. Refresh to retry.")
                    return
                }
                incoming.append(contentsOf: unique)
                offset += batch.count
                if batch.count < Self.catalogPageSize { break }
            }
            guard !Task.isCancelled else { return }
            let byID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
            let previousIDs = Set(self.songs.map(\.id))
            let updated = self.songs.compactMap { byID[$0.id] }
                + incoming.filter { !previousIDs.contains($0.id) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let previousPayload = try? encoder.encode(self.songs)
            let updatedPayload = try? encoder.encode(updated)
            let unchanged = previousPayload != nil && previousPayload == updatedPayload
            let needsSave = !unchanged || !self.hasCatalogSnapshot || self.hasMorePages
            if !unchanged { self.songs = updated }
            self.nextOffset = offset
            self.hasMorePages = false
            self.hasCatalogSnapshot = true
            self.errorMessage = nil
            if needsSave { await self.saveToCache() }
        } catch {
            guard !Task.isCancelled else { return }
            self.errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "Could not load songs from this server."
        }
    }

    public func loadMore() async {
        await self.loadMore(replacingSample: false)
    }

    private func loadCatalog(replacingFirstPage: Bool) async {
        if replacingFirstPage {
            await self.loadMore(replacingSample: true)
        }
        while self.hasMorePages, !self.isLoading, self.errorMessage == nil, !Task.isCancelled {
            await self.loadMore(replacingSample: false)
        }
    }

    private func loadMore(replacingSample: Bool) async {
        guard !self.isLoading, replacingSample || self.hasMorePages, !Task.isCancelled else { return }
        self.isLoading = true
        defer { self.isLoading = false }

        do {
            let offset = replacingSample ? 0 : self.nextOffset
            let pageSize = self.mode == .random ? Self.pageSize : Self.catalogPageSize
            let batch: [Song]
            if self.mode == .random {
                batch = try await self.dataSource.getRandomSongs(serverID: self.serverID, size: pageSize)
            } else {
                batch = try await self.dataSource.getSongs(serverID: self.serverID, count: pageSize, offset: offset)
            }
            guard !Task.isCancelled else { return }
            var existing = replacingSample ? Set<String>() : Set(self.songs.map(\.id))
            let appended = batch.filter { existing.insert($0.id).inserted }
            if self.mode == .catalog, !replacingSample, !batch.isEmpty, appended.isEmpty {
                self.errorMessage = L10n.string("The server repeated a song page. Refresh to retry.")
                return
            }

            if replacingSample {
                self.songs = appended
            } else {
                self.songs.append(contentsOf: appended)
            }
            // Advance by the server's page length, even if IDs overlap.
            self.nextOffset = offset + batch.count
            self.hasMorePages = batch.count >= pageSize
            self.hasCatalogSnapshot = self.mode == .catalog
            self.errorMessage = nil
            if self.mode == .catalog || replacingSample {
                await self.saveToCache()
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.log.error("subsonic.songs.load.failed", ["error": String(reflecting: error)])
            self.errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "Could not load songs from this server."
        }
    }

    private func hydrateFromCache() async {
        guard let cache = self.cache else { return }
        guard let data = await cache.loadCache(
            serverID: self.serverID,
            entityKind: self.cacheKind,
            entityID: Self.cacheEntityID
        ) else { return }
        if self.mode == .random {
            guard let cached = try? JSONDecoder().decode([Song].self, from: data) else { return }
            self.songs = cached
        } else {
            guard let cached = try? JSONDecoder().decode(CatalogSnapshot.self, from: data),
                  cached.nextOffset >= cached.songs.count else { return }
            self.songs = cached.songs
            self.nextOffset = cached.nextOffset
            self.hasMorePages = cached.hasMorePages
            self.hasCatalogSnapshot = true
        }
    }

    private func saveToCache() async {
        guard let cache = self.cache else { return }
        let payload: Data
        do {
            if self.mode == .random {
                payload = try JSONEncoder().encode(self.songs)
            } else {
                payload = try JSONEncoder().encode(CatalogSnapshot(
                    songs: self.songs, nextOffset: self.nextOffset, hasMorePages: self.hasMorePages
                ))
            }
        } catch { return }
        await cache.saveCache(
            serverID: self.serverID,
            entityKind: self.cacheKind,
            entityID: Self.cacheEntityID,
            payload: payload
        )
    }
}

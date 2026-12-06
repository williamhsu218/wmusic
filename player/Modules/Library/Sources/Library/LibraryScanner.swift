import Foundation
import Metadata
import Observability
import Persistence

// MARK: - LibraryScanner

/// Public entry point for all library-scanning operations.
///
/// ```swift
/// let scanner = await LibraryScanner(database: db)
/// try await scanner.addRoot(folderURL)
/// for await event in scanner.scan() {
///     print(event)
/// }
/// ```
public actor LibraryScanner {
    // MARK: - Properties

    let database: Database
    let rootRepo: LibraryRootRepository
    private let maintenanceRepo: PendingMaintenanceRepository
    private let coordinator: ScanCoordinator
    private let networkRootClassifier: @Sendable (Data) -> Bool
    /// Whether a saved root bookmark and the URL it resolves to now are the
    /// same network share, so a changed mount path is a remount, not a move.
    private let sameShareMatcher: @Sendable (Data, URL) -> Bool
    private var fsWatcher: FSWatcher?
    private(set) var isScanning = false
    private var isRemovingRoot = false
    private var activeFileImports = 0
    private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    let log = AppLogger.make(.library)

    /// Called on the caller's context after FSEvents imports one or more files.
    /// The ViewModel sets this to reload the tracks/albums/artists views.
    public var onFileImported: (@Sendable () async -> Void)?

    /// Sets the callback invoked after FSEvents imports one or more files.
    public func setOnFileImported(_ handler: (@Sendable () async -> Void)?) {
        self.onFileImported = handler
    }

    // MARK: - Init

    public init(database: Database) {
        self.database = database
        self.rootRepo = LibraryRootRepository(database: database)
        self.coordinator = ScanCoordinator(database: database)
        self.maintenanceRepo = PendingMaintenanceRepository(database: database)
        self.networkRootClassifier = Self.isNetworkRoot
        self.sameShareMatcher = Self.isSameNetworkShare
    }

    /// Internal injection supports deterministic offline NAS tests without a
    /// real mounted network volume. Public callers use cached bookmark values.
    init(
        database: Database,
        networkRootClassifier: @escaping @Sendable (Data) -> Bool,
        sameShareMatcher: @escaping @Sendable (Data, URL) -> Bool = LibraryScanner.isSameNetworkShare
    ) {
        self.database = database
        self.rootRepo = LibraryRootRepository(database: database)
        self.coordinator = ScanCoordinator(database: database)
        self.maintenanceRepo = PendingMaintenanceRepository(database: database)
        self.networkRootClassifier = networkRootClassifier
        self.sameShareMatcher = sameShareMatcher
    }

    // MARK: - Root management

    /// Adds a new library root from a user-chosen URL.
    ///
    /// Creates a security-scoped bookmark and persists it to the DB, retaining
    /// read-only access when the selected file cannot be opened for writing.
    /// Choosing an existing root again refreshes its bookmark in place. This
    /// lets users grant editing access to roots saved with older read-only
    /// bookmarks without removing their library entries or history.
    @discardableResult
    public func addRoot(_ url: URL) async throws -> LibraryRoot {
        let existing = try await self.rootRepo.fetchAll()
        let matchingRoot = existing.first(where: { $0.path == url.path })

        // Preserve the access the user selected. Read-only media remains
        // importable; writing uses the system's safe-save support for the file.
        let bookmark = try LibraryLocation.bookmark(for: url, includingResourceValuesForKeys: LibraryLocation.rootBookmarkResourceKeys)
        let root = LibraryRoot(
            id: matchingRoot?.id,
            path: url.path,
            bookmark: bookmark,
            addedAt: matchingRoot?.addedAt ?? Int64(Date.now.timeIntervalSince1970),
            isInaccessible: false
        )
        let saved = try await self.rootRepo.upsert(root)
        // An explicit file selection can renew an older read-only grant.
        // Refresh its track bookmark without reading tags or scanning sources.
        if let trackID = try await TrackRepository(database: self.database).fetchOne(fileURL: url.absoluteString)?.id {
            try await TrackRepository(database: self.database).setFileBookmark(bookmark, for: trackID)
        }
        if matchingRoot != nil {
            self.log.info("library.root.reauthorized", ["path": url.path])
            if let watcher = self.fsWatcher {
                await watcher.watch(url, bookmark: bookmark)
            }
            return saved
        }
        self.log.info("library.root.added", ["path": url.path])
        // If a watcher is already running, begin watching the new root immediately.
        if let watcher = self.fsWatcher {
            await watcher.watch(url, bookmark: bookmark)
        }
        return saved
    }

    /// Removes a root by its database ID and soft-deletes all tracks under it.
    public func removeRoot(id: Int64) async throws {
        guard !self.isScanning, !self.isRemovingRoot, self.activeFileImports == 0 else {
            throw LibraryError.scanAlreadyInProgress
        }
        self.isRemovingRoot = true
        defer { self.isRemovingRoot = false }
        // Fetch the root path before deleting so we can disable its tracks.
        let roots = try await self.rootRepo.fetchAll()
        guard let root = roots.first(where: { $0.id == id }) else {
            try await self.rootRepo.delete(id: id)
            return
        }
        let trackRepo = TrackRepository(database: self.database)
        // Use registered-root membership rather than LIKE on a plain path:
        // tracks store file URLs, and underscores in NAS folder names are
        // literal characters. Fetch before deleting the root that defines it.
        let tracks = try await trackRepo.fetchAll(libraryRootID: id)
        for track in tracks {
            if let trackID = track.id {
                try await trackRepo.disable(id: trackID)
            }
        }
        try await self.rootRepo.delete(id: id)
        if self.fsWatcher != nil {
            await self.stopWatching()
            await self.startWatching()
        }
        self.log.info("library.root.removed", ["id": id, "path": root.path])
    }

    /// Returns all persisted library roots.
    public func roots() async throws -> [LibraryRoot] {
        try await self.rootRepo.fetchAll()
    }

    // MARK: - Scanning

    /// Starts a scan and returns an `AsyncStream` of progress events.
    ///
    /// - Parameter mode: `.quick` (default) or `.full`.
    public func scan(mode: ScanMode = .quick, rootIDs: Set<Int64>? = nil) -> AsyncStream<ScanProgress> {
        AsyncStream { continuation in
            // Keep a handle to the scanning task and cancel it when the stream
            // terminates — either because we finished it ourselves or because
            // the consumer stopped iterating (or had its own task cancelled).
            // Without this, the unstructured Task inherited no cancellation, so
            // a consumer that cancelled could not stop the scan body; the
            // ScanCoordinator's cooperative `Task.isCancelled` checks never
            // tripped because nothing ever cancelled this task. See #266.
            let task = Task {
                guard !Task.isCancelled else { continuation.finish()
                    return
                }
                guard !self.isScanning, !self.isRemovingRoot else {
                    continuation.yield(.error(url: nil, error: LibraryError.scanAlreadyInProgress))
                    continuation.finish()
                    return
                }
                self.isScanning = true
                defer {
                    self.isScanning = false
                    let waiters = self.scanWaiters
                    self.scanWaiters.removeAll()
                    for waiter in waiters {
                        waiter.resume()
                    }
                }

                let allRoots: [LibraryRoot]
                do {
                    let saved = try await self.rootRepo.fetchAll()
                    allRoots = rootIDs.map { ids in saved.filter { $0.id.map(ids.contains) == true } } ?? saved
                } catch {
                    continuation.yield(.error(url: nil, error: error))
                    continuation.finish()
                    return
                }

                // Resolve bookmarks and keep security scopes active for the entire scan.
                // SecurityScope.withAccess stops the scope when its closure returns, which
                // is too early — file tag reading happens later in coordinator.scan().
                // Instead, start each scope manually and stop them all via defer once
                // the coordinator finishes.
                var resolved: [(url: URL, rootID: Int64)] = []
                var resolutionErrors = 0
                for root in allRoots {
                    guard let rootID = root.id else { continue }
                    var isStale = false
                    do {
                        let url = try URL(
                            resolvingBookmarkData: root.bookmark,
                            options: [.withSecurityScope, .withoutUI, .withoutMounting],
                            relativeTo: nil,
                            bookmarkDataIsStale: &isStale
                        )
                        guard url.startAccessingSecurityScopedResource() else {
                            throw LibraryError.bookmarkStale(url)
                        }
                        // A remounted NAS can gain a suffix such as "Music-1".
                        // Importing it as a new path would duplicate the old
                        // source and detach its queue/history associations.
                        // The same share at a new mount point is moved over,
                        // songs and all; anything else still fails closed.
                        if self.networkRootClassifier(root.bookmark),
                           LibrarySourcePath.canonical(url.path).precomposedStringWithCanonicalMapping !=
                           LibrarySourcePath.canonical(root.path).precomposedStringWithCanonicalMapping {
                            guard self.sameShareMatcher(root.bookmark, url),
                                  await self.relocateRoot(root, id: rootID, to: url) else {
                                url.stopAccessingSecurityScopedResource()
                                throw LibraryError.sourceMoved(expected: URL(fileURLWithPath: root.path), resolved: url)
                            }
                            isStale = false // relocateRoot saved a fresh bookmark
                        }
                        if isStale {
                            self.log.warning("security_scope.stale", ["url": url.path])
                            // Bookmark is still resolvable but macOS has flagged it for renewal.
                            // Persist a fresh bookmark now so future launches don't fail entirely.
                            do {
                                let fresh = try LibraryLocation.bookmark(
                                    for: url,
                                    includingResourceValuesForKeys: LibraryLocation.rootBookmarkResourceKeys
                                )
                                var updated = root
                                updated.bookmark = fresh
                                try await self.rootRepo.upsert(updated)
                                self.log.debug("security_scope.refreshed", ["url": url.path])
                            } catch {
                                self.log.warning(
                                    "security_scope.refresh_failed",
                                    ["url": url.path, "error": String(reflecting: error)]
                                )
                            }
                        }
                        resolved.append((url, rootID))
                    } catch {
                        resolutionErrors += 1
                        self.log.warning("library.root.inaccessible", ["id": rootID, "path": root.path])
                        do {
                            try await self.rootRepo.markInaccessible(id: rootID, true)
                        } catch {
                            // The row still says the folder is reachable, so
                            // the UI keeps offering it as healthy (#492).
                            self.log.warning("library.root.markInaccessibleFailed", [
                                "id": rootID,
                                "error": String(reflecting: error),
                            ])
                        }
                        continuation.yield(.error(url: URL(fileURLWithPath: root.path), error: error))
                    }
                }
                // Stop all scopes once the scan completes (or if we return early below).
                defer {
                    for (url, _) in resolved {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                guard !resolved.isEmpty else {
                    continuation.yield(.finished(ScanProgress.Summary(
                        inserted: 0, updated: 0, removed: 0,
                        skipped: 0, errors: resolutionErrors, duration: .zero
                    )))
                    continuation.finish()
                    return
                }

                // A migration may have asked for a full re-read (#425). Honour it
                // on any scan, silently, and clear the request only when that
                // full scan finishes, so a cancelled or crashed scan runs again.
                let effectiveMode = rootIDs == nil ? await self.effectiveScanMode(requested: mode) : mode
                let finished = FinishedFlag()
                let scanFailed = FinishedFlag()
                if resolved.count != allRoots.count {
                    scanFailed.mark()
                }
                let rootErrorCount = resolutionErrors
                await self.coordinator.scan(roots: resolved, mode: effectiveMode, pruneOrphans: rootIDs == nil) { event in
                    if case .finished = event {
                        finished.mark()
                    }
                    if case .error = event {
                        scanFailed.mark()
                    }
                    if case let .finished(summary) = event, rootErrorCount > 0 {
                        continuation.yield(.finished(ScanProgress.Summary(
                            inserted: summary.inserted, updated: summary.updated, removed: summary.removed,
                            skipped: summary.skipped, errors: summary.errors + rootErrorCount,
                            duration: summary.duration
                        )))
                    } else {
                        continuation.yield(event)
                    }
                }
                if rootIDs == nil, effectiveMode == .full, finished.isSet, !scanFailed.isSet, !Task.isCancelled {
                    await self.clearFullRescanRequest()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Waits for the scan producer to release its scopes and stop importing.
    /// A cancelled UI consumer can finish before that producer has unwound.
    public func waitForScanToFinish() async {
        guard self.isScanning else { return }
        await withCheckedContinuation { self.scanWaiters.append($0) }
    }

    // MARK: - Pending maintenance (#425)

    /// `.full` when a `full_rescan` request is outstanding, else `requested`.
    private func effectiveScanMode(requested: ScanMode) async -> ScanMode {
        guard requested == .quick else { return requested }
        do {
            if try await self.maintenanceRepo.hasRequest(task: PendingMaintenance.Task.fullRescan) {
                self.log.info("scan.mode.upgraded", ["reason": "pending full_rescan request"])
                return .full
            }
        } catch {
            self.log.warning("scan.maintenance.read_failed", ["error": String(reflecting: error)])
        }
        return requested
    }

    private func clearFullRescanRequest() async {
        do {
            try await self.maintenanceRepo.clear(task: PendingMaintenance.Task.fullRescan)
        } catch {
            self.log.warning("scan.maintenance.clear_failed", ["error": String(reflecting: error)])
        }
    }

    /// Rescans a single file, refreshing its tags, bookmark, and DB row.
    ///
    /// Finds the library root that covers `url`, activates its security scope,
    /// then delegates to the coordinator.  Returns a `ScanProgress.Summary`
    /// describing the outcome.
    public func scanSingleFile(url: URL) async throws -> ScanProgress.Summary {
        try await self.scanSingleFile(url: url, expectedRootID: nil)
    }

    private func scanSingleFile(url: URL, expectedRootID: Int64?) async throws -> ScanProgress.Summary {
        guard !self.isRemovingRoot else { throw LibraryError.scanAlreadyInProgress }
        self.activeFileImports += 1
        defer { self.activeFileImports -= 1 }
        let roots = try await self.rootRepo.fetchAll()
        if let expectedRootID, !roots.contains(where: { $0.id == expectedRootID }) {
            throw LibraryError.rootNotFound(expectedRootID)
        }
        let filePath = LibrarySourcePath.lexical(url.path)
        // Find the root whose path is a prefix of the file path so we can
        // activate its security scope before reading tags / creating a bookmark.
        if let root = roots
            .first(where: { LibrarySourcePath.contains(filePath: filePath, root: $0) }) {
            let coordinator = self.coordinator
            return try await SecurityScope.withAccess(root.bookmark) { _ in
                try await coordinator.scanSingleFile(url: url)
            }
        }
        // No matching root found — try without a scope (development builds /
        // files added directly without a root).
        return try await self.coordinator.scanSingleFile(url: url)
    }

    // MARK: - FSWatcher

    /// Starts watching all current library roots for file-system changes.
    ///
    /// When a supported audio file is created or modified inside a watched root,
    /// it is re-imported automatically via `scanSingleFile(url:)`.
    /// Calling this when a watcher is already running is a no-op.
    public func startWatching() async {
        guard self.fsWatcher == nil else { return }
        // An empty list starts a watcher that follows nothing, so the library
        // quietly stops noticing changes on disk (#492).
        var allRoots: [LibraryRoot] = []
        do {
            allRoots = try await self.rootRepo.fetchAll()
        } catch {
            self.log.error("fsevents.start.rootsUnavailable", ["error": String(reflecting: error)])
        }

        let watcher = FSWatcher { [weak self, log] urls in
            log.debug("fsevents.change", ["count": urls.count])
            guard let self else { return }
            Task {
                await self.handleFSChange(urls: urls)
            }
        }

        for root in allRoots {
            guard root.id != nil else { continue }
            let watchURL = self.watchableURL(for: root.path)
            await watcher.watch(watchURL, bookmark: root.bookmark)
        }

        self.fsWatcher = watcher
        self.log.info("fsevents.started", ["roots": allRoots.count])
    }

    /// Stops all active FSEvent streams.
    public func stopWatching() async {
        await self.fsWatcher?.stopAll()
        self.fsWatcher = nil
        self.log.info("fsevents.stopped")
    }

    /// Restarts every active FSEvent stream.  The App layer should call this
    /// from a `NSWorkspace.didWakeNotification` handler — FSEvents may stop
    /// firing reliably across long sleeps.
    public func restartWatcher() async {
        guard let watcher = self.fsWatcher else { return }
        await watcher.restartAllStreams()
        self.log.info("fsevents.restarted_after_wake")
    }

    // MARK: - Private helpers

    /// Returns the URL that FSEvents should watch for a given root path.
    ///
    /// FSEvents monitors directories. For file-type roots the parent directory
    /// is watched; the `onChange` handler then filters to just that file.
    private func watchableURL(for path: String) -> URL {
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return isDir.boolValue ? url : url.deletingLastPathComponent()
    }

    /// Handles a batch of FS-event URLs: filters to known audio extensions and
    /// triggers `scanSingleFile` for each matching, non-hidden file.
    ///
    /// When FSEvents reports a directory (e.g. when an entire folder is moved
    /// into a watched root) the event carries only the directory path — not one
    /// event per file inside it.  We recursively enumerate such directories so
    /// every audio file they contain is picked up automatically.
    func handleFSChange(urls: [URL]) async {
        guard !self.isRemovingRoot else { return }
        let roots: [LibraryRoot]
        do {
            roots = try await self.rootRepo.fetchAll()
        } catch {
            self.log.warning("fsevents.change.rootsUnavailable", ["error": String(reflecting: error)])
            return
        }
        var didChange = false
        let trackRepo = TrackRepository(database: self.database)
        for raw in urls {
            guard !self.isRemovingRoot else { break }
            // NFC-normalise — APFS may deliver decomposed UTF-8.
            let url = URL(fileURLWithPath: LibrarySourcePath.canonical(raw.path.precomposedStringWithCanonicalMapping))
            guard !url.lastPathComponent.hasPrefix(".") else { continue }
            guard let root = roots.first(where: {
                LibrarySourcePath.contains(filePath: url.path, root: $0)
            }) else { continue }

            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

            if !exists {
                guard await self.sourceAvailable(root) else {
                    if !root.isInaccessible {
                        didChange = true
                    }
                    continue
                }
                // File or directory was deleted — disable matching tracks.
                if TagReader.isSupported(url) {
                    // Single audio file: look it up by URL and mark disabled.
                    // The info line below claims the library was updated, so a
                    // failed read or write must not reach it (#492).
                    do {
                        if let track = try await trackRepo.fetchOne(fileURL: url.absoluteString),
                           let id = track.id {
                            var disabled = track
                            disabled.disabled = true
                            try await trackRepo.update(disabled)
                            self.log.info("fsevents.file_removed", ["id": id, "path": url.lastPathComponent])
                            didChange = true
                        }
                    } catch {
                        self.log.warning("fsevents.file_removed.failed", [
                            "path": url.lastPathComponent,
                            "error": String(reflecting: error),
                        ])
                    }
                } else {
                    // Directory (or unrecognised path): disable all tracks whose
                    // file_url starts with this URL.  This is a no-op if nothing
                    // in the DB lives under this path.
                    do {
                        try await trackRepo.disableAll(underPath: url.absoluteString)
                        self.log.info("fsevents.dir_removed", ["path": url.lastPathComponent])
                        didChange = true
                    } catch {
                        self.log.warning("fsevents.dir_removed.failed", [
                            "path": url.lastPathComponent,
                            "error": String(reflecting: error),
                        ])
                    }
                }
            } else if isDir.boolValue {
                // A whole directory was moved/created — enumerate it recursively.
                let audioFiles = self.audioFiles(under: url)
                for fileURL in audioFiles {
                    guard await self.contentChanged(url: fileURL, trackRepo: trackRepo) else { continue }
                    do {
                        _ = try await self.scanSingleFile(url: fileURL, expectedRootID: root.id)
                        self.log.debug("fsevents.file_rescanned", ["path": fileURL.lastPathComponent])
                        didChange = true
                    } catch {
                        self.log.warning("fsevents.rescan_failed", ["path": fileURL.path, "error": "\(error)"])
                    }
                }
                // ADR-087: the folder may have arrived with sidecar cues, and
                // the per-file cue event can fire before its audio is indexed
                // — running the attach after the folder's audio imports makes
                // a dropped-in single-file rip marker-complete either way.
                let service = CueMarkerService(
                    trackRepo: trackRepo,
                    markerRepo: TrackMarkerRepository(database: self.database)
                )
                for folder in ScanCoordinator.cueFolders(under: url) {
                    if await service.attachMarkers(inFolder: folder) > 0 {
                        didChange = true
                    }
                }
            } else {
                if url.pathExtension.lowercased() == "cue" {
                    // A cue appeared or changed: re-attach its folder's
                    // markers (ADR-087). The audio around it is unchanged, so
                    // the mtime guard below would skip everything; the marker
                    // pass needs no track rescan at all.
                    let service = CueMarkerService(
                        trackRepo: trackRepo,
                        markerRepo: TrackMarkerRepository(database: self.database)
                    )
                    let touched = await service.attachMarkers(inFolder: url.deletingLastPathComponent())
                    if touched > 0 {
                        self.log.debug("fsevents.cue_markers", ["path": url.lastPathComponent])
                        didChange = true
                    }
                    continue
                }
                if SidecarArt.matches(url) {
                    // A cover image appeared or changed. The audio around it
                    // is unchanged (so the mtime guard below would skip it);
                    // re-run one sibling through the importer, whose sidecar
                    // fallback links the art to the folder's album (#388).
                    if let sibling = self.audioFiles(under: url.deletingLastPathComponent()).first {
                        do {
                            _ = try await self.scanSingleFile(url: sibling, expectedRootID: root.id)
                            self.log.debug("fsevents.sidecar_art", ["path": url.lastPathComponent])
                            didChange = true
                        } catch {
                            self.log.warning("fsevents.sidecar_failed", ["path": url.path, "error": "\(error)"])
                        }
                    }
                    continue
                }
                guard TagReader.isSupported(url) else { continue }
                guard await self.contentChanged(url: url, trackRepo: trackRepo) else { continue }
                do {
                    _ = try await self.scanSingleFile(url: url, expectedRootID: root.id)
                    self.log.debug("fsevents.file_rescanned", ["path": url.lastPathComponent])
                    didChange = true
                } catch {
                    self.log.warning("fsevents.rescan_failed", ["path": url.path, "error": "\(error)"])
                }
            }
        }
        if didChange, let callback = self.onFileImported {
            await callback()
        }
    }

    private static func isNetworkRoot(bookmark: Data) -> Bool {
        guard let values = URL.resourceValues(
            forKeys: [.volumeIsLocalKey, .volumeURLForRemountingKey], fromBookmarkData: bookmark
        ) else { return false }
        return values.volumeIsLocal == false || values.volumeURLForRemounting?.scheme?.lowercased() == "smb"
    }

    /// A missing child is only a deletion while its source remains accessible.
    /// Unmounting SMB produces the same missing paths as deleting files.
    private func sourceAvailable(_ root: LibraryRoot) async -> Bool {
        do {
            let available = try await SecurityScope.withAccess(root.bookmark) { sourceURL in
                try sourceURL.checkResourceIsReachable()
            }
            guard available else { throw LibraryError.sourceUnavailable(URL(fileURLWithPath: root.path)) }
            return true
        } catch {
            if let id = root.id {
                do {
                    try await self.rootRepo.markInaccessible(id: id, true)
                } catch {
                    self.log.warning("library.root.markInaccessibleFailed", [
                        "id": id, "error": String(reflecting: error),
                    ])
                }
            }
            self.log.warning("fsevents.source_offline", ["path": root.path])
            return false
        }
    }

    /// Returns `true` when `url` needs a rescan: it is unknown to the DB,
    /// disabled, or its size/mtime differ from the stored row.
    ///
    /// FSEvents also fires for metadata-only changes (xattr, ownership,
    /// quarantine updates) that don't alter file content. Rescanning those is
    /// wasted work at best; at worst it loops — a write-intent open during the
    /// rescan makes macOS touch the quarantine metadata again, which emits the
    /// next FSEvents event. Size+mtime comparison is the same signal the quick
    /// scan's ChangeDetector uses.
    private func contentChanged(url: URL, trackRepo: TrackRepository) async -> Bool {
        guard let track = try? await trackRepo.fetchOne(fileURL: url.absoluteString),
              !track.disabled,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return true }
        let size = Int64(values.fileSize ?? 0)
        let mtime = Int64(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        if size == track.fileSize, mtime == track.fileMtime {
            self.log.debug("fsevents.skip_unchanged", ["path": url.lastPathComponent])
            return false
        }
        return true
    }

    /// Returns all supported audio files found recursively under `directory`.
    ///
    /// Hidden files and hidden directories are skipped.
    func audioFiles(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var results: [URL] = []
        for case let fileURL as URL in enumerator {
            guard TagReader.isSupported(fileURL) else { continue }
            results.append(fileURL)
        }
        return results
    }
}

/// A tiny thread-safe flag for the scan progress closure, which is
/// `@Sendable` and synchronous.
private final class FinishedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        self.lock.withLock { self.value }
    }

    func mark() {
        self.lock.withLock { self.value = true }
    }
}

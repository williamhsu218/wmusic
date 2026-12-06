import Foundation
import Metadata
import Persistence
import Testing
@testable import Library

// MARK: - Helpers

private func makeDB() async throws -> Database {
    try await Database(location: .inMemory)
}

private var sampleLibraryURL: URL {
    get throws {
        guard let url = Bundle.module.url(
            forResource: "sample-library",
            withExtension: nil,
            subdirectory: "Fixtures"
        ) else {
            throw LibraryError.invalidPath("Fixtures/sample-library not found in bundle")
        }
        return url
    }
}

// MARK: - LibraryScanner tests

@Suite("LibraryScanner")
struct LibraryScannerTests {
    // MARK: - Root management

    @Test("addRoot stores root in database")
    func addRootPersists() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL

        try await scanner.addRoot(dir)

        let roots = try await scanner.roots()
        #expect(roots.count == 1)
        #expect(roots[0].path == dir.path)
        #expect(!roots[0].bookmark.isEmpty)
    }

    @Test("removeRoot deletes root from database")
    func removeRootDeletes() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL

        try await scanner.addRoot(dir)
        let roots = try await scanner.roots()
        let id = try #require(roots.first?.id)

        try await scanner.removeRoot(id: id)

        let remaining = try await scanner.roots()
        #expect(remaining.isEmpty)
    }

    @Test("removing a source disables only its tracks, including underscore paths")
    func removeRootPreservesSiblingSource() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let source = base.appendingPathComponent("music_library", isDirectory: true)
        let sibling = base.appendingPathComponent("musicXlibrary", isDirectory: true)
        for folder in [source, sibling] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: sampleLibraryURL.appendingPathComponent("Artist A/Album One/01 - First Track.mp3"),
                to: folder.appendingPathComponent("track.mp3")
            )
            try await scanner.addRoot(folder)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        for await _ in await scanner.scan(mode: .full) {}
        let sourceID = try #require(try await scanner.roots().first { $0.path == source.path }?.id)

        try await scanner.removeRoot(id: sourceID)
        // An already queued watcher event from the removed root must not
        // re-import its still-present file after source removal.
        await scanner.handleFSChange(urls: [source.appendingPathComponent("track.mp3")])

        let tracks = try await TrackRepository(database: db).fetchAllIncludingDisabled()
        #expect(tracks.count == 2)
        #expect(tracks.first { $0.fileURL.contains("music_library/") }?.disabled == true)
        #expect(tracks.first { $0.fileURL.contains("musicXlibrary/") }?.disabled == false)
        #expect(try await scanner.roots().count == 1)
    }

    @Test("removing a single-file source disables its indexed track")
    func removeFileRootDisablesTrack() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("track.mp3")
        try FileManager.default.copyItem(
            at: sampleLibraryURL.appendingPathComponent("Artist A/Album One/01 - First Track.mp3"), to: audio
        )
        try await scanner.addRoot(audio)
        for await _ in await scanner.scan(mode: .full) {}
        let id = try #require(try await scanner.roots().first?.id)

        try await scanner.removeRoot(id: id)

        let tracks = try await TrackRepository(database: db).fetchAllIncludingDisabled()
        #expect(tracks.count == 1)
        #expect(tracks.first?.disabled == true)
    }

    @Test("roots returns empty array when no roots added")
    func rootsIsInitiallyEmpty() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let roots = try await scanner.roots()
        #expect(roots.isEmpty)
    }

    @Test("addRoot for same path twice does not create duplicate")
    func addRootIdempotent() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL

        try await scanner.addRoot(dir)
        try await scanner.addRoot(dir) // second call — upsert should be idempotent

        let roots = try await scanner.roots()
        #expect(roots.count == 1)
    }

    @Test("choosing an existing source again renews its bookmark without replacing the root")
    func addRootRenewsExistingBookmark() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        let old = try await LibraryRootRepository(database: db).upsert(LibraryRoot(
            path: dir.path,
            bookmark: Data([0x01, 0x02, 0x03]),
            addedAt: 123,
            isInaccessible: true
        ))

        try await scanner.addRoot(dir)

        let roots = try await scanner.roots()
        let renewed = try #require(roots.first)
        #expect(renewed.id == old.id)
        #expect(renewed.addedAt == old.addedAt)
        #expect(!renewed.isInaccessible)
        #expect(renewed.bookmark != old.bookmark)
        #expect(try LibraryLocation.resolve(renewed.bookmark).url.path == dir.path)
    }

    // MARK: - Scanning

    @Test("Saved source matching follows a cached symlink target after the source becomes unavailable")
    func sourceMatchingUsesCachedPath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = folder.appendingPathComponent("target")
        let alias = folder.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let bookmark = try LibraryLocation.bookmark(for: alias)
        let root = LibraryRoot(path: alias.path, bookmark: bookmark, addedAt: 1)
        try FileManager.default.removeItem(at: target)
        #expect(LibrarySourcePath.contains(filePath: target.appendingPathComponent("song.flac").path, root: root))
        #expect(!LibrarySourcePath.contains(filePath: folder.appendingPathComponent("other/song.flac").path, root: root))
    }

    @Test("A selected source import never resolves or marks unrelated broken bookmarks")
    func selectedSourceSkipsOtherBookmarks() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let selected = try await scanner.addRoot(sampleLibraryURL)
        let unrelated = try await LibraryRootRepository(database: db).upsert(LibraryRoot(
            path: "/synthetic/unavailable/source", bookmark: Data([1, 2, 3]), addedAt: 1
        ))
        var errors = 0
        for await event in try await scanner.scan(rootIDs: [#require(selected.id)]) {
            if case .error = event {
                errors += 1
            }
        }
        #expect(errors == 0)
        #expect(try await scanner.roots().first { $0.id == unrelated.id }?.isInaccessible == false)
        #expect(try await PendingMaintenanceRepository(database: db).hasRequest(task: PendingMaintenance.Task.fullRescan))
    }

    @Test("read-only audio imports with persistent root and track bookmarks")
    func readOnlyAudioPersistsAccess() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("只读 歌曲.mp3")
        try FileManager.default.copyItem(
            at: sampleLibraryURL.appendingPathComponent("Artist A/Album One/01 - First Track.mp3"), to: audio
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: audio.path)
        #expect(!FileManager.default.isWritableFile(atPath: audio.path))
        // Reproduce the original failure before exercising the recovery path.
        #expect(throws: (any Error).self) {
            try audio.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        try await scanner.addRoot(audio)
        for await _ in await scanner.scan(mode: .full) {}
        let root = try #require(try await scanner.roots().first)
        let track = try #require(try await TrackRepository(database: db).fetchAll().first)
        let bookmark = try #require(track.fileBookmark)
        #expect(try LibraryLocation.resolve(root.bookmark).url.resolvingSymlinksInPath().path == audio.resolvingSymlinksInPath().path)
        let resolved = try LibraryLocation.resolve(bookmark).url
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        #expect(try handle.read(upToCount: 16)?.isEmpty == false)

        // A new scanner reuses the persisted sources without picker access.
        let restarted = LibraryScanner(database: db)
        for await _ in await restarted.scan(mode: .quick) {}
        try await restarted.addRoot(audio)
        #expect(try await restarted.roots().first?.id == root.id)
        #expect(try await TrackRepository(database: db).fetchAll().map(\.id) == [track.id])
        #expect(try FileManager.default.attributesOfItem(atPath: audio.path)[.posixPermissions] as? Int == 0o444)
    }

    @Test("scan with no roots finishes immediately")
    func scanWithNoRootsFinishes() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)

        var events: [ScanProgress] = []
        for await event in await scanner.scan() {
            events.append(event)
        }

        // Should produce nothing or just finish cleanly — no crash
        #expect(!events.contains {
            if case .error = $0 {
                return true
            }
            return false
        })
    }

    @Test("scan emits started and finished events")
    func scanEmitsLifecycleEvents() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        var events: [ScanProgress] = []
        for await event in await scanner.scan(mode: .full) {
            events.append(event)
        }

        let hasStarted = events.contains {
            if case .started = $0 {
                return true
            }
            return false
        }
        let hasFinished = events.contains {
            if case .finished = $0 {
                return true
            }
            return false
        }
        #expect(hasStarted)
        #expect(hasFinished)
    }

    @Test("a pending full_rescan request upgrades a quick scan to full and is cleared when it finishes (#425)")
    func pendingRequestUpgradesQuickScan() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let maintenance = PendingMaintenanceRepository(database: db)
        try await scanner.addRoot(sampleLibraryURL)

        // First full scan populates; M045's own request is consumed by it.
        for await _ in await scanner.scan(mode: .full) {}
        #expect(try await maintenance.hasRequest(task: PendingMaintenance.Task.fullRescan) == false)

        // A plain quick scan of an unchanged library skips everything.
        var quick: ScanProgress.Summary?
        for await event in await scanner.scan(mode: .quick) {
            if case let .finished(summary) = event {
                quick = summary
            }
        }
        let skippedWhenQuick = try #require(quick).skipped
        #expect(skippedWhenQuick > 0)

        // With a request outstanding, the same quick scan re-reads every file.
        try await maintenance.request(task: PendingMaintenance.Task.fullRescan, requestedBy: "test")
        var upgraded: ScanProgress.Summary?
        for await event in await scanner.scan(mode: .quick) {
            if case let .finished(summary) = event {
                upgraded = summary
            }
        }
        let result = try #require(upgraded)
        #expect(result.skipped == 0)
        #expect(result.updated == skippedWhenQuick)
        #expect(try await maintenance.hasRequest(task: PendingMaintenance.Task.fullRescan) == false)
    }

    @Test("full scan inserts audio files into database")
    func scanInsertsAudioFiles() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        for await _ in await scanner.scan(mode: .full) {}

        let trackRepo = TrackRepository(database: db)
        let count = try await trackRepo.count()
        // Sample library has 13 real audio tracks + 2 edge-case audio files (no-tags + unicode)
        // = 15 audio files; hidden + artwork.psd + cover.jpg + .lrc are skipped
        #expect(count >= 10, "Expected at least 10 tracks, got \(count)")
    }

    @Test("quick scan skips unchanged files on second pass")
    func quickScanSkipsUnchanged() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        // Full scan first
        for await _ in await scanner.scan(mode: .full) {}

        // Second pass (quick)
        var skipped = 0
        for await event in await scanner.scan(mode: .quick) {
            if case .processed(_, outcome: .skippedUnchanged) = event {
                skipped += 1
            }
        }
        #expect(skipped > 0, "Expected unchanged files to be skipped on quick scan")
    }

    @Test("scan summary reports correct totals")
    func scanSummaryTotals() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        var summary: ScanProgress.Summary?
        for await event in await scanner.scan(mode: .full) {
            if case let .finished(s) = event {
                summary = s
            }
        }

        let s = try #require(summary)
        #expect(s.inserted > 0)
        #expect(s.errors == 0 || s.errors < s.inserted, "Errors should not dominate")
    }

    @Test("concurrent scan attempt yields scanAlreadyInProgress error")
    func concurrentScanFails() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        // Start first scan
        let stream1 = await scanner.scan(mode: .full)
        var iter1 = stream1.makeAsyncIterator()
        _ = await iter1.next() // pull first event to ensure scan started

        // Start a second scan — should immediately emit an error
        var secondScanError = false
        for await event in await scanner.scan(mode: .full) {
            if case .error = event {
                secondScanError = true
            }
        }
        #expect(secondScanError)

        // Drain the first scan
        while await iter1.next() != nil {}
    }

    @Test("cancelling the scan consumer stops the scan body (#266)")
    func cancellingConsumerStopsScan() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL
        try await scanner.addRoot(dir)

        // Consume the scan in a child task and cancel it the moment the scan
        // signals `.started` — before the coordinator has imported anything
        // (`.started` is emitted ahead of walking + importing). With the fix,
        // `continuation.onTermination` cancels the underlying scan task, so the
        // coordinator's cooperative `Task.isCancelled` checks trip almost
        // immediately and very few (often zero) files are imported. Without it,
        // the unstructured Task keeps running to completion in the background
        // and imports every file regardless of the cancellation.
        let consumer = Task {
            for await event in await scanner.scan(mode: .full) {
                if case .started = event {
                    break
                }
            }
        }
        consumer.cancel()
        await consumer.value

        // Give any *leaked* (uncancelled) background scan generous time to run
        // to completion. The full sample-library scan finishes well within this
        // window, so if cancellation did not propagate every file would be in
        // the DB by now.
        try await Task.sleep(nanoseconds: 500_000_000)

        let trackRepo = TrackRepository(database: db)
        let count = try await trackRepo.count()
        #expect(
            count < 10,
            "Cancelling the consumer should stop the scan; imported \(count) tracks (full library is ~15)"
        )
    }

    @Test("source removal waits for the scan producer to finish")
    func rootRemovalGuardAndScanWaiter() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        try await scanner.addRoot(sampleLibraryURL)
        let rootID = try #require(try await scanner.roots().first?.id)
        let stream = await scanner.scan(mode: .full)
        var iterator = stream.makeAsyncIterator()
        while let event = await iterator.next() {
            if case .started = event {
                break
            }
        }

        do {
            try await scanner.removeRoot(id: rootID)
            Issue.record("a running scan must prevent source removal")
        } catch let error as LibraryError {
            if case .scanAlreadyInProgress = error {} else {
                throw error
            }
        }
        await scanner.waitForScanToFinish()
        try await scanner.removeRoot(id: rootID)
        #expect(try await scanner.roots().isEmpty)
        while await iterator.next() != nil {}
    }

    @Test("a bookmark resolving to a different mount path preserves the old library")
    func movedSourceFailsClosed() async throws {
        let db = try await makeDB()
        // The bookmark resolves to a local fixture; inject its NAS identity so
        // this exercises the full scanner without contacting a real server.
        let scanner = LibraryScanner(database: db, networkRootClassifier: { _ in true })
        let root = try sampleLibraryURL
        let bookmark = try LibraryLocation.bookmark(for: root)
        let registered = try await LibraryRootRepository(database: db).upsert(LibraryRoot(
            path: root.path + "-original-mount", bookmark: bookmark, addedAt: 1
        ))
        let id = try #require(registered.id)
        let trackRepo = TrackRepository(database: db)
        let knownTrackID = try await trackRepo.upsert(Track(
            fileURL: URL(fileURLWithPath: registered.path).appendingPathComponent("known.mp3").absoluteString,
            title: "Saved NAS song", playCount: 7, rating: 70, loved: true, addedAt: 1, updatedAt: 1
        ))
        let before = try await trackRepo.fetch(id: knownTrackID)
        var summary: ScanProgress.Summary?
        var sourceMoved = false
        for await event in await scanner.scan(mode: .full) {
            if case let .error(_, error as LibraryError) = event,
               case .sourceMoved = error {
                sourceMoved = true
            }
            if case let .finished(value) = event {
                summary = value
            }
        }
        #expect(sourceMoved)
        #expect(try await trackRepo.count() == 1)
        #expect(try await trackRepo.fetch(id: knownTrackID) == before)
        #expect(try await LibraryRootRepository(database: db).fetch(id: id).isInaccessible)
        #expect(try #require(summary).errors == 1)
        #expect(try await PendingMaintenanceRepository(database: db).hasRequest(task: PendingMaintenance.Task.fullRescan))
    }

    @Test("the same share remounted at a new path moves the source and keeps its songs")
    func remountedShareRelocates() async throws {
        let db = try await makeDB()
        // The bookmark resolves to the fixture; inject that it is a NAS and
        // that the share it is mounted from is the one saved with it.
        let scanner = LibraryScanner(
            database: db,
            networkRootClassifier: { _ in true },
            sameShareMatcher: { _, _ in true }
        )
        let root = try sampleLibraryURL
        let bookmark = try LibraryLocation.bookmark(for: root)
        let oldMount = root.path + "-original-mount"
        let registered = try await LibraryRootRepository(database: db).upsert(LibraryRoot(
            path: oldMount, bookmark: bookmark, addedAt: 1
        ))
        let id = try #require(registered.id)
        let trackRepo = TrackRepository(database: db)
        let relative = "Artist A/Album One/02 - Second Track.mp3"
        let savedID = try await trackRepo.upsert(Track(
            fileURL: URL(fileURLWithPath: oldMount).appendingPathComponent(relative).absoluteString,
            title: "Saved NAS song", playCount: 7, rating: 70, loved: true, addedAt: 1, updatedAt: 1
        ))

        var sourceMoved = false
        for await event in await scanner.scan(mode: .full) {
            if case let .error(_, error as LibraryError) = event, case .sourceMoved = error {
                sourceMoved = true
            }
        }

        #expect(!sourceMoved)
        let relocated = try await LibraryRootRepository(database: db).fetch(id: id)
        #expect(relocated.path != oldMount)
        #expect(!relocated.isInaccessible)
        let saved = try await trackRepo.fetch(id: savedID)
        #expect(saved.fileURL.hasSuffix("/Artist%20A/Album%20One/02%20-%20Second%20Track.mp3"))
        #expect(!saved.fileURL.contains("-original-mount"))
        #expect(saved.playCount == 7, "history stays with the same row")
        #expect(saved.loved)
        #expect(!saved.disabled)
        let sameFile = try await trackRepo.fetchAll().filter { $0.fileURL == saved.fileURL }
        #expect(sameFile.count == 1, "the scan found the moved row instead of importing a duplicate")
    }

    @Test("a different share at the moved path still fails closed")
    func differentShareStillFailsClosed() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(
            database: db,
            networkRootClassifier: { _ in true },
            sameShareMatcher: { _, _ in false }
        )
        let root = try sampleLibraryURL
        let registered = try await LibraryRootRepository(database: db).upsert(LibraryRoot(
            path: root.path + "-original-mount", bookmark: LibraryLocation.bookmark(for: root), addedAt: 1
        ))
        var sourceMoved = false
        for await event in await scanner.scan(mode: .full) {
            if case let .error(_, error as LibraryError) = event, case .sourceMoved = error {
                sourceMoved = true
            }
        }
        #expect(sourceMoved)
        #expect(try await LibraryRootRepository(database: db).fetch(id: #require(registered.id)).path == registered.path)
    }

    // MARK: - scanSingleFile

    @Test("scanSingleFile inserts a single audio file into the database")
    func scanSingleFileInserts() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL

        // Pick the first audio file from the fixture directory
        let audioFile = FileManager.default
            .enumerator(at: dir, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .first { url in
                let ext = url.pathExtension.lowercased()
                return ["flac", "mp3", "aac", "m4a", "wav", "ogg", "opus"].contains(ext)
            }
        let url = try #require(audioFile, "No audio file found in fixture directory")

        let summary = try await scanner.scanSingleFile(url: url)
        #expect(summary.inserted + summary.updated == 1)
        #expect(summary.errors == 0)
    }

    @Test("scanSingleFile on a non-existent file records an error")
    func scanSingleFileNonExistent() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let url = URL(fileURLWithPath: "/tmp/does_not_exist_bocan_test.flac")

        let summary = try await scanner.scanSingleFile(url: url)
        #expect(summary.errors >= 1)
    }

    @Test("unmount events keep indexed tracks while marking the source offline")
    func offlineSourceEventsKeepTracks() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("track.mp3")
        try FileManager.default.copyItem(
            at: sampleLibraryURL.appendingPathComponent("Artist A/Album One/01 - First Track.mp3"), to: audio
        )
        try await scanner.addRoot(root)
        for await _ in await scanner.scan(mode: .full) {}
        #expect(try await TrackRepository(database: db).count() == 1)

        try FileManager.default.removeItem(at: root)
        await scanner.handleFSChange(urls: [audio, root])

        let tracks = try await TrackRepository(database: db).fetchAllIncludingDisabled()
        #expect(tracks.count == 1)
        #expect(tracks.allSatisfy { !$0.disabled })
        #expect(try await scanner.roots().first?.isInaccessible == true)
    }

    @Test("a deletion event still disables a track while its source is connected")
    func connectedSourceDeletionDisablesTrack() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("track.mp3")
        try FileManager.default.copyItem(
            at: sampleLibraryURL.appendingPathComponent("Artist A/Album One/01 - First Track.mp3"), to: audio
        )
        try await scanner.addRoot(root)
        for await _ in await scanner.scan(mode: .full) {}
        try FileManager.default.removeItem(at: audio)

        await scanner.handleFSChange(urls: [audio])
        let tracks = try await TrackRepository(database: db).fetchAllIncludingDisabled()
        #expect(tracks.count == 1)
        // Swift Testing's call macro cannot infer rethrows from a key path.
        // swiftformat:disable:next preferKeyPath
        #expect(tracks.allSatisfy { $0.disabled })
        #expect(try await scanner.roots().first?.isInaccessible == false)
    }

    // MARK: - audioFiles(under:)

    @Test("audioFiles(under:) returns audio files from fixture directory")
    func audioFilesFindsAudioInDirectory() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = try sampleLibraryURL

        let found = await scanner.audioFiles(under: dir)
        #expect(!found.isEmpty, "Expected audio files in the fixture directory")
        #expect(found.allSatisfy { TagReader.isSupported($0) })
    }

    @Test("audioFiles(under:) returns empty for a directory with no audio")
    func audioFilesEmptyForNonAudioDirectory() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bocan_empty_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let found = await scanner.audioFiles(under: dir)
        #expect(found.isEmpty)
    }

    @Test("audioFiles(under:) recursively finds files in subdirectories")
    func audioFilesRecursive() async throws {
        let db = try await makeDB()
        let scanner = LibraryScanner(database: db)

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bocan_recursive_\(UUID().uuidString)")
        let sub = root.appendingPathComponent("Artist/Album")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create two stub audio files (zero-byte — just testing enumeration, not tag reading)
        let f1 = sub.appendingPathComponent("track1.mp3")
        let f2 = sub.appendingPathComponent("track2.flac")
        FileManager.default.createFile(atPath: f1.path, contents: nil)
        FileManager.default.createFile(atPath: f2.path, contents: nil)

        // FileManager.enumerator returns canonical (symlink-resolved) paths, e.g.
        // /private/var/... on macOS where /var is a symlink.  Normalise both sides.
        let found = await scanner.audioFiles(under: root)
        let foundPaths = Set(found.map { ($0.path as NSString).standardizingPath })
        #expect(found.count == 2)
        #expect(foundPaths.contains((f1.path as NSString).standardizingPath))
        #expect(foundPaths.contains((f2.path as NSString).standardizingPath))
    }
}

// MARK: - LibraryLocation tests

@Suite("LibraryLocation")
struct LibraryLocationTests {
    @Test("applicationSupportDirectory returns a valid path under ~/Library")
    func applicationSupportDirectoryExists() {
        let dir = LibraryLocation.applicationSupportDirectory
        #expect(dir.path.contains("WMusic"))
        #expect(FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("coverArtCacheDirectory is inside applicationSupportDirectory")
    func coverArtCacheDirectoryIsNested() {
        let cache = LibraryLocation.coverArtCacheDirectory
        #expect(cache.path.contains("CoverArt"))
        #expect(FileManager.default.fileExists(atPath: cache.path))
    }

    @Test("bookmark roundtrip resolves to the same path")
    func bookmarkRoundtrip() throws {
        let dir = LibraryLocation.applicationSupportDirectory
        let bookmark = try LibraryLocation.bookmark(for: dir)
        let (resolved, isStale) = try LibraryLocation.resolve(bookmark)
        #expect(resolved.path == dir.path)
        #expect(!isStale)
    }
}

import AppKit
import Foundation
import Library
import Persistence
import Testing
@testable import UI

@Suite("Artwork refresh after save")
@MainActor
struct ArtworkRefreshTests {
    private func image(_ color: NSColor, in directory: URL, name: String) throws -> (URL, Data) {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let rgb = try #require(color.usingColorSpace(.deviceRGB))
        let pixels = try #require(bitmap.bitmapData)
        for y in 0 ..< 8 {
            for x in 0 ..< 8 {
                let offset = y * bitmap.bytesPerRow + x * 4
                pixels[offset] = UInt8(rgb.redComponent * 255)
                pixels[offset + 1] = UInt8(rgb.greenComponent * 255)
                pixels[offset + 2] = UInt8(rgb.blueComponent * 255)
                pixels[offset + 3] = 255
            }
        }
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let url = directory.appendingPathComponent(name + ".png")
        try data.write(to: url)
        return (url, data)
    }

    @Test("Saving art refreshes list siblings and the player without restarting playback or losing selection")
    func refreshSavedArtworkInPlace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (oldURL, _) = try self.image(.red, in: directory, name: "old")
        let (newURL, _) = try self.image(.blue, in: directory, name: "new")
        let db = try await Database(location: .inMemory)
        let covers = CoverArtRepository(database: db)
        try await covers.save(CoverArt(hash: "old", path: oldURL.path))
        try await covers.save(CoverArt(hash: "new", path: newURL.path))
        let artist = try await ArtistRepository(database: db).findOrCreate(name: "Artist")
        let albums = AlbumRepository(database: db)
        let album = try await albums.findOrCreate(title: "Album", albumArtistID: artist.id)
        let albumID = try #require(album.id)
        try await albums.setCoverArt(albumID: albumID, hash: "old", path: oldURL.path)
        let repo = TrackRepository(database: db)
        var first = Track(fileURL: "file:///synthetic/a.flac", title: "A", artistID: artist.id, albumID: albumID, addedAt: 0, updatedAt: 0)
        first.id = try await repo.insert(first)
        var second = Track(fileURL: "file:///synthetic/b.flac", title: "B", artistID: artist.id, albumID: albumID, addedAt: 0, updatedAt: 0)
        second.id = try await repo.insert(second)
        let engine = MockTransport()
        defer { engine.finishState() }
        let library = LibraryViewModel(database: db, engine: engine)
        await library.tracks.load()
        await library.albums.load()
        library.albums.selectedAlbumID = albumID
        library.albums.gridScrollOffset = 500
        library.tracks.selection = [first.id, second.id]
        let order = library.tracks.rows.map(\.id)
        let selection = library.tracks.selection
        library.nowPlaying.setCurrentTrack(first)
        let deadline = Date().addingTimeInterval(3)
        while library.nowPlaying.artwork == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(library.nowPlaying.artwork != nil)
        let oldImage = library.nowPlaying.artwork
        let version = library.tracks.rowsVersion

        // A cover-only save can leave the Track byte-for-byte unchanged;
        // the album path still has to be refreshed before rebuilding rows.
        try await albums.setCoverArt(albumID: albumID, hash: "new", path: newURL.path)
        try await albums.setYear(albumID: albumID, year: 2026)
        try await library.refreshTracks(ids: [#require(first.id)])

        #expect(library.tracks.rows.allSatisfy { $0.coverArtPath == newURL.path })
        #expect(library.tracks.rowsVersion == version + 1)
        #expect(library.tracks.rows.map(\.id) == order)
        #expect(library.tracks.selection == selection)
        #expect(library.albums.albums.first?.coverArtPath == newURL.path)
        #expect(library.albums.selectedAlbumID == albumID && library.albums.gridScrollOffset == 500)
        #expect(library.nowPlaying.artwork !== oldImage)
        let bytes = try #require(library.nowPlaying.artwork?.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: bytes))
        let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        #expect(pixel.blueComponent > pixel.redComponent + 0.5, "Expected blue replacement, got \(pixel)")
        #expect(library.nowPlaying.nowPlayingTrackID == first.id)
        #expect(engine.playCallCount == 0 && engine.pauseCallCount == 0)
        #expect(engine.loadedURL == nil && engine.seekTarget == nil)
    }

    @Test("Reopening the editor shows saved cached artwork even when the source is unavailable")
    func editorReadsSavedArtwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (url, data) = try self.image(.green, in: directory, name: "saved")
        let db = try await Database(location: .inMemory)
        try await CoverArtRepository(database: db).save(CoverArt(hash: "saved", path: url.path, source: "user"))
        var track = Track(fileURL: "file:///unmounted/synthetic.flac", title: "Saved", addedAt: 0, updatedAt: 0)
        track.coverArtHash = "saved"
        let id = try await TrackRepository(database: db).insert(track)
        let vm = try TagEditorViewModel(service: MetadataEditService(database: db), trackIDs: [id])
        await vm.load()
        #expect(vm.existingArtData == data)
        #expect(vm.singleTrack?.id == id)
    }

    @Test("Choosing a replacement after Remove saves the replacement instead of silently clearing it")
    func replacementAfterRemove() async throws {
        let db = try await Database(location: .inMemory)
        let vm = try TagEditorViewModel(service: MetadataEditService(database: db), trackIDs: [])
        vm.clearArtwork()
        let replacement = Data([1, 2, 3])
        vm.pendingArtData = replacement
        #expect(!vm.artworkCleared)
        #expect(vm.pendingArtData == replacement)
    }
}

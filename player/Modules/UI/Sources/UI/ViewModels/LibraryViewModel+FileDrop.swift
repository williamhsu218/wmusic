import Foundation
import Library
import Persistence

public extension LibraryViewModel {
    /// Handles a drag-and-drop of URLs onto the main window.
    ///
    /// Playlist files (`.m3u`, `.m3u8`, `.pls`, `.xspf`, `.cue`) are routed to
    /// ``PlaylistImportService``; audio files/directories go to the scanner.
    @discardableResult
    func addDroppedURLs(_ urls: [URL]) async -> [Int64] {
        guard scanner != nil else { return [] }
        let playlistExts: Set = ["m3u", "m3u8", "pls", "xspf", "cue"]
        let playlists = urls.filter { playlistExts.contains($0.pathExtension.lowercased()) }
        let audio = urls.filter { !playlistExts.contains($0.pathExtension.lowercased()) }
        var added: [URL] = []
        if !audio.isEmpty {
            added = await self.addURLs(audio)
            if !added.isEmpty {
                await self.scanTask?.value
            }
        }
        if !playlists.isEmpty {
            await self.importDroppedPlaylists(playlists)
        }
        guard !added.isEmpty else { return [] }
        do {
            let paths = added.flatMap { url in
                [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path]
            }
            return try await TrackRepository(database: self.database).fetchAll(sourcePaths: paths).compactMap(\.id)
        } catch {
            self.log.error("library.drop.readback.failed", ["error": String(reflecting: error)])
            return []
        }
    }
}

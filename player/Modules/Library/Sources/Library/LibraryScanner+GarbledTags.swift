import Foundation
import Metadata
import Persistence

/// What a garbled-tag repair did.
public struct GarbledTagRepairSummary: Sendable, Equatable {
    /// Songs whose garbled names were found and read again.
    public let repaired: Int
    /// Songs found garbled whose files could not be read (offline NAS, say).
    public let failed: Int

    public init(repaired: Int, failed: Int) {
        self.repaired = repaired
        self.failed = failed
    }
}

// MARK: - Garbled Chinese tags

public extension LibraryScanner {
    /// Finds songs whose title, artist or album is Chinese garbled by an old
    /// GBK tagger ("ÖÜ½ÜÂ×" for "周杰伦") and reads each file again. Tag
    /// reading now restores such text, so the rescan brings in the right
    /// names through the normal import, and the song keeps its ID, play
    /// count and playlists. Artists and albums left empty by the move to
    /// the correct spelling are removed. Files are not modified.
    ///
    /// Throws `scanAlreadyInProgress` while a library scan runs.
    func repairGarbledTags() async throws -> GarbledTagRepairSummary {
        guard !self.isScanning else { throw LibraryError.scanAlreadyInProgress }
        let trackRepo = TrackRepository(database: self.database)
        let garbled = try await trackRepo.latinTextCandidates().filter { track in
            track.names.contains { TagTextRepair.repaired($0) != nil }
        }
        self.log.notice("library.garbledTags.start", ["count": garbled.count])
        var repaired = 0
        var failed = 0
        for track in garbled {
            try Task.checkCancellation()
            guard let url = URL(string: track.fileURL) else {
                failed += 1
                continue
            }
            do {
                let summary = try await self.scanSingleFile(url: url)
                if summary.errors == 0 {
                    repaired += 1
                } else {
                    failed += 1
                }
            } catch {
                failed += 1
                self.log.warning("library.garbledTags.rescanFailed", ["id": track.id, "error": String(reflecting: error)])
            }
        }
        if repaired > 0 {
            let oldArtists = garbled.flatMap { [$0.artistID, $0.albumArtistID] }.compactMap(\.self)
            do {
                _ = try await AlbumRepository(database: self.database).pruneOrphans()
                try await ArtistRepository(database: self.database).deleteUnreferenced(ids: oldArtists)
            } catch {
                // Empty rows linger in the lists; the songs are already fixed.
                self.log.warning("library.garbledTags.pruneFailed", ["error": String(reflecting: error)])
            }
        }
        self.log.notice("library.garbledTags.end", ["repaired": repaired, "failed": failed])
        return GarbledTagRepairSummary(repaired: repaired, failed: failed)
    }
}

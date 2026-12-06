import Foundation
import GRDB

/// A song whose title, artist or album holds accented Latin letters, the
/// shape GBK text takes when it was read as Latin-1. The caller decides
/// which are really garbled; this only narrows the library down.
public struct LatinTextTrack: Sendable, Equatable {
    public let id: Int64
    public let fileURL: String
    public let title: String?
    public let artistID: Int64?
    public let artistName: String?
    public let albumArtistID: Int64?
    public let albumArtistName: String?
    public let albumTitle: String?

    /// Every name the song shows, for checking each one.
    public var names: [String] {
        [self.title, self.artistName, self.albumArtistName, self.albumTitle].compactMap(\.self)
    }
}

public extension TrackRepository {
    /// GLOB for a character from U+00A1 to U+00FE, where every byte of a
    /// GB2312 character lands when read as Latin-1 (or Windows-1252).
    static let latinMojibakeGlob = "*[\u{A1}-\u{FE}]*"

    /// Active songs with a title, artist, album artist or album in the
    /// Latin-1 accented range.
    func latinTextCandidates() async throws -> [LatinTextTrack] {
        try await self.database.read { db in
            let glob = Self.latinMojibakeGlob
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT tracks.id, tracks.file_url, tracks.title,
                       tracks.artist_id, artist.name AS artist_name,
                       COALESCE(tracks.album_artist_id, albums.album_artist_id) AS album_artist_id,
                       album_artist.name AS album_artist_name,
                       albums.title AS album_title
                FROM tracks
                LEFT JOIN artists AS artist ON artist.id = tracks.artist_id
                LEFT JOIN albums ON albums.id = tracks.album_id
                LEFT JOIN artists AS album_artist
                       ON album_artist.id = COALESCE(tracks.album_artist_id, albums.album_artist_id)
                WHERE tracks.disabled = 0
                  AND (tracks.title GLOB ? OR artist.name GLOB ? OR album_artist.name GLOB ? OR albums.title GLOB ?)
                ORDER BY tracks.id
                """,
                arguments: [glob, glob, glob, glob]
            )
            return rows.map { row in
                LatinTextTrack(
                    id: row["id"],
                    fileURL: row["file_url"],
                    title: row["title"],
                    artistID: row["artist_id"],
                    artistName: row["artist_name"],
                    albumArtistID: row["album_artist_id"],
                    albumArtistName: row["album_artist_name"],
                    albumTitle: row["album_title"]
                )
            }
        }
    }
}

public extension ArtistRepository {
    /// Deletes those of `ids` that no song or album points at any more, as
    /// after a repair moved their songs to a correctly spelled artist.
    /// Returns how many went.
    @discardableResult
    func deleteUnreferenced(ids: [Int64]) async throws -> Int {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return 0 }
        return try await self.database.write { db in
            var deleted = 0
            for offset in stride(from: 0, to: unique.count, by: 500) {
                let batch = Array(unique[offset ..< min(offset + 500, unique.count)])
                let placeholders = batch.map { _ in "?" }.joined(separator: ",")
                try db.execute(
                    sql: """
                    DELETE FROM artists
                    WHERE id IN (\(placeholders))
                      AND NOT EXISTS (SELECT 1 FROM tracks WHERE tracks.artist_id = artists.id OR tracks.album_artist_id = artists.id)
                      AND NOT EXISTS (SELECT 1 FROM albums WHERE albums.album_artist_id = artists.id)
                    """,
                    arguments: StatementArguments(batch)
                )
                deleted += db.changesCount
            }
            return deleted
        }
    }
}

import Foundation
import GRDB

/// What `relocate` moved: the songs now under the new path, and the songs it
/// left where they were because the new path already held a row for them.
public struct LibraryRootRelocation: Sendable, Equatable {
    public let movedTracks: Int
    public let conflictingTracks: Int

    public init(movedTracks: Int, conflictingTracks: Int) {
        self.movedTracks = movedTracks
        self.conflictingTracks = conflictingTracks
    }
}

public extension LibraryRootRepository {
    /// Moves a source folder, and every song saved under it, to the path its
    /// volume is mounted at now (a NAS share remounted as "Music-1", say).
    ///
    /// One transaction: the root's path and bookmark, each song's file URL and
    /// display path. Song rows keep their IDs, so play counts, ratings,
    /// playlists, queue entries and listening history stay attached. A song
    /// whose new URL already exists (imported earlier from the new mount) is
    /// left at the old path and counted as a conflict; the next scan of the
    /// folder treats it as missing, exactly as before this existed.
    ///
    /// Throws if another source already uses `newPath`; nothing changes then.
    @discardableResult
    func relocate(rootID: Int64, to newPath: String, bookmark: Data) async throws -> LibraryRootRelocation {
        try await self.database.write { db in
            guard let root = try LibraryRoot.fetchOne(db, key: rootID) else {
                throw PersistenceError.notFound(entity: "library_roots", id: rootID)
            }
            let oldPath = Self.trimmedDirectory(root.path)
            let newPath = Self.trimmedDirectory(newPath)
            try db.execute(
                sql: "UPDATE library_roots SET path = ?, bookmark = ?, is_inaccessible = 0 WHERE id = ?",
                arguments: [newPath, bookmark, rootID]
            )
            guard oldPath != newPath else {
                return LibraryRootRelocation(movedTracks: 0, conflictingTracks: 0)
            }

            let newURLPrefix = Self.directoryURLString(newPath)
            let newPathPrefix = newPath == "/" ? "/" : newPath + "/"
            var moved = 0
            var conflicting = 0
            // The saved rows may spell the old folder composed or decomposed,
            // and the URL form percent-encodes each spelling differently.
            for oldSpelling in Self.unicodeSpellings(oldPath) {
                let oldURLPrefix = Self.directoryURLString(oldSpelling)
                let oldPathPrefix = oldSpelling == "/" ? "/" : oldSpelling + "/"
                try db.execute(
                    sql: """
                    UPDATE OR IGNORE tracks
                    SET file_url = ? || substr(file_url, length(?) + 1),
                        file_path_display = CASE
                            WHEN substr(file_path_display, 1, length(?)) = ?
                            THEN ? || substr(file_path_display, length(?) + 1)
                            ELSE file_path_display
                        END
                    WHERE substr(file_url, 1, length(?)) = ?
                    """,
                    arguments: [
                        newURLPrefix, oldURLPrefix,
                        oldPathPrefix, oldPathPrefix, newPathPrefix, oldPathPrefix,
                        oldURLPrefix, oldURLPrefix,
                    ]
                )
                moved += db.changesCount
                conflicting += try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tracks WHERE substr(file_url, 1, length(?)) = ?",
                    arguments: [oldURLPrefix, oldURLPrefix]
                ) ?? 0
            }
            return LibraryRootRelocation(movedTracks: moved, conflictingTracks: conflicting)
        }
    }

    private static func trimmedDirectory(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// `file:///Volumes/Music/`, the prefix every saved song URL under the
    /// folder starts with (`URL.absoluteString`, as the importer stores it).
    private static func directoryURLString(_ path: String) -> String {
        let string = URL(fileURLWithPath: path, isDirectory: true).absoluteString
        return string.hasSuffix("/") ? string : string + "/"
    }

    private static func unicodeSpellings(_ path: String) -> [String] {
        // Byte comparison: Swift's String equality treats composed and
        // decomposed forms as equal, but SQLite compares bytes.
        var spellings: [String] = []
        for candidate in [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
            where !spellings.contains(where: { Array($0.utf8) == Array(candidate.utf8) }) {
            spellings.append(candidate)
        }
        return spellings
    }
}

import Foundation
import GRDB

public extension TrackRepository {
    /// Renew access without overwriting play counts or other concurrent edits.
    func setFileBookmark(_ bookmark: Data, for trackID: Int64) async throws {
        try await self.database.write { db in
            try db.execute(sql: "UPDATE tracks SET file_bookmark = ? WHERE id = ?", arguments: [bookmark, trackID])
        }
    }

    /// The saved file URL of each song in `ids` that still exists. A rescan
    /// can move a remounted NAS folder after a queue captured its songs'
    /// URLs; this reads the paths the library holds now, in batches.
    func fileURLs(ids: [Int64]) async throws -> [Int64: String] {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return [:] }
        return try await self.database.read { db in
            var urls: [Int64: String] = [:]
            for offset in stride(from: 0, to: unique.count, by: 500) {
                let batch = Array(unique[offset ..< min(offset + 500, unique.count)])
                let placeholders = batch.map { _ in "?" }.joined(separator: ",")
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT id, file_url FROM tracks WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(batch)
                )
                for row in rows {
                    urls[row["id"]] = row["file_url"]
                }
            }
            return urls
        }
    }

    /// Reads only the saved rows covered by the supplied file/folder paths.
    /// Matching is lexical: an import must never stat unrelated library URLs.
    func fetchAll(sourcePaths: [String]) async throws -> [Track] {
        let variants = Array(Set(sourcePaths.flatMap { Self.sourceURLVariants($0) }))
        guard !variants.isEmpty else { return [] }
        return try await self.database.read { db in
            var tracks: [Int64: Track] = [:]
            // Bound both SQLite's expression depth and argument count when a
            // legacy library has thousands of individually selected files.
            for offset in stride(from: 0, to: variants.count, by: 128) {
                let batch = variants[offset ..< min(offset + 128, variants.count)]
                let predicate = batch.map { _ in "(file_url = ? OR substr(file_url, 1, length(?)) = ?)" }
                    .joined(separator: " OR ")
                let arguments = batch.flatMap { url in
                    let prefix = url.hasSuffix("/") ? url : url + "/"
                    return [url, prefix, prefix]
                }
                for track in try Track.filter(Column("disabled") == false)
                    .filter(sql: predicate, arguments: StatementArguments(arguments)).fetchAll(db) {
                    if let id = track.id {
                        tracks[id] = track
                    }
                }
            }
            return tracks.values.sorted { ($0.id ?? 0) < ($1.id ?? 0) }
        }
    }

    /// Fetches active tracks belonging to a registered music folder or file.
    /// Root IDs resolve to existing paths: older libraries do not persist a
    /// per-track root foreign key, and nested roots intentionally share songs.
    func fetchAll(libraryRootID: Int64, query: String = "") async throws -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await self.database.read { db in
            guard let root = try LibraryRoot.fetchOne(db, key: libraryRootID) else {
                throw PersistenceError.notFound(entity: "library_roots", id: libraryRootID)
            }
            let rootURLs = Self.sourceURLVariants(root.path)
            let predicate = rootURLs.map { _ in
                "(file_url = ? OR substr(file_url, 1, length(?)) = ?)"
            }.joined(separator: " OR ")
            let arguments = rootURLs.flatMap { url in
                let prefix = url.hasSuffix("/") ? url : url + "/"
                return [url, prefix, prefix]
            }
            // Exact substr equality respects case and treats %, _ and other
            // characters literally while excluding similarly named siblings.
            var request = Track
                .filter(Column("disabled") == false)
                .filter(sql: predicate, arguments: StatementArguments(arguments))
            if !trimmed.isEmpty {
                request = request.filter(
                    sql: "id IN (SELECT rowid FROM tracks_fts WHERE tracks_fts MATCH ?)",
                    arguments: [SQL.escapeFTSTerm(trimmed)]
                )
            }
            return try request.order(Column("added_at").desc).fetchAll(db)
        }
    }

    private static func sourceURLVariants(_ path: String) -> Set<String> {
        var paths: Set<String> = [path]
        // Bookmarks and FSEvents can use the /private form of these standard
        // macOS aliases. Derive both lexically; browsing the saved index must
        // never stat, mount, or resolve symlinks on an unavailable NAS.
        let aliases = [("/var", "/private/var"), ("/tmp", "/private/tmp"), ("/etc", "/private/etc")]
        for (alias, canonical) in aliases {
            if path == alias || path.hasPrefix(alias + "/") {
                paths.insert(canonical + path.dropFirst(alias.count))
            } else if path == canonical || path.hasPrefix(canonical + "/") {
                paths.insert(alias + path.dropFirst(canonical.count))
            }
        }
        // Normalize before URI encoding, where accents become ASCII escapes.
        return Set(paths.flatMap { path in
            [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
                .map { URL(fileURLWithPath: $0, isDirectory: false).absoluteString }
        })
    }
}

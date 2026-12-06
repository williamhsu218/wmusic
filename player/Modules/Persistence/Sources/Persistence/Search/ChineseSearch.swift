import GRDB

/// The extra search passes for Chinese titles and names, run after the
/// full-text search and appended to its results.
///
/// Full-text search treats a run of Chinese characters as one word, so a
/// query for part of a name ("杰伦") finds nothing, and pinyin ("zjl",
/// "jielun") never matches characters. Two passes fill those gaps:
///
/// - a query holding Chinese characters matches as a substring, each
///   space-separated word somewhere in the title, artist, album or composer;
/// - a query of plain letters is tried as pinyin against every row whose
///   names hold Chinese characters.
///
/// Both run inside the caller's read, off the main actor. Rows the full-text
/// search already returned are skipped, so its ranking stays first.
enum ChineseSearch {
    // MARK: - Tracks

    static func extraTracks(_ query: String, excluding seen: Set<Int64>, db: GRDB.Database) throws -> [TrackSearchHit] {
        let columns = ["tracks.title", "artists.name", "albums.title", "tracks.composer"]
        let select = """
        SELECT tracks.*,
               artists.name          AS srch_artist_name,
               albums.cover_art_path AS srch_cover_art_path,
               albums.title          AS srch_album_title
        FROM tracks
        LEFT JOIN artists ON artists.id = tracks.artist_id
        LEFT JOIN albums  ON albums.id  = tracks.album_id
        WHERE tracks.disabled = 0
        """
        return try Self.extras(query, select: select, columns: columns, order: "tracks.title", db: db) { row in
            guard let id: Int64 = row["id"], !seen.contains(id) else { return nil }
            return try TrackSearchHit(row: row)
        } names: { row in
            [row["title"], row["srch_artist_name"], row["srch_album_title"], row["composer"]]
        }
    }

    // MARK: - Artists

    static func extraArtists(_ query: String, excluding seen: Set<Int64>, db: GRDB.Database) throws -> [Artist] {
        try Self.extras(
            query,
            select: "SELECT artists.* FROM artists WHERE 1",
            columns: ["artists.name"],
            order: "artists.name",
            db: db
        ) { row in
            guard let id: Int64 = row["id"], !seen.contains(id) else { return nil }
            return try Artist(row: row)
        } names: { row in
            [row["name"]]
        }
    }

    // MARK: - Albums

    static func extraAlbums(_ query: String, excluding seen: Set<Int64>, db: GRDB.Database) throws -> [Album] {
        let select = """
        SELECT albums.*, artists.name AS srch_artist_name
        FROM albums
        LEFT JOIN artists ON artists.id = albums.album_artist_id
        WHERE 1
        """
        return try Self.extras(
            query,
            select: select,
            columns: ["albums.title", "artists.name"],
            order: "albums.title",
            db: db
        ) { row in
            guard let id: Int64 = row["id"], !seen.contains(id) else { return nil }
            return try Album(row: row)
        } names: { row in
            [row["title"], row["srch_artist_name"]]
        }
    }

    // MARK: - Shared

    /// `GLOB` pattern for "holds a CJK ideograph" (extension A through the
    /// main block), the cheap SQL prefilter before the pinyin check.
    static let hanGlob = "*[\u{3400}-\u{9FFF}]*"

    private static func extras<Result>(
        _ query: String,
        select: String,
        columns: [String],
        order: String,
        db: GRDB.Database,
        decode: (Row) throws -> Result?,
        names: (Row) -> [String?]
    ) throws -> [Result] {
        if ChineseText.containsHan(query) {
            // Every word must appear in at least one of the columns.
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return [] }
            let clause = columns.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
            let predicate = words.map { _ in "(\(clause))" }.joined(separator: " AND ")
            let arguments = words.flatMap { word in
                Array(repeating: "%\(SQL.escapeLIKETerm(word))%", count: columns.count)
            }
            let rows = try Row.fetchCursor(
                db,
                sql: "\(select) AND (\(predicate)) ORDER BY \(order)",
                arguments: StatementArguments(arguments)
            )
            var results: [Result] = []
            while let row = try rows.next() {
                if let result = try decode(row) {
                    results.append(result)
                }
            }
            return results
        }
        guard let pinyin = ChineseText.pinyinQuery(query) else { return [] }
        let predicate = columns.map { "\($0) GLOB ?" }.joined(separator: " OR ")
        let rows = try Row.fetchCursor(
            db,
            sql: "\(select) AND (\(predicate)) ORDER BY \(order)",
            arguments: StatementArguments(Array(repeating: Self.hanGlob, count: columns.count))
        )
        var results: [Result] = []
        while let row = try rows.next() {
            let matches = names(row).contains { name in
                name.map { ChineseText.matchesPinyin(query: pinyin, in: $0) } ?? false
            }
            if matches, let result = try decode(row) {
                results.append(result)
            }
        }
        return results
    }
}

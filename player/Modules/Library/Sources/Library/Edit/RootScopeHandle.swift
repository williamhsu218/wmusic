import Foundation
import Observability
import Persistence

/// RAII wrapper around a security-scoped URL.
///
/// `init` calls `startAccessingSecurityScopedResource()`; `deinit` calls
/// `stopAccessingSecurityScopedResource()`.  This eliminates the bare-pair
/// pattern flagged in the ADR-004 audit (M3) and lets callers hold the scope
/// for the lifetime of a `let` binding without an explicit `defer`.
///
/// `URL` is `Sendable`; the class is `@unchecked Sendable` because the
/// underlying access counter is itself thread-safe and the wrapper has no
/// other mutable state.
final class RootScopeHandle: @unchecked Sendable {
    let url: URL

    init?(url: URL) {
        guard url.startAccessingSecurityScopedResource() else { return nil }
        self.url = url
    }

    deinit {
        self.url.stopAccessingSecurityScopedResource()
    }

    /// File and folder grants complement each other. A narrow old read-only
    /// bookmark must not hide a renewed write grant on an ancestor or file.
    static func acquire(for track: Track, roots: [LibraryRoot]) -> [RootScopeHandle] {
        guard let file = URL(string: track.fileURL) else { return [] }
        let path = LibrarySourcePath.lexical(file.path)
        var bookmarks = roots.filter {
            LibrarySourcePath.contains(filePath: path, root: $0)
        }.sorted { $0.path.count > $1.path.count }.map(\.bookmark)
        if let bookmark = track.fileBookmark {
            bookmarks.append(bookmark)
        }
        var seen: Set<Data> = []
        return bookmarks.compactMap { bookmark in
            guard seen.insert(bookmark).inserted else { return nil }
            do {
                return try RootScopeHandle(url: LibraryLocation.resolve(bookmark).url)
            } catch {
                AppLogger.make(.library).warning(
                    "file_access.bookmark_unavailable",
                    ["trackID": track.id ?? -1, "error": String(reflecting: error)]
                )
                return nil
            }
        }
    }
}

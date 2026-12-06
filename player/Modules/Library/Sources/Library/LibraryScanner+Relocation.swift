import Foundation
import Persistence

// MARK: - Remounted NAS roots

extension LibraryScanner {
    /// The saved bookmark's share (as macOS recorded it when the folder was
    /// added) against the share the resolved folder is mounted from now.
    /// Credentials are stripped and host, port and share name compared; DNS
    /// aliases are not resolved, so a different spelling of the server stays
    /// a move and fails closed.
    static func isSameNetworkShare(savedBookmark: Data, resolvedURL: URL) -> Bool {
        guard let saved = URL.resourceValues(
            forKeys: [.volumeURLForRemountingKey], fromBookmarkData: savedBookmark
        )?.volumeURLForRemounting,
            let savedShare = NetworkShareAddress.sanitized(saved) else { return false }
        let current: URL?
        do {
            current = try resolvedURL.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting
        } catch {
            return false
        }
        guard let current else { return false }
        return savedShare.matchesVolume(current)
    }

    /// Moves a remounted network root and its songs to `url`, the path its
    /// share is mounted at now. Returns false (and changes nothing) when the
    /// new path cannot be taken, such as another source already using it.
    func relocateRoot(_ root: LibraryRoot, id rootID: Int64, to url: URL) async -> Bool {
        do {
            let fresh = try LibraryLocation.bookmark(
                for: url,
                includingResourceValuesForKeys: LibraryLocation.rootBookmarkResourceKeys
            )
            let newPath = url.path // as addRoot saves it
            let result = try await self.rootRepo.relocate(rootID: rootID, to: newPath, bookmark: fresh)
            self.log.notice("library.root.relocated", [
                "id": rootID,
                "from": root.path,
                "to": newPath,
                "moved": result.movedTracks,
                "conflicts": result.conflictingTracks,
            ])
            return true
        } catch {
            self.log.warning("library.root.relocateFailed", [
                "id": rootID,
                "error": String(reflecting: error),
            ])
            return false
        }
    }
}

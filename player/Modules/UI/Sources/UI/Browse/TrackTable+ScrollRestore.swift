import AppKit
import Persistence

// MARK: - TrackTableScrollLink

/// What lets a rebuilt `TrackTable` open where the last one was left, and scroll
/// only when somebody asked it to. Both facts outlive the table, so neither can
/// be kept in its coordinator.
@MainActor
struct TrackTableScrollLink {
    let memory: ListScrollMemory
    let key: ListScrollMemory.Key
    /// `true` the first time it is given a request, `false` ever after, so a new
    /// table does not replay a jump an earlier one already made.
    let claimRequest: (Int) -> Bool
}

// MARK: - TrackTable + scrolling

extension TrackTable {
    /// Puts a new table back where this list was last left. Once per table, on
    /// the first pass with rows; after that the scroll position is the user's.
    func restoreScrollIfNeeded(coordinator: TrackTableCoordinator, tableView: NSTableView) {
        guard !coordinator.hasRestoredScroll, !coordinator.rows.isEmpty else { return }
        coordinator.hasRestoredScroll = true
        guard let link = self.scrollLink, let position = link.memory.position(for: link.key) else { return }
        position.apply(to: tableView) { row in
            (row.base as? Int64).flatMap { coordinator.dataSource?.row(forItemIdentifier: $0) }
        }
    }

    /// Records where the table was as it goes away. Read here and not while
    /// scrolling: a re-sort changes the rows without moving the viewport.
    static func rememberScroll(coordinator: TrackTableCoordinator) {
        guard coordinator.hasRestoredScroll, let link = coordinator.parent.scrollLink,
              let tableView = coordinator.tableView,
              let position = ListScrollMemory.Position(of: tableView, rowID: { index in
                  coordinator.dataSource?.itemIdentifier(forRow: index).map(AnyHashable.init)
              }) else { return }
        link.memory.save(position, for: link.key)
    }

    /// Carries out a pending "show me this song" request.
    func applyScrollIfNeeded(coordinator: TrackTableCoordinator, tableView: NSTableView) {
        guard let link = self.scrollLink, link.claimRequest(self.scrollRequest) else { return }
        // nowPlayingTrackID is Track.ID? (a double optional); flatten it.
        let target: Int64? = self.scrollTargetTrackID ?? self.nowPlayingTrackID.flatMap(\.self)
        if let target,
           let idx = coordinator.rows.firstIndex(where: { $0.id == target }) {
            tableView.scrollRowToVisible(idx)
        }
    }
}

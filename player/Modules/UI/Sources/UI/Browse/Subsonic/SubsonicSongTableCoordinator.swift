import AppKit
import Foundation
import SwiftUI

// MARK: - Coordinator

@MainActor
final class SubsonicSongTableCoordinator: NSObject, NSTableViewDelegate, NSMenuDelegate {
    var parent: SubsonicSongTable

    // Row data
    var rows: [SubsonicSongTableRow] = []
    var rowsByID: [String: SubsonicSongTableRow] = [:]

    // Snapshot-tracking
    /// What the last `updateNSView` applied: rows version and the ID list in
    /// the table's own order, which a header-click sort rewrites (#455).
    var applied = SubsonicSongTableUpdatePlan.Applied()
    var hasAppliedInitialSnapshot = false
    /// Row ID last driven onto the selection by the now-playing sync. Tracked so
    /// the selection only follows the playing track when it actually changes,
    /// leaving the user free to select other rows in between.
    var lastNowPlayingRowID: String?
    var lastRowDensity = UserDefaults.standard.string(forKey: "appearance.rowDensity") ?? "spacious"

    weak var tableView: NSTableView?
    var dataSource: SubsonicSongDiffableDataSource?

    private var paginationCooldown = false
    private let sortDefaults: UserDefaults
    private static let sortKey = "bocan.subsonicSongsTable.sort.v1"

    init(parent: SubsonicSongTable, sortDefaults: UserDefaults = .standard) {
        self.parent = parent
        self.sortDefaults = sortDefaults
    }

    func updateRows(_ newRows: [SubsonicSongTableRow]) {
        self.rowsByID = Dictionary(newRows.map { ($0.id, $0) }) { _, new in new }
        let previousIDs = Set(self.applied.ids)
        self.rows = self.applied.ids.compactMap { self.rowsByID[$0] }
            + newRows.filter { !previousIDs.contains($0.id) }
        self.sortRows(using: self.tableView?.sortDescriptors.first)
    }

    /// Resolve selection and playback through the diffable identifiers, never
    /// through the view model's independently ordered catalog indexes.
    func playRow(withID id: String) {
        guard let dataSource = self.dataSource else { return }
        let displayed = dataSource.snapshot().itemIdentifiers.compactMap { self.rowsByID[$0] }
        guard let index = displayed.firstIndex(where: { $0.id == id }) else { return }
        self.parent.actions.playNow(displayed, index)
    }

    func applyDisplayedRows(reloading changed: [String] = []) {
        guard let dataSource = self.dataSource else { return }
        let ids = self.rows.map(\.id)
        let existing = dataSource.snapshot().itemIdentifiers
        let selectedIDs = self.tableView?.selectedRowIndexes.compactMap {
            dataSource.itemIdentifier(forRow: $0)
        } ?? []
        let existingSet = Set(existing)
        let reload = changed.filter { existingSet.contains($0) && self.rowsByID[$0] != nil }
        guard ids != existing || !reload.isEmpty else {
            self.applied.ids = ids
            return
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids)
        snapshot.reloadItems(reload)
        dataSource.apply(snapshot, animatingDifferences: false)
        self.applied.ids = ids
        self.hasAppliedInitialSnapshot = true
        let selectedSet = Set(selectedIDs)
        let selected = IndexSet(ids.indices.filter { selectedSet.contains(ids[$0]) })
        self.tableView?.selectRowIndexes(selected, byExtendingSelection: false)
    }

    /// Follow the playing identity without moving the user's scroll position.
    /// Between track changes the user remains free to select other rows.
    func syncSelectionToNowPlaying(_ rowID: String?) {
        guard rowID != self.lastNowPlayingRowID else { return }
        self.lastNowPlayingRowID = rowID
        guard let rowID,
              let tableView = self.tableView,
              let index = self.applied.ids.firstIndex(of: rowID) else { return }
        guard tableView.selectedRowIndexes != IndexSet(integer: index) else { return }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
    }

    /// Drag payload for a row, used to drag a streamed song into the queue (#332).
    func dragPayload(forID id: String) -> SubsonicSongDragPayload? {
        guard let row = self.rowsByID[id] else { return nil }
        return SubsonicSongDragPayload(
            serverID: row.serverID,
            songID: row.song.id,
            title: row.title,
            artist: row.artist,
            album: row.album,
            genre: row.genre,
            durationSeconds: row.duration
        )
    }

    // MARK: Cell population

    func cellView(
        for column: NSTableColumn,
        songID: String,
        in tableView: NSTableView
    ) -> NSView? {
        guard let row = self.rowsByID[songID] else { return nil }
        let colID = column.identifier.rawValue

        if colID == "scol.art" {
            return self.artCell(for: row, in: tableView)
        }

        if colID == "scol.starred" {
            return self.starCell(for: row, in: tableView)
        }

        let cellID = NSUserInterfaceItemIdentifier("sTextCell.\(colID)")
        let cell: NSTableCellView = if let reused = tableView.makeView(withIdentifier: cellID, owner: nil) as? NSTableCellView {
            reused
        } else {
            self.makeTextCell(cellID: cellID)
        }
        cell.textField?.stringValue = self.displayValue(colID: colID, row: row)
        cell.setAccessibilityLabel(L10n.string("\(column.title): \(cell.textField?.stringValue ?? "")"))
        return cell
    }

    private func artCell(for row: SubsonicSongTableRow, in tableView: NSTableView) -> NSView {
        let cellID = NSUserInterfaceItemIdentifier("sArtCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: nil) as? SubsonicCoverArtCell)
            ?? SubsonicCoverArtCell()
        cell.configure(
            provider: self.parent.coverArtProvider,
            serverID: row.serverID,
            entityID: row.coverArtEntityID,
            seed: abs(row.id.hashValue),
            title: row.title
        )
        return cell
    }

    private func starCell(for row: SubsonicSongTableRow, in tableView: NSTableView) -> NSView {
        let cellID = NSUserInterfaceItemIdentifier("sStarCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: nil) as? SubsonicStarButtonCell)
            ?? SubsonicStarButtonCell()
        cell.configure(starred: row.starred, action: self.parent.actions.toggleStar, songID: row.id)
        return cell
    }

    private func makeTextCell(cellID: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = cellID
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingTail
        cell.addSubview(tf)
        cell.textField = tf
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func displayValue(colID: String, row: SubsonicSongTableRow) -> String {
        switch colID {
        case "scol.title":
            return row.title.isEmpty ? L10n.string("Unknown") : row.title

        case "scol.artist":
            return row.artist

        case "scol.album":
            return row.album

        case "scol.year":
            return row.year > 0 ? String(row.year) : ""

        case "scol.genre":
            return row.genre

        case "scol.duration":
            let s = row.duration
            guard s > 0 else { return "" }
            return String(format: "%d:%02d", s / 60, s % 60)

        case "scol.trackNum":
            return row.trackNumber > 0 ? String(row.trackNumber) : ""

        case "scol.bitrate":
            return row.bitrate > 0 ? L10n.string("\(row.bitrate) kbps") : ""

        case "scol.rating":
            let n = row.rating
            return n > 0 ? String(repeating: "★", count: min(n, 5)) : ""

        case "scol.source":
            return row.serverName

        default:
            return ""
        }
    }

    // MARK: NSTableViewDelegate

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch UserDefaults.standard.string(forKey: "appearance.rowDensity") {
        case "compact":
            22

        case "spacious":
            36

        default:
            28
        }
    }

    func tableView(_ tableView: NSTableView, accessibilityLabelForRow row: Int) -> String? {
        guard let id = self.dataSource?.itemIdentifier(forRow: row),
              let r = self.rowsByID[id] else { return nil }
        let dur = r.duration > 0 ? String(format: "%d:%02d", r.duration / 60, r.duration % 60) : ""
        return "\(r.title), \(r.artist), \(r.album), \(dur)"
    }

    // MARK: Sort

    func handleSortChanged(in tableView: NSTableView) {
        guard let desc = tableView.sortDescriptors.first else { return }
        self.sortDefaults.set(["key": desc.key ?? "", "ascending": desc.ascending], forKey: Self.sortKey)
        self.sortRows(using: desc)
        self.applyDisplayedRows()
    }

    func restoreSort(in tableView: NSTableView) {
        guard let saved = self.sortDefaults.dictionary(forKey: Self.sortKey),
              let key = saved["key"] as? String,
              let ascending = saved["ascending"] as? Bool else { return }
        tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
    }

    private func sortRows(using descriptor: NSSortDescriptor?) {
        guard let desc = descriptor else { return }
        let asc = desc.ascending
        let previousOrder = Dictionary(uniqueKeysWithValues: self.rows.enumerated().map { ($0.element.id, $0.offset) })
        func ordered<T: Comparable>(_ a: T, _ b: T, _ lhs: SubsonicSongTableRow, _ rhs: SubsonicSongTableRow) -> Bool {
            if a == b { return previousOrder[lhs.id, default: 0] < previousOrder[rhs.id, default: 0] }
            return asc ? a < b : a > b
        }
        switch desc.key {
        case "title":
            self.rows.sort { ordered($0.title, $1.title, $0, $1) }

        case "artist":
            self.rows.sort { ordered($0.artist, $1.artist, $0, $1) }

        case "album":
            self.rows.sort { ordered($0.album, $1.album, $0, $1) }

        case "year":
            self.rows.sort { ordered($0.year, $1.year, $0, $1) }

        case "genre":
            self.rows.sort { ordered($0.genre, $1.genre, $0, $1) }

        case "duration":
            self.rows.sort { ordered($0.duration, $1.duration, $0, $1) }

        case "trackNum":
            self.rows.sort { ordered($0.trackNumber, $1.trackNumber, $0, $1) }

        case "bitrate":
            self.rows.sort { ordered($0.bitrate, $1.bitrate, $0, $1) }

        case "rating":
            self.rows.sort { ordered($0.rating, $1.rating, $0, $1) }

        case "starred":
            self.rows.sort { ordered($0.starred ? 1 : 0, $1.starred ? 1 : 0, $0, $1) }

        case "source":
            self.rows.sort { ordered($0.serverName, $1.serverName, $0, $1) }

        default:
            return
        }

    }

    // MARK: Actions

    @objc func doubleClickAction(_ sender: NSTableView) {
        let row = sender.clickedRow
        guard row >= 0, row < sender.numberOfRows else { return }
        guard let id = self.dataSource?.itemIdentifier(forRow: row) else { return }
        self.playRow(withID: id)
    }

    @objc func toggleColumnVisibility(_ sender: NSMenuItem) {
        guard let col = sender.representedObject as? NSTableColumn else { return }
        col.isHidden.toggle()
        sender.state = col.isHidden ? .off : .on
        let key = "bocan.col.hidden.bocan.subsonicSongsTable.v1.\(col.identifier.rawValue)"
        UserDefaults.standard.set(col.isHidden, forKey: key)
    }

    // MARK: NSMenuDelegate — context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let tv = self.tableView else { return }

        // Select the clicked row if it's not already selected.
        let clickedRow = tv.clickedRow
        if clickedRow >= 0, !tv.selectedRowIndexes.contains(clickedRow) {
            tv.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
        }

        let selectedRows = Array(tv.selectedRowIndexes).sorted()
        guard !selectedRows.isEmpty else { return }

        let selectedID = selectedRows.first.flatMap { self.dataSource?.itemIdentifier(forRow: $0) }
        let playItem = ActionMenuItem(L10n.string("Play")) { [weak self] in
            guard let selectedID else { return }
            self?.playRow(withID: selectedID)
        }
        menu.addItem(playItem)

        // Per-song annotation actions for single selection.
        if selectedRows.count == 1, let rowIdx = selectedRows.first, rowIdx < self.rows.count {
            let row = self.rows[rowIdx]
            menu.addItem(NSMenuItem.separator())

            let starTitle = row.starred ? L10n.string("Unstar") : L10n.string("Star")
            menu.addItem(ActionMenuItem(starTitle) { [weak self] in
                self?.parent.actions.toggleStar(row.id)
            })

            let ratingMenu = NSMenu(title: L10n.string("Rating"))
            for stars in 0 ... 5 {
                let label = stars == 0 ? L10n.string("None") : String(repeating: "★", count: stars)
                let rItem = ActionMenuItem(label) { [weak self] in
                    self?.parent.actions.setRating(row.id, stars)
                }
                if stars == row.rating {
                    rItem.state = .on
                }
                ratingMenu.addItem(rItem)
            }
            let ratingParent = NSMenuItem(title: L10n.string("Rating"), action: nil, keyEquivalent: "")
            ratingParent.submenu = ratingMenu
            menu.addItem(ratingParent)
        }
    }

    // MARK: Pagination

    @objc func scrollViewBoundsChanged(_ notification: Notification) {
        guard self.parent.hasMorePages,
              !self.parent.isLoading,
              !self.paginationCooldown else { return }
        guard let tv = self.tableView else { return }
        let visible = tv.rows(in: tv.visibleRect)
        guard NSMaxRange(visible) >= self.rows.count - 10 else { return }
        self.paginationCooldown = true
        self.parent.actions.loadMore()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.paginationCooldown = false
        }
    }
}

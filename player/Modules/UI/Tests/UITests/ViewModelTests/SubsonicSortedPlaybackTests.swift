import AppKit
import Foundation
import SwiftSonic
import Testing
@testable import UI

@Suite("Subsonic sorted playback", .serialized)
@MainActor
struct SubsonicSortedPlaybackTests {
    private final class PlaybackCapture {
        var ids: [String] = []
        var chosen: String?
    }

    private func row(_ title: String, rating: Int = 0) -> SubsonicSongTableRow {
        SubsonicSongTableRow(song: Song(id: title, title: title), serverID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, serverName: "Fixture", starred: false, rating: rating)
    }

    private func harness(_ rows: [SubsonicSongTableRow], capture: PlaybackCapture, defaults: UserDefaults) -> (SubsonicSongTableCoordinator, NSTableView) {
        let parent = SubsonicSongTable(rows: rows, rowsVersion: 1, isLoading: false, hasMorePages: false, coverArtProvider: nil, showsSource: false, nowPlayingRowID: nil, actions: SubsonicSongTableActions(playNow: { displayed, index in
            capture.ids = displayed.map { $0.song.id }
            capture.chosen = displayed[index].song.id
        }, loadMore: {}, toggleStar: { _ in }, setRating: { _, _ in }))
        let coordinator = SubsonicSongTableCoordinator(parent: parent, sortDefaults: defaults)
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("scol.title")))
        table.allowsMultipleSelection = true
        coordinator.restoreSort(in: table)
        let source = SubsonicSongDiffableDataSource(tableView: table) { _, _, _, _ in NSTableCellView() }
        source.coordinator = coordinator
        coordinator.tableView = table
        coordinator.dataSource = source
        table.dataSource = source
        table.delegate = coordinator
        coordinator.updateRows(rows)
        coordinator.applyDisplayedRows()
        return (coordinator, table)
    }

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "wmusic.tests.sorted-playback.\(UUID().uuidString)")!
    }

    @Test("sorted playback enqueues the visible order and the chosen identity")
    func sortedPlay() {
        let capture = PlaybackCapture()
        let (c, table) = harness([row("C"), row("A"), row("B")], capture: capture, defaults: defaults())
        table.sortDescriptors = [NSSortDescriptor(key: "title", ascending: true)]
        c.handleSortChanged(in: table)
        c.playRow(withID: c.dataSource!.itemIdentifier(forRow: 0)!)
        #expect(capture.ids == ["A", "B", "C"])
        #expect(capture.chosen == "A")
        c.syncSelectionToNowPlaying(row("A").id)
        #expect(table.selectedRow == 0)
    }

    @Test("sorting and metadata refresh retain selection by song identity")
    func sortedRefresh() {
        let capture = PlaybackCapture()
        let (c, table) = harness([row("C"), row("A"), row("B")], capture: capture, defaults: defaults())
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.sortDescriptors = [NSSortDescriptor(key: "title", ascending: true)]
        c.handleSortChanged(in: table)
        #expect(table.selectedRow == 2)
        c.updateRows([row("C", rating: 5), row("A"), row("B"), row("AA")])
        c.applyDisplayedRows(reloading: [row("C").id])
        #expect(c.rows.map { $0.song.id } == ["A", "AA", "B", "C"])
        #expect(table.selectedRow == 3)
        c.playRow(withID: row("C").id)
        #expect(capture.chosen == "C")
    }

    @Test("context menu Play retains the selected identity in the current sort")
    func contextMenuPlay() {
        let capture = PlaybackCapture()
        let (c, table) = harness([row("C"), row("A"), row("B")], capture: capture, defaults: defaults())
        table.sortDescriptors = [NSSortDescriptor(key: "title", ascending: true)]
        c.handleSortChanged(in: table)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let menu = NSMenu()
        c.menuNeedsUpdate(menu)
        let item = menu.items[0]
        _ = (item.target as? NSObject)?.perform(item.action!)
        #expect(capture.ids == ["A", "B", "C"])
        #expect(capture.chosen == "B")
    }

    @Test("a new table restores the selected sort without changing catalog order")
    func sortPersists() {
        let capture = PlaybackCapture()
        let saved = defaults()
        let original = [row("C"), row("A"), row("B")]
        let (c, table) = harness(original, capture: capture, defaults: saved)
        table.sortDescriptors = [NSSortDescriptor(key: "title", ascending: false)]
        c.handleSortChanged(in: table)
        let (reopened, retainedTable) = harness(original, capture: capture, defaults: saved)
        #expect(retainedTable.sortDescriptors.first?.ascending == false)
        #expect(reopened.rows.map { $0.song.id } == ["C", "B", "A"])
        #expect(original.map { $0.song.id } == ["C", "A", "B"])
    }

    @Test("a removed row cannot accidentally play a different song")
    func staleIdentity() {
        let capture = PlaybackCapture()
        let (c, table) = harness([row("A"), row("B")], capture: capture, defaults: defaults())
        c.updateRows([row("B")])
        c.applyDisplayedRows()
        c.playRow(withID: row("A").id)
        #expect(capture.chosen == nil)
        #expect(table.numberOfRows == 1)
    }
}

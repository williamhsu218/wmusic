import AppKit
import Foundation
import Persistence
import SwiftUI
import Testing
@testable import UI

// MARK: - ListScrollMemoryTests

/// A list opens where it was left. Closing the main window destroys every list
/// in it, and a rebuilt one used to jump to the playing song or to the top.
@Suite("Lists remember where they were left", .serialized)
@MainActor
struct ListScrollMemoryTests {
    private static let songs = ListScrollMemory.Key(destination: .songs)

    // MARK: Memory

    @Test("a place belongs to its page and its search")
    func keyedByPageAndSearch() {
        let memory = ListScrollMemory()
        let place = ListScrollMemory.Position(row: AnyHashable(Int64(7)), index: 6, offset: 3, x: 0)
        memory.save(place, for: Self.songs)

        #expect(memory.position(for: Self.songs) == place)
        #expect(memory.position(for: .init(destination: .recentlyAdded)) == nil)
        #expect(memory.position(for: .init(destination: .songs, query: "abc")) == nil)
        #expect(memory.position(for: .init(destination: .songs, query: "  ")) == place)
    }

    @Test("a place is found again after rows are added above it, or it is deleted")
    func followsItsRow() throws {
        let table = PlainTable(rows: Array(0 ..< 200))
        table.scroll(to: 1003)
        let saved = try #require(ListScrollMemory.Position(of: table.view, rowID: { AnyHashable(table.rows[$0]) }))
        let topRow = try #require(saved.row?.base as? Int)
        let distance = table.y - table.view.rect(ofRow: topRow).minY

        let grown = PlainTable(rows: Array(-10 ..< 200))
        saved.apply(to: grown.view) { row in grown.rows.firstIndex { AnyHashable($0) == row } }
        #expect(grown.y - grown.view.rect(ofRow: topRow + 10).minY == distance)

        let shrunk = PlainTable(rows: (0 ..< 200).filter { $0 != topRow })
        saved.apply(to: shrunk.view) { row in shrunk.rows.firstIndex { AnyHashable($0) == row } }
        #expect(shrunk.y == 1003, "a deleted row falls back to its old index")
    }

    @Test("a list left at the top is not scrolled at all")
    func topStaysTop() {
        let table = PlainTable(rows: Array(0 ..< 50))
        #expect(ListScrollMemory.Position(of: table.view) == .top)
        ListScrollMemory.Position.top.apply(to: table.view)
        #expect(table.y == 0)
        #expect(ListScrollMemory.Position(of: PlainTable(rows: []).view) == nil)
    }

    // MARK: Song table

    @Test("a rebuilt song table opens where the last one was left, not at the playing song")
    func songTableReopensInPlace() async throws {
        let model = SongTableModel()
        let first = HostedView(SongTableHost(model: model))
        let before = try await first.table(rows: SongTableModel.count)
        try #require(before.enclosingScrollView).contentView.scroll(to: NSPoint(x: 0, y: 1200))
        let topBefore = before.rows(in: before.visibleRect).location
        first.close()

        let second = HostedView(SongTableHost(model: model))
        let after = try await second.table(rows: SongTableModel.count)
        try await eventually { after.visibleRect.minY >= 1200 }
        #expect(after !== before)
        #expect(after.rows(in: after.visibleRect).location == topBefore)
        second.close()
    }

    @Test("asking for the playing song still scrolls to it, once")
    func jumpHappensOnce() async throws {
        let model = SongTableModel()
        model.scrollRequest = 1
        let first = HostedView(SongTableHost(model: model))
        let table = try await first.table(rows: SongTableModel.count)
        let playing = SongTableModel.playingIndex
        try await eventually { table.rows(in: table.visibleRect).contains(playing) }
        try #require(table.enclosingScrollView).contentView.scroll(to: NSPoint(x: 0, y: 900))
        first.close()

        let second = HostedView(SongTableHost(model: model))
        let rebuilt = try await second.table(rows: SongTableModel.count)
        try await eventually { rebuilt.visibleRect.minY >= 900 }
        #expect(!rebuilt.rows(in: rebuilt.visibleRect).contains(playing), "the jump was replayed")
        second.close()
    }

    // MARK: List

    @Test("a rebuilt List opens where the last one was left")
    func listReopensInPlace() async throws {
        let memory = ListScrollMemory()
        let key = ListScrollMemory.Key(destination: .artists)
        let first = HostedView(ListHost(memory: memory, key: key))
        let before = try await first.table(rows: ListHost.count)
        before.scroll(NSPoint(x: 0, y: 900))
        try await eventually { (memory.position(for: key)?.index ?? 0) > 0 }
        let saved = try #require(memory.position(for: key))
        first.close()

        let second = HostedView(ListHost(memory: memory, key: key))
        let after = try await second.table(rows: ListHost.count)
        try await eventually { ListScrollMemory.Position(of: after)?.index == saved.index }
        try await eventually { after.enclosingScrollView?.alphaValue == 1 }
        #expect(memory.position(for: key)?.index == saved.index, "restoring must not save a new place")
        second.close()
    }

    // MARK: Grid

    /// A source check: SwiftUI does not scroll a grid in a test process.
    @Test(
        "every grid restores its place, and saves it on the way out",
        arguments: [
            "Browse/AlbumsGridView.swift", "Components/CollectionCardGrid.swift",
            "Browse/Podcasts/PodcastsGridView.swift",
        ]
    )
    func gridsRestore(file: String) throws {
        let url = URL(filePath: #filePath)
            .deletingLastPathComponent() // UITests/
            .deletingLastPathComponent() // Tests/
            .deletingLastPathComponent() // Modules/UI/
            .appendingPathComponent("Sources/UI/\(file)")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains(".modifier(GridScrollRestore("))
        #expect(source.contains("currentOffset: self.$liveScrollOffset"))
        #expect(source.contains("$0.contentOffset.y + $0.contentInsets.top"), "each visit would drift by the inset")
        #expect(source.contains(".onDisappear {"))
    }
}

// MARK: - Helpers

/// Polls until `condition` holds; records an issue when it never does.
@MainActor
private func eventually(
    _ condition: () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    for _ in 0 ..< 200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the condition never held", sourceLocation: sourceLocation)
}

/// A bare table of fixed-height rows in a scroll view.
@MainActor
private final class PlainTable: NSObject, NSTableViewDataSource {
    let rows: [Int]
    let view = NSTableView()
    private let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))

    var y: CGFloat {
        self.scrollView.contentView.bounds.minY
    }

    init(rows: [Int]) {
        self.rows = rows
        super.init()
        self.view.headerView = nil
        self.view.rowHeight = 20
        self.view.addTableColumn(NSTableColumn(identifier: .init("c")))
        self.view.dataSource = self
        self.scrollView.documentView = self.view
        self.view.reloadData()
        self.view.layoutSubtreeIfNeeded()
    }

    func scroll(to y: CGFloat) {
        self.view.scroll(NSPoint(x: 0, y: y))
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        self.rows.count
    }
}

/// A view in a window of its own; closing it destroys the view tree, as closing
/// the main window does.
@MainActor
private final class HostedView {
    private let window: NSWindow
    private let host: NSHostingView<AnyView>

    init(_ root: some View) {
        self.window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        self.window.isReleasedWhenClosed = false
        self.host = NSHostingView(rootView: AnyView(root))
        self.window.contentView = self.host
        self.host.layoutSubtreeIfNeeded()
    }

    func table(rows: Int) async throws -> NSTableView {
        try await eventually { self.find()?.numberOfRows ?? 0 >= rows }
        return try #require(self.find())
    }

    func close() {
        self.host.rootView = AnyView(EmptyView())
        self.host.layoutSubtreeIfNeeded()
        self.window.close()
    }

    private func find() -> NSTableView? {
        var queue: [NSView] = [self.host]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let table = view as? NSTableView { return table }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// Stands in for the view models, which outlive the window.
@MainActor
private final class SongTableModel {
    static let count = 300
    static let playingIndex = 250

    let memory = ListScrollMemory()
    var scrollRequest = 0
    private var claimed = 0

    let rows: [TrackRow] = (0 ..< SongTableModel.count).map { index in
        let track = Track(
            id: Int64(index), fileURL: "file:///tmp/\(index).flac", fileSize: 0, fileMtime: 0,
            fileFormat: "flac", duration: 100, title: "Song \(index)", addedAt: 0, updatedAt: 0
        )
        return TrackRow(track: track, artistName: "Artist", albumName: "Album")
    }

    func claim(_ request: Int) -> Bool {
        guard request > self.claimed else { return false }
        self.claimed = request
        return true
    }
}

private struct SongTableHost: View {
    let model: SongTableModel

    var body: some View {
        TrackTable(
            rows: self.model.rows, rowsVersion: 1, selection: .constant([]), sortOrder: .constant([]),
            nowPlayingTrackID: Int64(SongTableModel.playingIndex), sortable: false, emphasizesPlayCount: false,
            playlistNodes: [], actions: Self.actions, scrollRequest: self.model.scrollRequest,
            scrollTargetTrackID: nil, onMove: nil,
            scrollLink: TrackTableScrollLink(
                memory: self.model.memory, key: .init(destination: .songs), claimRequest: self.model.claim
            )
        )
    }

    private static let actions = TrackContextMenuActions(
        playNow: { _ in }, playSingle: { _ in }, playAlbum: { _ in }, shuffleAlbum: { _ in },
        playArtist: { _ in }, playNext: { _ in }, addToQueue: { _ in }, addToPlaylist: { _, _ in },
        newPlaylistFromSelection: { _ in }, love: { _ in }, goToArtist: { _ in }, goToAlbum: { _ in },
        showInFinder: { _ in }, rescanFile: { _ in }, getInfo: { _ in }, identify: { _ in },
        removeFromLibrary: { _ in }, deleteFromDisk: { _ in }, copy: { _ in }, toggleShuffle: { _, _ in },
        computeReplayGain: { _ in }, rate: { _, _ in }, removeFromPlaylist: nil, editLyrics: nil,
        fetchLyricsFromLRClib: nil
    )
}

private struct ListHost: View {
    static let count = 200

    let memory: ListScrollMemory
    let key: ListScrollMemory.Key
    @State private var tracker = ListScrollTracker()

    var body: some View {
        List(0 ..< Self.count, id: \.self) { index in
            Text(verbatim: "Row \(index)")
                .leadsScroll(self.tracker, isFirst: index == 0)
        }
        .remembersScroll(self.tracker, in: self.memory, as: self.key)
    }
}

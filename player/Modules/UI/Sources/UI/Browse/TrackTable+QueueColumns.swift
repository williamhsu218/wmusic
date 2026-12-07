import AppKit
import SwiftUI

// MARK: - Environment

private struct TrackTableQueueCompactKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// `true` while the right-hand playback inspector shows its Queue tab
    /// beside the main library. `BocanRootView` scopes it to `ContentPane`,
    /// so the inspector and the sidebar's Up Next destination never see it.
    /// Track tables then show only Title, Artist, Album and Length, fitted to
    /// their viewport, without touching any saved column preference.
    var trackTableQueueCompact: Bool {
        get { self[TrackTableQueueCompactKey.self] }
        set { self[TrackTableQueueCompactKey.self] = newValue }
    }
}

// MARK: - TrackQueueColumnsController

/// Applies and removes the temporary four-column layout on one live
/// `NSTableView`, in place.
///
/// Entering snapshots the normal layout (order, widths, width limits, hidden
/// flags, autoresizing, header menu, horizontal scrolling and offset) and
/// disarms `NSTableView` autosave before touching a column, so nothing done
/// here can be written as a normal preference: not the interim layout, not a
/// page switch, not quitting with the queue open. Leaving re-arms autosave
/// and restores the snapshot. Rows, selection, sort descriptors and the data
/// source are never touched, and all work is per column, never per row,
/// apart from refreshing tooltips on the cells already on screen.
@MainActor
final class TrackQueueColumnsController: NSObject {
    /// The temporary layout, in display order.
    static let coreIDs: [NSUserInterfaceItemIdentifier] = [.title, .artist, .album, .duration]
    /// Text columns that may truncate and so carry the full value as a tooltip.
    private static let tooltipIDs: [NSUserInterfaceItemIdentifier] = [.title, .artist, .album]
    /// Share of the flexible width given to each of Artist and Album; Title
    /// takes the rest, so it always gets the largest share.
    private static let sideShare: CGFloat = 0.28
    /// Artist and Album stop growing here; wider viewports go to Title.
    private static let sideMaxWidth: CGFloat = 220
    /// Temporary floor for the flexible columns, so a narrow viewport
    /// shrinks them instead of pushing Length out of view.
    private static let compactMinWidth: CGFloat = 16

    private struct ColumnState {
        let width: CGFloat
        let minWidth: CGFloat
        let maxWidth: CGFloat
        let hidden: Bool

        @MainActor
        init(_ column: NSTableColumn) {
            self.width = column.width
            self.minWidth = column.minWidth
            self.maxWidth = column.maxWidth
            self.hidden = column.isHidden
        }
    }

    private struct Snapshot {
        var order: [NSUserInterfaceItemIdentifier]
        var columns: [NSUserInterfaceItemIdentifier: ColumnState]
        var autosaveName: NSTableView.AutosaveName?
        var autosaveTableColumns: Bool
        var autoresizingStyle: NSTableView.ColumnAutoresizingStyle
        var horizontalSpacing: CGFloat
        var allowsColumnReordering: Bool
        var allowsColumnResizing: Bool
        var headerMenu: NSMenu?
        var hasHorizontalScroller: Bool
        var horizontalScrollElasticity: NSScrollView.Elasticity
        var horizontalOffset: CGFloat
    }

    /// `true` while the temporary layout is applied.
    private(set) var isActive = false
    private var snapshot: Snapshot?
    private weak var tableView: NSTableView?
    private weak var scrollView: NSScrollView?
    private var isFitting = false

    // MARK: Cells

    /// The tooltip a text cell in `column` should carry for `value`: the full
    /// value in the temporary layout, where the native tail ellipsis may cut
    /// it, and none otherwise.
    func tooltip(for column: NSUserInterfaceItemIdentifier, value: String) -> String? {
        guard self.isActive, !value.isEmpty, Self.tooltipIDs.contains(column) else { return nil }
        return value
    }

    // MARK: Transitions

    /// Brings the table into line with `compact`. Cheap when nothing changed.
    func update(compact: Bool, tableView: NSTableView, scrollView: NSScrollView) {
        guard compact != self.isActive else { return }
        if compact {
            self.enter(tableView: tableView, scrollView: scrollView)
        } else {
            self.exit()
        }
    }

    /// The table is going away. Autosave stays disarmed so teardown can
    /// write nothing; the interim layout dies with the table.
    func teardown() {
        self.stopFollowingViewport()
        self.isActive = false
        self.snapshot = nil
    }

    private func enter(tableView: NSTableView, scrollView: NSScrollView) {
        let columns = tableView.tableColumns
        let ids = Set(columns.map(\.identifier))
        guard Self.coreIDs.allSatisfy(ids.contains) else { return }
        let clip = scrollView.contentView

        self.tableView = tableView
        self.scrollView = scrollView
        self.snapshot = Snapshot(
            order: columns.map(\.identifier),
            columns: Dictionary(columns.map { ($0.identifier, ColumnState($0)) }) { first, _ in first },
            autosaveName: tableView.autosaveName,
            autosaveTableColumns: tableView.autosaveTableColumns,
            autoresizingStyle: tableView.columnAutoresizingStyle,
            horizontalSpacing: tableView.intercellSpacing.width,
            allowsColumnReordering: tableView.allowsColumnReordering,
            allowsColumnResizing: tableView.allowsColumnResizing,
            headerMenu: tableView.headerView?.menu,
            hasHorizontalScroller: scrollView.hasHorizontalScroller,
            horizontalScrollElasticity: scrollView.horizontalScrollElasticity,
            horizontalOffset: clip.bounds.origin.x
        )

        // Disarm autosave before any column changes: with no name and no
        // flag, NSTableView has nowhere to write the interim layout.
        tableView.autosaveTableColumns = false
        tableView.autosaveName = nil
        self.isActive = true

        // Interim layout is not user-editable: no header visibility menu,
        // reordering or resizing, and no horizontal scrolling.
        tableView.headerView?.menu = nil
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        // The text cells already carry their own padding. Recover the extra
        // inset-table column gaps for song and album names.
        tableView.intercellSpacing.width = 0
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none

        // Core four first, in order, visible even if hidden by the user;
        // everything else hidden.
        Self.move(tableView, toOrder: Self.coreIDs)
        for column in tableView.tableColumns {
            let hidden = !Self.coreIDs.contains(column.identifier)
            if column.isHidden != hidden {
                column.isHidden = hidden
            }
        }

        self.fitToViewport()
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.viewportFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: clip
        )
        self.refreshVisibleTooltips(in: tableView)
    }

    private func exit() {
        self.stopFollowingViewport()
        self.isActive = false
        guard let snapshot = self.snapshot, let tableView = self.tableView else {
            self.snapshot = nil
            return
        }
        self.snapshot = nil

        // Restore every column while autosave and automatic resizing are
        // still off, so even the intermediate restoration steps stay private.
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.intercellSpacing.width = snapshot.horizontalSpacing
        Self.move(tableView, toOrder: snapshot.order)
        for column in tableView.tableColumns {
            guard let state = snapshot.columns[column.identifier] else { continue }
            // Limits before width: the width setter clamps to them.
            column.minWidth = state.minWidth
            column.maxWidth = state.maxWidth
            column.width = state.width
            if column.isHidden != state.hidden {
                column.isHidden = state.hidden
            }
        }
        tableView.columnAutoresizingStyle = snapshot.autoresizingStyle
        tableView.allowsColumnReordering = snapshot.allowsColumnReordering
        tableView.allowsColumnResizing = snapshot.allowsColumnResizing
        tableView.headerView?.menu = snapshot.headerMenu
        tableView.autosaveTableColumns = snapshot.autosaveTableColumns
        tableView.autosaveName = snapshot.autosaveName

        if let scrollView = self.scrollView {
            scrollView.hasHorizontalScroller = snapshot.hasHorizontalScroller
            scrollView.horizontalScrollElasticity = snapshot.horizontalScrollElasticity
            tableView.tile()
            let clip = scrollView.contentView
            let maxX = max(0, tableView.frame.width - clip.bounds.width)
            clip.scroll(to: NSPoint(x: min(snapshot.horizontalOffset, maxX), y: clip.bounds.origin.y))
            scrollView.reflectScrolledClipView(clip)
        }
        self.refreshVisibleTooltips(in: tableView)
    }

    private func stopFollowingViewport() {
        NotificationCenter.default.removeObserver(
            self,
            name: NSView.frameDidChangeNotification,
            object: self.scrollView?.contentView
        )
    }

    // MARK: Fitting

    @objc private func viewportFrameDidChange(_: Notification) {
        self.fitToViewport()
    }

    /// Sizes the core four to the scroll view's actual viewport: Length at
    /// a readable fixed width, Artist and Album at a capped share, Title the
    /// rest. Constant cost: four columns, no rows.
    private func fitToViewport() {
        guard self.isActive, !self.isFitting,
              let tableView = self.tableView, let scrollView = self.scrollView else { return }
        let clipWidth = scrollView.contentView.bounds.width
        guard clipWidth > 0 else { return }
        let columns = Self.coreIDs.compactMap { tableView.tableColumn(withIdentifier: $0) }
        guard columns.count == Self.coreIDs.count else { return }
        let firstIndex = tableView.column(withIdentifier: Self.coreIDs[0])
        let lastIndex = tableView.column(withIdentifier: Self.coreIDs[Self.coreIDs.count - 1])
        guard firstIndex >= 0, lastIndex >= firstIndex else { return }

        self.isFitting = true
        defer { self.isFitting = false }

        let title = columns[0], artist = columns[1], album = columns[2], length = columns[3]
        for column in [title, artist, album] {
            column.minWidth = Self.compactMinWidth
            column.maxWidth = max(column.maxWidth, 10000)
        }
        let lengthWidth = Self.readableLengthWidth(for: length)
        length.maxWidth = max(length.maxWidth, lengthWidth)

        // Measure the table's own per-column spacing and edge inset rather
        // than assuming the inset style's metrics.
        let leadingInset = max(0, tableView.rect(ofColumn: firstIndex).minX)
        let spanned = tableView.rect(ofColumn: lastIndex).maxX - tableView.rect(ofColumn: firstIndex).minX
        let spacing = max(0, spanned - columns.reduce(0) { $0 + $1.width })
        let available = floor(clipWidth - spacing - 2 * leadingInset)

        let flexible = max(0, available - lengthWidth)
        let side = min(floor(flexible * Self.sideShare), Self.sideMaxWidth)
        length.width = lengthWidth
        artist.width = side
        album.width = side
        title.width = max(Self.compactMinWidth, flexible - 2 * side)

        // Any remaining overflow comes out of Title, then Album, then Artist;
        // Length is never what gets cut.
        var overflow = ceil(tableView.rect(ofColumn: lastIndex).maxX + leadingInset - clipWidth)
        for column in [title, album, artist] where overflow > 0 {
            let reduced = max(column.minWidth, column.width - overflow)
            overflow -= column.width - reduced
            column.width = reduced
        }
    }

    /// Wide enough for an hour-long duration in the bold now-playing font
    /// and for the header title, at the user's current text size.
    private static func readableLengthWidth(for column: NSTableColumn) -> CGFloat {
        let body = NSFont.preferredFont(forTextStyle: .body)
        let bold = NSFontManager.shared.convert(body, toHaveTrait: .boldFontMask)
        let sample = ("8:88:88" as NSString).size(withAttributes: [.font: bold]).width
        let header = column.headerCell.attributedStringValue.size().width
        // Cell text insets are 4 pt each side; the header leaves room for
        // its sort indicator.
        let needed = ceil(max(sample + 12, header + 18))
        return max(column.minWidth, needed)
    }

    // MARK: Helpers

    /// Moves columns so `order` comes first, in sequence. Per column, never
    /// per row.
    private static func move(_ tableView: NSTableView, toOrder order: [NSUserInterfaceItemIdentifier]) {
        for (target, id) in order.enumerated() {
            let current = tableView.column(withIdentifier: id)
            if current >= 0, current != target, target < tableView.numberOfColumns {
                tableView.moveColumn(current, toColumn: target)
            }
        }
    }

    /// Cells already on screen were configured before the switch; bring
    /// their tooltips in line. Bounded by the viewport, not the row count.
    private func refreshVisibleTooltips(in tableView: NSTableView) {
        let rect = tableView.visibleRect.union(tableView.preparedContentRect)
        let rows = tableView.rows(in: rect)
        guard rows.location != NSNotFound, rows.length > 0 else { return }
        let columns = Self.tooltipIDs.compactMap { id -> (Int, NSUserInterfaceItemIdentifier)? in
            let index = tableView.column(withIdentifier: id)
            return index >= 0 ? (index, id) : nil
        }
        for row in rows.location ..< NSMaxRange(rows) {
            for (index, id) in columns {
                guard let field = (tableView.view(atColumn: index, row: row, makeIfNecessary: false) as? NSTableCellView)?
                    .textField else { continue }
                field.toolTip = self.tooltip(for: id, value: field.stringValue)
            }
        }
    }
}

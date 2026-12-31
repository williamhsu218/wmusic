import AppKit
import SwiftUI

// MARK: - ListScrollMemory

/// Where each list was left, so a rebuilt one opens in the same place.
///
/// Closing the main window destroys its whole view tree, and changing page
/// destroys the list being left. `LibraryViewModel` outlives both, so the
/// positions live there. In memory only: a relaunch starts every list at the
/// top.
@MainActor
public final class ListScrollMemory {
    /// One list's identity: the page plus the search narrowing it. A position
    /// taken in filtered results means nothing in the full list.
    struct Key: Hashable {
        let destination: SidebarDestination
        let query: String

        init(destination: SidebarDestination, query: String = "") {
            self.destination = destination
            self.query = query.trimmingCharacters(in: .whitespaces)
        }
    }

    /// A place in a table, held as a row plus its distance from the top of the
    /// viewport. A raw offset would point at a different row as soon as something
    /// above it is added or removed.
    struct Position: Equatable {
        /// The row's own identity, when the table has one to offer.
        var row: AnyHashable?
        /// Its index, for tables with no identity and for a row that has gone.
        var index: Int
        /// The viewport's top measured from the row's; usually negative, since the
        /// row is the first one that starts inside the viewport.
        var offset: CGFloat
        /// Horizontal offset, since the track tables scroll sideways too.
        var x: CGFloat

        /// The start of the list. Applying it is a no-op: a new table is there
        /// already, and an explicit scroll would slide row one under the header.
        static var top: Self {
            Self(row: nil, index: 0, offset: 0, x: 0)
        }
    }

    /// One entry per page, so typing a search cannot grow this.
    private var entries: [SidebarDestination: (query: String, position: Position)] = [:]

    public init() {}

    func save(_ position: Position, for key: Key) {
        self.entries[key.destination] = (key.query, position)
    }

    func position(for key: Key) -> Position? {
        guard let entry = self.entries[key.destination], entry.query == key.query else { return nil }
        return entry.position
    }
}

// MARK: - Reading and applying a position

@MainActor
extension ListScrollMemory.Position {
    /// Reads where `tableView` is scrolled to; `nil` when it has no rows.
    init?(of tableView: NSTableView, rowID: (Int) -> AnyHashable? = { _ in nil }) {
        guard let clip = tableView.enclosingScrollView?.contentView, tableView.numberOfRows > 0 else { return nil }
        guard clip.bounds.minY > 0 || clip.bounds.minX > 0 else {
            self = .top
            return
        }
        // The table's own middle, not the viewport's edge: a list that runs
        // under the sidebar starts left of its first column.
        let probe = NSRect(x: tableView.bounds.midX, y: max(clip.bounds.minY, 0), width: 1, height: 1)
        let visible = tableView.rows(in: probe)
        var index = visible.length > 0 ? visible.location : 0
        // Not a row cut off by the top edge: a rebuilt `List` may never draw that
        // one, and an undrawn row reports a guessed height.
        if tableView.rect(ofRow: index).minY < clip.bounds.minY, index + 1 < tableView.numberOfRows {
            index += 1
        }
        self.init(
            row: rowID(index),
            index: index,
            offset: clip.bounds.minY - tableView.rect(ofRow: index).minY,
            x: clip.bounds.minX
        )
    }

    /// Scrolls `tableView` back to this position.
    func apply(to tableView: NSTableView, indexOf: (AnyHashable) -> Int? = { _ in nil }) {
        guard self != .top, tableView.numberOfRows > 0 else { return }
        let found = self.row.flatMap(indexOf) ?? self.index
        let index = min(max(found, 0), tableView.numberOfRows - 1)
        tableView.scroll(NSPoint(x: self.x, y: tableView.rect(ofRow: index).minY + self.offset))
    }
}

// MARK: - ListScrollTracker

/// Gives a SwiftUI `List` the same memory. `List` has no way to read or set its
/// offset, so this follows the `NSTableView` behind it.
///
/// The table is found from inside, by a ``ListScrollProbe`` in the first row,
/// which a new list always shows. Searching for it from outside found the page
/// being left, which is still in the window while the next one is built.
@MainActor
final class ListScrollTracker: NSObject {
    private var memory: ListScrollMemory?
    private var key: ListScrollMemory.Key?
    private weak var tableView: NSTableView?
    private var isSaveScheduled = false
    /// `true` while a new table is being put in place; its moves are not the
    /// user's and must not be saved over the position being restored.
    private var isPlacing = false
    private static let placementPasses = 3

    func follow(_ memory: ListScrollMemory, as key: ListScrollMemory.Key) {
        self.memory = memory
        self.key = key
    }

    /// Takes over a table not seen before: puts it back where its list was left,
    /// then follows it.
    ///
    /// The scroll waits a turn, because this is called while the table is adding
    /// a row and moving it then is a reentrant table operation. Until it lands
    /// the list is transparent, so it does not show its top first.
    func attach(to found: NSTableView) {
        guard found !== self.tableView, let memory, let key, let scrollView = found.enclosingScrollView else { return }
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        self.tableView = found
        self.isPlacing = true
        let position = memory.position(for: key) ?? .top
        if position != .top {
            scrollView.alphaValue = 0
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                scrollView.alphaValue = 1
                return
            }
            self.place(found, in: scrollView, at: position, passesLeft: Self.placementPasses)
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.didScroll(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    /// A new list guesses the height of rows it has not drawn, so the first
    /// scroll can land a little off. Repeating it once they are drawn does not.
    private func place(
        _ table: NSTableView,
        in scrollView: NSScrollView,
        at position: ListScrollMemory.Position,
        passesLeft: Int
    ) {
        position.apply(to: table)
        if passesLeft > 1, position != .top, table === self.tableView {
            // Held strongly on purpose: whatever happens, the last pass runs
            // and the list is visible again.
            DispatchQueue.main.async {
                self.place(table, in: scrollView, at: position, passesLeft: passesLeft - 1)
            }
            return
        }
        scrollView.alphaValue = 1
        if table === self.tableView {
            self.isPlacing = false
        }
    }

    /// Saved after every move, because SwiftUI gives no notice before it takes a
    /// list down. It also moves the list to the top while doing so, still in the
    /// window, so the position is read a turn later, when a list on its way out
    /// has left.
    @objc private func didScroll(_ notification: Notification) {
        guard !self.isSaveScheduled else { return }
        self.isSaveScheduled = true
        DispatchQueue.main.async { [weak self] in self?.save() }
    }

    private func save() {
        self.isSaveScheduled = false
        guard !self.isPlacing, let tableView, tableView.window != nil, let memory, let key,
              let position = ListScrollMemory.Position(of: tableView) else { return }
        memory.save(position, for: key)
    }
}

// MARK: - ListScrollProbe

/// An empty view for the background of a list's first row; it hands the table
/// around that row to the tracker.
struct ListScrollProbe: NSViewRepresentable {
    let tracker: ListScrollTracker

    func makeNSView(context: Context) -> ListScrollProbeView {
        let view = ListScrollProbeView()
        view.tracker = self.tracker
        return view
    }

    func updateNSView(_ view: ListScrollProbeView, context: Context) {
        view.tracker = self.tracker
    }
}

final class ListScrollProbeView: NSView {
    weak var tracker: ListScrollTracker?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard self.window != nil,
              let table = self.enclosingScrollView?.documentView as? NSTableView else { return }
        self.tracker?.attach(to: table)
    }
}

extension View {
    /// Keeps this list's place under `key`. Its rows must call
    /// ``leadsScroll(_:isFirst:)`` with the same tracker.
    func remembersScroll(
        _ tracker: ListScrollTracker,
        in memory: ListScrollMemory,
        as key: ListScrollMemory.Key
    ) -> some View {
        self.onChange(of: key, initial: true) { _, key in tracker.follow(memory, as: key) }
    }

    /// Lets the tracker find the list through this row, when it is the first.
    func leadsScroll(_ tracker: ListScrollTracker, isFirst: Bool) -> some View {
        self.background {
            if isFirst {
                ListScrollProbe(tracker: tracker)
            }
        }
    }
}

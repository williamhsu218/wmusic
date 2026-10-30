import AppKit
import Persistence
import SwiftUI

// MARK: - ActionMenuItem

/// `NSMenuItem` that executes a closure when activated.  Owns the block
/// as its target to avoid external retain cycles.
final class ActionMenuItem: NSMenuItem {
    private let block: () -> Void

    init(_ title: String, _ block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(Self.fire), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("unavailable")
    }

    @objc private func fire() {
        self.block()
    }
}

// MARK: - Shuffle-exclusion menu item

extension TrackTableCoordinator {
    /// "Exclude from Shuffle" / "Include in Shuffle" toggle, love-item style:
    /// an all-excluded selection offers include; anything else excludes all.
    /// Lives here (not in the coordinator file) for `file_length` headroom.
    func addShuffleItem(to menu: NSMenu, selected: [Track], acts: TrackContextMenuActions) {
        guard !selected.isEmpty else { return }
        let allExcluded = selected.allSatisfy(\.excludedFromShuffle)
        let title = allExcluded ? L10n.string("Include in Shuffle") : L10n.string("Exclude from Shuffle")
        menu.addItem(ActionMenuItem(title) {
            for id in selected.compactMap(\.id) {
                acts.toggleShuffle(id, !allExcluded)
            }
        })
    }
}

// MARK: - ShuffleCheckCell

/// `NSTableCellView` subclass for the Shuffle Exclude column.
final class ShuffleCheckCell: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var trackID: Int64?
    private var trackTitle = ""
    private var onToggle: ((Int64, Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("checkCell.shuffleExclude")
        self.checkbox.translatesAutoresizingMaskIntoConstraints = false
        self.checkbox.target = self
        self.checkbox.action = #selector(self.checkboxChanged(_:))
        addSubview(self.checkbox)
        NSLayoutConstraint.activate([
            self.checkbox.centerXAnchor.constraint(equalTo: centerXAnchor),
            self.checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("unavailable")
    }

    func configure(row: TrackRow, action: @escaping (Int64, Bool) -> Void) {
        self.trackID = row.id
        self.trackTitle = row.title
        self.onToggle = action
        self.checkbox.state = row.excludedFromShuffle ? .on : .off
        self.updateAccessibilityLabel()
    }

    @objc private func checkboxChanged(_ sender: NSButton) {
        guard let id = trackID else { return }
        self.onToggle?(id, sender.state == .on)
        self.updateAccessibilityLabel()
    }

    private func updateAccessibilityLabel() {
        self.checkbox.setAccessibilityLabel(L10n.string("Exclude \(self.trackTitle) from shuffle"))
    }
}

// MARK: - LoveButtonCell

/// `NSTableCellView` subclass for the Loved (♥) column.
/// Shows a filled red heart when loved and a faint outline heart when not.
/// Clicking the cell toggles the loved state on just that one track.
final class LoveButtonCell: NSTableCellView {
    private static let lovedColor = NSColor(Color.lovedTint)

    private let button = NSButton(frame: .zero)
    private var track: Track?
    private var onToggle: (([Track]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("loveCell.loved")
        self.button.translatesAutoresizingMaskIntoConstraints = false
        self.button.isBordered = false
        self.button.bezelStyle = .inline
        self.button.target = self
        self.button.action = #selector(self.tapped)
        addSubview(self.button)
        NSLayoutConstraint.activate([
            self.button.centerXAnchor.constraint(equalTo: centerXAnchor),
            self.button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("unavailable")
    }

    func configure(row: TrackRow, action: @escaping ([Track]) -> Void) {
        self.track = row.track
        self.onToggle = action
        // Use preferredFont so the heart scales with macOS text size settings.
        let bodyFont = NSFont.preferredFont(forTextStyle: .body)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: row.loved ? Self.lovedColor : NSColor.tertiaryLabelColor,
        ]
        self.button.attributedTitle = NSAttributedString(string: row.loved ? "\u{2665}" : "\u{2661}", attributes: attrs)
        self.button.setAccessibilityLabel(row.loved ? L10n.string("Loved") : L10n.string("Not loved"))
        self.button.toolTip = row.loved ? L10n.string("Loved — click to unlove") : L10n.string("Click to love")
    }

    @objc private func tapped() {
        guard let track else { return }
        self.onToggle?([track])
    }
}

// MARK: - CoverArtImageCell

/// `NSTableCellView` for the album-art column.
///
/// The image view is constrained as a square that fills the row height
/// (minus 2 pt padding on each side).  When `artPath` changes the cell
/// cancels any in-flight load and starts a fresh `Task` via `ArtworkLoader`.
final class CoverArtImageCell: NSTableCellView {
    /// A small synchronous front cache for reused/new table cells. The shared
    /// ArtworkLoader is actor-isolated, so even one of its cache hits resumes
    /// asynchronously; that leaves a newly created image view empty for a frame.
    private static let visibleThumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 512
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private let imageContainer = NSView()
    private let artImageView = NSImageView()
    private var loadTask: Task<Void, Never>?
    private var currentArtPath: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("artCell.albumArt")

        // Container fills the cell and clips the image.
        self.imageContainer.translatesAutoresizingMaskIntoConstraints = false
        self.imageContainer.wantsLayer = true
        self.imageContainer.layer?.cornerRadius = 3
        self.imageContainer.layer?.masksToBounds = true
        addSubview(self.imageContainer)

        self.artImageView.translatesAutoresizingMaskIntoConstraints = false
        self.artImageView.imageScaling = .scaleProportionallyUpOrDown
        self.artImageView.imageAlignment = .alignCenter
        self.artImageView.animates = false
        self.imageContainer.addSubview(self.artImageView)

        NSLayoutConstraint.activate([
            // Container: square, vertically inset 2 pt, horizontally centred.
            self.imageContainer.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            self.imageContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            self.imageContainer.widthAnchor.constraint(equalTo: self.imageContainer.heightAnchor),
            self.imageContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            // Image fills the container.
            self.artImageView.leadingAnchor.constraint(equalTo: self.imageContainer.leadingAnchor),
            self.artImageView.trailingAnchor.constraint(equalTo: self.imageContainer.trailingAnchor),
            self.artImageView.topAnchor.constraint(equalTo: self.imageContainer.topAnchor),
            self.artImageView.bottomAnchor.constraint(equalTo: self.imageContainer.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("unavailable")
    }

    func configure(artPath: String?, trackTitle: String) {
        setAccessibilityLabel(artPath == nil ? L10n.string("No artwork") : L10n.string("\(trackTitle) artwork"))
        // NSTableView may ask for the same cell again when only its row's
        // playing/selection state changes. Keep the already rendered image (or
        // its in-flight request) when the underlying cover has not changed.
        guard self.currentArtPath != artPath else { return }
        self.currentArtPath = artPath
        self.loadTask?.cancel()
        self.loadTask = nil
        self.artImageView.image = artPath.flatMap { Self.visibleThumbnailCache.object(forKey: $0 as NSString) }
        guard let path = artPath else { return }
        guard self.artImageView.image == nil else { return }
        self.loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Track rows show art at roughly row height (~36 pt); request a
            // matching thumbnail rather than decoding the full-resolution cover.
            let img = await ArtworkLoader.shared.image(at: path, maxDimensionPoints: 40)
            guard !Task.isCancelled, self.currentArtPath == path else { return }
            self.artImageView.image = img
            if let img {
                let pixels = max(Int(img.size.width * img.size.height), 1)
                Self.visibleThumbnailCache.setObject(img, forKey: path as NSString, cost: pixels * 4)
            } else {
                // An unavailable file may appear later; allow a future row
                // configuration to retry instead of pinning this miss forever.
                self.currentArtPath = nil
            }
            self.loadTask = nil
        }
    }
}

// MARK: - TrackDiffableDataSource

/// Subclass of `NSTableViewDiffableDataSource` that adds drag-to-playlist
/// support by implementing `tableView(_:pasteboardWriterForRow:)`.
/// The section identifier is a single `Int` (0); item identifiers are `Int64` track IDs.
@MainActor
final class TrackDiffableDataSource: NSTableViewDiffableDataSource<Int, Int64> {
    /// Forwarded to the coordinator so sort-descriptor changes reach SwiftUI.
    weak var coordinator: TrackTableCoordinator?

    /// When non-nil, the data source participates in intra-table reorder.
    var onMove: ((IndexSet, Int) -> Void)?

    @objc func tableView(
        _ tableView: NSTableView,
        sortDescriptorsDidChange _: [NSSortDescriptor]
    ) {
        MainActor.assumeIsolated {
            self.coordinator?.handleSortDescriptorsDidChange(in: tableView)
        }
    }

    @objc func tableView(
        _ tableView: NSTableView,
        pasteboardWriterForRow row: Int
    ) -> (any NSPasteboardWriting)? {
        guard let id = itemIdentifier(forRow: row) else { return nil }
        let item = NSPasteboardItem()
        // The track-ID string drives intra-table reorder; the file URL lets the
        // same drag drop a real file onto Finder/Desktop or another app (#311).
        item.setString(String(id), forType: .string)
        MainActor.assumeIsolated {
            if let url = self.coordinator?.fileURL(forTrackID: id) {
                item.setString(url.absoluteString, forType: .fileURL)
            }
        }
        return item
    }

    // MARK: - Drag-reorder (intra-table)

    /// Internal drags reorder; Finder drags import through the owning view.
    @objc func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard info.draggingSource as? NSTableView === tableView else {
            guard self.coordinator?.parent.onDropFiles != nil,
                  !FileDrop.urls(from: info.draggingPasteboard).isEmpty else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }
        guard self.onMove != nil else { return [] }
        // Only allow drop between rows, not onto a row.
        if dropOperation == .on {
            tableView.setDropRow(row, dropOperation: .above)
        }
        return .move
    }

    /// Accept the drop and call `onMove` with SwiftUI-style indices.
    @objc func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard info.draggingSource as? NSTableView === tableView else {
            guard let receive = self.coordinator?.parent.onDropFiles else { return false }
            let urls = FileDrop.urls(from: info.draggingPasteboard)
            guard !urls.isEmpty else { return false }
            receive(urls)
            return true
        }
        guard let onMove = self.onMove else { return false }

        // Collect the dragged row indices by looking up each pasteboard item's
        // track-ID string and finding its current index in the snapshot.
        var sourceIndices = IndexSet()
        info.draggingPasteboard.pasteboardItems?.forEach { item in
            guard let str = item.string(forType: .string),
                  let trackID = Int64(str) else { return }
            if let idx = self.row(forItemIdentifier: trackID), idx >= 0 {
                sourceIndices.insert(idx)
            }
        }
        guard !sourceIndices.isEmpty else { return false }

        onMove(sourceIndices, row)
        return true
    }
}

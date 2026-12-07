import AppKit
import Testing
@testable import UI

@Suite("Track table columns beside the queue")
@MainActor
struct TrackTableQueueColumnsTests {
    @Test
    func fitsAllFourColumnsWhenTheViewportChanges() {
        for style in [NSScroller.Style.overlay, .legacy] {
            let (table, scroll) = self.makeTable(style: style)
            let layout = TrackQueueColumnsController()
            layout.update(compact: true, tableView: table, scrollView: scroll)
            defer { layout.teardown() }

            for width: CGFloat in [580, 500, 300, 720] {
                scroll.frame.size.width = width
                scroll.layoutSubtreeIfNeeded()
                let visible = table.tableColumns.filter { !$0.isHidden }.map(\.identifier)
                let lengthFrame = table.rect(ofColumn: table.column(withIdentifier: .duration))

                #expect(visible == [.title, .artist, .album, .duration])
                #expect(lengthFrame.maxX <= scroll.contentView.bounds.maxX)
                #expect(!scroll.hasHorizontalScroller)
            }
        }
    }

    @Test
    func restoresCustomizedColumnsAndDisarmsAutosaveWhileCompact() throws {
        let (table, scroll) = self.makeTable()
        let name = "wmusic.queue-columns-test.\(UUID().uuidString)"
        table.autosaveTableColumns = true
        table.autosaveName = name
        defer {
            table.autosaveTableColumns = false
            table.autosaveName = nil
            UserDefaults.standard.removeObject(forKey: "NSTableView Columns \(name)")
        }

        let title = try #require(table.tableColumn(withIdentifier: .title))
        let length = try #require(table.tableColumn(withIdentifier: .duration))
        title.width = 265
        length.isHidden = true
        table.moveColumn(table.column(withIdentifier: .album), toColumn: 0)
        let order = table.tableColumns.map(\.identifier)
        let widths = table.tableColumns.map(\.width)
        let hidden = table.tableColumns.map(\.isHidden)
        let spacing = table.intercellSpacing

        let layout = TrackQueueColumnsController()
        layout.update(compact: true, tableView: table, scrollView: scroll)
        #expect(!length.isHidden)
        #expect(table.autosaveName == nil)
        #expect(!table.autosaveTableColumns)

        layout.update(compact: false, tableView: table, scrollView: scroll)
        #expect(table.tableColumns.map(\.identifier) == order)
        #expect(table.tableColumns.map(\.width) == widths)
        #expect(table.tableColumns.map(\.isHidden) == hidden)
        #expect(table.intercellSpacing == spacing)
        #expect(table.autosaveName == name)
        #expect(scroll.hasHorizontalScroller)

        layout.update(compact: true, tableView: table, scrollView: scroll)
        layout.teardown()
        #expect(table.autosaveName == nil)
        #expect(!table.autosaveTableColumns)
    }

    private func makeTable(style: NSScroller.Style = .overlay) -> (NSTableView, NSScrollView) {
        let frame = NSRect(x: 0, y: 0, width: 580, height: 380)
        let table = NSTableView(frame: frame)
        table.style = .inset
        table.columnAutoresizingStyle = .noColumnAutoresizing
        TrackTable.addColumns(to: table, sortable: true, autosaveName: UUID().uuidString)

        let scroll = NSScrollView(frame: frame)
        scroll.documentView = table
        scroll.scrollerStyle = style
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.layoutSubtreeIfNeeded()
        return (table, scroll)
    }
}

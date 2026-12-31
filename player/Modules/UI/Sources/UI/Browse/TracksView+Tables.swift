import Library
import SwiftUI

// MARK: - TracksView Table definitions

extension TracksView {
    var sortableTable: some View {
        TrackTable(
            rows: self.vm.rows,
            rowsVersion: self.vm.rowsVersion,
            selection: self.$vm.selection,
            sortOrder: self.$sortOrder,
            nowPlayingTrackID: self.nowPlaying.nowPlayingTrackID,
            sortable: true,
            emphasizesPlayCount: self.emphasizesPlayCount,
            playlistNodes: self.library.playlistSidebar.nodes,
            actions: self.trackContextMenuActions,
            scrollRequest: self.vm.scrollRequest,
            scrollTargetTrackID: self.vm.scrollTargetTrackID,
            onMove: self.effectiveOnMove,
            onScroll: self.onScroll,
            isPlaying: self.nowPlaying.isPlaying,
            onDropFiles: self.receiveDroppedFiles,
            scrollLink: self.scrollLink
        )
    }

    var plainTable: some View {
        TrackTable(
            rows: self.vm.rows,
            rowsVersion: self.vm.rowsVersion,
            selection: self.$vm.selection,
            sortOrder: self.$sortOrder,
            nowPlayingTrackID: self.nowPlaying.nowPlayingTrackID,
            sortable: false,
            emphasizesPlayCount: self.emphasizesPlayCount,
            playlistNodes: self.library.playlistSidebar.nodes,
            actions: self.trackContextMenuActions,
            scrollRequest: self.vm.scrollRequest,
            scrollTargetTrackID: self.vm.scrollTargetTrackID,
            onMove: self.effectiveOnMove,
            onScroll: self.onScroll,
            isPlaying: self.nowPlaying.isPlaying,
            onDropFiles: self.receiveDroppedFiles,
            scrollLink: self.scrollLink
        )
    }

    /// The place this list was left at, keyed by page and search.
    private var scrollLink: TrackTableScrollLink {
        TrackTableScrollLink(
            memory: self.library.scrollMemory,
            key: .init(destination: self.library.selectedDestination, query: self.library.searchQuery),
            claimRequest: self.vm.claimScrollRequest
        )
    }

    private func receiveDroppedFiles(_ urls: [URL]) {
        if let onDropFiles = self.onDropFiles {
            onDropFiles(urls)
        } else {
            Task { await self.library.addDroppedURLs(urls) }
        }
    }
}

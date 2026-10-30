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
            onDropFiles: self.receiveDroppedFiles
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
            onDropFiles: self.receiveDroppedFiles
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

import SwiftUI

// MARK: - LyricsPlaybackDriver

/// Feeds playback into the lyrics view model: a track change reloads the
/// document, and each position tick moves the synced line.
///
/// Applied once, at the root of the main window, not inside the lyrics pane,
/// so every surface that shows the document sees the same highlight whether
/// or not the pane is on screen: the pane, and the Immersive Mode lyrics
/// column (ADR-089).
///
/// This modifier is the only reader of `position` at the root. A modifier's
/// body is its own graph node, so the 0.5 s tick re-evaluates this small
/// chain and not `BocanRootView.body` (#450); keep position reads out of
/// the root body itself.
struct LyricsPlaybackDriver: ViewModifier {
    @ObservedObject var lyricsVM: LyricsViewModel
    let nowPlaying: NowPlayingViewModel

    private struct Identity: Equatable {
        let localID: Int64?
        let serverID: UUID?
        let songID: String?
    }

    private var identity: Identity {
        Identity(localID: self.nowPlaying.nowPlayingTrackID,
                 serverID: self.nowPlaying.nowPlayingSubsonicServerID,
                 songID: self.nowPlaying.nowPlayingSubsonicSongID)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: self.identity, initial: true) { _, identity in
                let remote: RemoteLyricsTrack?
                if let serverID = identity.serverID, let songID = identity.songID {
                    remote = RemoteLyricsTrack(serverID: serverID, songID: songID,
                                               artist: self.nowPlaying.artist, title: self.nowPlaying.title,
                                               album: self.nowPlaying.album, duration: self.nowPlaying.duration)
                } else { remote = nil }
                self.lyricsVM.trackDidChange(trackID: identity.localID, remoteTrack: remote)
            }
            .onChange(of: self.nowPlaying.position, initial: true) { _, position in
                self.lyricsVM.positionDidChange(position)
            }
            .onChange(of: self.lyricsVM.document) { _, _ in
                // Lyrics can finish loading while paused; no position tick is
                // guaranteed before the listener opens the expanded player.
                self.lyricsVM.positionDidChange(self.nowPlaying.position)
            }
    }
}

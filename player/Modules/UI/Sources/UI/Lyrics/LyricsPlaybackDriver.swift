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

    static func remoteTrack(for serverID: UUID?, songID: String?, nowPlaying: NowPlayingViewModel) -> RemoteLyricsTrack? {
        guard let serverID, let songID else { return nil }
        return RemoteLyricsTrack(serverID: serverID, songID: songID,
                                 artist: nowPlaying.artist, title: nowPlaying.title,
                                 album: nowPlaying.album, duration: nowPlaying.duration)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: self.identity, initial: true) { _, identity in
                // "If needed": the desktop lyrics may have loaded this track
                // already, while the main window was closed.
                self.lyricsVM.trackDidChangeIfNeeded(
                    trackID: identity.localID,
                    remoteTrack: Self.remoteTrack(for: identity.serverID, songID: identity.songID, nowPlaying: self.nowPlaying)
                )
            }
            .onChange(of: self.nowPlaying.position, initial: true) { _, position in
                self.lyricsVM.positionDidChange(position)
            }
            .onChange(of: self.nowPlaying.isPlaying, initial: true) { _, playing in
                self.lyricsVM.clock.isPlaying = playing
            }
            .onAppear {
                DesktopLyricsController.shared.attach(lyricsVM: self.lyricsVM, nowPlaying: self.nowPlaying)
            }
            .onChange(of: self.lyricsVM.document) { _, _ in
                // Lyrics can finish loading while paused; no position tick is
                // guaranteed before the listener opens the expanded player.
                self.lyricsVM.positionDidChange(self.nowPlaying.position)
            }
    }
}

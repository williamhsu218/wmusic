import Foundation

// MARK: - TracksViewModel + Scrolling

/// Programmatic scroll requests, split from the main file to stay inside its
/// length budget. Both bump `scrollRequest` so repeated jumps always scroll,
/// even to the same row.
public extension TracksViewModel {
    /// Signals `TrackTable` to scroll the now-playing track into view on the
    /// next `updateNSView` pass, clearing any earlier reveal target.
    func requestScrollToNowPlaying() {
        self.scrollTargetTrackID = nil
        self.scrollRequest += 1
    }

    /// Signals `TrackTable` to scroll a specific track into view: the
    /// Library Summary's reveal path.
    func requestScroll(to trackID: Int64) {
        self.scrollTargetTrackID = trackID
        self.scrollRequest += 1
    }

    /// `true` once per request. The count is kept here because tables come and
    /// go: a new one used to treat the current value as a request it had not
    /// seen, and every rebuilt list jumped to the playing song unasked.
    internal func claimScrollRequest(_ request: Int) -> Bool {
        guard request > self.claimedScrollRequest else { return false }
        self.claimedScrollRequest = request
        return true
    }
}

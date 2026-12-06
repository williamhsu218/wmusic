import Metadata
import SwiftUI

// MARK: - LyricsClock

/// The playback position between the half-second ticks, for word-by-word
/// highlighting. Deliberately not observable: only the current line's
/// `TimelineView` reads it, on its own frame clock, so a tick never
/// re-renders anything else (#450).
@MainActor
public final class LyricsClock {
    private var position: TimeInterval = 0
    private var stamp = Date.distantPast
    /// Whether playback is running; while paused the estimate stays put.
    public var isPlaying = false

    public init() {}

    func update(position: TimeInterval, at date: Date = Date()) {
        self.position = position
        self.stamp = date
    }

    /// The position now, advanced from the last tick while playing. Capped
    /// at a second past the tick, so a stalled engine cannot run it away.
    func estimate(at date: Date) -> TimeInterval {
        guard self.isPlaying else { return self.position }
        return self.position + min(max(0, date.timeIntervalSince(self.stamp)), 1)
    }
}

public extension LyricsViewModel {
    /// Lyric time (the timestamps in the document) at `date`, after the
    /// document's offset and the listener's timing adjustment.
    func lyricTime(at date: Date) -> TimeInterval {
        self.clock.estimate(at: date) - self.effectiveOffsetSeconds
    }

    /// `trackDidChange` unless that track is already the one loaded, so two
    /// drivers (the main window's and the desktop lyrics') never reload the
    /// document twice, nor reload it when the main window reopens.
    func trackDidChangeIfNeeded(trackID: Int64?, remoteTrack: RemoteLyricsTrack? = nil) {
        if let trackID, trackID == self.currentTrackID { return }
        if trackID == nil, self.currentTrackID == nil, remoteTrack == self.remoteTrack { return }
        self.trackDidChange(trackID: trackID, remoteTrack: remoteTrack)
    }

    /// The document's offset plus any unsaved timing adjustment, in seconds.
    internal var effectiveOffsetSeconds: TimeInterval {
        TimeInterval((self.document?.offsetMS ?? 0) + self.userOffsetMS - self.persistedOffsetMS) / 1000
    }
}

// MARK: - LyricsLineText

/// One lyric line as text, with its translation underneath when the
/// listener shows translations. The current line of a word-timed document
/// lights up word by word as it is sung; other lines are plain.
struct LyricsLineText: View {
    let line: LyricsDocument.LyricsLine
    let isCurrent: Bool
    let font: Font
    let translationFont: Font
    /// Colour of sung words and of the current line.
    let activeColor: Color
    /// Colour of lines not being sung and of words still to come.
    let inactiveColor: Color
    let alignment: TextAlignment
    /// Lyric time at a given moment; nil leaves the line unhighlighted.
    let lyricTime: ((Date) -> TimeInterval)?

    @AppStorage("lyrics.showTranslation") private var showTranslation = true

    var body: some View {
        VStack(alignment: self.stackAlignment, spacing: 4) {
            self.mainText
            if self.showTranslation, let translation = self.line.translation, !translation.isEmpty {
                Text(translation)
                    .font(self.translationFont)
                    .foregroundStyle(self.isCurrent ? self.activeColor.opacity(0.8) : self.inactiveColor)
                    .multilineTextAlignment(self.alignment)
            }
        }
    }

    @ViewBuilder private var mainText: some View {
        if self.isCurrent, let words = self.line.words, !words.isEmpty, let lyricTime = self.lyricTime {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                Text(self.karaoke(words, at: lyricTime(context.date)))
                    .font(self.font)
                    .multilineTextAlignment(self.alignment)
            }
        } else {
            Text(self.line.text)
                .font(self.font)
                .foregroundStyle(self.isCurrent ? self.activeColor : self.inactiveColor)
                .multilineTextAlignment(self.alignment)
        }
    }

    private var stackAlignment: HorizontalAlignment {
        switch self.alignment {
        case .leading:
            .leading

        case .trailing:
            .trailing

        case .center:
            .center
        }
    }

    private func karaoke(_ words: [LyricsDocument.WordTime], at time: TimeInterval) -> AttributedString {
        Self.karaoke(words, at: time, active: self.activeColor, inactive: self.inactiveColor)
    }

    /// The words as one string, those already reached in `active` and the
    /// rest in `inactive`.
    static func karaoke(
        _ words: [LyricsDocument.WordTime], at time: TimeInterval, active: Color, inactive: Color
    ) -> AttributedString {
        var text = AttributedString()
        for word in words {
            var run = AttributedString(word.word)
            run.foregroundColor = word.start <= time ? active : inactive
            text.append(run)
        }
        return text
    }
}

extension LyricsDocument.LyricsLine {
    /// The line, then its translation, for VoiceOver.
    var spokenText: String {
        guard let translation, !translation.isEmpty else { return self.text }
        return self.text + "\n" + translation
    }
}

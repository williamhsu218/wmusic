import Foundation
import Metadata
import SwiftUI
import Testing
@testable import UI

@Suite("Word-by-word lyrics and desktop lyrics")
@MainActor
struct LyricsKaraokeTests {
    private let words = [
        LyricsDocument.WordTime(start: 10, word: "晴"),
        LyricsDocument.WordTime(start: 10.5, word: "朗"),
        LyricsDocument.WordTime(start: 11, word: "的天"),
    ]

    /// The text as runs of one colour (AttributedString merges neighbours).
    private func colours(at time: TimeInterval) -> [String] {
        let text = LyricsLineText.karaoke(self.words, at: time, active: .red, inactive: .gray)
        return text.runs.map { run in
            String(text[run.range].characters) + (run.foregroundColor == .red ? ":sung" : ":next")
        }
    }

    @Test("Words light up as their start time passes")
    func karaokeProgress() {
        let text = LyricsLineText.karaoke(self.words, at: 10.6, active: .red, inactive: .gray)
        #expect(String(text.characters) == "晴朗的天")
        #expect(self.colours(at: 9.9) == ["晴朗的天:next"])
        #expect(self.colours(at: 10.6) == ["晴朗:sung", "的天:next"])
        #expect(self.colours(at: 12) == ["晴朗的天:sung"])
    }

    @Test("The clock runs on between ticks while playing and holds while paused")
    func clock() {
        let clock = LyricsClock()
        let tick = Date(timeIntervalSinceReferenceDate: 1000)
        clock.update(position: 30, at: tick)
        #expect(clock.estimate(at: tick.addingTimeInterval(0.25)) == 30)
        clock.isPlaying = true
        #expect(clock.estimate(at: tick.addingTimeInterval(0.25)) == 30.25)
        // A stalled engine cannot run the estimate away.
        #expect(clock.estimate(at: tick.addingTimeInterval(5)) == 31)
    }

    @Test("A line's translation is read after it")
    func spokenText() {
        let line = LyricsDocument.LyricsLine(start: 1, text: "Hello", translation: "你好")
        #expect(line.spokenText == "Hello\n你好")
        #expect(LyricsDocument.LyricsLine(start: 1, text: "Hello").spokenText == "Hello")
    }

    @Test("Desktop lyrics float on every Space without taking focus, and follow playback on their own")
    func desktopPanelConvention() throws {
        let source = try String(contentsOf: Self.sourceURL("Lyrics/DesktopLyrics.swift"), encoding: .utf8)
        #expect(source.contains(".nonactivatingPanel"))
        #expect(source.contains("panel.level = .floating"))
        #expect(source.contains(".canJoinAllSpaces"))
        #expect(source.contains("panel.setFrameAutosaveName"))
        #expect(source.contains("trackDidChangeIfNeeded"))
        let driver = try String(contentsOf: Self.sourceURL("Lyrics/LyricsPlaybackDriver.swift"), encoding: .utf8)
        #expect(driver.contains("DesktopLyricsController.shared.attach"))
        #expect(driver.contains("self.lyricsVM.clock.isPlaying = playing"))
    }

    private static func sourceURL(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // UITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // UI
            .appendingPathComponent("Sources/UI/\(path)")
    }
}

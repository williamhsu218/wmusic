import Combine
import Foundation
import Library
import Metadata
import Observability
import SwiftUI

// MARK: - LyricsViewModel

/// Drives lyrics display: resolves the document for the current track, tracks playback
/// position to highlight the current line, and exposes offset and editor state.
@MainActor
public final class LyricsViewModel: ObservableObject {
    // MARK: - Published state

    /// The resolved lyrics for the current track, or `nil` when unavailable.
    @Published public private(set) var document: LyricsDocument? {
        didSet { self.menuState.update(hasDocument: self.document != nil) }
    }

    /// `@Observable` mirror of `document != nil` and `isFetching` for the menu
    /// bar, which cannot observe the `@Published` originals (#546).
    public let menuState = LyricsMenuState()

    /// Position between ticks, for word-by-word highlighting.
    public let clock = LyricsClock()

    /// The source that produced ``document``: `"user"`, `"sidecar"`, `"embedded"`, `"lrclib"`, `"netease"`, or `nil`.
    @Published public private(set) var documentSource: String?
    /// Lookup status for the currently displayed track, separate from no lyrics.
    @Published public private(set) var fetchMessage: String?

    /// Index into `syncedLines` that corresponds to the current playback position.
    @Published public private(set) var currentLineIndex: Int?

    /// Whether the lyrics pane is visible.
    @AppStorage("lyrics.paneVisible") public var paneVisible = false

    @AppStorage("lyrics.autoShowPane") private var autoShowPane = false
    @AppStorage("lyrics.embedOnSave") private var embedOnSave = false

    /// Display font size bucket for the lyrics pane.
    @AppStorage("lyrics.fontSize") public var fontSizeKey: LyricsFontSize = .medium

    /// Per-track sync adjustment in milliseconds, on top of any embedded
    /// `[offset:]` tag. Loaded from `lyrics.offset_ms` on track change and
    /// saved back (debounced, and on popover dismiss) via `commitOffset()`.
    @Published public var userOffsetMS = 0 {
        didSet {
            guard self.userOffsetMS != oldValue, self.userOffsetMS != self.persistedOffsetMS else { return }
            self.scheduleOffsetCommit()
        }
    }

    /// `true` while an auto-fetch or force-fetch is in progress.
    @Published public private(set) var isFetching = false {
        didSet { self.menuState.update(isFetching: self.isFetching) }
    }

    /// Controls whether the lyrics editor sheet is visible.
    /// Set to `true` from external callers (menu bar, context menu) to open the editor.
    @Published public var isEditorPresented = false {
        didSet {
            // When the editor closes, restore observation to the now-playing track if
            // we temporarily overrode it to edit a non-playing track.
            if !self.isEditorPresented {
                if let nowPlaying = self.nowPlayingTrackID, nowPlaying != self.currentTrackID {
                    self.currentTrackID = nowPlaying
                    self.document = nil
                    self.documentSource = nil
                    self.currentLineIndex = nil
                    self.observeTask?.cancel()
                    self.startObserving(trackID: nowPlaying)
                }
                self.nowPlayingTrackID = nil
            }
        }
    }

    /// Whether LRClib fetching is enabled (mirrors `lyrics.lrclibEnabled` in Settings).
    @AppStorage("lyrics.lrclibEnabled") public private(set) var lrclibEnabled = false

    // MARK: - Internal

    private let service: LyricsService
    private let remoteFetcher: (any RemoteLyricsFetching)?
    @Published public private(set) var remoteTrack: RemoteLyricsTrack?
    public var canEditLyrics: Bool { self.currentTrackID != nil }
    private let log = AppLogger.make(.ui)

    private var observeTask: Task<Void, Never>?
    private var positionTask: Task<Void, Never>?
    private var offsetLoadTask: Task<Void, Never>?
    private var offsetCommitTask: Task<Void, Never>?
    private(set) var currentTrackID: Int64?
    private var fetchTask: Task<Void, Never>?
    private var fetchGeneration = UUID()
    /// The offset currently stored in the database for `currentTrackID`. The
    /// observed document already has this folded in (LyricsService.parse), so
    /// position maths applies only the unsaved delta.
    private(set) var persistedOffsetMS = 0
    /// Stores the now-playing track ID when the editor is temporarily overridden
    /// to show a non-playing track via `openEditor(for:)`.
    private var nowPlayingTrackID: Int64?

    // MARK: - Init

    public init(service: LyricsService, remoteFetcher: (any RemoteLyricsFetching)? = nil) {
        self.remoteFetcher = remoteFetcher
        self.service = service
    }

    // MARK: - Public API

    /// Inverse of the highlight calculation, including saved and pending timing
    /// adjustments. A lyric timestamp alone is not always the audio timestamp.
    public func playbackPosition(for line: LyricsDocument.LyricsLine) -> TimeInterval {
        let offset = (self.document?.offsetMS ?? 0) + self.userOffsetMS - self.persistedOffsetMS
        return max(0, line.start + TimeInterval(offset) / 1000)
    }

    /// Human-readable label for ``documentSource``, suitable for a badge in the UI.
    ///
    /// Returns `nil` when no lyrics are loaded.
    public var documentSourceLabel: String? {
        switch self.documentSource {
        case "server":
            L10n.string("Music Server")

        case "embedded":
            L10n.string("Embedded")

        case "sidecar":
            L10n.string("Sidecar")

        case "lrclib":
            "LRClib"

        case "netease":
            L10n.string("NetEase Cloud Music")

        case "kugou":
            L10n.string("Kugou")

        case "user":
            L10n.string("Edited")

        default:
            nil
        }
    }

    /// Called whenever the now-playing track changes.  Loads lyrics and wires observation.
    public func trackDidChange(trackID: Int64?, remoteTrack: RemoteLyricsTrack? = nil) {
        self.cancelFetch()
        // If the editor is open for a non-playing track, close it before switching context.
        if self.isEditorPresented {
            self.isEditorPresented = false
        }
        self.nowPlayingTrackID = nil
        self.currentTrackID = trackID
        self.remoteTrack = trackID == nil ? remoteTrack : nil
        self.document = nil
        self.documentSource = nil
        self.currentLineIndex = nil
        self.offsetCommitTask?.cancel()
        self.offsetLoadTask?.cancel()
        self.persistedOffsetMS = 0
        self.userOffsetMS = 0
        self.observeTask?.cancel()
        self.positionTask?.cancel()

        guard let trackID else {
            if self.remoteTrack != nil { self.fetchIfMissing() }
            return
        }
        self.startObserving(trackID: trackID)
        self.loadOffset(trackID: trackID)
        self.fetchIfMissing()
    }

    /// Persists the slider value for the current track. Called on popover
    /// dismiss and by the debounce; harmless when nothing changed.
    public func commitOffset() {
        self.offsetCommitTask?.cancel()
        guard let trackID = currentTrackID, self.userOffsetMS != self.persistedOffsetMS else { return }
        let value = self.userOffsetMS
        self.persistedOffsetMS = value
        Task { [service, log] in
            do {
                try await service.setUserOffset(value, for: trackID)
            } catch {
                log.error("lyrics.offset.save_failed", ["error": String(reflecting: error)])
            }
        }
    }

    /// Updates `currentLineIndex` from the engine's playback position.
    ///
    /// Called on every 0.5 s position tick. A `@Published` assignment emits
    /// `objectWillChange` even when the value is unchanged, and every
    /// `@ObservedObject` / `@EnvironmentObject` consumer of this model (the
    /// root view, the tracks view) re-renders on each emission, so this must
    /// publish only when the index actually moves (#450).
    public func positionDidChange(_ position: TimeInterval) {
        self.clock.update(position: position)
        guard case let .synced(lines, offsetMS) = document, !lines.isEmpty else {
            if self.currentLineIndex != nil {
                self.currentLineIndex = nil
            }
            return
        }

        // `offsetMS` already includes the persisted adjustment; add only what
        // the slider has changed since the last save.
        let adjusted = position - TimeInterval(offsetMS + (self.userOffsetMS - self.persistedOffsetMS)) / 1000.0
        let idx = lines.lastIndex { $0.start <= adjusted }
        if idx != self.currentLineIndex {
            self.currentLineIndex = idx
        }
    }

    /// Triggers an opt-in online lookup when the current track needs lyrics.
    public func fetchIfMissing() {
        guard !isFetching else { return }
        if let remoteTrack { self.beginRemoteFetch(remoteTrack, forceOnline: false); return }
        guard let trackID = currentTrackID else { return }
        self.beginFetch(for: trackID, explicit: false)
    }

    /// Fetches online lyrics for the current track, replacing
    /// any existing lyrics regardless of source. Does nothing when online lyrics are not
    /// enabled in Settings or no track is loaded.
    public func forceFetch() {
        guard !isFetching, lrclibEnabled else { return }
        if let remoteTrack { self.beginRemoteFetch(remoteTrack, forceOnline: true); return }
        guard let trackID = currentTrackID else { return }
        self.beginFetch(for: trackID, explicit: true)
    }

    /// Fetches online lyrics for a track, replacing existing lyrics.
    /// Caller is responsible for checking the online lyrics opt-in.
    public func forceFetch(for trackID: Int64) {
        guard !self.isFetching else { return }
        self.beginFetch(for: trackID, explicit: true)
    }

    private func beginRemoteFetch(_ track: RemoteLyricsTrack, forceOnline: Bool) {
        guard let remoteFetcher else { return }
        self.isFetching = true
        self.fetchMessage = nil
        let generation = UUID()
        self.fetchGeneration = generation
        let onlineEnabled = self.lrclibEnabled
        self.fetchTask = Task {
            defer { if self.fetchGeneration == generation { self.isFetching = false } }
            do {
                let result = try await remoteFetcher.fetch(track, onlineEnabled: onlineEnabled, forceOnline: forceOnline)
                try Task.checkCancellation()
                guard self.fetchGeneration == generation, self.remoteTrack == track else { return }
                if let result {
                    self.document = result.document
                    self.documentSource = result.source
                    if self.autoShowPane { self.paneVisible = true }
                } else {
                    self.fetchMessage = L10n.string("No matching lyrics were found. Check the song title and artist.")
                }
            } catch is CancellationError {
                // The next track owns the pane now.
            } catch {
                guard self.fetchGeneration == generation, self.remoteTrack == track else { return }
                self.fetchMessage = L10n.string("Lyrics could not be retrieved. Check your connection or try again.")
            }
        }
    }

    private func cancelFetch() {
        self.fetchTask?.cancel()
        self.fetchGeneration = UUID()
        self.isFetching = false
        self.fetchMessage = nil
    }

    private func beginFetch(for trackID: Int64, explicit: Bool) {
        self.isFetching = true
        self.fetchMessage = nil
        let generation = UUID()
        self.fetchGeneration = generation
        self.fetchTask = Task {
            defer {
                if self.fetchGeneration == generation { self.isFetching = false }
            }
            do {
                if explicit {
                    let result = try await self.service.forceFetchWithSource(for: trackID, embedInFile: self.embedOnSave)
                    try Task.checkCancellation()
                    self.reflectFetched(result?.document, for: trackID, source: result?.source)
                    if result == nil, self.currentTrackID == trackID {
                        self.fetchMessage = L10n.string("No matching lyrics were found. Check the song title and artist.")
                    }
                } else {
                    _ = try await self.service.autoFetchIfMissing(for: trackID)
                }
            } catch is CancellationError {
                // A track change cancels its old lookup without an error banner.
            } catch {
                guard self.fetchGeneration == generation, self.currentTrackID == trackID else { return }
                if case LyricsLookupError.missingMetadata = error {
                    self.fetchMessage = L10n.string("Add a song title and artist before fetching lyrics.")
                } else {
                    self.fetchMessage = L10n.string("Online lyrics could not be retrieved. Check your connection or try again.")
                }
                self.log.error("lyrics.fetch.failed", ["error": String(reflecting: error)])
            }
        }
    }

    /// Surfaces a just-fetched document immediately when it belongs to the track
    /// currently on display, so the pane and editor do not have to wait for the DB
    /// observation to round-trip. Fetches for any other track are left to persist
    /// silently so they never hijack what the now-playing pane is showing.
    private func reflectFetched(_ doc: LyricsDocument?, for trackID: Int64, source: String?) {
        guard let doc, self.currentTrackID == trackID else { return }
        self.document = doc
        self.documentSource = source
    }

    /// Opens the lyrics pane (if not already visible) and presents the editor sheet
    /// for the currently observed (now-playing) track.
    public func openEditor() {
        guard self.canEditLyrics else { return }
        self.paneVisible = true
        self.isEditorPresented = true
    }

    /// Opens the lyrics editor for a specific track, regardless of what is currently
    /// playing.  When the editor is dismissed the pane reverts to the now-playing track.
    public func openEditor(for trackID: Int64) {
        guard trackID != self.currentTrackID else {
            // Already observing the right track — just open the sheet.
            self.openEditor()
            return
        }
        self.cancelFetch()
        // Remember the now-playing track so we can restore after editing.
        self.nowPlayingTrackID = self.currentTrackID
        self.currentTrackID = trackID
        self.document = nil
        self.documentSource = nil
        self.currentLineIndex = nil
        self.observeTask?.cancel()
        self.startObserving(trackID: trackID)
        self.paneVisible = true
        // Resolve any stored lyrics up front so the sheet opens with data already
        // in hand, rather than racing the async observation on first appearance.
        Task {
            do {
                let resolved = try await self.service.lyricsWithSource(for: trackID)
                if self.currentTrackID == trackID {
                    self.document = resolved.0
                    self.documentSource = resolved.1
                }
            } catch {
                // The editor opens empty, which reads as a track with no stored
                // lyrics rather than lyrics that could not be read (#491).
                self.log.warning("lyrics.editor.storedLoad.failed", [
                    "trackID": trackID,
                    "error": String(reflecting: error),
                ])
            }
            self.isEditorPresented = true
        }
    }

    /// Deletes stored lyrics for any given track ID.
    public func clearLyrics(for trackID: Int64) {
        Task {
            do {
                try await self.service.setLyrics(nil, for: trackID)
            } catch {
                self.log.error("lyrics.clear.failed", ["error": String(reflecting: error)])
            }
        }
    }

    /// Saves user-edited lyrics text for the current track.
    /// Detects LRC-formatted input (lines with `[mm:ss.xx]` timestamps) and stores
    /// it as `.synced`; plain text is stored as `.unsynced`.
    public func save(text: String) {
        guard let trackID = currentTrackID else { return }
        let doc = LRCParser.parseDocument(text)
        let embed = self.embedOnSave
        Task {
            do {
                try await self.service.setLyrics(doc, for: trackID, source: "user", persistToFile: embed)
            } catch {
                self.log.error("lyrics.save.failed", ["error": String(reflecting: error)])
            }
        }
    }

    /// Saves a fully-formed ``LyricsDocument`` (from the editor's synced wizard).
    public func save(document: LyricsDocument) {
        guard let trackID = currentTrackID else { return }
        let embed = self.embedOnSave
        Task {
            do {
                try await self.service.setLyrics(document, for: trackID, source: "user", persistToFile: embed)
            } catch {
                self.log.error("lyrics.save.failed", ["error": String(reflecting: error)])
            }
        }
    }

    /// Deletes stored lyrics for the current track.
    public func deleteLyrics() {
        guard let trackID = currentTrackID else { return }
        Task {
            do {
                try await self.service.setLyrics(nil, for: trackID)
            } catch {
                self.log.error("lyrics.delete.failed", ["error": String(reflecting: error)])
            }
        }
    }

    // MARK: - Private

    private func loadOffset(trackID: Int64) {
        self.offsetLoadTask = Task { [weak self] in
            guard let self else { return }
            let stored: Int
            do {
                stored = try await self.service.userOffsetMS(for: trackID)
            } catch {
                // The slider resets to zero, silently discarding the offset the
                // user saved for this track (#491).
                self.log.warning("lyrics.offsetLoad.failed", [
                    "trackID": trackID,
                    "error": String(reflecting: error),
                ])
                stored = 0
            }
            await MainActor.run {
                guard self.currentTrackID == trackID, !Task.isCancelled else { return }
                self.persistedOffsetMS = stored
                self.userOffsetMS = stored
            }
        }
    }

    private func scheduleOffsetCommit() {
        self.offsetCommitTask?.cancel()
        self.offsetCommitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.commitOffset() }
        }
    }

    private func startObserving(trackID: Int64) {
        self.observeTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.service.observeWithSource(trackID)
            do {
                for try await (doc, source) in stream {
                    try Task.checkCancellation()
                    await MainActor.run {
                        self.document = doc
                        self.documentSource = source
                        self.currentLineIndex = nil
                        if doc != nil, self.autoShowPane {
                            self.paneVisible = true
                        }
                    }
                }
            } catch is CancellationError {
                // Expected on track change.
            } catch {
                self.log.error("lyrics.observe.failed", ["error": String(reflecting: error)])
            }
        }
    }
}

// MARK: - LyricsFontSize

/// Named font size presets for the lyrics display.
public enum LyricsFontSize: String, CaseIterable, Sendable {
    case small, medium, large, extraLarge

    /// The resolved `Font` to use in `LyricsView`.
    public var font: Font {
        switch self {
        case .small:
            .body

        case .medium:
            .title3

        case .large:
            .title2

        case .extraLarge:
            .title
        }
    }

    /// Short display label shown in the size picker.
    public var label: String {
        switch self {
        case .small:
            "S"

        case .medium:
            "M"

        case .large:
            "L"

        case .extraLarge:
            "XL"
        }
    }

    /// Full name used in tooltips and accessibility labels.
    public var fullName: String {
        switch self {
        case .small:
            L10n.string("Small")

        case .medium:
            L10n.string("Medium")

        case .large:
            L10n.string("Large")

        case .extraLarge:
            L10n.string("Extra Large")
        }
    }
}

/// Environment access to the shared ``LyricsViewModel`` as a plain reference.
public extension EnvironmentValues {
    /// The app-wide lyrics model, or `nil` where none was injected (previews,
    /// tests). Views that only call into the model, such as a context menu's
    /// "Edit Lyrics" action, read it from here instead of `@EnvironmentObject`,
    /// so they never subscribe to its `objectWillChange` and do not re-render
    /// on every synced lyric line (#456). Views that display lyrics state keep
    /// observing the model directly.
    @Entry var lyricsViewModel: LyricsViewModel?
}

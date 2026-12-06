import AppKit
import Metadata
import SwiftUI

// MARK: - DesktopLyricsController

/// The floating desktop lyrics: a borderless, transparent panel above other
/// windows and on every Space, showing the line being sung.
///
/// Shown and hidden by the `lyrics.desktopVisible` preference, from the View
/// menu, Settings, or the panel's own close button. It keeps following
/// playback when the main window is closed. Drag the text to move it; macOS
/// remembers where it was left.
@MainActor
final class DesktopLyricsController {
    static let shared = DesktopLyricsController()
    static let visibleKey = "lyrics.desktopVisible"
    private static let frameName = "WMusicDesktopLyrics"

    private weak var lyricsVM: LyricsViewModel?
    private var nowPlaying: NowPlayingViewModel?
    private var panel: NSPanel?
    private var defaultsObserver: (any NSObjectProtocol)?

    private init() {}

    /// Connects the panel to the app's lyrics and playback. The first call
    /// wins; later ones (the main window reopening) change nothing.
    func attach(lyricsVM: LyricsViewModel, nowPlaying: NowPlayingViewModel) {
        guard self.lyricsVM == nil else { return }
        self.lyricsVM = lyricsVM
        self.nowPlaying = nowPlaying
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyVisibility() }
        }
        self.applyVisibility()
    }

    private func applyVisibility() {
        let wanted = UserDefaults.standard.bool(forKey: Self.visibleKey)
        if wanted {
            guard self.panel?.isVisible != true else { return }
            self.makePanelIfNeeded()?.orderFrontRegardless()
        } else if self.panel?.isVisible == true {
            self.panel?.orderOut(nil)
        }
    }

    private func makePanelIfNeeded() -> NSPanel? {
        if let panel { return panel }
        guard let lyricsVM, let nowPlaying else { return nil }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.string("Desktop Lyrics")
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: DesktopLyricsView(vm: lyricsVM, nowPlaying: nowPlaying))
        panel.setFrameAutosaveName(Self.frameName)
        if !panel.setFrameUsingName(Self.frameName), let screen = NSScreen.main {
            // First time: centred near the bottom of the screen, above the Dock.
            let area = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 60))
        }
        self.panel = panel
        return panel
    }
}

// MARK: - DesktopLyricsView

/// The panel's content: the current line (word by word when the lyrics time
/// each word), then its translation or the next line. A dark backdrop and
/// a close button appear while the pointer is over it.
struct DesktopLyricsView: View {
    @ObservedObject var vm: LyricsViewModel
    let nowPlaying: NowPlayingViewModel

    @AppStorage(DesktopLyricsController.visibleKey) private var visible = false
    @AppStorage("lyrics.showTranslation") private var showTranslation = true
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            self.lyrics
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color.black.opacity(self.hovering ? 0.4 : 0))
                }
            if self.hovering {
                Button {
                    self.visible = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .padding(10)
                .help(L10n.string("Hides the desktop lyrics. Turn them back on from the View menu or Lyrics settings."))
                .accessibilityLabel(L10n.string("Hide Desktop Lyrics"))
            }
        }
        .onHover { self.hovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: self.hovering)
        .modifier(DesktopLyricsDriver(lyricsVM: self.vm, nowPlaying: self.nowPlaying))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("Desktop Lyrics"))
    }

    @ViewBuilder private var lyrics: some View {
        if case let .synced(lines, _) = self.vm.document, let index = self.vm.currentLineIndex, lines.indices.contains(index) {
            let line = lines[index]
            VStack(spacing: 6) {
                LyricsLineText(
                    line: line,
                    isCurrent: true,
                    font: .system(size: 32, weight: .bold),
                    translationFont: .system(size: 19, weight: .semibold),
                    activeColor: .accentColor,
                    inactiveColor: .white,
                    alignment: .center,
                    lyricTime: self.vm.lyricTime(at:)
                )
                let translated = self.showTranslation && !(line.translation ?? "").isEmpty
                if !translated, let next = lines[(index + 1)...].first(where: { !$0.text.isEmpty }) {
                    Text(next.text)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
            .accessibilityElement(children: .combine)
        } else {
            Text(self.nowPlaying.title.isEmpty ? L10n.string("Desktop Lyrics") : self.nowPlaying.title)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
        }
    }
}

// MARK: - DesktopLyricsDriver

/// Keeps the lyrics following playback while the main window, and with it
/// the root `LyricsPlaybackDriver`, is closed. Both drivers can run at once:
/// a track already loaded is not reloaded, and the line index only
/// publishes when it moves.
private struct DesktopLyricsDriver: ViewModifier {
    @ObservedObject var lyricsVM: LyricsViewModel
    let nowPlaying: NowPlayingViewModel

    private struct Identity: Equatable {
        let localID: Int64?
        let serverID: UUID?
        let songID: String?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Identity(
                localID: self.nowPlaying.nowPlayingTrackID,
                serverID: self.nowPlaying.nowPlayingSubsonicServerID,
                songID: self.nowPlaying.nowPlayingSubsonicSongID
            ), initial: true) { _, identity in
                self.lyricsVM.trackDidChangeIfNeeded(
                    trackID: identity.localID,
                    remoteTrack: LyricsPlaybackDriver.remoteTrack(
                        for: identity.serverID, songID: identity.songID, nowPlaying: self.nowPlaying
                    )
                )
            }
            .onChange(of: self.nowPlaying.position, initial: true) { _, position in
                self.lyricsVM.positionDidChange(position)
            }
            .onChange(of: self.nowPlaying.isPlaying, initial: true) { _, playing in
                self.lyricsVM.clock.isPlaying = playing
            }
    }
}

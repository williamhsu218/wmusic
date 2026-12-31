import SwiftUI

/// A centred loading-state placeholder view.
///
/// Shows an animated activity indicator with an optional title and secondary
/// message. Respects the system Reduce Motion preference: when enabled the
/// spinner is replaced by a static hourglass symbol so the view remains
/// informative without any animation.
///
/// Use this instead of a bare `ProgressView()` whenever the loading state
/// occupies a significant portion of the screen (a full pane, a sheet body,
/// etc.). For tiny inline indicators (inside a toolbar label, a row badge,
/// etc.) continue using `ProgressView` directly.
///
/// ```swift
/// if vm.isLoading {
///     LoadingState(title: "Scanning library…")
/// }
/// ```
public struct LoadingState: View {
    /// How long a page may take before it admits to loading. Most pages are
    /// ready sooner, and a spinner that shows for a few frames reads as a blink.
    static let browseRevealDelay: Duration = .milliseconds(300)

    private let title: String
    private let message: String?
    private let revealDelay: Duration

    @State private var isRevealed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        title: String? = nil,
        message: String? = nil,
        revealDelay: Duration = .zero
    ) {
        self.title = title ?? L10n.string("Loading…")
        self.message = message
        self.revealDelay = revealDelay
        self._isRevealed = State(initialValue: revealDelay == .zero)
    }

    public var body: some View {
        VStack(spacing: 16) {
            if self.reduceMotion {
                Image(systemName: "hourglass")
                    .font(.system(size: 48, weight: .thin))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.large)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 6) {
                Text(self.title)
                    .font(Typography.title)
                    .foregroundStyle(Color.textPrimary)

                if let message {
                    Text(message)
                        .font(Typography.body)
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
        .opacity(self.isRevealed ? 1 : 0)
        .task {
            guard !self.isRevealed else { return }
            do {
                try await Task.sleep(for: self.revealDelay)
                self.isRevealed = true
            } catch {
                // Cancelled: the page arrived first, so nothing is revealed.
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(self.message.map { "\(self.title). \($0)" } ?? self.title)
        .accessibilityValue(L10n.string("Loading"))
    }
}

#if DEBUG
    #Preview("LoadingState – default") {
        LoadingState()
            .frame(width: 600, height: 400)
    }

    #Preview("LoadingState – with message") {
        LoadingState(
            title: "Scanning library…",
            message: "Reading file metadata from your music folders."
        )
        .frame(width: 600, height: 400)
    }

    #Preview("LoadingState – dark") {
        LoadingState(title: "Loading…")
            .frame(width: 600, height: 400)
            .colorScheme(.dark)
    }
#endif

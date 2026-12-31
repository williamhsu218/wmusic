import Combine
import Foundation
import Observability
import Observation
import Sparkle

/// In-app updates through Sparkle, from WMusic's own signed feed.
///
/// The feed address and public key live in `Resources/Info.plist`. The feed is
/// an asset of the newest GitHub release, so publishing a release is what
/// offers it. Sparkle asks on the second launch before it checks by itself.
///
/// The upstream Bòcan feed must never be used here: it would replace this app.
/// Debug builds and E2E runs never start the updater, so they stay offline and
/// cannot be swapped for a release.
@Observable
@MainActor
final class UpdateController {
    /// False while a check is already running, and in builds without updates.
    private(set) var canCheckForUpdates = false

    /// Whether Sparkle looks for new versions by itself, once a day.
    var checksAutomatically = false {
        didSet {
            guard let updater = self.controller?.updater,
                  updater.automaticallyChecksForUpdates != self.checksAutomatically else { return }
            updater.automaticallyChecksForUpdates = self.checksAutomatically
        }
    }

    /// Whether this build can update itself at all.
    var isAvailable: Bool {
        self.controller != nil
    }

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observers: Set<AnyCancellable> = []
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private let log = AppLogger.make(.app)

    init() {
        guard Self.isSupportedBuild else {
            self.controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.controller = controller
        // Sparkle also changes both by itself: during a check, and when the
        // listener answers its question about automatic checks.
        controller.updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &self.observers)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.checksAutomatically = $0 }
            .store(in: &self.observers)
    }

    /// Call once the main window is up, never from the app's `init`. On the
    /// second launch Sparkle asks its question straight away, and SwiftUI opens
    /// no main window while another window is already showing, so the library
    /// would never load.
    func start() {
        guard !self.hasStarted, let controller else { return }
        self.hasStarted = true
        controller.startUpdater()
        self.log.debug("app.updates.started", ["automatic": self.checksAutomatically])
    }

    func checkForUpdates() {
        self.controller?.checkForUpdates(nil)
    }

    private static var isSupportedBuild: Bool {
        #if DEBUG
            false
        #else
            !E2EEnvironment.isActive
        #endif
    }
}

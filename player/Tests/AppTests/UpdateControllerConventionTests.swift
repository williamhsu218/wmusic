import Foundation
import Testing

/// Guards in-app updates: WMusic may only ever be updated from its own signed
/// feed, and a release that shipped with any of this missing could not repair
/// itself through an update.
@Suite("UpdateController conventions")
struct UpdateControllerConventionTests {
    private let root = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func source(_ path: String) throws -> String {
        try String(contentsOf: self.root.appendingPathComponent(path), encoding: .utf8)
    }

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: self.root.appendingPathComponent(path))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test("the feed is an asset of WMusic's own newest release")
    func feedIsOurs() throws {
        let info = try self.plist("Resources/Info.plist")
        #expect(info["SUFeedURL"] as? String
            == "https://github.com/williamhsu218/wmusic/releases/latest/download/appcast.xml")
        let key = try #require(info["SUPublicEDKey"] as? String)
        #expect(Data(base64Encoded: key)?.count == 32)
    }

    @Test("feed and download must both be signed, and meant for this app")
    func updatesAreVerified() throws {
        let info = try self.plist("Resources/Info.plist")
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        #expect(info["SURequireFeedBundleIdentifier"] as? Bool == true)
        #expect(info["SUAllowsPackageUpdates"] as? Bool == false)
    }

    @Test("nothing is installed, and no check is made, without the listener's say")
    func listenerDecides() throws {
        let info = try self.plist("Resources/Info.plist")
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == false)
        // Left out on purpose: Sparkle then asks before its first own check.
        #expect(info["SUEnableAutomaticChecks"] == nil)
    }

    @Test("the sandboxed app can reach Sparkle's installer")
    func sandboxReachesInstaller() throws {
        let info = try self.plist("Resources/Info.plist")
        #expect(info["SUEnableInstallerLauncherService"] as? Bool == true)
        let entitlements = try self.plist("Resources/Bocan.entitlements")
        #expect(entitlements["com.apple.security.app-sandbox"] as? Bool == true)
        #expect(entitlements["com.apple.security.network.client"] as? Bool == true)
        #expect(entitlements["com.apple.security.temporary-exception.mach-lookup.global-name"] as? [String] == [
            "$(PRODUCT_BUNDLE_IDENTIFIER)-spks",
            "$(PRODUCT_BUNDLE_IDENTIFIER)-spki",
        ])
        // codesign does not expand build settings, so the packaging step must.
        #expect(try self.source("Scripts/embed-deps.sh").contains("s/\\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/g"))
    }

    @Test("Debug and E2E builds never start the updater")
    func developmentBuildsStayOffline() throws {
        let source = try self.source("App/Updates/UpdateController.swift")
        let gate = try #require(source.range(of: "guard Self.isSupportedBuild else"))
        let start = try #require(source.range(of: "SPUStandardUpdaterController(\n"))
        #expect(gate.lowerBound < start.lowerBound)
        #expect(source.contains("#if DEBUG\n            false\n        #else\n            !E2EEnvironment.isActive"))
    }

    @Test("the updater waits for the main window, so its question cannot replace it")
    func startsAfterLaunch() throws {
        let controller = try self.source("App/Updates/UpdateController.swift")
        #expect(controller.contains("startingUpdater: false"))
        let gate = try self.source("App/LaunchLoadingView.swift")
        let bootstrap = try #require(gate.range(of: "await self.model.bootstrap(appDelegate: self.appDelegate)"))
        let start = try #require(gate.range(of: "self.updateController.start()"))
        #expect(bootstrap.upperBound < start.lowerBound)
    }

    @Test("the app menu and the About window both offer the check")
    func checkIsReachable() throws {
        let menu = try self.source("App/BocanCommands.swift")
        #expect(menu.contains("self.updateController.checkForUpdates()"))
        #expect(menu.contains(".disabled(!self.updateController.canCheckForUpdates)"))
        let app = try self.source("App/BocanApp.swift")
        #expect(app.contains("Bindable(self.updateController).checksAutomatically"))
    }
}

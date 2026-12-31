import Testing
@testable import Observability

@Suite("KeychainNamespace")
struct KeychainNamespaceTests {
    /// Changing any of these strands the credentials users have already saved.
    @Test("the installed app keeps the names its saved credentials use", arguments: ["subsonic", "scrobble", "sync"])
    func installedAppNamesAreStable(_ name: String) {
        #expect(KeychainNamespace.service(name, bundleIdentifier: "com.willhsu.wmusic.local") == "com.willhsu.wmusic.local.\(name)")
    }

    @Test("a copy with another bundle ID, or none, cannot reach them", arguments: ["com.willhsu.wmusic.qa", nil])
    func otherCopiesAreSeparate(_ bundleIdentifier: String?) {
        let service = KeychainNamespace.service("subsonic", bundleIdentifier: bundleIdentifier)
        #expect(!service.hasPrefix("com.willhsu.wmusic.local"))
        #expect(service.hasSuffix(".subsonic"))
    }
}

import Foundation

/// Names the login Keychain services this app stores credentials under.
///
/// The login Keychain is shared by every process of the user, unlike the
/// library and the preferences, which the sandbox separates by bundle ID. A
/// fixed service name therefore let a test copy with an empty library take the
/// installed app's server password for an orphan and delete it.
public enum KeychainNamespace {
    /// The service for `name` belonging to the running app.
    ///
    /// The installed app gets `com.willhsu.wmusic.local.<name>`, the name its
    /// existing items already use. Any other bundle ID gets its own namespace.
    public static func service(_ name: String, bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        "\(bundleIdentifier ?? "com.willhsu.wmusic.unbundled").\(name)"
    }
}

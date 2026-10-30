import Foundation
import Security

/// The file-based login Keychain does not consistently honor SecItem's newer
/// per-query UI flags. Scope the legacy policy to one synchronous operation,
/// restoring the exact prior value before releasing the shared lock.
enum LoginKeychainAccess {
    private static let lock = NSRecursiveLock()

    static func perform(allowInteraction: Bool, _ operation: () -> OSStatus) -> OSStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !allowInteraction else { return operation() }

        var previous = DarwinBoolean(false)
        let readStatus = SecKeychainGetUserInteractionAllowed(&previous)
        guard readStatus == errSecSuccess else { return readStatus }
        let setStatus = SecKeychainSetUserInteractionAllowed(false)
        guard setStatus == errSecSuccess else { return setStatus }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return operation()
    }
}

import Foundation

/// A user-entered NAS connection target. DSM's web address is accepted as a
/// convenience, but only a validated SMB URL is handed to macOS.
public struct NetworkShareConnection: Sendable, Equatable {
    public let url: URL
    public let usesDSMWebAddress: Bool

    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else if trimmed.hasPrefix("//") {
            candidate = "smb:" + trimmed
        } else {
            candidate = "smb://" + trimmed
        }

        if var components = URLComponents(string: candidate),
           let scheme = components.scheme?.lowercased(),
           ["smb", "http", "https"].contains(scheme),
           let port = components.port, [5000, 5001].contains(port) {
            let isWebURL = scheme == "http" || scheme == "https"
            let isBareAddress = !trimmed.contains("://") && !trimmed.hasPrefix("//")
            // Keep explicit smb:// ports: a NAS can deliberately run SMB on a
            // custom port. Web URLs with paths may refer to another service.
            if (isWebURL && (components.path.isEmpty || components.path == "/")) || isBareAddress {
                components.scheme = "smb"
                components.port = nil
                guard let smbURL = components.url else {
                    throw NetworkShareAddressError.invalidAddress
                }
                self.url = try NetworkShareAddress.connectionURL(for: smbURL.absoluteString)
                self.usesDSMWebAddress = true
                return
            }
        }

        self.url = try NetworkShareAddress.connectionURL(for: trimmed)
        self.usesDSMWebAddress = false
    }
}

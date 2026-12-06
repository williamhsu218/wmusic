import Foundation
import Library

// MARK: - Garbled Chinese tags

extension LibraryViewModel {
    /// Tools > Repair Garbled Chinese Tags: re-reads the songs whose names
    /// came in as GBK mojibake ("ÖÜ½ÜÂ×"), so they show in Chinese. Songs
    /// keep their play counts and playlists; files are not changed. Reports
    /// the outcome in a toast.
    public func repairGarbledTags() async {
        guard let scanner else { return }
        guard !self.isScanning else {
            self.showToast(ToastMessage(text: L10n.string("Wait for the library scan to finish, then try again."), kind: .info))
            return
        }
        do {
            let summary = try await scanner.repairGarbledTags()
            if summary.repaired > 0 {
                await self.albums.load()
                await self.artists.load()
                await self.loadCurrentDestination()
            }
            self.showToast(ToastMessage(text: Self.garbledTagsMessage(summary), kind: summary.repaired > 0 ? .success : .info))
        } catch {
            self.log.error("library.garbledTags.failed", ["error": String(reflecting: error)])
            self.showToast(ToastMessage(text: L10n.string("Could not repair the garbled tags: \(error.localizedDescription)"), kind: .info))
        }
    }

    static func garbledTagsMessage(_ summary: GarbledTagRepairSummary) -> String {
        switch (summary.repaired, summary.failed) {
        case (0, 0):
            L10n.string("No garbled Chinese tags found.")

        case (_, 0):
            L10n.string("Songs with garbled Chinese tags repaired: \(summary.repaired).")

        default:
            L10n.string("Repaired: \(summary.repaired). Could not be read: \(summary.failed). Reconnect their folders and try again.")
        }
    }
}

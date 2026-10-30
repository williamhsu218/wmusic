import AppKit
import Library

extension TagEditorViewModel {
    /// A saved read-only grant can outlive a later permission change. Ask for
    /// the original file only when an edit actually needs renewed write access.
    func ensureWriteAccess(for patch: TrackTagPatch) async throws -> Bool {
        let needed = try await self.service.filesNeedingWriteAccess(trackIDs: self.trackIDs, patch: patch)
        guard let first = needed.first else { return true }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = needed.count > 1
        panel.directoryURL = first.deletingLastPathComponent()
        panel.nameFieldStringValue = first.lastPathComponent
        panel.prompt = L10n.string("Allow Editing")
        panel.message = L10n.string("Choose the original audio file to allow saving your changes.")
        guard await LibraryViewModel.runOpenPanelAsync(panel) == .OK else { return false }
        try await self.service.authorizeEditing(panel.urls, trackIDs: self.trackIDs)
        if let remaining = try await self.service.filesNeedingWriteAccess(trackIDs: self.trackIDs, patch: patch).first {
            throw EditError.readOnlyFile(remaining)
        }
        return true
    }
}

import AppKit
import UniformTypeIdentifiers

/// Shared decoding for AppKit tables and SwiftUI's window/empty-state target.
enum FileDrop {
    @MainActor
    static func urls(from pasteboard: NSPasteboard) -> [URL] {
        // Local track drags also advertise file URLs for dragging out to Finder.
        // Do not turn those into a second library import when reordering is off.
        if pasteboard.pasteboardItems?.contains(where: {
            $0.string(forType: .string).flatMap(Int64.init) != nil
        }) == true {
            return []
        }
        return (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }

    @MainActor
    static func loadURL(from provider: NSItemProvider) async -> URL? {
        // Finder commonly vends public.file-url as UTF-8 Data. Loading only
        // URL.self can silently return nil even though the drag was accepted.
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = switch item {
                case let value as URL: value
                case let value as Data: URL(dataRepresentation: value, relativeTo: nil)
                case let value as String: URL(string: value)
                default: nil
                }
                continuation.resume(returning: url?.isFileURL == true ? url : nil)
            }
        }
    }
}

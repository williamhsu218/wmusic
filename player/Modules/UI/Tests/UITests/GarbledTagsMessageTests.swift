import Foundation
import Library
import Testing
@testable import UI

@Suite("Garbled tag repair messages")
@MainActor
struct GarbledTagsMessageTests {
    @Test("The toast says what the repair did")
    func messages() {
        #expect(LibraryViewModel.garbledTagsMessage(.init(repaired: 0, failed: 0)) == "No garbled Chinese tags found.")
        #expect(LibraryViewModel.garbledTagsMessage(.init(repaired: 12, failed: 0)) == "Songs with garbled Chinese tags repaired: 12.")
        #expect(LibraryViewModel.garbledTagsMessage(.init(repaired: 3, failed: 2))
            == "Repaired: 3. Could not be read: 2. Reconnect their folders and try again.")
    }

    @Test("The Tools menu offers the repair, disabled while a scan runs")
    func menuConvention() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/BocanCommands+Tools.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("self.vm.repairGarbledTags()"))
        #expect(source.contains(".disabled(self.libraryScanActive)"))
    }
}

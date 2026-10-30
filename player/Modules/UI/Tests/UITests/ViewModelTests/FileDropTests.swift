import AppKit
import AVFoundation
import Foundation
import Library
import Persistence
import Testing
import UniformTypeIdentifiers
@testable import UI

@Suite("Finder file drop")
@MainActor
struct FileDropTests {
    @Test("Finder file URLs preserve Unicode, spaces and multi-selection")
    func pasteboardFiles() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let urls = [URL(fileURLWithPath: "/tmp/拖放 单曲.wav"), URL(fileURLWithPath: "/tmp/Second Drop.flac")]
        #expect(board.writeObjects(urls as [NSURL]))
        #expect(FileDrop.urls(from: board) == urls)
    }

    @Test("Internal track drag file URLs cannot trigger another import")
    func internalDragIsNotFileImport() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("42", forType: .string)
        item.setString("file:///tmp/song.wav", forType: .fileURL)
        board.writeObjects([item])
        #expect(FileDrop.urls(from: board).isEmpty)
    }

    @Test("Non-file URLs are rejected")
    func rejectsRemoteURL() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try board.writeObjects([#require(NSURL(string: "https://example.com/song.wav"))])
        #expect(FileDrop.urls(from: board).isEmpty)
    }

    @Test("SwiftUI target decodes Finder's raw public.file-url representation")
    func rawFileURLProvider() async {
        let url = URL(fileURLWithPath: "/tmp/拖放 单曲.wav")
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
            done(url.dataRepresentation, nil)
            return nil
        }
        #expect(await FileDrop.loadURL(from: provider) == url)
    }

    @Test("SwiftUI target rejects a web URL advertised as a file URL")
    func rejectsMislabelledWebURL() async {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
            done(Data("https://example.com/song.wav".utf8), nil)
            return nil
        }
        #expect(await FileDrop.loadURL(from: provider) == nil)
    }

    @Test("A drop indexes only selected files and repeat drops retain one library track")
    func realFileImport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = folder.appendingPathComponent("拖放 单曲.wav")
        try self.writeTone(to: selected)
        try self.writeTone(to: folder.appendingPathComponent("unselected.wav"))
        let database = try await Database(location: .inMemory)
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: LibraryScanner(database: database))
        let first = await vm.addDroppedURLs([selected])
        #expect(first.count == 1)
        #expect(try await TrackRepository(database: database).count() == 1)
        #expect(await vm.addDroppedURLs([selected]) == first)
        #expect(try await TrackRepository(database: database).count() == 1)
    }

    @Test("A file dropped during a scan is included by a subsequent scan")
    func dropDuringScan() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = folder.appendingPathComponent("Second Drop.wav")
        try self.writeTone(to: selected)
        let database = try await Database(location: .inMemory)
        let scanner = LibraryScanner(database: database)
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: scanner)
        vm.rescanLibrary(mode: .quick)
        #expect(vm.isScanning)
        let ids = await vm.addDroppedURLs([selected])
        #expect(ids.count == 1)
        #expect(try await TrackRepository(database: database).count() == 1)
    }

    @Test("Read-only dropped audio is imported without changing its permissions")
    func readOnlyDrop() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selected = folder.appendingPathComponent("只读 单曲.wav")
        try self.writeTone(to: selected)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: selected.path)
        let database = try await Database(location: .inMemory)
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: LibraryScanner(database: database))

        let ids = await vm.addDroppedURLs([selected])

        #expect(ids.count == 1)
        #expect(vm.importErrorMessage == nil)
        #expect(try await TrackRepository(database: database).fetchAll().first?.fileBookmark != nil)
        #expect(!FileManager.default.isWritableFile(atPath: selected.path))
    }

    @Test("Rejected files report an import error without scanning unrelated roots")
    func rejectedDropReportsFailure() async throws {
        let database = try await Database(location: .inMemory)
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: LibraryScanner(database: database))
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".flac")

        #expect(await vm.addDroppedURLs([missing]).isEmpty)

        #expect(vm.importErrorMessage?.contains(missing.lastPathComponent) == true)
        #expect(vm.scanTask == nil)
        #expect(try await LibraryRootRepository(database: database).fetchAll().isEmpty)
        #expect(try await TrackRepository(database: database).count() == 0)
    }

    private func writeTone(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410))
        buffer.frameLength = 4410
        let channel = try #require(buffer.floatChannelData?[0])
        for index in 0 ..< 4410 {
            channel[index] = 0
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    @Test("Concurrent file drops both finish indexing their selected file")
    func concurrentDrops() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("First.wav")
        let second = folder.appendingPathComponent("Second.wav")
        try self.writeTone(to: first)
        try self.writeTone(to: second)
        let database = try await Database(location: .inMemory)
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: LibraryScanner(database: database))
        async let one = vm.addDroppedURLs([first])
        async let two = vm.addDroppedURLs([second])
        let results = await (one, two)
        #expect(results.0.count == 1 && results.1.count == 1)
        #expect(try await TrackRepository(database: database).count() == 2)
    }

    @Test("Adding one file never walks, imports or removes tracks from other sources")
    func importScopeExcludesOtherSources() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let other = folder.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = other.appendingPathComponent("previous.wav")
        try self.writeTone(to: old)
        let database = try await Database(location: .inMemory)
        let scanner = LibraryScanner(database: database)
        try await scanner.addRoot(other)
        for await _ in await scanner.scan(mode: .full) {}
        let previous = try #require(try await TrackRepository(database: database).fetchAll().first)
        try FileManager.default.removeItem(at: old)
        try self.writeTone(to: other.appendingPathComponent("not selected.wav"))
        let selected = folder.appendingPathComponent("selected.wav")
        try self.writeTone(to: selected)
        let maintenance = PendingMaintenanceRepository(database: database)
        try await maintenance.request(task: PendingMaintenance.Task.fullRescan, requestedBy: "test")
        let vm = LibraryViewModel(database: database, engine: MockTransport(), scanner: scanner)

        let ids = await vm.addDroppedURLs([selected])

        #expect(ids.count == 1)
        #expect(vm.scanWalked == 1)
        #expect(vm.scanSummary?.removed == 0)
        #expect(try await TrackRepository(database: database).count() == 2)
        #expect(try await TrackRepository(database: database).fetch(id: #require(previous.id)) == previous)
        #expect(try await maintenance.hasRequest(task: PendingMaintenance.Task.fullRescan))
    }
}

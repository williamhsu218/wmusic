import Foundation
import Testing
@testable import Persistence

@Suite("Track source selection")
struct TrackSourceSelectionTests {
    @Test("Selection queries match literal Unicode paths and exclude similarly named folders")
    func literalSelection() async throws {
        let db = try await Database(location: .inMemory)
        let repo = TrackRepository(database: db)
        let folder = "/tmp/music_library/café_%"
        let selected = URL(fileURLWithPath: folder + "/selected.flac")
        let id = try await repo.insert(Track(fileURL: selected.absoluteString, title: "Selected", addedAt: 1, updatedAt: 1))
        _ = try await repo.insert(Track(
            fileURL: URL(fileURLWithPath: "/tmp/musicXlibrary/café_%/other.flac").absoluteString,
            title: "Other",
            addedAt: 1,
            updatedAt: 1
        ))

        let tracks = try await repo.fetchAll(sourcePaths: [folder, "/private" + folder, selected.path])

        #expect(tracks.map(\.id) == [id])
    }

    @Test("Hundreds of individual sources stay within SQLite limits and return each active track once")
    func batchedSelection() async throws {
        let db = try await Database(location: .inMemory)
        let repo = TrackRepository(database: db)
        var paths: [String] = []
        for index in 0 ..< 301 {
            let url = URL(fileURLWithPath: "/synthetic/library/\(index).flac")
            paths.append(url.path)
            _ = try await repo.insert(Track(fileURL: url.absoluteString, title: "Track", disabled: index == 300, addedAt: 1, updatedAt: 1))
        }
        let tracks = try await repo.fetchAll(sourcePaths: paths + ["/synthetic/library"])
        #expect(tracks.count == 300)
        #expect(Set(tracks.compactMap(\.id)).count == 300)
    }
}

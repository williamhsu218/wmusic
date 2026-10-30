import Foundation
import Persistence
import Testing
@testable import Subsonic

@Suite("Subsonic credential failures")
struct SubsonicServiceCredentialTests {
    @Test func missingCredentialIsNotAnUnknownServer() async throws {
        let db = try await Persistence.Database(location: .inMemory)
        let repo = SubsonicServerRepository(database: db)
        let store = SubsonicServerStore(repository: repo, keychainService: "wmusic.tests.missing.\(UUID().uuidString)")
        let id = UUID()
        try await repo.insert(SubsonicServerDTO(
            id: id, name: "Credential fixture", serverURL: #require(URL(string: "https://nas.example")),
            authKind: "tokenSalt", username: "fixture", keychainAccount: id.uuidString
        ))
        let service = SubsonicService(store: store)
        try await service.reloadClients()
        do {
            try await service.ping(serverID: id)
            Issue.record("A server without credentials unexpectedly connected")
        } catch let error as SubsonicError {
            #expect(error.isCredentialMissing)
        }
        await service.removeClient(for: id)
        do {
            try await service.ping(serverID: id)
            Issue.record("A removed client unexpectedly connected")
        } catch let error as SubsonicError {
            guard case let .unknownServer(missingID) = error else {
                Issue.record("Removed clients must not retain a stale credential error")
                return
            }
            #expect(missingID == id)
        }
    }
}

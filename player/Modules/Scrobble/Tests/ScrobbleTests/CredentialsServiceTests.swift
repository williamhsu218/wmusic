import Testing
@testable import Scrobble

@Suite("Credentials service name")
struct CredentialsServiceTests {
    @Test("the default service belongs to the running app, not to the installed one")
    func defaultServiceIsScoped() {
        #expect(Credentials.defaultService.hasSuffix(".scrobble"))
        #expect(!Credentials.defaultService.hasPrefix("com.willhsu.wmusic.local"))
    }
}

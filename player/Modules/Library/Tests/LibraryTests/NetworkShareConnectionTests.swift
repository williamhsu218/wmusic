import Foundation
import Testing
@testable import Library

// All numeric fixtures are documentation addresses, never personal NAS IPs.
@Suite("NetworkShareConnection")
struct NetworkShareConnectionTests {
    @Test(arguments: [
        "192.0.2.1:5001", "192.0.2.1:5000", "  192.0.2.1:5001\n",
        "https://192.0.2.1:5001", "http://192.0.2.1:5000/",
    ])
    func convertsDSMWebPortToSMB(_ input: String) throws {
        let connection = try NetworkShareConnection(input)
        #expect(connection.url.absoluteString == "smb://192.0.2.1")
        #expect(connection.usesDSMWebAddress)
        #expect(connection.url.user == nil && connection.url.password == nil)
    }

    @Test(arguments: ["nas.example", "nas.tailnet-example.ts.net", "[2001:db8::1]"])
    func convertsDSMAddressesWithoutRequiringIPv4(_ host: String) throws {
        let connection = try NetworkShareConnection("https://\(host):5001/")
        #expect(connection.url.absoluteString == "smb://\(host)")
        #expect(connection.usesDSMWebAddress)
    }

    @Test func preservesShareWhenBareAddressHasDSMPort() throws {
        let connection = try NetworkShareConnection("nas.tailnet-example.ts.net:5001/音乐 文件")
        #expect(connection.url.port == nil)
        #expect(connection.url.path == "/音乐 文件")
        #expect(connection.usesDSMWebAddress)
    }

    @Test(arguments: [
        "192.0.2.1", "nas", "nas.tailnet-example.ts.net/music", "smb://nas/music",
        "smb://nas:5001/music", "//nas:5000/music", "[2001:db8::1]/music", "nas:1445/music",
    ])
    func preservesExplicitSMBAndOrdinaryAddresses(_ input: String) throws {
        let connection = try NetworkShareConnection(input)
        let expected = try NetworkShareAddress.connectionURL(for: input)
        #expect(connection.url == expected)
        #expect(!connection.usesDSMWebAddress)
    }

    @Test func strictShareValidationKeepsTheOriginalPort() throws {
        let share = try NetworkShareAddress("nas.example:5001/music")
        #expect(share.url.absoluteString == "smb://nas.example:5001/music")
        let connection = try NetworkShareConnection("nas.example:5001/music")
        #expect(connection.url.absoluteString == "smb://nas.example/music")
    }

    @Test(arguments: [
        "", "https://nas", "https://nas:5001/webman/index.cgi", "https://nas:443/",
        "ftp://nas:5001", "file://nas:5001", "https://nas:5001?secret=value",
        "https://nas:5001#fragment", "https://alice:secret@nas:5001",
        "alice:secret@nas:5001", "nas:5001/music/../other", "nas:5001/music%5c..",
    ])
    func rejectsUnsupportedOrUnsafeAddresses(_ input: String) {
        #expect(throws: NetworkShareAddressError.self) { try NetworkShareConnection(input) }
    }
}

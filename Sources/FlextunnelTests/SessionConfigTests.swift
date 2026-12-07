import XCTest
@testable import Flextunnel

/// The config `ProxyController` hands `flextunnel_start`, as built from a
/// session's settings. Starting a session needs the core, and is covered by
/// the e2e UI tests.
final class SessionConfigTests: XCTestCase {
    private func settings(
        relayURLs: [String], quicAddrDiscovery: Bool,
        excludeVPNPaths: Bool = true, excludeDirectPaths: [String] = []
    ) -> ProxyController.Settings {
        ProxyController.Settings(
            destinations: [.init(
                name: "office", serverNodeID: "node", serverFingerprint: Self.fingerprint,
                routedDomains: ["*.corp.example"], routedCIDRs: [])],
            authKey: "mldsa87-sec:abc",
            socksPort: 0,
            relayURLs: relayURLs,
            relayAuthToken: "",
            relayQuicAddrDiscovery: quicAddrDiscovery,
            excludeVPNPaths: excludeVPNPaths,
            excludeDirectPaths: excludeDirectPaths)
    }

    private static let fingerprint = "SHA384:" + String(repeating: "A", count: 64)

    /// The config as the core reads it: through JSON, as it is sent.
    private func sent(_ s: ProxyController.Settings) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ProxyController.configDict(s))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEachDestinationCarriesItsServersFingerprint() throws {
        let config = try sent(settings(relayURLs: [], quicAddrDiscovery: true))
        let destinations = try XCTUnwrap(config["destinations"] as? [[String: Any]])
        XCTAssertEqual(destinations.count, 1)
        XCTAssertEqual(destinations[0]["name"] as? String, "office")
        XCTAssertEqual(destinations[0]["server_node_id"] as? String, "node")
        XCTAssertEqual(destinations[0]["server_fingerprint"] as? String, Self.fingerprint)
        XCTAssertEqual(config["auth_key"] as? String, "mldsa87-sec:abc")
    }

    func testQuicAddrDiscoveryTurnedOffForCustomRelaysIsSent() throws {
        let config = try sent(settings(relayURLs: ["https://relay.example"], quicAddrDiscovery: false))
        XCTAssertEqual(config["relay_urls"] as? [String], ["https://relay.example"])
        XCTAssertEqual(config["relay_quic_addr_discovery"] as? Bool, false)
    }

    func testQuicAddrDiscoveryOnIsLeftToTheCoresDefault() throws {
        let config = try sent(settings(relayURLs: ["https://relay.example"], quicAddrDiscovery: true))
        XCTAssertTrue(config["relay_quic_addr_discovery"] is NSNull)
    }

    func testOtherVPNsAreKeptOffByDefault() throws {
        let config = try sent(settings(relayURLs: [], quicAddrDiscovery: true))
        XCTAssertEqual(config["exclude_vpn_paths"] as? Bool, true)
        XCTAssertEqual(config["exclude_direct_paths"] as? [String], [])
    }

    func testTheDirectPathsKeptOffAreSent() throws {
        let config = try sent(settings(
            relayURLs: [], quicAddrDiscovery: true,
            excludeVPNPaths: false, excludeDirectPaths: ["10.147.0.0/16", "fd7a::1"]))
        XCTAssertEqual(config["exclude_vpn_paths"] as? Bool, false)
        XCTAssertEqual(config["exclude_direct_paths"] as? [String], ["10.147.0.0/16", "fd7a::1"])
    }

    func testQuicAddrDiscoveryIsNotSentWithTheDefaultRelays() throws {
        let config = try sent(settings(relayURLs: [], quicAddrDiscovery: false))
        XCTAssertTrue(
            config["relay_quic_addr_discovery"] is NSNull,
            "the core refuses the setting with the default relays")
    }
}

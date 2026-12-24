import XCTest
@testable import Flextunnel

/// A local port belongs to one forward, whichever destination it goes through.
final class PortForwardTests: XCTestCase {
    private func forward(_ port: UInt16, _ host: String, label: String = "", enabled: Bool = true) -> PortForward {
        PortForward(label: label, localPort: port, remoteHost: host, remotePort: 80, enabled: enabled)
    }

    private func destination(_ host: String) -> String? {
        host == "nas.localhost.flextunnel.internal" ? "nas" : nil
    }

    func testATakenLocalPortNamesItsForwardAndDestinationAndAFreePort() {
        let nas = forward(5432, "nas.localhost.flextunnel.internal", label: "postgres", enabled: false)
        let forwards = [nas, forward(5433, "db.example")]

        // Switched off, it still has its port. 5433 is taken too.
        XCTAssertEqual(
            forwards.localPortCollision(5432, excluding: nil, destination: destination),
            LocalPortCollision(
                message: "Port 5432 is already used by forward “postgres” via nas.", freePort: 5434))
        // Nothing routes this one, so there is no destination to name.
        XCTAssertEqual(
            forwards.localPortCollision(5433, excluding: nil, destination: destination)?.message,
            "Port 5433 is already used by forward “db.example:80”.")
        XCTAssertNil(forwards.localPortCollision(5434, excluding: nil, destination: destination))
        // The port of the forward being edited is its own.
        XCTAssertNil(forwards.localPortCollision(5432, excluding: nas.id, destination: destination))
    }

    func testTheFreePortStaysInRange() {
        let forwards = [80, 65534, 65535].map { forward($0, "db.example") }
        let free = { (port: UInt16) in
            forwards.localPortCollision(port, excluding: nil, destination: self.destination)?.freePort
        }
        XCTAssertEqual(free(80), 1024)
        XCTAssertEqual(free(65534), 65533)
        XCTAssertEqual(free(65535), 65533)
    }
}

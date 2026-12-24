import Foundation

/// A local TCP port forward: connections accepted on loopback are relayed to
/// `remoteHost:remotePort` over a QUIC stream to the destination that routes
/// `remoteHost`. A forward never connects directly.
///
/// A destination's `<name>.localhost.flextunnel.internal` is that server's
/// loopback: unless the server sets `allow_implicit_loopback = false` (it is
/// on by default), it dials its own localhost, whatever it routes, so such a
/// target need not be in the server's routed set; with it off, the server
/// refuses the name. Any other target is an ordinary routed one, which the
/// server dials only if its own routed set allows it, and rejects otherwise.
struct PortForward: Identifiable, Codable, Equatable {
    let id: UUID
    /// Optional display name; empty shows the target instead.
    var label: String
    var localPort: UInt16
    /// Hostname or IP literal. Kept a string end-to-end: it picks the
    /// destination, and an ordinary routed hostname resolves on that server
    /// (a destination's loopback name is not resolved at all — it means the
    /// server's loopback).
    var remoteHost: String
    var remotePort: UInt16
    /// Runtime-only by design: the start/stop toggle is per-session, so it is
    /// excluded from persistence (see `CodingKeys`) and every launch loads the
    /// forward switched off.
    var enabled: Bool = false

    /// Everything but `enabled` — what a forward *is* persists; whether it is
    /// running does not.
    private enum CodingKeys: String, CodingKey {
        case id, label, localPort, remoteHost, remotePort
    }

    init(
        id: UUID = UUID(),
        label: String = "",
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.enabled = enabled
    }

    var displayName: String {
        label.isEmpty ? "\(remoteHost):\(remotePort)" : label
    }

    var routeDescription: String {
        "localhost:\(localPort) → \(remoteHost):\(remotePort)"
    }
}

/// A local port that another forward already has: what to say about it, and
/// the next port no forward has, to offer instead. Whether another app holds
/// that one is only known once the forward listens.
struct LocalPortCollision: Equatable {
    let message: String
    let freePort: UInt16?
}

extension [PortForward] {
    /// What `port` collides with, leaving out the forward being edited. A
    /// local port belongs to one forward, whichever destination it goes
    /// through and whether or not it is switched on. The forward is named with
    /// the `destination` that routes its host: several destinations often have
    /// a forward for the same service, with much the same name.
    func localPortCollision(
        _ port: UInt16, excluding id: UUID?, destination: (String) -> String?
    ) -> LocalPortCollision? {
        let others = filter { $0.id != id }
        guard let owner = others.first(where: { $0.localPort == port }) else { return nil }
        let via = destination(owner.remoteHost).map { " via \($0)" } ?? ""
        let taken = Set(others.map(\.localPort))
        // The next one up, else the nearest below; never one below 1024,
        // which apps usually can't bind.
        let above = (Swift.max(port, 1023)...UInt16.max).dropFirst()
        let freePort = above.first { !taken.contains($0) }
            ?? (1024...UInt16.max).last { $0 < port && !taken.contains($0) }
        return LocalPortCollision(
            message: "Port \(port) is already used by forward “\(owner.displayName)”\(via).",
            freePort: freePort)
    }
}

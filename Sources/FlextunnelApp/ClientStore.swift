import Foundation
import Combine

/// The client's saved setup: its **destinations** and the settings they share.
///
/// A destination is a name for one flextunnel server — one DNS label, unique
/// among the destinations: `<name>.localhost.flextunnel.internal:<port>`
/// through the client is that port on the server's own loopback, and the
/// destination's routed domains and IP ranges are the further targets sent
/// through that server. One session serves every destination at once, and a
/// server is only connected when something is first sent to it — so, unlike a
/// list of profiles, nothing here is picked before starting.
///
/// The auth key and the relays belong to the client, not to a destination: one
/// keypair identifies this device to every server, and one relay list carries
/// every connection.
///
/// Everything here is non-secret and persists as one JSON document in
/// Application Support. The secrets stay in the Keychain: the auth keys in
/// `AuthKeyStore` (this only references one by id), and the relay auth token
/// under `SecretStore.relayTokenService`, written once it has been used for a
/// connection.
@MainActor
final class ClientStore: ObservableObject {
    /// One server this client reaches. Everything here is safe to write in
    /// plaintext.
    struct Destination: Identifiable, Codable, Equatable {
        let id: String
        /// The name the server goes by on this client: one DNS label,
        /// lowercased.
        var name: String
        var serverNodeID: String
        /// The fingerprint (`SHA384:…`) of the server's authentication key,
        /// as the server shows it at startup. The server has to prove that key
        /// on every connection before this client sends it anything. Empty in
        /// a destination saved before it was asked for: such a destination
        /// stops a session from starting until it is edited (see
        /// `fingerprintBlocker`).
        var serverFingerprint: String
        /// Exact names, `*.suffix` or `*`, sent through this server.
        var routedDomains: [String]
        /// Networks or bare IPs sent through this server.
        var routedCIDRs: [String]

        init(id: String, name: String, serverNodeID: String, serverFingerprint: String,
             routedDomains: [String], routedCIDRs: [String]) {
            self.id = id
            self.name = name
            self.serverNodeID = serverNodeID
            self.serverFingerprint = serverFingerprint
            self.routedDomains = routedDomains
            self.routedCIDRs = routedCIDRs
        }

        /// A destination saved without `serverFingerprint` loads with it
        /// empty, to be entered in its editor, rather than taking the whole
        /// file down with it.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            serverNodeID = try c.decode(String.self, forKey: .serverNodeID)
            serverFingerprint = try c.decodeIfPresent(String.self, forKey: .serverFingerprint) ?? ""
            routedDomains = try c.decode([String].self, forKey: .routedDomains)
            routedCIDRs = try c.decode([String].self, forKey: .routedCIDRs)
        }

        /// Whether it has a fingerprint the core takes. Every saved one has,
        /// but one saved before the fingerprint was asked for.
        var hasValidFingerprint: Bool {
            ClientStore.isFingerprint(serverFingerprint)
        }

        /// The routing input the core is given for this destination.
        var routeEntry: RouteTable.Entry {
            RouteTable.Entry(name: name, domains: routedDomains, cidrs: routedCIDRs)
        }
    }

    /// A user-facing reason a destination can't be saved.
    struct ValidationError: Error, Equatable {
        let message: String
    }

    /// The persisted shape.
    private struct Document: Codable {
        var authKeyID: String
        var relayURLs: String
        var relayQuicAddrDiscovery: Bool
        var excludeVPNPaths: Bool
        var excludeDirectPaths: String
        var destinations: [Destination]

        init(authKeyID: String, relayURLs: String, relayQuicAddrDiscovery: Bool,
             excludeVPNPaths: Bool, excludeDirectPaths: String, destinations: [Destination]) {
            self.authKeyID = authKeyID
            self.relayURLs = relayURLs
            self.relayQuicAddrDiscovery = relayQuicAddrDiscovery
            self.excludeVPNPaths = excludeVPNPaths
            self.excludeDirectPaths = excludeDirectPaths
            self.destinations = destinations
        }

        /// A file without `relayQuicAddrDiscovery` or `excludeVPNPaths` has
        /// it on, and one without `excludeDirectPaths` has none: those are the
        /// settings' defaults, as they are the core's.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            authKeyID = try c.decode(String.self, forKey: .authKeyID)
            relayURLs = try c.decode(String.self, forKey: .relayURLs)
            relayQuicAddrDiscovery =
                try c.decodeIfPresent(Bool.self, forKey: .relayQuicAddrDiscovery) ?? true
            excludeVPNPaths = try c.decodeIfPresent(Bool.self, forKey: .excludeVPNPaths) ?? true
            excludeDirectPaths =
                try c.decodeIfPresent(String.self, forKey: .excludeDirectPaths) ?? ""
            destinations = try c.decode([Destination].self, forKey: .destinations)
        }
    }

    @Published private(set) var destinations: [Destination]

    /// Which key from the shared `AuthKeyStore` list this client authenticates
    /// with; empty when none is picked. A plain reference, not a secret.
    @Published var authKeyID: String {
        didSet { if authKeyID != oldValue { persist() } }
    }

    /// The relay URLs as typed — comma-separated, split when a session starts.
    @Published var relayURLs: String {
        didSet { if relayURLs != oldValue { persist() } }
    }

    /// Whether the custom relays serve QUIC address discovery, all of them or
    /// none. On by default; off is for relays behind a Cloudflare Tunnel or
    /// another HTTP-only front, where probing for it can add a few seconds
    /// to each destination's connection (made on first use). Means nothing with the default relays, and is not sent then
    /// (see `quicAddrDiscoverySetting`).
    @Published var relayQuicAddrDiscovery: Bool {
        didSet { if relayQuicAddrDiscovery != oldValue { persist() } }
    }

    /// Whether every destination's connection is kept off direct paths
    /// through the device's other VPNs (Tailscale, WireGuard and the like;
    /// one that carries the default route is the uplink and stays in use).
    /// On by default, as in the core: a server on the same VPN as the device
    /// is otherwise reached through it, tunnel inside tunnel. Off is for a
    /// server reachable only through a VPN. A connection kept off its only
    /// direct path uses the relay.
    @Published var excludeVPNPaths: Bool {
        didSet { if excludeVPNPaths != oldValue { persist() } }
    }

    /// Networks (CIDR) or addresses whose direct paths are kept off as well,
    /// as typed — for a VPN the detection misses (ZeroTier, OpenVPN in tap
    /// mode). Split with `splitRules` when a session starts.
    @Published var excludeDirectPaths: String {
        didSet { if excludeDirectPaths != oldValue { persist() } }
    }

    private let fileURL: URL

    init(directory: URL? = nil) {
        fileURL = (directory ?? JSONStore.directory(named: "Client"))
            .appendingPathComponent("client.json")
        let document = JSONStore.load(Document.self, from: fileURL)
        destinations = document?.destinations ?? []
        authKeyID = document?.authKeyID ?? ""
        relayURLs = document?.relayURLs ?? ""
        relayQuicAddrDiscovery = document?.relayQuicAddrDiscovery ?? true
        excludeVPNPaths = document?.excludeVPNPaths ?? true
        excludeDirectPaths = document?.excludeDirectPaths ?? ""
    }

    /// Whether the core takes `entry`, exactly as it is sent, as a direct
    /// path to keep off (`DirectPaths::from_settings`): a bare address, or an
    /// address, `/` and a prefix length as `ipnet` reads one — decimal digits,
    /// leading zeros allowed, at most 2 of them for IPv4 and 3 for IPv6, up to
    /// the address's bits; host bits are allowed. Nothing is trimmed: the
    /// split that made `entry` already dropped the whitespace the core trims.
    nonisolated static func isDirectPathEntry(_ entry: String) -> Bool {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first,
              let address = RouteTable.addressBytes(String(first)) else { return false }
        guard parts.count == 2 else { return true }
        let prefix = parts[1].utf8
        let maxDigits = address.count == 4 ? 2 : 3
        guard !prefix.isEmpty, prefix.count <= maxDigits,
              prefix.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let bits = Int(String(parts[1])) else { return false }
        return bits <= address.count * 8
    }

    /// The excluded-networks field, split into its entries.
    var excludeDirectPathList: [String] {
        Self.splitRules(excludeDirectPaths)
    }

    /// Why a session can't start with this excluded-networks field, if an
    /// entry is neither a network nor an address: the core refuses the whole
    /// session for one (`DirectPaths::from_settings`).
    var excludeDirectPathsBlocker: String? {
        Self.excludeDirectPathsProblem(excludeDirectPathList)
    }

    /// The first entry of `networks` the core would refuse as a direct path
    /// to keep off, as a message; nil when it takes them all.
    nonisolated static func excludeDirectPathsProblem(_ networks: [String]) -> String? {
        guard let bad = networks.first(where: { !isDirectPathEntry($0) }) else {
            return nil
        }
        return "\(bad) under Excluded networks is not a network such as 10.147.0.0/16, "
            + "nor an IP address."
    }

    /// `relay_quic_addr_discovery` as the FFI takes it: `false` only when it
    /// is turned off for custom relays, and null otherwise — on is the core's
    /// default, and the core refuses the setting with the default relays, as
    /// it does a relay auth token.
    nonisolated static func quicAddrDiscoverySetting(relayURLs: [String], enabled: Bool) -> Any {
        if relayURLs.isEmpty || enabled { return NSNull() }
        return false
    }

    /// Why a session can't start with these destinations, if one lacks the
    /// fingerprint of its server's key: the core refuses the whole session
    /// for one destination without it.
    var fingerprintBlocker: String? {
        guard let missing = destinations.first(where: { !$0.hasValidFingerprint }) else {
            return nil
        }
        return "\(missing.name) has no server key fingerprint. Edit it to enter the one "
            + "its server shows."
    }

    /// The routing table these destinations make, for labels before a session
    /// has started.
    var routeTable: RouteTable {
        RouteTable(entries: destinations.map(\.routeEntry))
    }

    /// Add `destination`, or replace the one with its id. The fields are
    /// normalized first; returns why it can't be saved, leaving the list as it
    /// was.
    func save(_ destination: Destination) -> ValidationError? {
        let normalized: Destination
        switch validated(destination) {
        case .success(let valid): normalized = valid
        case .failure(let error): return error
        }
        if let index = destinations.firstIndex(where: { $0.id == normalized.id }) {
            guard destinations[index] != normalized else { return nil }
            destinations[index] = normalized
        } else {
            destinations.append(normalized)
        }
        persist()
        return nil
    }

    func delete(id: String) {
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations.remove(at: index)
        persist()
    }

    /// Normalize `destination` and check it against the others. These are the
    /// core's own rules for a destination (`route_table.rs`), repeated here so a
    /// mistake is reported next to the field instead of when a session starts;
    /// the core checks again at start and is the authority — whether a
    /// well-formed server node id is a real key is only decided there.
    func validated(_ destination: Destination) -> Result<Destination, ValidationError> {
        var result = destination
        switch Self.validatedName(destination.name) {
        case .success(let name): result.name = name
        case .failure(let error): return .failure(error)
        }
        result.serverNodeID = destination.serverNodeID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        result.serverFingerprint = destination.serverFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
        result.routedDomains = Self.cleaned(destination.routedDomains)
        result.routedCIDRs = Self.cleaned(destination.routedCIDRs)

        if result.serverNodeID.isEmpty {
            return .failure(.init(message: "Server node id is required."))
        }
        // One bad id stops the whole session from starting, for every
        // destination, so it is refused here rather than saved.
        guard let node = Self.nodeKey(result.serverNodeID) else {
            return .failure(.init(
                message: "That is not a server node id. Paste the id the server prints: "
                    + "64 hex digits, or its 52-character base32 form."))
        }
        if result.serverFingerprint.isEmpty {
            return .failure(.init(message: "Server key fingerprint is required."))
        }
        guard Self.isFingerprint(result.serverFingerprint) else {
            return .failure(.init(
                message: "That is not a key fingerprint. Paste the one the server shows: "
                    + "SHA384: and 64 more characters."))
        }
        let others = destinations.filter { $0.id != destination.id }
        if others.contains(where: { $0.name == result.name }) {
            return .failure(.init(message: "Another destination is already named \(result.name)."))
        }
        if let other = others.first(where: { Self.nodeKey($0.serverNodeID) == node }) {
            return .failure(.init(message: "\(other.name) already reaches that server."))
        }

        for domain in result.routedDomains {
            let rule = Self.ruleKey(domain)
            // The name as written, which is what the core reads: lowercased
            // first, a letter it refuses (the Kelvin sign) would pass as the
            // `k` it becomes, and the saved rule would stop every session.
            let written = RouteTable.routingKey(domain)
            let writtenName = written.hasPrefix("*.") ? String(written.dropFirst(2)) : written
            let name = writtenName.lowercased()
            if RouteTable.addressBytes(Self.unbracketed(name)) != nil {
                return .failure(.init(message: "\(domain) is an IP address — list it under IP ranges."))
            }
            if rule != "*", name.isEmpty || name.contains("*") || Self.hostnameProblem(writtenName) != nil {
                return .failure(.init(message: "\(domain) is not a domain rule. Use a name, *.suffix or *."))
            }
            if name == RouteTable.statusHost || RouteTable.isReserved(name) {
                return .failure(.init(message: "\(domain) is in the reserved flextunnel.internal namespace."))
            }
            if let other = others.first(where: { $0.routedDomains.contains { Self.ruleKey($0) == rule } }) {
                return .failure(.init(message: "\(domain) is already routed through \(other.name)."))
            }
        }
        for cidr in result.routedCIDRs {
            guard let network = RouteTable.networkKey(cidr) else {
                return .failure(.init(
                    message: "\(cidr) is not an IP range. Use a network like 10.0.0.0/8, or one address."))
            }
            if let standard = RouteTable.networkWithoutHostBits(cidr) {
                return .failure(.init(
                    message: "\(cidr) has address bits beyond its prefix. Use \(standard)."))
            }
            // By the network itself, not its spelling: a bare address and its
            // /32 are one rule, as are two ways of writing an IPv6 address.
            if let other = others.first(where: { $0.routedCIDRs.contains { RouteTable.networkKey($0) == network } }) {
                return .failure(.init(message: "\(cidr) is already routed through \(other.name)."))
            }
        }
        return .success(result)
    }

    /// Split a rules field — one rule per line, or separated by commas or
    /// spaces — into its entries.
    nonisolated static func splitRules(_ text: String) -> [String] {
        text.split { $0 == "," || $0.isWhitespace }.map(String.init)
    }

    // MARK: - Rules

    /// The core's `validate_destination_name`: one DNS label (RFC 1123) — 1 to
    /// 63 ASCII letters, digits and hyphens, not starting or ending with a
    /// hyphen — as the first label of `<name>.localhost.flextunnel.internal`,
    /// and no reserved `ab--` label. Returns it lowercased.
    static func validatedName(_ raw: String) -> Result<String, ValidationError> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            return .failure(.init(message: "Name is required."))
        }
        if name.utf8.count > 63 {
            return .failure(.init(message: "Name is longer than 63 characters."))
        }
        let allowed = name.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D
        }
        if !allowed {
            return .failure(.init(
                message: "Name may only contain letters, digits and hyphens (one DNS label, no dots)."))
        }
        if name.hasPrefix("-") || name.hasSuffix("-") {
            return .failure(.init(message: "Name can't start or end with a hyphen."))
        }
        // Hyphens in the third and fourth places make a reserved label
        // (RFC 5891 §4.2.3.1), `xn--` among them, and WebKit refuses a host
        // whose `xn--` label is not a valid IDNA name — so the loopback host
        // made from it could not be opened.
        if name.utf8.count >= 4, Array(name.utf8)[2...3] == [0x2D, 0x2D] {
            return .failure(.init(
                message: "Name can't have hyphens as its third and fourth characters (reserved for internationalized names, like xn--)."))
        }
        return .success(name.lowercased())
    }

    /// The core's hostname rules (`forwards::validate_remote_host`):
    /// permissive (underscores allowed for internal names) but catching real
    /// typos. Returns what is wrong, phrased to follow the field's name.
    private static func hostnameProblem(_ host: String) -> String? {
        if host.utf8.count > 253 { return "is too long (253 characters max)" }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            if label.isEmpty { return "has an empty label — check the dots" }
            if label.utf8.count > 63 { return "has a label longer than 63 characters" }
            if label.hasPrefix("-") || label.hasSuffix("-") {
                return "labels can't start or end with a hyphen"
            }
            let allowed = label.utf8.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                    || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
            }
            if !allowed { return "may only contain letters, digits, dots, hyphens and underscores" }
        }
        return nil
    }

    private static func unbracketed(_ text: String) -> String {
        text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
    }

    /// The 32-byte key a server node id names, as hex — the form its
    /// equivalent spellings share — or nil when it is not a node id. This is
    /// how the core reads one (iroh's `PublicKey`): 64 lowercase hex digits, or
    /// unpadded base32 in either case. Both name the same key, which the core
    /// refuses to have on two destinations. What it cannot be told here is
    /// whether the 32 bytes are a point on the curve; the core decides that
    /// when a session starts.
    static func nodeKey(_ id: String) -> String? {
        let text = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let hexDigits = Array("0123456789abcdef".utf8)
        if text.utf8.count == 64 {
            return text.utf8.allSatisfy(hexDigits.contains) ? text : nil
        }
        // RFC 4648 base32, 5 bits a character: 52 characters carry the 256 bits
        // of a key and 4 more, which must be zero.
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var bytes: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for character in text.uppercased().utf8 {
            guard let value = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> UInt32(bits)) & 0xFF))
            }
        }
        guard text.utf8.count == 52, bytes.count == 32, buffer & ((1 << UInt32(bits)) - 1) == 0 else {
            return nil
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `text` is a key fingerprint as the core reads one
    /// (`flexaccess-keys`' `Fingerprint`, after the trim `parse_fingerprint`
    /// does): `SHA384:` and the 48-byte hash in unpadded base64url, which is
    /// exactly 64 characters of its alphabet, with no bits left over. That
    /// form is the only spelling of a fingerprint, so it is also canonical.
    nonisolated static func isFingerprint(_ text: String) -> Bool {
        let prefix = "SHA384:"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return false }
        let encoded = trimmed.utf8.dropFirst(prefix.utf8.count)
        return encoded.count == 64 && encoded.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
        }
    }

    /// A domain rule as the core compares it.
    private static func ruleKey(_ raw: String) -> String {
        RouteTable.routingKey(raw.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
    }

    /// Trimmed, without blanks or repeats, in the order given: the rules as
    /// saving keeps them.
    nonisolated static func cleaned(_ rules: [String]) -> [String] {
        var seen = Set<String>()
        return rules
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private func persist() {
        JSONStore.save(
            Document(
                authKeyID: authKeyID, relayURLs: relayURLs,
                relayQuicAddrDiscovery: relayQuicAddrDiscovery,
                excludeVPNPaths: excludeVPNPaths, excludeDirectPaths: excludeDirectPaths,
                destinations: destinations),
            to: fileURL)
    }
}

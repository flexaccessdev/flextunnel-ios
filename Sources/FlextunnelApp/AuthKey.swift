import Foundation

/// Client auth keypair primitives, via the Rust FFI. A secret key
/// ("mldsa87-sec:…", an ML-DSA-87 key) authenticates the tunnel handshake; its
/// public key ("mldsa87-pub:…", about 3.5 KB of text) is not a secret — it's what the user puts on the
/// server's authorized-keys file, and it's re-derived from the secret
/// whenever needed rather than stored. The app's named key list lives in
/// `AuthKeyStore`.
enum AuthKey {
    struct Keypair {
        let secretKey: String
        let publicKey: String
    }

    /// Room for what the FFI writes about a key: the public key is about
    /// 3.5 KB of text, for which the core asks for 4 KiB; double that leaves
    /// the generated document (the public key, the secret and a date) room.
    private static let bufferSize = 8 * 1024

    /// Generate a fresh ML-DSA-87 keypair. Nil only if the FFI misbehaves.
    static func generate() -> Keypair? {
        var buf = [CChar](repeating: 0, count: bufferSize)
        guard flextunnel_generate_client_key(&buf, buf.count) == 1,
              let data = String(cString: buf).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secretKey = obj["secret_key"] as? String,
              let publicKey = obj["public_key"] as? String
        else { return nil }
        return Keypair(secretKey: secretKey, publicKey: publicKey)
    }

    /// The public key of `secret`, or nil when it isn't a valid secret key —
    /// which also makes this the validator for pasted keys.
    static func publicKey(forSecret secret: String) -> String? {
        guard !secret.isEmpty else { return nil }
        var buf = [CChar](repeating: 0, count: bufferSize)
        let ok = secret.withCString { flextunnel_client_public_key($0, &buf, buf.count) }
        guard ok == 1 else { return nil }
        return String(cString: buf)
    }
}

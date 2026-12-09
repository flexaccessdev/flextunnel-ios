import Foundation

/// Client auth keypair primitives, via the Rust FFI. A secret key
/// ("mldsa87-sec:…", an ML-DSA-87 key) authenticates the tunnel handshake; its
/// public key ID ("mldsa87-sha384:…", the public key's SHA-384) is not a
/// secret — it's what the user adds to the server's authorized-clients file,
/// and it's re-derived from the secret whenever needed rather than stored.
/// The app's named key list lives in `AuthKeyStore`.
enum AuthKey {
    struct Keypair {
        let secretKey: String
        let publicKeyId: String
    }

    /// Room for what the FFI writes about a key: the generated document (the
    /// public key ID, the secret and a date) fits in 512 bytes and the ID
    /// alone in 128, so twice the larger leaves margin.
    private static let bufferSize = 1024

    /// Generate a fresh ML-DSA-87 keypair. Nil only if the FFI misbehaves.
    static func generate() -> Keypair? {
        var buf = [CChar](repeating: 0, count: bufferSize)
        guard flextunnel_generate_client_key(&buf, buf.count) == 1,
              let data = String(cString: buf).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secretKey = obj["secret_key"] as? String,
              let publicKeyId = obj["public_key_id"] as? String
        else { return nil }
        return Keypair(secretKey: secretKey, publicKeyId: publicKeyId)
    }

    /// The public key ID of `secret`, or nil when it isn't a valid secret
    /// key — which also makes this the validator for pasted keys.
    static func publicKeyId(forSecret secret: String) -> String? {
        guard !secret.isEmpty else { return nil }
        var buf = [CChar](repeating: 0, count: bufferSize)
        let ok = secret.withCString { flextunnel_client_public_key_id($0, &buf, buf.count) }
        guard ok == 1 else { return nil }
        return String(cString: buf)
    }
}

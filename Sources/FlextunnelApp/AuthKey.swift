import Foundation

/// Client auth keypair primitives, via the Rust FFI. A secret key
/// ("mldsa87-sec:…", an ML-DSA-87 key) authenticates the tunnel handshake; its
/// public key ID ("mldsa87-id:…", the public key's SHA-384) is not a
/// secret — it's what the user adds to the server's authorized-clients file,
/// and it's re-derived from the secret whenever needed rather than stored.
/// Each ends in a checksum, so a mistyped one is refused where it is read
/// instead of standing for another key. The app's named key list lives in
/// `AuthKeyStore`.
enum AuthKey {
    struct Keypair {
        let secretKey: String
        let publicKeyId: String
    }

    /// Why the core refused a secret key.
    enum Refusal: Error, Equatable {
        /// It has a secret key's shape and its checksum does not match.
        case mistyped
        /// It is not a secret key: another prefix, characters or length.
        case malformed

        var message: String {
            switch self {
            case .mistyped:
                return "The secret key's checksum does not match: "
                    + "check it for a mistyped character."
            case .malformed:
                return "Not a valid secret key (expected mldsa87-sec: "
                    + "and 48 more characters)."
            }
        }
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

    /// The public key ID of `secret`, or why the core refuses it — which
    /// makes this the validator for pasted keys. The core's own message is
    /// only read for which refusal it is (it names the checksum the way the
    /// core's tests hold it to), never shown.
    static func check(secret: String) -> Result<String, Refusal> {
        guard !secret.isEmpty else { return .failure(.malformed) }
        var buf = [CChar](repeating: 0, count: bufferSize)
        let ok = secret.withCString { flextunnel_client_public_key_id($0, &buf, buf.count) }
        let written = String(cString: buf)
        guard ok == 1 else {
            return .failure(written.contains("checksum does not match") ? .mistyped : .malformed)
        }
        return .success(written)
    }
}

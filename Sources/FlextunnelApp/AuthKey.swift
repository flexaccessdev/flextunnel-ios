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

    /// What the core makes of a secret key.
    enum Check: Equatable {
        /// It is a key, with this public key ID.
        case valid(publicKeyId: String)
        /// It is not a key.
        case refused(Refusal)
        /// The check itself failed (the key library on a well-formed key, or
        /// a buffer the ID did not fit), which says nothing about the key: a
        /// stored one must be kept. It carries the reason alone, with no full
        /// stop: whoever shows it says what could not be done.
        case failed(String)
    }

    /// Why the core refused a secret key.
    enum Refusal: Equatable {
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

    /// What the core makes of `secret`, which it trims first: its public key
    /// ID, or which refusal it gets — that makes this the validator for
    /// pasted keys. The core's return value says which; nothing is read out
    /// of its message. A check that itself failed is `.failed`, never a
    /// refusal, so a stored key is not taken for something that is no key.
    static func check(secret: String) -> Check {
        var buf = [CChar](repeating: 0, count: bufferSize)
        let status = secret.withCString { flextunnel_client_public_key_id($0, &buf, buf.count) }
        let written = String(cString: buf)
        switch status {
        case 1: return .valid(publicKeyId: written)
        case FLEXTUNNEL_SECRET_KEY_MISTYPED: return .refused(.mistyped)
        case FLEXTUNNEL_SECRET_KEY_MALFORMED: return .refused(.malformed)
        default:
            let reason = written.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return .failed(reason.isEmpty ? "unknown error" : reason)
        }
    }
}

import XCTest
@testable import Flextunnel

/// The key format as the linked core reads and writes it
/// (`flexaccess-keys`): a secret key and a public key ID each end in a
/// checksum, so a mistyped secret is refused when it is pasted — and told
/// apart from something that isn't a secret key at all, by the core's own
/// return value for each.
final class AuthKeyTests: XCTestCase {
    private static let secretPrefix = "mldsa87-sec:"
    private static let idPrefix = "mldsa87-id:"

    /// `token` with the character at `offset` after its prefix replaced by
    /// another one of the alphabet.
    private func mistyped(_ token: String, at offset: Int = 0) throws -> String {
        let colon = try XCTUnwrap(token.firstIndex(of: ":"))
        let at = token.index(colon, offsetBy: 1 + offset)
        var wrong = token
        wrong.replaceSubrange(at...at, with: token[at] == "A" ? "B" : "A")
        return wrong
    }

    func testAGeneratedKeyIsChecksummedAndDerivesItsID() throws {
        let pair = try XCTUnwrap(AuthKey.generate())
        // The seed and its checksum, 36 bytes, in unpadded base64url.
        XCTAssertTrue(pair.secretKey.hasPrefix(Self.secretPrefix))
        XCTAssertEqual(pair.secretKey.count, Self.secretPrefix.count + 48)
        // The public key's SHA-384 and its checksum, 52 bytes: 81 characters
        // with the prefix, as flextunnel.h says.
        XCTAssertTrue(pair.publicKeyId.hasPrefix(Self.idPrefix), pair.publicKeyId)
        XCTAssertEqual(pair.publicKeyId.count, 81)

        let valid = AuthKey.Check.valid(publicKeyId: pair.publicKeyId)
        XCTAssertEqual(AuthKey.check(secret: pair.secretKey), valid)
        // The core trims what it is handed, as a pasted key needs.
        XCTAssertEqual(AuthKey.check(secret: " \(pair.secretKey)\n"), valid)
    }

    /// One wrong character anywhere — in the seed or in the checksum itself —
    /// is a typo, not another key.
    func testAMistypedSecretIsRefusedAsMistyped() throws {
        let secret = try XCTUnwrap(AuthKey.generate()).secretKey
        for offset in [0, 20, 47] {
            let wrong = try mistyped(secret, at: offset)
            XCTAssertEqual(AuthKey.check(secret: wrong), .refused(.mistyped), "offset \(offset)")
        }
    }

    func testWhatIsNotASecretKeyIsRefusedAsMalformed() throws {
        let pair = try XCTUnwrap(AuthKey.generate())
        let body = pair.secretKey.dropFirst(Self.secretPrefix.count)
        let notKeys = [
            "", "nope", Self.secretPrefix,
            // Another prefix, and a public key ID, which is not a secret.
            "ed25519-sec:\(body)", String(body), pair.publicKeyId,
            // A seed alone, 32 bytes: no checksum, so not a secret key.
            Self.secretPrefix + String(repeating: "A", count: 43),
            // Too long, and not base64url.
            pair.secretKey + "AAAA", Self.secretPrefix + String(repeating: "!", count: 48),
        ]
        for notKey in notKeys {
            XCTAssertEqual(AuthKey.check(secret: notKey), .refused(.malformed), notKey)
        }
    }

    /// A stored secret the core refuses is not a key: it is left out of the
    /// list that is read. Nothing reads or converts a key in another format.
    @MainActor
    func testAStoredSecretTheCoreRefusesIsDropped() throws {
        let pair = try XCTUnwrap(AuthKey.generate())
        let stored = [
            AuthKeyStore.StoredKey(
                id: "1", name: "no checksum",
                secret: Self.secretPrefix + String(repeating: "A", count: 43)),
            AuthKeyStore.StoredKey(id: "2", name: "phone", secret: pair.secretKey),
            AuthKeyStore.StoredKey(id: "3", name: "typo", secret: try mistyped(pair.secretKey)),
        ]
        let read = AuthKeyStore.read(stored, check: AuthKey.check(secret:))
        XCTAssertEqual(read.keys, [
            AuthKeyStore.Key(
                id: "2", name: "phone", secret: pair.secretKey, publicKeyId: pair.publicKeyId),
        ])
        XCTAssertNil(read.unread)
    }

    /// A check that failed says nothing about the record it was for, which
    /// may be a key: it is left out, the keys that did check stay usable, and
    /// the list counts as unread, which refuses every write.
    @MainActor
    func testAFailedCheckLeavesTheStoredListUnread() throws {
        let kept = try XCTUnwrap(AuthKey.generate())
        let other = try XCTUnwrap(AuthKey.generate())
        let stored = [
            AuthKeyStore.StoredKey(id: "1", name: "phone", secret: kept.secretKey),
            AuthKeyStore.StoredKey(id: "2", name: "tablet", secret: other.secretKey),
        ]
        // The key library fails on the second record, a key like the first.
        let read = AuthKeyStore.read(stored) { secret in
            secret == other.secretKey
                ? .failed("could not read the secret key")
                : AuthKey.check(secret: secret)
        }
        XCTAssertEqual(read.keys, [
            AuthKeyStore.Key(
                id: "1", name: "phone", secret: kept.secretKey, publicKeyId: kept.publicKeyId),
        ])
        XCTAssertEqual(
            read.unread?.message,
            "Couldn't read the whole key list: a stored key could not be checked "
                + "(could not read the secret key). Keys can't be changed until it can be read.")
    }

    /// What the Keys screen shows for each refusal says what to do about it,
    /// and neither repeats anything of the key.
    func testRefusalsSayWhatToCheck() {
        XCTAssertTrue(AuthKey.Refusal.mistyped.message.contains("mistyped character"))
        XCTAssertTrue(AuthKey.Refusal.malformed.message.contains("mldsa87-sec: and 48 more"))
    }
}

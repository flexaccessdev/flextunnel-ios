import Security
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

    /// Stands in for the Keychain entry the list is kept in.
    private final class MemoryStorage {
        var stored: Result<String?, SecretStore.ReadError>
        var clearStatus = errSecSuccess
        private(set) var writes = 0

        init(_ stored: Result<String?, SecretStore.ReadError>) {
            self.stored = stored
        }

        var storage: AuthKeyStore.Storage {
            AuthKeyStore.Storage(
                read: { self.stored },
                save: {
                    self.stored = .success($0)
                    self.writes += 1
                    return errSecSuccess
                },
                clear: {
                    guard self.clearStatus == errSecSuccess else { return self.clearStatus }
                    self.stored = .success(nil)
                    self.writes += 1
                    return errSecSuccess
                })
        }

        /// The names stored, in order.
        var names: [String] {
            guard case .success(let json?) = stored,
                  let records = try? JSONSerialization.jsonObject(with: Data(json.utf8))
                    as? [[String: String]]
            else { return [] }
            return records.compactMap { $0["name"] }
        }
    }

    /// The list as it is stored: `{id, name, secret}` records.
    private func json(_ records: [(id: String, name: String, secret: String)]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: records.map { ["id": $0.id, "name": $0.name, "secret": $0.secret] })
        return String(decoding: data, as: UTF8.self)
    }

    /// Every write `store` offers is refused with `message`, and `memory`
    /// stays as it was.
    @MainActor
    private func assertWritesRefused(
        _ store: AuthKeyStore, _ memory: MemoryStorage, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let before = memory.stored
        let pair = try XCTUnwrap(AuthKey.generate())
        guard case .failure(let error) = store.add(name: "laptop", secret: pair.secretKey) else {
            return XCTFail("a key was added", file: file, line: line)
        }
        XCTAssertEqual(error.message, message, file: file, line: line)
        XCTAssertEqual(store.rename(id: "1", to: "handset")?.message, message, file: file, line: line)
        XCTAssertEqual(store.delete(id: "1")?.message, message, file: file, line: line)
        XCTAssertEqual(memory.stored, before, file: file, line: line)
        XCTAssertEqual(memory.writes, 0, file: file, line: line)
    }

    /// Nothing stored is a list read in full: a fresh install has no keys.
    @MainActor
    func testNothingStoredIsAnEmptyListThatTakesKeys() throws {
        let memory = MemoryStorage(.success(nil))
        let store = AuthKeyStore(storage: memory.storage)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertNil(store.unread)

        let pair = try XCTUnwrap(AuthKey.generate())
        let added = try store.add(name: "phone", secret: pair.secretKey).get()
        XCTAssertEqual(added.publicKeyId, pair.publicKeyId)
        XCTAssertEqual(memory.names, ["phone"])
    }

    /// A stored secret the core refuses is not a key: it is left out of the
    /// list, and of what is stored from then on. Nothing reads or converts a
    /// key in another format.
    @MainActor
    func testAStoredSecretTheCoreRefusesIsDropped() throws {
        let pair = try XCTUnwrap(AuthKey.generate())
        let memory = MemoryStorage(.success(try json([
            ("1", "no checksum", Self.secretPrefix + String(repeating: "A", count: 43)),
            ("2", "phone", pair.secretKey),
            ("3", "typo", try mistyped(pair.secretKey)),
        ])))
        let store = AuthKeyStore(storage: memory.storage)
        XCTAssertEqual(store.keys, [
            AuthKeyStore.Key(
                id: "2", name: "phone", secret: pair.secretKey, publicKeyId: pair.publicKeyId),
        ])
        XCTAssertNil(store.unread)
        XCTAssertEqual(memory.names, ["phone"])
    }

    /// A check that failed says nothing about the record it was for, which
    /// may be a key: it is left out, the keys that did check stay usable, and
    /// the list counts as unread, so no write goes over what is stored —
    /// which is not reset either.
    @MainActor
    func testAFailedCheckLeavesTheStoredListAsItIs() throws {
        let kept = try XCTUnwrap(AuthKey.generate())
        let other = try XCTUnwrap(AuthKey.generate())
        let memory = MemoryStorage(.success(try json([
            ("1", "phone", kept.secretKey),
            ("2", "tablet", other.secretKey),
            ("3", "nope", "nope"),
        ])))
        // The key library fails on the second record, a key like the first.
        let store = AuthKeyStore(storage: memory.storage) { secret in
            secret == other.secretKey
                ? .failed("could not read the secret key")
                : AuthKey.check(secret: secret)
        }
        XCTAssertEqual(store.keys, [
            AuthKeyStore.Key(
                id: "1", name: "phone", secret: kept.secretKey, publicKeyId: kept.publicKeyId),
        ])
        XCTAssertEqual(store.unread, .check("could not read the secret key"))
        try assertWritesRefused(
            store, memory,
            "Couldn't read the whole key list: a stored key could not be checked "
                + "(could not read the secret key). Keys can't be changed until it can be read.")
        XCTAssertNil(store.reset())
        XCTAssertEqual(store.unread, .check("could not read the secret key"))
        XCTAssertEqual(memory.names, ["phone", "tablet", "nope"])
    }

    /// A pasted key whose check failed is not added, and is not called
    /// invalid.
    @MainActor
    func testAKeyWhoseCheckFailedIsNotAdded() throws {
        let memory = MemoryStorage(.success(nil))
        let store = AuthKeyStore(storage: memory.storage) { _ in
            .failed("could not read the secret key")
        }
        let pair = try XCTUnwrap(AuthKey.generate())
        guard case .failure(let error) = store.add(name: "phone", secret: pair.secretKey) else {
            return XCTFail("a key was added")
        }
        XCTAssertEqual(
            error.message, "The key could not be checked: could not read the secret key.")
        XCTAssertEqual(memory.writes, 0)
    }

    /// The Keychain not handing the list over says nothing of what is stored
    /// (`errSecInteractionNotAllowed`: the device still locked since it
    /// booted). It is not an empty list, and nothing is written over it or
    /// resets it.
    @MainActor
    func testAKeychainReadErrorIsNotAnEmptyList() throws {
        let memory = MemoryStorage(.failure(.keychain(errSecInteractionNotAllowed)))
        let store = AuthKeyStore(storage: memory.storage)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertEqual(store.unread, .keychain(errSecInteractionNotAllowed))
        XCTAssertFalse(store.readInFull)
        try assertWritesRefused(
            store, memory,
            "Couldn't read the key list from the Keychain (error -25308). "
                + "Keys can't be changed until it can be read.")
        XCTAssertNil(store.reset())
        XCTAssertEqual(store.unread, .keychain(errSecInteractionNotAllowed))
        XCTAssertEqual(memory.writes, 0)
    }

    /// What is stored and is no key list is not an empty list either: it is
    /// left as stored until it is reset, which is what lets keys be kept
    /// again.
    @MainActor
    func testAnUndecodableListStaysUntilItIsReset() throws {
        let undecodable: [Result<String?, SecretStore.ReadError>] = [
            .success("not json"), .success("{}"), .success(#"[{"id":"1"}]"#), .failure(.notText),
        ]
        for stored in undecodable {
            let memory = MemoryStorage(stored)
            let store = AuthKeyStore(storage: memory.storage)
            XCTAssertTrue(store.keys.isEmpty, "\(stored)")
            XCTAssertEqual(store.unread, .undecodable, "\(stored)")
            try assertWritesRefused(
                store, memory,
                "The stored key list can't be decoded. Keys can't be changed until it is reset.")

            // A removal that didn't land leaves it unread.
            memory.clearStatus = errSecInteractionNotAllowed
            XCTAssertEqual(
                store.reset()?.message,
                "Couldn't remove the stored key list from the Keychain (error -25308).")
            XCTAssertEqual(store.unread, .undecodable, "\(stored)")
            XCTAssertEqual(memory.stored, stored)

            memory.clearStatus = errSecSuccess
            XCTAssertNil(store.reset())
            XCTAssertNil(store.unread)
            XCTAssertEqual(memory.stored, .success(nil))
            let pair = try XCTUnwrap(AuthKey.generate())
            _ = try store.add(name: "phone", secret: pair.secretKey).get()
            XCTAssertEqual(memory.names, ["phone"])
        }
    }

    /// What the Keys screen shows for each refusal says what to do about it,
    /// and neither repeats anything of the key.
    func testRefusalsSayWhatToCheck() {
        XCTAssertTrue(AuthKey.Refusal.mistyped.message.contains("mistyped character"))
        XCTAssertTrue(AuthKey.Refusal.malformed.message.contains("mldsa87-sec: and 48 more"))
    }
}

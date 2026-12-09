import Foundation
import Combine
import Security

/// The shared, named client auth keys — the iOS mirror of the desktop app's
/// Keys pane. The whole list persists as one JSON blob in the Keychain entry
/// `SecretStore.authKeyService`: the names ride along with the secrets (they
/// aren't sensitive, but one storage home keeps the list atomic), and the
/// public key IDs are never stored — each is re-derived from its secret via
/// the FFI on load. A stored secret the core refuses is not a key and is
/// dropped. What says nothing about the keys is no reason to drop them — the
/// Keychain not handing the list over, a key's check failing — and neither is
/// a list that cannot be decoded: the list then counts as unread (`unread`),
/// left as stored, with every write refused. Which key the connection uses is
/// a plain reference kept in `@AppStorage` upstream, like every other
/// non-secret setting.
@MainActor
final class AuthKeyStore: ObservableObject {
    /// One named keypair. `publicKeyId`, its public key ID, is derived, not
    /// persisted.
    struct Key: Identifiable, Equatable {
        let id: String
        var name: String
        var secret: String
        var publicKeyId: String
    }

    /// A user-facing failure: the name rules, an invalid or duplicate secret,
    /// a secret whose check failed, a stored list that was not read in full,
    /// or a Keychain write that didn't land.
    struct ValidationError: Error {
        let message: String
    }

    /// Why `keys` is not the whole stored list. While one holds, every write
    /// is refused: it would replace the stored list with this view of it.
    enum Unread: Equatable {
        /// The Keychain did not hand the list over (its status). Reading
        /// again, at the next launch, may.
        case keychain(OSStatus)
        /// A stored key's check failed (the reason): that key is left out,
        /// and the ones that did check are listed. The next launch checks
        /// again.
        case check(String)
        /// What is stored is not a key list, and never will be: the only one
        /// `reset()` discards.
        case undecodable

        var message: String {
            switch self {
            case .keychain(let status):
                return "Couldn't read the key list from the Keychain (error \(status)). "
                    + "Keys can't be changed until it can be read."
            case .check(let reason):
                return "Couldn't read the whole key list: a stored key could not be "
                    + "checked (\(reason)). Keys can't be changed until it can be read."
            case .undecodable:
                return "The stored key list can't be decoded. "
                    + "Keys can't be changed until it is reset."
            }
        }
    }

    /// Where the list is kept: the Keychain, or a stand-in for the tests.
    struct Storage {
        var read: () -> Result<String?, SecretStore.ReadError>
        var save: (String) -> OSStatus
        var clear: () -> OSStatus

        static var keychain: Storage {
            Storage(
                read: { SecretStore.read(service: SecretStore.authKeyService) },
                save: { SecretStore.save($0, service: SecretStore.authKeyService) },
                clear: { SecretStore.clear(service: SecretStore.authKeyService) })
        }
    }

    /// The persisted shape: everything but the derived public key ID.
    private struct StoredKey: Codable {
        var id: String
        var name: String
        var secret: String
    }

    @Published private(set) var keys: [Key] = []

    /// Why the stored list was not read in full, or nil when it was (nothing
    /// stored counts: a fresh install has no keys). The list is read once,
    /// when the app starts.
    @Published private(set) var unread: Unread?

    /// Whether `keys` is the whole stored list. While it isn't, a key missing
    /// from it may still be stored: a reference to one is not dangling.
    var readInFull: Bool { unread == nil }

    private let storage: Storage
    private let check: (String) -> AuthKey.Check

    init(
        storage: Storage = .keychain,
        check: @escaping (String) -> AuthKey.Check = AuthKey.check(secret:)
    ) {
        self.storage = storage
        self.check = check
        let json: String
        switch storage.read() {
        case .success(.none):
            return
        case .success(.some(let stored)):
            json = stored
        case .failure(.keychain(let status)):
            unread = .keychain(status)
            return
        case .failure(.notText):
            unread = .undecodable
            return
        }
        guard let data = json.data(using: .utf8),
              let stored = try? JSONDecoder().decode([StoredKey].self, from: data)
        else {
            unread = .undecodable
            return
        }
        // A record whose secret the core refuses is not a key — drop it
        // rather than carry one that can never connect. A check that failed
        // says nothing about its record, which may be a key: it is left out,
        // and the keys that did check stay usable.
        for record in stored {
            switch check(record.secret) {
            case .valid(let publicKeyId):
                keys.append(Key(
                    id: record.id, name: record.name, secret: record.secret,
                    publicKeyId: publicKeyId))
            case .refused:
                continue
            case .failed(let reason):
                unread = .check(reason)
            }
        }
        // Make the pruning stick, so a record that is no key doesn't sit in
        // the Keychain until the next add/rename/delete happens to rewrite
        // it (refused while the list is unread). Nothing to surface this
        // early — a failed write just leaves it there.
        if keys.count != stored.count { persist() }
    }

    /// Discard a stored list that cannot be decoded, so that keys can be kept
    /// again: the Keychain entry outlives the app being deleted, and nothing
    /// else would ever clear it. Returns a user-facing error when the removal
    /// didn't land. Any other unread list is left alone: its keys may be fine.
    func reset() -> ValidationError? {
        guard unread == .undecodable else { return nil }
        let status = storage.clear()
        guard status == errSecSuccess || status == errSecItemNotFound else {
            return .init(
                message: "Couldn't remove the stored key list from the Keychain "
                    + "(error \(status)).")
        }
        unread = nil
        return nil
    }

    func key(id: String) -> Key? {
        keys.first { $0.id == id }
    }

    /// Validate and add a key. Mirrors the desktop rules: the name collapses
    /// to single-spaced words, is required, ≤64 characters, and unique; the
    /// secret must parse; the same keypair twice under two names is an
    /// accidental re-add, not a use case.
    func add(name rawName: String, secret: String) -> Result<Key, ValidationError> {
        if let unread { return .failure(.init(message: unread.message)) }
        let name: String
        switch validated(name: rawName, excluding: nil) {
        case .success(let valid): name = valid
        case .failure(let error): return .failure(error)
        }
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let publicKeyId: String
        switch check(secret) {
        case .valid(let derived): publicKeyId = derived
        case .refused(let refusal): return .failure(.init(message: refusal.message))
        case .failed(let reason):
            return .failure(.init(message: "The key could not be checked: \(reason)."))
        }
        if let other = keys.first(where: { $0.publicKeyId == publicKeyId }) {
            return .failure(.init(message: "Key \"\(other.name)\" already holds this secret."))
        }
        let key = Key(id: UUID().uuidString, name: name, secret: secret, publicKeyId: publicKeyId)
        keys.append(key)
        // A failed write means the key would vanish on relaunch — roll the list
        // back so what's on screen is what's actually stored, and say so.
        if let error = persist() {
            keys.removeLast()
            return .failure(error)
        }
        return .success(key)
    }

    /// Rename `id`; returns a user-facing error when the new name is invalid.
    func rename(id: String, to newName: String) -> ValidationError? {
        if let unread { return .init(message: unread.message) }
        guard let index = keys.firstIndex(where: { $0.id == id }) else { return nil }
        switch validated(name: newName, excluding: id) {
        case .success(let name):
            let previous = keys[index].name
            keys[index].name = name
            if let error = persist() {
                keys[index].name = previous
                return error
            }
            return nil
        case .failure(let error):
            return error
        }
    }

    /// Delete `id`; returns a user-facing error when the removal couldn't be
    /// written back (the key stays listed then, since it's still stored).
    func delete(id: String) -> ValidationError? {
        if let unread { return .init(message: unread.message) }
        guard let index = keys.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = keys.remove(at: index)
        if let error = persist() {
            keys.insert(removed, at: index)
            return error
        }
        return nil
    }

    /// Normalize (whitespace runs collapse to single spaces, ends trimmed)
    /// and validate a name, rejecting duplicates of any key but `own`.
    private func validated(
        name raw: String, excluding own: String?
    ) -> Result<String, ValidationError> {
        let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if name.isEmpty {
            return .failure(.init(message: "Key name is required."))
        }
        if name.count > 64 {
            return .failure(.init(message: "Key name must be 64 characters or fewer."))
        }
        if keys.contains(where: { $0.name == name && $0.id != own }) {
            return .failure(.init(message: "Another key is already named \"\(name)\"."))
        }
        return .success(name)
    }

    /// Write the whole list back to the Keychain, returning a user-facing
    /// error when it didn't land — a silently dropped write would lose keys
    /// at the next launch.
    @discardableResult
    private func persist() -> ValidationError? {
        if let unread { return .init(message: unread.message) }
        let stored = keys.map { StoredKey(id: $0.id, name: $0.name, secret: $0.secret) }
        guard let data = try? JSONEncoder().encode(stored),
              let json = String(data: data, encoding: .utf8)
        else {
            return .init(message: "Couldn't encode the key list.")
        }
        let status = storage.save(json)
        guard status == errSecSuccess else {
            return .init(message: "Couldn't save the key to the Keychain (error \(status)).")
        }
        return nil
    }
}

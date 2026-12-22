import CryptoKit
import Foundation
import Security

/// The two Amazon sign-ins, each in a file that only this Mac can open: the key is made by the Secure Enclave
/// and never leaves it; the file holds a wrapped copy that is worthless on any other computer.
///
/// Why not the keychain (up to 1.6.0)? For an app without a paid Apple developer account it ties every entry to
/// the exact build that wrote it. After each update macOS asked for the login password again – once per read,
/// several times in a row, and without Touch ID.
enum SecretStore {
    private static let lock = NSRecursiveLock()
    private static var cache: [String: Data] = [:]
    private static var keys: [String: Key] = [:]
    private static var waiting: Set<String> = []

    static var folder: URL { AppPaths.support.appendingPathComponent("Secrets", isDirectory: true) }
    static func file(_ account: String) -> URL { folder.appendingPathComponent(account + ".sealed") }

    @discardableResult
    static func save(_ data: Data, account: String) -> Bool {
        lock.withLock {
            cache[account] = data   // whatever happens below, it works until the app quits
            do {
                let key = try keys[account] ?? Key.make()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try key.seal(data, account: account).write(to: file(account), options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(account).path)
                keys[account] = key
                settled(account)
                return true
            } catch {
                return false
            }
        }
    }

    static func load(account: String) -> Data? {
        lock.withLock {
            if let hit = cache[account] { return hit }
            if let sealed = try? Data(contentsOf: file(account)) {
                guard let (data, key) = try? Key.open(sealed, account: account) else { return nil }
                cache[account] = data
                keys[account] = key
                return data
            }
            return moveSilently(account)
        }
    }

    static func delete(account: String) {
        lock.withLock {
            cache[account] = nil
            keys[account] = nil
            try? FileManager.default.removeItem(at: file(account))
            settled(account)
        }
    }

    // MARK: moving out of the keychain, once

    private static func movedKey(_ account: String) -> String { "movedOutOfKeychain." + account }

    /// The old entry is there, but macOS wants the password for it.
    static func isWaiting(_ account: String) -> Bool {
        if load(account: account) != nil { return false }
        return lock.withLock { waiting.contains(account) }
    }

    private static func settled(_ account: String) {
        waiting.remove(account)
        guard !UserDefaults.standard.bool(forKey: movedKey(account)) else { return }
        LegacyKeychain.delete(account: account)
        // should the old entry survive for whatever reason: never ask for it again
        UserDefaults.standard.set(true, forKey: movedKey(account))
    }

    private static func moveSilently(_ account: String) -> Data? {
        guard !waiting.contains(account), !UserDefaults.standard.bool(forKey: movedKey(account)) else { return nil }
        let (data, status) = LegacyKeychain.read(account: account, mayAsk: false)
        if let data {
            save(data, account: account)
            return data
        }
        if status != errSecItemNotFound { waiting.insert(account) }
        return nil
    }

    /// Reads the old entry even if macOS asks for the password. Not on the main thread: it waits for the answer.
    static func moveAsking(_ account: String) -> Bool {
        guard let data = LegacyKeychain.read(account: account, mayAsk: true).0 else { return false }
        return save(data, account: account)
    }

    // MARK: sealing

    /// P-256 key agreement with the enclave's key, then AES-GCM.
    /// File: kind (1 byte), length of the wrapped key (2 bytes), wrapped key, one-time public key (65 bytes), sealed box.
    private enum Key {
        case enclave(SecureEnclave.P256.KeyAgreement.PrivateKey)
        /// Without a Secure Enclave (virtual machines): protected by the file permissions only.
        case plain(P256.KeyAgreement.PrivateKey)

        struct Malformed: Error {}

        static func make() throws -> Key {
            // after the first unlock: a sync also runs while the screen is locked
            if SecureEnclave.isAvailable,
               let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil),
               let k = try? SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access) {
                return .enclave(k)
            }
            return .plain(P256.KeyAgreement.PrivateKey())
        }

        private var kind: UInt8 { if case .enclave = self { return 1 } else { return 2 } }
        private var wrapped: Data {
            switch self {
            case .enclave(let k): return k.dataRepresentation
            case .plain(let k): return k.rawRepresentation
            }
        }
        private var publicKey: P256.KeyAgreement.PublicKey {
            switch self {
            case .enclave(let k): return k.publicKey
            case .plain(let k): return k.publicKey
            }
        }
        private func shared(with other: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
            switch self {
            case .enclave(let k): return try k.sharedSecretFromKeyAgreement(with: other)
            case .plain(let k): return try k.sharedSecretFromKeyAgreement(with: other)
            }
        }
        private static func symmetric(_ s: SharedSecret, _ account: String) -> SymmetricKey {
            s.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("Scribe Sync".utf8), sharedInfo: Data(account.utf8),
                                      outputByteCount: 32)
        }

        func seal(_ data: Data, account: String) throws -> Data {
            let once = P256.KeyAgreement.PrivateKey()
            let key = Self.symmetric(try once.sharedSecretFromKeyAgreement(with: publicKey), account)
            guard let box = try AES.GCM.seal(data, using: key).combined else { throw Malformed() }
            var out = Data([kind, UInt8(wrapped.count >> 8), UInt8(wrapped.count & 0xff)])
            out += wrapped
            out += once.publicKey.x963Representation
            out += box
            return out
        }

        static func open(_ file: Data, account: String) throws -> (Data, Key) {
            let b = [UInt8](file)
            guard b.count > 3 else { throw Malformed() }
            let end = 3 + Int(b[1]) * 256 + Int(b[2])
            guard b.count > end + 65 else { throw Malformed() }
            let rep = Data(b[3..<end])
            let key: Key
            switch b[0] {
            case 1: key = .enclave(try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: rep))
            case 2: key = .plain(try P256.KeyAgreement.PrivateKey(rawRepresentation: rep))
            default: throw Malformed()
            }
            let once = try P256.KeyAgreement.PublicKey(x963Representation: Data(b[end..<(end + 65)]))
            let sealed = try AES.GCM.SealedBox(combined: Data(b[(end + 65)...]))
            return (try AES.GCM.open(sealed, using: symmetric(try key.shared(with: once), account)), key)
        }
    }
}

/// Where the sign-ins were up to 1.6.0.
enum LegacyKeychain {
    static let service = "io.github.ata88.scribesync"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// `mayAsk: false`: fails at once where macOS would open its password window.
    static func read(account: String, mayAsk: Bool) -> (Data?, OSStatus) {
        if !mayAsk { SecKeychainSetUserInteractionAllowed(false) }
        defer { if !mayAsk { SecKeychainSetUserInteractionAllowed(true) } }
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        return (status == errSecSuccess ? out as? Data : nil, status)
    }

    @discardableResult
    static func delete(account: String) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return SecItemDelete(query(account) as CFDictionary)
    }

    /// As 1.6.0 wrote it – only for the self-test of the move.
    static func add(_ data: Data, account: String) -> OSStatus {
        var q = query(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil)
    }
}

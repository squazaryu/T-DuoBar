import CryptoKit
import Foundation
import OpenDirectory
import Security

enum CredentialError: LocalizedError, Equatable {
    case keyMissing
    case storageFailed
    case corrupted

    var errorDescription: String? {
        switch self {
        case .keyMissing: "Ключ шифрования не найден на этом Mac."
        case .storageFailed: "Связка ключей недоступна."
        case .corrupted: "Сохранённые данные повреждены."
        }
    }
}

/// Checks the password against the local user record without a subprocess:
/// `ODRecord.verifyPassword` is what `dscl -authonly` wraps, and it keeps the
/// plaintext inside this process instead of publishing it in `argv`.
enum LocalAccount {
    static func verify(_ password: String, user: String = NSUserName()) -> Bool {
        guard !password.isEmpty else { return false }
        do {
            let node = try ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: user, attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch { return false }
    }
}

/// Where the encryption key lives (the Keychain, in production).
protocol CredentialKeyStore {
    func load(account: String) throws -> Data?
    func create(account: String, data: Data) throws
    func delete(account: String) throws
}

struct KeychainCredentialKeyStore: CredentialKeyStore {
    static let service = "com.mikeli.duobar.unlock"
    var service: String = Self.service

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func load(account: String) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw CredentialError.storageFailed }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialError.storageFailed
        }
    }

    /// `AfterFirstUnlockThisDeviceOnly`: never synced, never in backups.
    /// No user-presence prompt is attached: Face Lab needs the key while the
    /// screen is locked and nobody can answer a Touch ID dialog there.
    func create(account: String, data: Data) throws {
        var query = baseQuery(account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialError.storageFailed }
    }

    func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.storageFailed }
    }
}

@MainActor
protocol UnlockCredentialProviding: AnyObject {
    var hasStoredPassword: Bool { get }
    var isStale: Bool { get }
    /// Decrypts from memory; `nil` when nothing is saved or the key is gone.
    func passwordBytes() -> Data?
    func markStale()
}

/// Storage for the account password.
///
/// A random 256-bit key is kept in the login Keychain; the password is sealed
/// with AES-GCM under that key into `Application Support/Face Lab/unlock-credential.bin`
/// (0600, atomic write). The key and ciphertext are cached in memory once read,
/// so the lock-screen path never touches the Keychain or the file: it decrypts
/// the cached ciphertext and types it.
///
/// This is deliberately "recoverable" storage: the password must be readable
/// by Face Lab to be typed, which is what makes password replay possible. The
/// file alone is useless without the Keychain item, and neither leaves this Mac.
@MainActor
final class CredentialVault: ObservableObject, UnlockCredentialProviding {
    static let keyAccount = "session-key-v1"
    private static let staleKey = "unlockPasswordStaleV1"

    @Published private(set) var hasStoredPassword: Bool
    @Published private(set) var isStale: Bool
    @Published private(set) var keyMissing = false
    @Published private(set) var working = false
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false

    private let directory: URL
    private let blobURL: URL
    private let defaults: UserDefaults
    private let keyStore: CredentialKeyStore
    private let verifyAccount: (String) -> Bool
    private var cachedKey: SymmetricKey?
    private var sealedPassword: Data?

    init(
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        keyStore: CredentialKeyStore = KeychainCredentialKeyStore(),
        verifyAccount: @escaping (String) -> Bool = { LocalAccount.verify($0) }
    ) {
        let dir = directory ?? FaceLabStorage.directory
        self.directory = dir
        self.blobURL = dir.appendingPathComponent("unlock-credential.bin")
        self.defaults = defaults
        self.keyStore = keyStore
        self.verifyAccount = verifyAccount
        self.hasStoredPassword = FileManager.default.fileExists(atPath: blobURL.path)
        self.isStale = defaults.bool(forKey: Self.staleKey)
    }

    // MARK: - Key

    /// Reads the Keychain item once; after that the key stays in memory.
    private func sessionKey(createIfMissing: Bool) -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        do {
            var data = try keyStore.load(account: Self.keyAccount)
            if data == nil {
                guard createIfMissing else {
                    if hasStoredPassword { keyMissing = true }
                    return nil
                }
                let key = SymmetricKey(size: .bits256)
                try keyStore.create(account: Self.keyAccount, data: key.withUnsafeBytes { Data($0) })
                data = try keyStore.load(account: Self.keyAccount)
            }
            guard let data, data.count == 32 else {
                keyMissing = hasStoredPassword
                return nil
            }
            let key = SymmetricKey(data: data)
            cachedKey = key
            keyMissing = false
            return key
        } catch {
            keyMissing = hasStoredPassword
            return nil
        }
    }

    // MARK: - Public API

    /// Verifies the password against the local account, then seals and saves it.
    /// The plaintext is never written to disk.
    @discardableResult
    func save(_ password: String) -> Bool {
        guard !working else { return false }
        let bytes = Data(password.utf8)
        guard !bytes.isEmpty else {
            note("Введите пароль учётной записи «\(NSUserName())».", error: true)
            return false
        }
        guard verifyAccount(password) else {
            note("Пароль не подходит к учётной записи «\(NSUserName())».", error: true)
            return false
        }
        working = true
        defer { working = false }
        note(nil)
        // Re-saving after a lost key (new Mac, restored backup) starts over
        // with a fresh key; the old ciphertext is simply replaced.
        guard let key = sessionKey(createIfMissing: true) else {
            note("Не удалось получить ключ шифрования из связки ключей.", error: true)
            return false
        }
        do {
            guard let sealed = try AES.GCM.seal(bytes, using: key).combined else {
                note("Не удалось зашифровать пароль.", error: true)
                return false
            }
            try writeBlob(sealed)
            sealedPassword = sealed
            hasStoredPassword = true
            setStale(false)
            note("Пароль проверен и сохранён. Он вводится только после совпадения лица.")
            return true
        } catch {
            note("Не удалось сохранить пароль на диск.", error: true)
            return false
        }
    }

    /// Loads the ciphertext and the Keychain key once while the app is in the
    /// foreground. The lock screen must never be the first to touch the
    /// Keychain: after a rebuild macOS may ask for access there, and nobody
    /// can answer that prompt on a locked screen.
    var needsPreparation: Bool { hasStoredPassword && (cachedKey == nil || sealedPassword == nil) }

    func prepare() {
        guard needsPreparation else { return }
        if var bytes = passwordBytes() { bytes.resetBytes(in: 0..<bytes.count) }
    }

    func passwordBytes() -> Data? {
        guard hasStoredPassword else { return nil }
        if sealedPassword == nil {
            sealedPassword = try? readBlob()
        }
        guard let sealed = sealedPassword, let key = sessionKey(createIfMissing: false) else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return plain
    }

    /// Deletes the ciphertext and the key; any remaining item would be
    /// permanently unreadable without this key.
    func forget() {
        try? FileManager.default.removeItem(at: blobURL)
        try? keyStore.delete(account: Self.keyAccount)
        cachedKey = nil
        sealedPassword = nil
        hasStoredPassword = false
        keyMissing = false
        setStale(false)
        note("Сохранённый пароль удалён.")
    }

    func markStale() {
        setStale(true)
    }

    func clearMessage() {
        note(nil)
    }

    private func setStale(_ value: Bool) {
        isStale = value
        defaults.set(value, forKey: Self.staleKey)
    }

    private func note(_ text: String?, error: Bool = false) {
        message = text
        messageIsError = error
    }

    // MARK: - Storage

    private func readBlob() throws -> Data? {
        guard FileManager.default.fileExists(atPath: blobURL.path) else { return nil }
        return try Data(contentsOf: blobURL)
    }

    /// Written to a sibling 0600 temp file and renamed into place so there is
    /// no window where the file exists with default permissions.
    private func writeBlob(_ data: Data) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let temp = directory.appendingPathComponent(".unlock-credential.tmp-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CredentialError.storageFailed
        }
        guard rename(temp.path, blobURL.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw CredentialError.storageFailed
        }
    }
}

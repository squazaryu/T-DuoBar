import CryptoKit
import Foundation
import os

/// Where Face Lab keeps its local files. Under XCTest the directory is
/// redirected to a per-process temporary folder, so tests never read or
/// delete a real saved face sample or password in Application Support.
enum FaceLabStorage {
    /// Only the XCTest runtime itself counts. An environment variable is not
    /// enough: a shell that exported FACELAB_FIXTURES for the fixtures path
    /// would otherwise redirect the installed app to a throwaway directory
    /// and make the saved face sample disappear on the next launch.
    static var isRunningTests: Bool {
        NSClassFromString("XCTestCase") != nil ||
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static var directory: URL {
        let fileManager = FileManager.default
        if isRunningTests {
            return fileManager.temporaryDirectory
                .appendingPathComponent("FaceLab-TestStorage-\(getpid())", isDirectory: true)
        }
        return fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("T-DuoBar", isDirectory: true)
            .appendingPathComponent("FaceUnlock", isDirectory: true)
    }
}

/// Encrypted storage for the enrollment reference (`FaceReferenceArchive`).
///
/// Same scheme as `CredentialVault`: a random 256-bit key in the login Keychain
/// (`ThisDeviceOnly`, never synced) seals the binary plist with AES-GCM into
/// `Application Support/T-DuoBar/FaceUnlock/face-sample.bin` (0600, atomic write). The
/// ciphertext alone is useless without the Keychain item.
@MainActor
final class FaceSampleStore {
    static let keyAccount = "face-key-v1"
    static let fileName = "face-sample.bin"
    private static let logger = Logger(subsystem: FaceUnlock.logSubsystem, category: "Sample")

    private let directory: URL
    private let fileURL: URL
    private let keyStore: CredentialKeyStore
    private var cachedKey: SymmetricKey?
    private(set) var hasStoredSample: Bool

    init(directory: URL? = nil, keyStore: CredentialKeyStore = KeychainCredentialKeyStore()) {
        let dir = directory ?? FaceLabStorage.directory
        self.directory = dir
        self.fileURL = dir.appendingPathComponent(Self.fileName)
        self.keyStore = keyStore
        self.hasStoredSample = FileManager.default.fileExists(atPath: fileURL.path)
    }

    private func sessionKey(createIfMissing: Bool) -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        do {
            var data = try keyStore.load(account: Self.keyAccount)
            if data == nil {
                guard createIfMissing else { return nil }
                let key = SymmetricKey(size: .bits256)
                try keyStore.create(account: Self.keyAccount, data: key.withUnsafeBytes { Data($0) })
                data = try keyStore.load(account: Self.keyAccount)
            }
            guard let data, data.count == 32 else {
                Self.logger.error("Face sample key has an unexpected length")
                return nil
            }
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        } catch {
            Self.logger.error("Face sample key could not be read: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    @discardableResult
    func save(_ archive: Data) -> Bool {
        guard !archive.isEmpty, let key = sessionKey(createIfMissing: true),
              let sealed = try? AES.GCM.seal(archive, using: key).combined else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let temp = directory.appendingPathComponent(".\(Self.fileName).tmp-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: temp.path, contents: sealed,
                                                 attributes: [.posixPermissions: 0o600]) else { return false }
            guard rename(temp.path, fileURL.path) == 0 else {
                try? FileManager.default.removeItem(at: temp)
                return false
            }
            hasStoredSample = true
            return true
        } catch { return false }
    }

    func load() -> Data? {
        guard hasStoredSample else { return nil }
        guard let key = sessionKey(createIfMissing: false) else {
            Self.logger.error("Stored face sample cannot be opened: key unavailable")
            return nil
        }
        guard let sealed = try? Data(contentsOf: fileURL) else {
            Self.logger.error("Stored face sample file could not be read")
            return nil
        }
        guard let box = try? AES.GCM.SealedBox(combined: sealed) else {
            Self.logger.error("Stored face sample is not AES-GCM data")
            return nil
        }
        guard let plain = try? AES.GCM.open(box, using: key) else {
            Self.logger.error("Stored face sample did not decrypt with the stored key")
            return nil
        }
        return plain
    }

    /// Removes the ciphertext and its key.
    func delete() {
        try? FileManager.default.removeItem(at: fileURL)
        try? keyStore.delete(account: Self.keyAccount)
        cachedKey = nil
        hasStoredSample = false
    }
}

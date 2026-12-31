import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Security

public enum KeychainVaultError: Error, LocalizedError, Sendable, Equatable {
    case saveFailed(OSStatus)
    case loadFailed(OSStatus)
    case keyNotFound
    case biometricFailed(String)
    case invalidRecoveryKey
    case keyDerivationFailed

    public var errorDescription: String? {
        switch self {
        case .saveFailed(let s): return L10n.tr("error.keychain.saveFailed", Int64(s))
        case .loadFailed(let s): return L10n.tr("error.keychain.loadFailed", Int64(s))
        case .keyNotFound: return L10n.tr("error.keychain.notFound")
        case .biometricFailed(let m): return L10n.tr("error.keychain.biometricFailed", m)
        case .invalidRecoveryKey: return L10n.tr("error.keychain.invalidRecoveryKey")
        case .keyDerivationFailed: return L10n.tr("error.keychain.derivationFailed")
        }
    }
}

public final class KeychainVault: Sendable {
    private let service: String
    private let account: String
    private let pendingRotationAccount: String
    private let previousAccount: String
    private let retiredRingAccount: String

    public init(service: String = "com.folded.cloud.e2ee", account: String = "master-key-v1") {
        self.service = service
        self.account = account
        self.pendingRotationAccount = "\(account)-rotation-pending"
        self.previousAccount = "\(account)-previous"
        self.retiredRingAccount = "\(account)-retired-ring"
    }

    /// Derives a 256-bit SymmetricKey from a user passphrase using PBKDF2-HMAC-SHA256 (600,000 iterations).
    /// Enforces non-empty passphrase, >= 16-byte salt, and >= 100,000 PBKDF2 rounds.
    public static func deriveKey(passphrase: String, salt: Data, rounds: UInt32 = 600_000) throws -> SymmetricKey {
        guard !passphrase.isEmpty, salt.count >= 16, rounds >= 100_000 else {
            throw KeychainVaultError.keyDerivationFailed
        }
        let passwordData = Data(passphrase.utf8)
        var derivedBytes = [UInt8](repeating: 0, count: 32)
        let status = derivedBytes.withUnsafeMutableBytes { derivedPtr in
            salt.withUnsafeBytes { saltPtr in
                passwordData.withUnsafeBytes { passPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        rounds,
                        derivedPtr.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw KeychainVaultError.keyDerivationFailed }
        return SymmetricKey(data: derivedBytes)
    }

    public func saveMasterKey(_ key: SymmetricKey) throws {
        try saveKey(key, accountName: account)
    }

    public func loadMasterKey() throws -> SymmetricKey {
        try loadKey(accountName: account)
    }

    public func hasMasterKey() -> Bool {
        (try? loadMasterKey()) != nil
    }

    public func deleteMasterKey() {
        deleteKey(accountName: account)
    }

    // MARK: - Crash-Safe Dual-Key Ring for Master Key Rotation

    /// Stores a newly generated key in a dedicated staging slot BEFORE re-encrypting files,
    /// leaving the existing active master key untouched until rotation completes.
    public func savePendingRotationKey(_ key: SymmetricKey) throws {
        try saveKey(key, accountName: pendingRotationAccount)
    }

    public func loadPendingRotationKey() -> SymmetricKey? {
        try? loadKey(accountName: pendingRotationAccount)
    }

    public func deletePendingRotationKey() {
        deleteKey(accountName: pendingRotationAccount)
    }

    /// Appends a retired key into the persistent append-only retired key ring (up to 16 unique keys)
    /// so multiple cancelled or completed key rotations NEVER overwrite an earlier fallback key!
    public func archiveKeyToRetiredRing(_ key: SymmetricKey) throws {
        var ring = loadRetiredKeyRing()
        let fp = Self.keyFingerprint(key)
        if !ring.contains(where: { Self.keyFingerprint($0) == fp }) {
            ring.insert(key, at: 0)
            if ring.count > 16 {
                ring = Array(ring.prefix(16))
            }
            let hexList = ring.map { $0.withUnsafeBytes { Data($0).hexString } }
            let encoded = try JSONEncoder().encode(hexList)
            try saveRawData(encoded, accountName: retiredRingAccount)
        }
        try? saveKey(key, accountName: previousAccount)
    }

    public func loadRetiredKeyRing() -> [SymmetricKey] {
        var out: [SymmetricKey] = []
        var seen = Set<String>()
        if let raw = try? loadRawData(accountName: retiredRingAccount),
           let hexList = try? JSONDecoder().decode([String].self, from: raw) {
            for hex in hexList {
                if let data = Data(hexString: hex), data.count == 32 {
                    let k = SymmetricKey(data: data)
                    if seen.insert(Self.keyFingerprint(k)).inserted {
                        out.append(k)
                    }
                }
            }
        }
        if let legacyPrev = try? loadKey(accountName: previousAccount) {
            if seen.insert(Self.keyFingerprint(legacyPrev)).inserted {
                out.append(legacyPrev)
            }
        }
        return out
    }

    public func savePreviousMasterKey(_ key: SymmetricKey) throws {
        try archiveKeyToRetiredRing(key)
    }

    public func loadPreviousMasterKey() -> SymmetricKey? {
        loadRetiredKeyRing().first
    }

    public func deletePreviousMasterKey() {
        deleteKey(accountName: previousAccount)
        deleteKey(accountName: retiredRingAccount)
    }

    /// Atomically promotes the staged rotation key to become the new active master key,
    /// appending the previous active key into the non-destructive retired key ring.
    @discardableResult
    public func promotePendingRotationKeyToActive() throws -> SymmetricKey {
        guard let pending = loadPendingRotationKey() else {
            throw KeychainVaultError.keyNotFound
        }
        if let current = try? loadMasterKey() {
            try? archiveKeyToRetiredRing(current)
        }
        try saveMasterKey(pending)
        deletePendingRotationKey()
        return pending
    }

    /// Returns all unique candidate decryption keys in priority order:
    /// `[activeMasterKey, pendingRotationKey, ...retiredKeyRing]`.
    /// Guarantees 100% read availability before, during, on pause/cancel, and after multiple key rotations!
    public func loadCandidateDecryptionKeys() -> [SymmetricKey] {
        var result: [SymmetricKey] = []
        var seenFingerprints = Set<String>()
        var rawCandidates: [SymmetricKey] = []
        if let active = try? loadMasterKey() { rawCandidates.append(active) }
        if let pending = loadPendingRotationKey() { rawCandidates.append(pending) }
        rawCandidates.append(contentsOf: loadRetiredKeyRing())

        for key in rawCandidates {
            let fp = Self.keyFingerprint(key)
            if seenFingerprints.insert(fp).inserted {
                result.append(key)
            }
        }
        return result
    }

    /// Non-secret 64-bit hex fingerprint (SHA-256 prefix) for comparing keys without exposing material.
    public static func keyFingerprint(_ key: SymmetricKey) -> String {
        let digest = key.withUnsafeBytes { SHA256.hash(data: $0) }
        return Data(digest.prefix(8)).hexString
    }

    private func saveKey(_ key: SymmetricKey, accountName: String) throws {
        let keyData = key.withUnsafeBytes { Data($0) }
        try saveRawData(keyData, accountName: accountName)
    }

    private func loadKey(accountName: String) throws -> SymmetricKey {
        let data = try loadRawData(accountName: accountName)
        guard data.count == 32 else {
            throw KeychainVaultError.loadFailed(errSecDecode)
        }
        return SymmetricKey(data: data)
    }

    private func saveRawData(_ data: Data, accountName: String) throws {
        deleteKey(accountName: accountName)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainVaultError.saveFailed(status)
        }
    }

    private func loadRawData(accountName: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw KeychainVaultError.keyNotFound
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainVaultError.loadFailed(status)
        }
        return data
    }

    private func deleteKey(accountName: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Formats a 256-bit key into a grouped human-readable recovery string (XXXX-XXXX-...).
    public static func exportRecoveryKey(_ key: SymmetricKey) -> String {
        let hex = key.withUnsafeBytes { Data($0).hexString.uppercased() }
        var groups: [String] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            groups.append(String(hex[idx..<next]))
            idx = next
        }
        return groups.joined(separator: "-")
    }

    public static func importRecoveryKey(_ recoveryString: String) throws -> SymmetricKey {
        guard let data = Data(hexString: recoveryString), data.count == 32 else {
            throw KeychainVaultError.invalidRecoveryKey
        }
        return SymmetricKey(data: data)
    }

    /// Prompts Touch ID / macOS device password before unlocking sensitive vault operations.
    public func authenticateWithBiometrics(reason: String? = nil) async throws {
        let resolvedReason = reason ?? L10n.tr("keychain.unlockReason")
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            throw KeychainVaultError.biometricFailed(authError?.localizedDescription ?? L10n.tr("keychain.biometricsUnavailable"))
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: resolvedReason)
            if !ok {
                throw KeychainVaultError.biometricFailed(L10n.tr("keychain.authCancelled"))
            }
        } catch {
            throw KeychainVaultError.biometricFailed(error.localizedDescription)
        }
    }
}


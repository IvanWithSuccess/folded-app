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

    public init(service: String = "com.folded.cloud.e2ee", account: String = "master-key-v1") {
        self.service = service
        self.account = account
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
        let keyData = key.withUnsafeBytes { Data($0) }
        deleteMasterKey()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainVaultError.saveFailed(status)
        }
    }

    public func loadMasterKey() throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw KeychainVaultError.keyNotFound
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw KeychainVaultError.loadFailed(status)
        }
        return SymmetricKey(data: data)
    }

    public func hasMasterKey() -> Bool {
        (try? loadMasterKey()) != nil
    }

    public func deleteMasterKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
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


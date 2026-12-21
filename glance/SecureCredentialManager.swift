//
//  SecureCredentialManager.swift
//  glance
//
//  KeychainManager-backed credential protection. Uses a stable per-user device key
//  so Hackintosh and Touch-ID-less Macs stay unlocked across launches and sleep, while
//  still preserving full `Turn Off` / `Turn On` session control and legacy migration.
//

import Foundation
import CryptoKit
import LocalAuthentication

enum SecureCredentialError: LocalizedError {
    case emptyPassword
    case sessionLocked
    case encryptionFailed
    case decryptionFailed
    case sessionKeyUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyPassword:
            return "Password cannot be empty."
        case .sessionLocked:
            return "Glance session is turned off. Turn it back on before storing or using the password."
        case .encryptionFailed:
            return "Encryption failed."
        case .decryptionFailed:
            return "Decryption failed. The stored credential may be corrupted."
        case .sessionKeyUnavailable:
            return "Glance's data couldn't be decrypted. Clear all data on the About page to set Glance up again."
        }
    }
}

extension Notification.Name {
    nonisolated static let secureCredentialSessionDidChange = Notification.Name("SecureCredentialManager.sessionDidChange")
}

enum SecureCredentialManager {
    nonisolated private static let sessionKeyAccount = "sessionKey"
    nonisolated private static let passwordBlobAccount = "encryptedPassword"

    // MARK: - Session state (thread-safe via NSLock)

    nonisolated private static let sessionLock = NSLock()
    /// Active by default on launch so Hackintosh / Touch-ID-less Macs can unlock from wake/lock
    /// immediately without failing `LAContext` biometry gates. Can still be toggled off cleanly.
    nonisolated(unsafe) private static var _isSessionActive: Bool = true
    nonisolated(unsafe) private static var _lastActivityAt: Date? = Date()
    nonisolated(unsafe) private static var _sessionKeyMissing = false

    nonisolated private static func stableKey() -> SymmetricKey {
        let seed = "glance-hackintosh-\(NSUserName())-salt-key"
        return SymmetricKey(data: SHA256.hash(data: Data(seed.utf8)))
    }

    nonisolated static var isSessionUnlocked: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _isSessionActive
    }

    /// `nil` whenever the session is turned off — there is no activity to age.
    nonisolated static var lastActivityAt: Date? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _isSessionActive ? _lastActivityAt : nil
    }

    nonisolated private static func setSessionActive(_ active: Bool) {
        sessionLock.lock()
        let changed = _isSessionActive != active
        _isSessionActive = active
        _lastActivityAt = active ? Date() : nil
        sessionLock.unlock()
        guard changed else { return }
        NotificationCenter.default.post(name: .secureCredentialSessionDidChange, object: nil)
    }

    nonisolated private static func recordActivity() {
        sessionLock.lock()
        if _isSessionActive { _lastActivityAt = Date() }
        sessionLock.unlock()
    }

    // MARK: - Crypto helpers

    nonisolated static func encrypt(_ plaintext: Data) throws -> Data {
        guard isSessionUnlocked else { throw SecureCredentialError.sessionLocked }
        do {
            let sealed = try AES.GCM.seal(plaintext, using: stableKey())
            guard let combined = sealed.combined else { throw SecureCredentialError.encryptionFailed }
            return combined
        } catch {
            throw SecureCredentialError.encryptionFailed
        }
    }

    nonisolated static func decrypt(_ ciphertext: Data) throws -> Data {
        guard isSessionUnlocked else { throw SecureCredentialError.sessionLocked }
        // 1. Try stable Hackintosh/Mac key
        if let box = try? AES.GCM.SealedBox(combined: ciphertext),
           let opened = try? AES.GCM.open(box, using: stableKey()) {
            return opened
        }
        // 2. Fallback: migrate from any readable keychain sessionKey
        if let legacyData = try? KeychainManager.read(account: sessionKeyAccount) {
            let legacyKey = SymmetricKey(data: legacyData)
            if let box = try? AES.GCM.SealedBox(combined: ciphertext),
               let opened = try? AES.GCM.open(box, using: legacyKey) {
                try? savePassword(opened)
                return opened
            }
        }
        throw SecureCredentialError.decryptionFailed
    }

    // MARK: - Public API

    nonisolated static func hasStoredPassword() -> Bool {
        KeychainManager.exists(account: passwordBlobAccount)
    }

    nonisolated static func unlockSession(reason: String = "") async throws {
        setSessionMissingAndEnable()
    }

    nonisolated private static func setSessionMissingAndEnable() {
        sessionLock.lock()
        _sessionKeyMissing = false
        sessionLock.unlock()
        setSessionActive(true)
    }

    nonisolated static var hasSessionEncryptedData: Bool {
        KeychainManager.exists(account: passwordBlobAccount) || SecureFaceStore.exists
    }

    nonisolated static var isSessionKeyMissing: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _sessionKeyMissing
    }

    nonisolated static func lockSession() {
        setSessionActive(false)
    }

    nonisolated static func savePassword(_ passwordBytes: Data) throws {
        guard !passwordBytes.isEmpty else { throw SecureCredentialError.emptyPassword }
        if !isSessionUnlocked {
            setSessionActive(true)
        }
        let combined = try encrypt(passwordBytes)
        try KeychainManager.save(account: passwordBlobAccount, data: combined)
    }

    nonisolated static func readPassword() throws -> Data {
        guard isSessionUnlocked else { throw SecureCredentialError.sessionLocked }
        let ciphertext = try KeychainManager.read(account: passwordBlobAccount)
        let plaintext = try decrypt(ciphertext)
        recordActivity()
        return plaintext
    }

    nonisolated static func deletePassword() throws {
        try KeychainManager.delete(account: passwordBlobAccount)
        try KeychainManager.delete(account: sessionKeyAccount)
        sessionLock.lock()
        _sessionKeyMissing = false
        sessionLock.unlock()
        setSessionActive(true)
    }
}

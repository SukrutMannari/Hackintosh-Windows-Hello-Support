//
//  POCController.swift
//  glance
//
//  Orchestration for credential storage: wires SecureCredentialManager to
//  KeystrokeInjector and exposes session/password status for Settings.
//

import Foundation
import Observation

@Observable
@MainActor
final class POCController {
    var accessibilityGranted: Bool = KeystrokeInjector.isAccessibilityTrusted()

    var hasStoredPassword: Bool = SecureCredentialManager.hasStoredPassword()
    var isSessionUnlocked: Bool = SecureCredentialManager.isSessionUnlocked
    /// Encrypted data left without its session key, as found by the last unlock attempt
    /// (see `SecureCredentialManager.isSessionKeyMissing`).
    var hasUnreadableData: Bool = SecureCredentialManager.isSessionKeyMissing
    var sessionError: String? = nil

    /// Bound to the setup SecureField. Cleared immediately after a successful save.
    var passwordInput: String = ""

    var statusMessage: String = "Idle"

    func refreshAccessibilityStatus() {
        accessibilityGranted = KeystrokeInjector.isAccessibilityTrusted()
    }

    func requestAccessibility() {
        KeystrokeInjector.promptForAccessibility()
    }

    func refreshCredentialStatus() {
        hasStoredPassword = SecureCredentialManager.hasStoredPassword()
        isSessionUnlocked = SecureCredentialManager.isSessionUnlocked
        hasUnreadableData = SecureCredentialManager.isSessionKeyMissing
    }

    // MARK: - Session (Touch ID gate)

    /// Must succeed before `savePassword()` or `injectStoredPassword()` will do anything.
    func unlockSession() async {
        sessionError = nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try await SecureCredentialManager.unlockSession(reason: "Authenticate to set up or use Glance")
            }.value
            isSessionUnlocked = true
        } catch {
            isSessionUnlocked = false
            sessionError = error.localizedDescription
        }
        // Only an unlock attempt can learn this (see `SecureCredentialManager.isSessionKeyMissing`).
        hasUnreadableData = SecureCredentialManager.isSessionKeyMissing
    }

    func lockSession() {
        SecureCredentialManager.lockSession()
        isSessionUnlocked = false
    }

    // MARK: - Setup flow

    /// Encrypts and stores `passwordInput`. Requires the session to already
    /// be unlocked (Touch ID happens in `unlockSession()`, not here).
    func savePassword() async {
        guard !passwordInput.isEmpty else {
            statusMessage = "Enter a password first."
            return
        }
        let plaintext = passwordInput
        passwordInput = ""

        do {
            try await Task.detached(priority: .userInitiated) {
                guard var bytes = plaintext.data(using: .utf8) else {
                    throw SecureCredentialError.emptyPassword
                }
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try SecureCredentialManager.savePassword(bytes)
            }.value
            statusMessage = "Password saved and encrypted."
            hasStoredPassword = true
        } catch {
            statusMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Injection

    private nonisolated func logUnlock(_ message: String) {
        let line = "[\(Date())] \(message)\n"
        if let data = line.data(using: .utf8) {
            let url = URL(fileURLWithPath: "/tmp/glance_unlock.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// True while a password is being typed — a second injection must never start on top of the first.
    private var isInjecting = false
    /// When the last injection finished. `CGSSessionScreenIsLocked` can still read "locked" for a beat after the first
    /// injection unlocked the Mac, so a second matching scan cycle in that window would type into the desktop.
    private var lastInjectionAt: ContinuousClock.Instant?
    /// Longer than the post-unlock lag, shorter than any real retry (hover/auto-retry wait out the failure hold first).
    private static let reinjectionCooldown: Duration = .seconds(3)

    /// True right after Glance typed the password itself, so the unlock that follows is not the owner entering it.
    var didInjectRecently: Bool {
        guard let lastInjectionAt else { return isInjecting }
        return isInjecting || ContinuousClock.now - lastInjectionAt < .seconds(10)
    }

    /// Types the stored password into a macOS password window. The owner of the window is checked again here, and before
    /// every key the window must still have the keyboard.
    func fillSystemPrompt(pid: pid_t) async -> Bool {
        guard KeystrokeInjector.isAccessibilityTrusted(), SecureCredentialManager.isSessionUnlocked, !isInjecting else {
            return false
        }
        if let lastInjectionAt, ContinuousClock.now - lastInjectionAt < Self.reinjectionCooldown { return false }

        isInjecting = true
        defer {
            isInjecting = false
            lastInjectionAt = .now
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                guard case .eligible = SystemPromptIdentity.evaluate(pid) else { throw KeystrokeError.lockScreenDismissed }
                var bytes = try SecureCredentialManager.readPassword()
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try KeystrokeInjector.typeAndReturn(bytes, promptPID: pid) {
                    SystemPromptIdentity.secureInputPID() == pid && !LockMonitor.isScreenActuallyLocked()
                }
            }.value
            return true
        } catch {
            return false
        }
    }

    /// Reads + decrypts + injects the stored password, zeroing the plaintext
    /// buffer before returning. When `requireAuthoritativeLock` is true (the
    /// auto-trigger path), refuses to inject unless the screen is actually
    /// locked — checked again before every keystroke, not just once up front.
    @discardableResult
    func injectStoredPassword(requireAuthoritativeLock: Bool = false) async -> Bool {
        logUnlock("injectStoredPassword called (requireAuthoritativeLock: \(requireAuthoritativeLock))")
        let axTrusted = KeystrokeInjector.isAccessibilityTrusted()
        let sessionUnlocked = SecureCredentialManager.isSessionUnlocked
        let hasPassword = SecureCredentialManager.hasStoredPassword()
        let isLocked = LockMonitor.isScreenActuallyLocked()
        logUnlock("State: axTrusted=\(axTrusted), sessionUnlocked=\(sessionUnlocked), hasPassword=\(hasPassword), isLocked=\(isLocked)")

        guard axTrusted else {
            statusMessage = "Accessibility not granted — open System Settings and enable glance."
            logUnlock("FAILED: Accessibility not granted")
            DispatchQueue.main.async {
                KeystrokeInjector.promptForAccessibility()
            }
            return false
        }
        guard sessionUnlocked else {
            statusMessage = "Glance session is off — turn it on from the menu bar."
            logUnlock("FAILED: Session is turned off")
            return false
        }
        guard !isInjecting else {
            statusMessage = "Skipped: an injection is already in progress."
            logUnlock("SKIPPED: Injection already in progress")
            return false
        }
        if let lastInjectionAt, ContinuousClock.now - lastInjectionAt < Self.reinjectionCooldown {
            statusMessage = "Skipped: password was just typed."
            logUnlock("SKIPPED: Within reinjection cooldown")
            return false
        }
        // Cheap early-out only; the real gate is the live guard checked per keystroke below.
        if requireAuthoritativeLock {
            guard isLocked else {
                statusMessage = "Skipped: CGSession reports screen is not actually locked."
                logUnlock("SKIPPED: CGSession reports screen is not locked")
                return false
            }
        }

        isInjecting = true
        defer {
            isInjecting = false
            lastInjectionAt = .now
        }
        // Taken before the Keychain read so an unlock during that read also counts.
        let lockGuard: LockScreenGuard? = requireAuthoritativeLock ? LockScreenGuard.begin() : nil

        statusMessage = "Injecting…"
        do {
            try await Task.detached(priority: .userInitiated) {
                var bytes = try SecureCredentialManager.readPassword()
                self.logUnlock("Read password (\(bytes.count) bytes); typing into loginwindow...")
                defer { bytes.resetBytes(in: 0..<bytes.count) }
                try KeystrokeInjector.typeAndReturn(bytes) {
                    lockGuard?.isStillLocked() ?? true
                }
                self.logUnlock("KeystrokeInjector.typeAndReturn completed.")
            }.value
            statusMessage = "Injected stored password + Return at \(Date().formatted(date: .omitted, time: .standard))"
            logUnlock("SUCCESS: Password injected + Return pressed.")
            return true
        } catch KeystrokeError.lockScreenDismissed {
            statusMessage = "Skipped: lock screen dismissed mid-injection."
            logUnlock("SKIPPED: lockScreenDismissed mid-injection")
            return false
        } catch {
            statusMessage = "Injection failed: \(error.localizedDescription)"
            logUnlock("FAILED: \(error.localizedDescription)")
            return false
        }
    }
}

//
//  FingerprintUnlockCoordinator.swift
//  glance
//
//  Coordinates Broadcom ControlVault 3/3+ AND libfprint USB fingerprint
//  unlock alongside FaceUnlockCoordinator without polling USB in a tight loop
//  while asleep, preventing USB/BCM58200 wedges while keeping Glance's
//  loginwindow-only CGEvent injection and Places/Session security gates intact.
//  Readers that detect the finger themselves (Betterlife) listen for as long as
//  the Mac is locked and can wake the display, like Touch ID.
//

import Foundation
import AppKit
import CoreGraphics
import IOKit.ps
import IOKit.pwr_mgt
import Observation

@Observable
@MainActor
final class FingerprintUnlockCoordinator {
    private let pocController: POCController
    private let placesMonitor: PlacesMonitor
    private let lockMonitor: LockMonitor

    var isEnabled: Bool {
        didSet {
            GlanceSettings.shared.isFingerprintUnlockEnabled = isEnabled
            if isEnabled {
                evaluateTrigger()
            } else {
                disarm()
            }
        }
    }

    private(set) var statusMessage: String = "Idle"
    private(set) var isListening: Bool = false

    private var verifyTask: Task<Void, Never>?
    private var generation: Int = 0
    /// True while Settings is enrolling or testing a finger, which needs the reader for itself.
    private(set) var isSettingsUIPaused: Bool = false
    /// Set while the password is being typed: the wake events it causes must not restart the listen cycle.
    private var isUnlocking: Bool = false
    private var lastArmedAt: ContinuousClock.Instant?
    private let rearmDebounce: Duration = .seconds(2)
    /// How long to keep listening on battery after a lock or wake. No limit on AC power.
    private static let batteryListenLimit: Duration = .seconds(10 * 60)

    init(pocController: POCController, placesMonitor: PlacesMonitor, lockMonitor: LockMonitor) {
        self.pocController = pocController
        self.placesMonitor = placesMonitor
        self.lockMonitor = lockMonitor
        self.isEnabled = GlanceSettings.shared.isFingerprintUnlockEnabled
        _ = FingerprintPolicy.shared // records the login that started this session
        observeLockEvents()
        observePlacesGate()
    }

    /// Readers that detect the finger themselves can wait for as long as the Mac is locked. The others keep the short
    /// window, because constant polling can wedge them.
    private var canListenContinuously: Bool {
        let profiles = FingerprintEngine.shared.activeProfiles()
        return !profiles.isEmpty && profiles.allSatisfy { ($0.driver ?? "").hasPrefix("betterlife347d") }
    }

    private nonisolated static func isOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (source as String) == "Battery Power"
    }

    func setSettingsSessionActive(_ active: Bool) {
        isSettingsUIPaused = active
        if active {
            disarm()
        } else {
            evaluateTrigger()
        }
    }

    private func observePlacesGate() {
        withObservationTracking {
            _ = placesMonitor.allowsUnlock
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observePlacesGate()
                if !self.placesMonitor.allowsUnlock {
                    self.disarm()
                } else {
                    self.evaluateTrigger()
                }
            }
        }
    }

    private func observeLockEvents() {
        withObservationTracking {
            _ = lockMonitor.isScreenLocked
            _ = lockMonitor.wakeEventCount
            _ = lockMonitor.isSleeping
            _ = lockMonitor.eventCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeLockEvents()
                // Wait briefly for CGSession lock state to settle on wake/lock
                try? await Task.sleep(nanoseconds: 120_000_000)
                if !LockMonitor.isScreenActuallyLocked(),
                   (self.lockMonitor.lastEvent == .screenLocked || self.lockMonitor.lastEvent == .wake) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                } else if LockMonitor.isScreenActuallyLocked(), self.lockMonitor.lastEvent == .screenUnlocked {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                self.recordPasswordUnlockIfNeeded()
                self.evaluateTrigger()
            }
        }
    }

    /// Any unlock that Glance did not type itself is the owner entering the password. The notification can be forged, so the
    /// session has to agree that the screen is unlocked.
    private func recordPasswordUnlockIfNeeded() {
        guard lockMonitor.lastEvent == .screenUnlocked,
              !pocController.didInjectRecently,
              !LockMonitor.isScreenActuallyLocked() else { return }
        FingerprintPolicy.shared.recordPassword()
    }

    private func evaluateTrigger() {
        guard isEnabled,
              !isSettingsUIPaused,
              !lockMonitor.isSleeping,
              LockMonitor.isScreenActuallyLocked(),
              placesMonitor.allowsUnlock,
              SecureCredentialManager.isSessionUnlocked,
              SecureCredentialManager.hasStoredPassword(),
              FingerprintEngine.shared.hasActiveProfiles() else {
            if !LockMonitor.isScreenActuallyLocked() || lockMonitor.isSleeping || !isEnabled || isSettingsUIPaused {
                disarm()
            }
            return
        }

        if isUnlocking { return }
        if isListening && canListenContinuously {
            // A wake can rebuild the lock screen above the indicator.
            FingerprintIndicator.shared.show(.lockScreen)
            return
        }

        // Collapse rapid wake notifications into one arm cycle
        if let lastArmedAt, ContinuousClock.now - lastArmedAt < rearmDebounce, isListening {
            return
        }

        switch lockMonitor.lastEvent {
        case .screenLocked, .wake:
            startListenCycle()
        case .screenUnlocked, .willSleep, nil:
            break
        }
    }

    private func disarm() {
        generation &+= 1
        verifyTask?.cancel()
        verifyTask = nil
        if isListening {
            FingerprintEngine.shared.cancel()
            isListening = false
        }
        FingerprintIndicator.shared.hide(.lockScreen)
        statusMessage = "Idle"
    }

    private func startListenCycle() {
        verifyTask?.cancel()
        generation &+= 1
        let myGen = generation
        lastArmedAt = .now
        isListening = true
        statusMessage = "Touch fingerprint sensor to unlock…"
        FingerprintIndicator.shared.show(.lockScreen)
        FingerprintIndicator.shared.update(FingerprintPolicy.shared.blockReason == nil ? .waiting : .passwordRequired)

        verifyTask = Task { [weak self] in
            guard let self else { return }
            // Without this, macOS may slow a background app down while the display is off.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for a fingerprint")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                if self.generation == myGen {
                    self.isListening = false
                    FingerprintIndicator.shared.stopWaiting()
                }
            }
            await self.listen(generation: myGen)
        }
    }

    private func isCurrent(_ myGen: Int) -> Bool {
        myGen == generation
            && !Task.isCancelled
            && !isSettingsUIPaused
            && !lockMonitor.isSleeping
            && isEnabled
            && placesMonitor.allowsUnlock
            && SecureCredentialManager.isSessionUnlocked
            && LockMonitor.isScreenActuallyLocked()
    }

    private func listen(generation myGen: Int) async {
        let continuous = canListenContinuously
        let startedAt = ContinuousClock.now
        var scans = 0
        var readerErrors = 0
        var failedUnlocks = 0

        while isCurrent(myGen) {
            if let message = FingerprintPolicy.shared.blockMessage {
                statusMessage = message
                if scans > 0 {
                    // Let the last wrong finger be seen first.
                    try? await Task.sleep(for: .milliseconds(900))
                    guard isCurrent(myGen) else { return }
                }
                FingerprintIndicator.shared.update(.passwordRequired)
                return
            }
            if continuous, Self.isOnBattery(), ContinuousClock.now - startedAt > Self.batteryListenLimit {
                statusMessage = "Waiting for next wake"
                return
            }

            let outcome = await FingerprintEngine.shared.verify(timeoutSeconds: continuous ? 110 : 25)
            guard isCurrent(myGen) else { return }

            switch outcome {
            case .matched:
                FingerprintPolicy.shared.recordMatch()
                FingerprintIndicator.shared.update(.matched)
                if await unlock(generation: myGen) {
                    FingerprintIndicator.shared.finish()
                    return
                }
                failedUnlocks += 1
                FingerprintIndicator.shared.update(.passwordRequired)
                // The finger is right but the password is not accepted: stop instead of locking the account.
                if !continuous || failedUnlocks >= 2 { return }
                try? await Task.sleep(for: .seconds(3))
                if isCurrent(myGen) { FingerprintIndicator.shared.update(.waiting) }

            case .noMatch, .badRead:
                if case .noMatch = outcome {
                    FingerprintPolicy.shared.recordFailure()
                    FingerprintIndicator.shared.update(.wrongFinger)
                } else {
                    FingerprintIndicator.shared.update(.unclear)
                }
                scans += 1
                if !continuous && scans >= 3 {
                    statusMessage = "Not recognized (wake screen or enter password)"
                    return
                }
                statusMessage = "Not recognized — try again"
                try? await Task.sleep(for: .milliseconds(continuous ? 150 : 350))

            case .timeout:
                if !continuous {
                    // Cleanly stop rather than looping USB while display sleeps
                    statusMessage = "Waiting for next wake"
                    return
                }
                readerErrors = 0

            case .unavailable(let err):
                statusMessage = err
                readerErrors += 1
                if !continuous || readerErrors >= 5 { return }
                try? await Task.sleep(for: .seconds(readerErrors))
            }
        }
    }

    /// Wakes the display if needed and types the password. Returns whether the Mac is unlocked.
    private func unlock(generation myGen: Int) async -> Bool {
        isUnlocking = true
        defer { isUnlocking = false }
        statusMessage = "Fingerprint matched — unlocking…"

        let displayWasAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        if displayWasAsleep {
            var assertion = IOPMAssertionID(0)
            IOPMAssertionDeclareUserActivity("Glance fingerprint" as CFString, kIOPMUserActiveLocal, &assertion)
            // loginwindow needs a moment before its password field takes keys
            try? await Task.sleep(for: .milliseconds(900))
        }

        UnlockSound.armIfEnabled()
        if GlanceSettings.shared.hapticFeedbackEnabled {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }

        // One retry, only for a display that was still waking up when the first keys were sent.
        for attempt in 1...(displayWasAsleep ? 2 : 1) {
            if attempt > 1 {
                try? await Task.sleep(for: .milliseconds(1200))
                guard isCurrent(myGen) else { return !LockMonitor.isScreenActuallyLocked() }
            }
            guard await pocController.injectStoredPassword(requireAuthoritativeLock: true) else { break }
            for _ in 0..<20 {
                if !LockMonitor.isScreenActuallyLocked() {
                    // The indicator already shows the match.
                    if GlanceSettings.shared.showUnlockAnimation, !FingerprintIndicator.shared.isEnabled {
                        NotchOverlayController.shared.finish(success: true)
                    }
                    statusMessage = "Unlocked via fingerprint"
                    return true
                }
                // Not cancellable on purpose: the unlock itself cancels the listen task.
                await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
            }
        }
        UnlockSound.disarm()
        statusMessage = "Unlock skipped or cancelled"
        return false
    }
}

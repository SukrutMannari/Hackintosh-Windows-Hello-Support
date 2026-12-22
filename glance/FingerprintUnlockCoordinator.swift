//
//  FingerprintUnlockCoordinator.swift
//  glance
//
//  Coordinates Broadcom ControlVault 3/3+ AND libfprint USB fingerprint
//  unlock alongside FaceUnlockCoordinator without polling USB in a tight loop
//  loop while asleep, preventing USB/BCM58200 wedges while keeping Glance's
//  loginwindow-only CGEvent injection and Places/Session security gates intact.
//

import Foundation
import AppKit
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
    private var isSettingsUIPaused: Bool = false
    private var lastArmedAt: ContinuousClock.Instant?
    private let rearmDebounce: Duration = .seconds(2)

    init(pocController: POCController, placesMonitor: PlacesMonitor, lockMonitor: LockMonitor) {
        self.pocController = pocController
        self.placesMonitor = placesMonitor
        self.lockMonitor = lockMonitor
        self.isEnabled = GlanceSettings.shared.isFingerprintUnlockEnabled
        observeLockEvents()
        observePlacesGate()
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
                }
                self.evaluateTrigger()
            }
        }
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

        // Collapse rapid wake notifications into one arm cycle
        if let lastArmedAt, ContinuousClock.now - lastArmedAt < rearmDebounce, isListening {
            return
        }

        switch lockMonitor.lastEvent {
        case .screenLocked, .wake:
            startBoundedListenCycle()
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
        statusMessage = "Idle"
    }

    private func startBoundedListenCycle() {
        verifyTask?.cancel()
        generation &+= 1
        let myGen = generation
        lastArmedAt = .now
        isListening = true
        statusMessage = "Touch fingerprint sensor to unlock…"

        verifyTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == myGen {
                    self.isListening = false
                }
            }

            // Bounded to at most 3 non-match retries per lock/wake window; never infinite-polls USB
            for attempt in 1...3 {
                guard myGen == self.generation,
                      !Task.isCancelled,
                      !self.isSettingsUIPaused,
                      !self.lockMonitor.isSleeping,
                      self.isEnabled,
                      self.placesMonitor.allowsUnlock,
                      SecureCredentialManager.isSessionUnlocked,
                      LockMonitor.isScreenActuallyLocked() else {
                    return
                }

                let outcome = await FingerprintEngine.shared.verify(timeoutSeconds: 25)
                guard myGen == self.generation, !Task.isCancelled else { return }

                switch outcome {
                case .matched:
                    self.statusMessage = "Fingerprint matched — unlocking…"
                    UnlockSound.armIfEnabled()
                    if GlanceSettings.shared.hapticFeedbackEnabled {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    let ok = await self.pocController.injectStoredPassword(requireAuthoritativeLock: true)
                    if ok {
                        if GlanceSettings.shared.showUnlockAnimation {
                            NotchOverlayController.shared.finish(success: true)
                        }
                        self.statusMessage = "Unlocked via fingerprint"
                        return
                    } else {
                        UnlockSound.disarm()
                        self.statusMessage = "Unlock skipped or cancelled"
                        return
                    }

                case .noMatch:
                    if attempt < 3 {
                        self.statusMessage = "Not recognized — try again"
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                    self.statusMessage = "Not recognized (wake screen or enter password)"
                    return

                case .timeout:
                    // Cleanly stop rather than looping USB while display sleeps
                    self.statusMessage = "Waiting for next wake"
                    return

                case .unavailable(let err):
                    self.statusMessage = err
                    return
                }
            }
        }
    }
}

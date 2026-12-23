//
//  SystemPromptCoordinator.swift
//  glance
//
//  Lets an enrolled finger answer macOS windows that ask for the Mac password (administrator approval, saved passwords in
//  Safari, Firefox or Chrome, the Passwords app). The sensor is used only while such a window has the keyboard.
//

import Foundation
import Observation

@Observable
@MainActor
final class SystemPromptCoordinator {
    @ObservationIgnored private let pocController: POCController
    @ObservationIgnored private let placesMonitor: PlacesMonitor
    @ObservationIgnored private let lockScreen: FingerprintUnlockCoordinator

    var isEnabled: Bool {
        didSet {
            GlanceSettings.shared.isSystemPromptUnlockEnabled = isEnabled
            isEnabled ? start() : stop()
        }
    }

    private static let pollInterval: Duration = .milliseconds(600)
    private static let maxWrongFingersPerPrompt = 3

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var lastLoggedLine = ""
    @ObservationIgnored private var isScanning = false
    /// Owner of the focused password field, already refused: not checked again until another field gets the keyboard.
    @ObservationIgnored private var refusedPID: pid_t?

    init(pocController: POCController, placesMonitor: PlacesMonitor, lockScreen: FingerprintUnlockCoordinator) {
        self.pocController = pocController
        self.placesMonitor = placesMonitor
        self.lockScreen = lockScreen
        isEnabled = GlanceSettings.shared.isSystemPromptUnlockEnabled
        if isEnabled { start() }
    }

    private func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval, tolerance: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                // Almost always nil: one cheap call per tick while no password field has the keyboard.
                guard let pid = SystemPromptIdentity.secureInputPID() else {
                    self.lastLoggedLine = ""
                    self.refusedPID = nil
                    continue
                }
                if pid != self.refusedPID { await self.handlePrompt(pid) }
            }
        }
    }

    private func stop() {
        pollTask?.cancel()
        pollTask = nil
        if isScanning { FingerprintEngine.shared.cancel() }
    }

    private var canListen: Bool {
        isEnabled
            && !Task.isCancelled
            && !lockScreen.isSettingsUIPaused
            && !LockMonitor.isScreenActuallyLocked()
            && placesMonitor.allowsUnlock
            && SecureCredentialManager.isSessionUnlocked
            && SecureCredentialManager.hasStoredPassword()
            && FingerprintEngine.shared.hasActiveProfiles()
            && FingerprintPolicy.shared.blockReason == nil
    }

    /// Handles one password window until it closes, is answered, or refuses too many fingers.
    private func handlePrompt(_ pid: pid_t) async {
        guard canListen else { return }

        let verdict = await Task.detached(priority: .userInitiated) { SystemPromptIdentity.evaluate(pid) }.value
        guard case .eligible(let owner) = verdict else {
            if case .refused(let reason) = verdict {
                log("ignored: \(reason)")
                if reason.hasPrefix(SystemPromptIdentity.passwordsApp) {
                    // Its window may still be opening, or lock itself later.
                    try? await Task.sleep(for: .seconds(1))
                } else {
                    refusedPID = pid
                }
            }
            return
        }
        log("listening: \(owner)")
        let indicator = FingerprintIndicator.shared
        indicator.show(.prompt(pid))
        defer { indicator.hide(.prompt(pid)) }

        var wrongFingers = 0
        while canListen, SystemPromptIdentity.secureInputPID() == pid {
            let outcome = await verifyWhilePromptIsOpen(pid)
            guard canListen, SystemPromptIdentity.secureInputPID() == pid else { return }

            switch outcome {
            case .matched:
                FingerprintPolicy.shared.recordMatch()
                indicator.update(.matched)
                let filled = await pocController.fillSystemPrompt(pid: pid)
                log(filled ? "filled: \(owner)" : "not filled: \(owner)")
                if filled { indicator.finish() } else { indicator.update(.passwordRequired) }
                try? await Task.sleep(for: .milliseconds(1500))
                return
            case .noMatch:
                FingerprintPolicy.shared.recordFailure()
                wrongFingers += 1
                indicator.update(.wrongFinger)
                if wrongFingers >= Self.maxWrongFingersPerPrompt || FingerprintPolicy.shared.blockReason != nil {
                    log("too many wrong fingers: \(owner)")
                    try? await Task.sleep(for: .milliseconds(900))
                    indicator.update(.passwordRequired)
                    await waitUntilPromptCloses(pid)
                    return
                }
                try? await Task.sleep(for: .milliseconds(350))
            case .badRead, .timeout:
                if case .badRead = outcome { indicator.update(.unclear) }
                try? await Task.sleep(for: .milliseconds(200))
            case .unavailable(let message):
                log("reader: \(message)")
                try? await Task.sleep(for: .seconds(1))
                return
            }
        }
    }

    /// Frees the reader as soon as the window is gone, instead of at the end of the timeout.
    private func verifyWhilePromptIsOpen(_ pid: pid_t) async -> FingerprintVerifyResult {
        let watcher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
                if SystemPromptIdentity.secureInputPID() != pid {
                    // On the lock screen the reader already belongs to FingerprintUnlockCoordinator.
                    if !LockMonitor.isScreenActuallyLocked() { FingerprintEngine.shared.cancel() }
                    return
                }
            }
        }
        isScanning = true
        defer {
            isScanning = false
            watcher.cancel()
        }
        return await FingerprintEngine.shared.verify(timeoutSeconds: 60)
    }

    private func waitUntilPromptCloses(_ pid: pid_t) async {
        while !Task.isCancelled, SystemPromptIdentity.secureInputPID() == pid {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Log

    /// ~/Library/Logs/Glance/prompts.log: which macOS process asked and what happened, never any secret.
    private func log(_ line: String) {
        guard line != lastLoggedLine else { return }
        lastLoggedLine = line
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Glance")
        let url = directory.appendingPathComponent("prompts.log")
        guard let data = "[\(Date())] \(line)\n".data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), size > 200_000 { try? handle.truncate(atOffset: 0) }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

//
//  FingerprintPolicy.swift
//  glance
//
//  Touch ID-style limits: the Mac password is needed again after a restart, after five wrong fingers, or when it has not
//  been typed for 48 hours.
//

import Foundation

/// Pure rules, no I/O.
nonisolated struct FingerprintLockout: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case tooManyFailures
        case passwordExpired
        case restarted
    }

    static let maxFailures = 5
    static let passwordLifetime: TimeInterval = 48 * 60 * 60
    /// A stored date further ahead than this means the clock was moved; don't let it extend the limit.
    static let clockTolerance: TimeInterval = 5 * 60

    var failures = 0
    var lastPasswordEntry: Date?

    func blockReason(now: Date, bootTime: Date) -> Reason? {
        if failures >= Self.maxFailures { return .tooManyFailures }
        guard let lastPasswordEntry, lastPasswordEntry >= bootTime else { return .restarted }
        let age = now.timeIntervalSince(lastPasswordEntry)
        if age >= Self.passwordLifetime || age < -Self.clockTolerance { return .passwordExpired }
        return nil
    }

    mutating func recordFailure() {
        failures = min(failures + 1, Self.maxFailures)
    }

    mutating func recordMatch() {
        failures = 0
    }

    mutating func recordPassword(at date: Date) {
        failures = 0
        lastPasswordEntry = date
    }
}

/// Persisted lockout state, shared by the lock screen and system password windows.
@MainActor
final class FingerprintPolicy {
    static let shared = FingerprintPolicy()

    private static let failuresKey = "FingerprintPolicy.failures"
    private static let lastPasswordKey = "FingerprintPolicy.lastPasswordEntry"

    private let defaults = UserDefaults.standard
    private var state: FingerprintLockout {
        didSet { save() }
    }

    private init() {
        state = FingerprintLockout(
            failures: defaults.integer(forKey: Self.failuresKey),
            lastPasswordEntry: defaults.object(forKey: Self.lastPasswordKey) as? Date
        )
        // Glance starting inside an unlocked session means that the owner has logged in since the last restart.
        if !LockMonitor.isScreenActuallyLocked(),
           (state.lastPasswordEntry ?? .distantPast) < Self.bootTime() {
            state.recordPassword(at: Date())
            save() // observers don't run inside init
        }
    }

    private func save() {
        defaults.set(state.failures, forKey: Self.failuresKey)
        defaults.set(state.lastPasswordEntry, forKey: Self.lastPasswordKey)
    }

    var blockReason: FingerprintLockout.Reason? {
        state.blockReason(now: Date(), bootTime: Self.bootTime())
    }

    /// Shown in Settings; nil while fingerprints are accepted.
    var blockMessage: String? {
        switch blockReason {
        case .tooManyFailures: return "Paused after 5 wrong fingers. Unlock your Mac once with your password."
        case .passwordExpired: return "Your password is needed every 48 hours. Unlock your Mac once with it."
        case .restarted: return "Your password is needed after a restart. Unlock your Mac once with it."
        case nil: return nil
        }
    }

    func recordFailure() { state.recordFailure() }
    func recordMatch() { state.recordMatch() }
    func recordPassword() { state.recordPassword(at: Date()) }

    nonisolated static func bootTime() -> Date {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var value = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctl(&mib, 2, &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(value.tv_sec))
    }
}

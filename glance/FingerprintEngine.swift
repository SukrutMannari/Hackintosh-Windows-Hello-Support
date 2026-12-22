//
//  FingerprintEngine.swift
//  glance
//
//  Native Swift bridge to hardened static `cvfp_tool` for Broadcom
//  ControlVault 3/3+ (0a5c:5840-5845) fingerprint enrollment, verification,
//  and multi-vendor USB fingerprint detection.
//

import Foundation
import os

nonisolated enum FingerprintVerifyResult: Sendable {
    case matched(handle: UInt32)
    case noMatch
    case timeout
    case unavailable(String)
}

nonisolated struct FingerprintProfile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var vid: String
    var pid: String
    var handle: UInt32
    var templateId: String
    var stages: Int
    var enabled: Bool
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, name, vid, pid, handle, templateId, stages, enabled, createdAt
    }

    init(
        id: String,
        name: String,
        vid: String = "0a5c",
        pid: String = "5843",
        handle: UInt32,
        templateId: String,
        stages: Int = 12,
        enabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.vid = vid
        self.pid = pid
        self.handle = handle
        self.templateId = templateId
        self.stages = stages
        self.enabled = enabled
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Fingerprint"
        vid = try c.decodeIfPresent(String.self, forKey: .vid) ?? "0a5c"
        pid = try c.decodeIfPresent(String.self, forKey: .pid) ?? "5843"
        handle = try c.decodeIfPresent(UInt32.self, forKey: .handle) ?? 0
        templateId = try c.decodeIfPresent(String.self, forKey: .templateId) ?? ""
        stages = try c.decodeIfPresent(Int.self, forKey: .stages) ?? 12
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

nonisolated struct FingerprintStoreFile: Codable, Sendable {
    var version: Int
    var profiles: [FingerprintProfile]
}

nonisolated struct USBFingerprintRecommended: Codable, Hashable, Sendable {
    let vid: String
    let pid: String
    let portPath: String
    let product: String
    let family: String
    let status: String
    let claimable: Bool
}

nonisolated struct USBFingerprintDevice: Identifiable, Codable, Hashable, Sendable {
    let vid: String
    let pid: String
    let bus: Int
    let address: Int
    let portPath: String
    let manufacturer: String
    let product: String
    let family: String
    let status: String
    let supported: Bool
    let claimable: Bool
    let reason: String

    var id: String { "\(vid):\(pid)-\(portPath)-\(bus)-\(address)" }
}

nonisolated struct USBFingerprintScanReport: Codable, Sendable {
    let summary: String
    let diagNote: String
    let supportedCount: Int
    let unsupportedCount: Int
    let recommended: USBFingerprintRecommended?
    let devices: [USBFingerprintDevice]
}

nonisolated struct FingerprintEnrollEvent: Codable, Sendable {
    let event: String
    let step: Int
    let target: Int
    let vid: String?
    let pid: String?
    let handle: UInt32?
    let templateId: String?
    let message: String
}

private nonisolated struct LegacyControlVaultFile: Codable {
    struct Item: Codable {
        let handle: UInt32?
        let id: String?
        let stages: Int?
        let name: String?
    }
    let templates: [Item]
}

private nonisolated final class EnrollStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var chunkBuffer = Data()
    private var finalCompletedEvent: FingerprintEnrollEvent?
    private var lastErrorMsg = "Enrollment stopped."

    func append(_ data: Data) -> [FingerprintEnrollEvent] {
        lock.lock()
        defer { lock.unlock() }
        chunkBuffer.append(data)
        var events: [FingerprintEnrollEvent] = []
        while let nl = chunkBuffer.firstIndex(of: 0x0A) {
            let lineData = chunkBuffer.subdata(in: chunkBuffer.startIndex..<nl)
            chunkBuffer.removeSubrange(chunkBuffer.startIndex...nl)
            if let evt = try? JSONDecoder().decode(FingerprintEnrollEvent.self, from: lineData) {
                if evt.event == "complete" {
                    finalCompletedEvent = evt
                } else if evt.event == "error" {
                    lastErrorMsg = evt.message
                }
                events.append(evt)
            }
        }
        return events
    }

    func snapshot() -> (completed: FingerprintEnrollEvent?, errorMsg: String) {
        lock.lock()
        defer { lock.unlock() }
        return (finalCompletedEvent, lastErrorMsg)
    }
}

nonisolated final class FingerprintEngine: @unchecked Sendable {
    nonisolated static let shared = FingerprintEngine()
    nonisolated static let profilesDidChangeNotification = Notification.Name("com.sukrutmannari.glance.fingerprintProfilesDidChange")
    private nonisolated static let logger = Logger(subsystem: "com.sukrutmannari.glance", category: "FingerprintEngine")

    private nonisolated let processLock = NSLock()
    private nonisolated(unsafe) var activeProcess: Process?
    private nonisolated(unsafe) var cancelledCurrent = false

    // MARK: - Paths

    nonisolated static func resolvedBinaryPath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("MacFaceID/cvfp_tool").path)
        }
        candidates.append("/Applications/Glance.app/Contents/Resources/MacFaceID/cvfp_tool")
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/cvfp_tool").path)
        candidates.append("/usr/local/libexec/glance/cvfp_tool")

        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated static func resolvedPAMInstallScriptPath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("MacFaceID/pam/install_cvfp_pam.sh").path)
        }
        candidates.append("/Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh")
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/pam/install_cvfp_pam.sh").path)
        for path in candidates where fm.fileExists(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated func storeDirectoryURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/Glance/fingerprints", isDirectory: true)
    }

    nonisolated func storeFileURL(username: String = NSUserName()) -> URL {
        let safeUser = sanitizeUsername(username)
        return storeDirectoryURL().appendingPathComponent("\(safeUser).json")
    }

    nonisolated private func sanitizeUsername(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(raw.unicodeScalars.filter { allowed.contains($0) })
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "default"
        }
        return cleaned
    }

    // MARK: - Secure Store Management (0700 / 0600)

    nonisolated private func ensureSecureStoreDirectories() {
        let fm = FileManager.default
        let appSupportGlance = storeDirectoryURL().deletingLastPathComponent()
        let fpDir = storeDirectoryURL()
        try? fm.createDirectory(at: appSupportGlance, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupportGlance.path)
        try? fm.createDirectory(at: fpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fpDir.path)
    }

    nonisolated func profiles(username: String = NSUserName()) -> [FingerprintProfile] {
        let url = storeFileURL(username: username)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            // Enforce strict 0600 even on pre-existing user store files
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(FingerprintStoreFile.self, from: data) {
                return decoded.profiles
            }
            return []
        }

        // One-time migration from legacy ControlVaultFP / ~/.cvfp_template_id if present
        let migrated = migrateLegacyProfiles(username: username)
        if !migrated.isEmpty {
            saveProfiles(migrated, username: username)
        }
        return migrated
    }

    nonisolated private func migrateLegacyProfiles(username: String) -> [FingerprintProfile] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let legacyJsonURL = home.appendingPathComponent("Library/Application Support/ControlVaultFP/mac_template.json")
        if let data = try? Data(contentsOf: legacyJsonURL),
           let legacy = try? JSONDecoder().decode(LegacyControlVaultFile.self, from: data) {
            var out: [FingerprintProfile] = []
            for (idx, item) in legacy.templates.enumerated() {
                let h = item.handle ?? 0
                let tid = item.id ?? ""
                if h > 0 || tid.count == 40 {
                    out.append(FingerprintProfile(
                        id: "migrated_\(idx + 1)",
                        name: (item.name?.isEmpty == false ? item.name! : "Finger \(idx + 1)"),
                        vid: "0a5c",
                        pid: "5843",
                        handle: h,
                        templateId: tid,
                        stages: item.stages ?? 12,
                        enabled: true
                    ))
                }
            }
            if !out.isEmpty { return out }
        }

        let rawURL = home.appendingPathComponent(".cvfp_template_id")
        if let raw = try? Data(contentsOf: rawURL), raw.count == 20 {
            let hex = raw.map { String(format: "%02x", $0) }.joined()
            return [FingerprintProfile(
                id: "migrated_raw",
                name: "Finger 1",
                vid: "0a5c",
                pid: "5843",
                handle: 0,
                templateId: hex,
                stages: 12,
                enabled: true
            )]
        }

        _ = username
        return []
    }

    nonisolated private func saveProfiles(_ list: [FingerprintProfile], username: String) {
        ensureSecureStoreDirectories()
        let url = storeFileURL(username: username)
        let tmp = url.appendingPathExtension("tmp")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(FingerprintStoreFile(version: 1, profiles: list)) else { return }

        let fm = FileManager.default
        if fm.fileExists(atPath: tmp.path) {
            try? fm.removeItem(at: tmp)
        }
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try? fm.replaceItemAt(url, withItemAt: tmp)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
        }
    }

    nonisolated func activeProfiles(username: String = NSUserName()) -> [FingerprintProfile] {
        profiles(username: username).filter { $0.enabled && ($0.handle > 0 || $0.templateId.count == 40) }
    }

    nonisolated func hasActiveProfiles(username: String = NSUserName()) -> Bool {
        !activeProfiles(username: username).isEmpty
    }

    nonisolated func setProfileEnabled(_ enabled: Bool, id: String, username: String = NSUserName()) {
        var list = profiles(username: username)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].enabled = enabled
        saveProfiles(list, username: username)
    }

    nonisolated func renameProfile(id: String, name: String, username: String = NSUserName()) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = profiles(username: username)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].name = trimmed
        saveProfiles(list, username: username)
    }

    nonisolated func deleteProfile(id: String, username: String = NSUserName()) {
        var list = profiles(username: username)
        list.removeAll { $0.id == id }
        saveProfiles(list, username: username)
    }

    nonisolated func deleteAll(username: String = NSUserName()) {
        cancel()
        let url = storeFileURL(username: username)
        try? FileManager.default.removeItem(at: url)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
        }
    }

    // MARK: - PAM Status

    nonisolated static func isPAMModuleEnabled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: "/usr/local/lib/pam/pam_cvfp.so"),
              fm.isExecutableFile(atPath: "/usr/local/libexec/glance/cvfp_tool"),
              let contents = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8) else {
            return false
        }
        return contents.contains("pam_cvfp.so")
    }

    nonisolated static func isPAMStoreSynced(username: String = NSUserName()) -> Bool {
        let path = "/Library/Application Support/Glance/pam_fp/\(username).json"
        return FileManager.default.fileExists(atPath: path)
    }

    // MARK: - USB Hardware Scanner

    nonisolated static func scanUSBReaders() -> USBFingerprintScanReport? {
        guard let bin = resolvedBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["scan", "--json"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return try? JSONDecoder().decode(USBFingerprintScanReport.self, from: data)
    }

    nonisolated static func scanUSBReadersTextReport() -> String? {
        guard let bin = resolvedBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["scan"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = out
        do {
            try proc.run()
        } catch {
            return nil
        }
        proc.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    // MARK: - Verification / Enrollment

    nonisolated func cancel() {
        processLock.lock()
        cancelledCurrent = true
        let proc = activeProcess
        processLock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    nonisolated func resetHardwareState() -> Bool {
        guard let bin = Self.resolvedBinaryPath() else { return false }
        cancel()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["enroll", "--reset", "--json"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    nonisolated func enroll(
        name: String,
        username: String = NSUserName(),
        onEvent: @escaping @MainActor @Sendable (FingerprintEnrollEvent) -> Void,
        onComplete: @escaping @MainActor @Sendable (Bool, String) -> Void
    ) {
        guard let bin = Self.resolvedBinaryPath() else {
            Task { @MainActor in onComplete(false, "Bundled cvfp_tool verifier missing.") }
            return
        }
        cancel()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["enroll", "--json"]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        processLock.lock()
        activeProcess = proc
        cancelledCurrent = false
        processLock.unlock()

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = trimmedName.isEmpty ? "Finger \(profiles(username: username).count + 1)" : trimmedName

        let streamState = EnrollStreamState()

        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty { return }
            let parsed = streamState.append(data)
            for evt in parsed {
                Task { @MainActor in
                    onEvent(evt)
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            pipe.fileHandleForReading.readabilityHandler = nil
            self?.processLock.lock()
            if self?.activeProcess === p {
                self?.activeProcess = nil
            }
            let wasCancelled = self?.cancelledCurrent ?? false
            self?.processLock.unlock()

            let snap = streamState.snapshot()
            if p.terminationStatus == 0, let evt = snap.completed {
                let h = evt.handle ?? 0
                let tid = evt.templateId ?? ""
                if h > 0 || tid.count == 40 {
                    var current = self?.profiles(username: username) ?? []
                    current.removeAll { existing in
                        (h > 0 && existing.handle == h) || (!tid.isEmpty && existing.templateId == tid)
                    }
                    let added = FingerprintProfile(
                        id: "fp_\(UUID().uuidString.lowercased().prefix(8))",
                        name: profileName,
                        vid: evt.vid ?? "0a5c",
                        pid: evt.pid ?? "5843",
                        handle: h,
                        templateId: tid,
                        stages: max(1, evt.step),
                        enabled: true
                    )
                    current.append(added)
                    self?.saveProfiles(current, username: username)
                    Task { @MainActor in
                        onComplete(true, "Enrolled \"\(profileName)\".")
                    }
                    return
                }
            }

            let msg = wasCancelled ? "Enrollment cancelled." : snap.errorMsg
            Task { @MainActor in
                onComplete(false, msg)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try proc.run()
            } catch {
                let errMsg = error.localizedDescription
                Task { @MainActor in
                    onComplete(false, errMsg)
                }
            }
        }
    }

    nonisolated func verify(timeoutSeconds: Int = 20, username: String = NSUserName()) async -> FingerprintVerifyResult {
        guard let bin = Self.resolvedBinaryPath() else {
            return .unavailable("Bundled cvfp_tool binary missing.")
        }
        let active = activeProfiles(username: username)
        guard !active.isEmpty else {
            return .unavailable("No active enrolled fingerprint profiles.")
        }
        let storeURL = storeFileURL(username: username)
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            return .unavailable("Fingerprint store missing.")
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: bin)
                let ms = max(1000, min(120_000, timeoutSeconds * 1000))
                proc.arguments = ["verify", "--store", storeURL.path, "--timeout", "\(ms)", "--json"]

                let out = Pipe()
                proc.standardOutput = out
                proc.standardError = out

                self?.processLock.lock()
                if let prev = self?.activeProcess, prev.isRunning {
                    prev.terminate()
                }
                self?.activeProcess = proc
                self?.cancelledCurrent = false
                self?.processLock.unlock()

                do {
                    try proc.run()
                } catch {
                    self?.processLock.lock()
                    if self?.activeProcess === proc { self?.activeProcess = nil }
                    self?.processLock.unlock()
                    continuation.resume(returning: .unavailable(error.localizedDescription))
                    return
                }

                proc.waitUntilExit()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8) ?? ""

                self?.processLock.lock()
                if self?.activeProcess === proc { self?.activeProcess = nil }
                self?.processLock.unlock()

                var matchedHandle: UInt32 = 0
                var lastMsg = "ControlVault 3 reader unavailable."
                var timedOut = false

                for line in text.split(separator: "\n") {
                    if let d = String(line).data(using: .utf8),
                       let evt = try? JSONDecoder().decode(FingerprintEnrollEvent.self, from: d) {
                        if evt.event == "matched" {
                            matchedHandle = evt.handle ?? 0
                        } else if evt.event == "timeout" {
                            timedOut = true
                        } else if evt.event == "error" {
                            lastMsg = evt.message
                        }
                    }
                }

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: .matched(handle: matchedHandle))
                } else if timedOut {
                    continuation.resume(returning: .timeout)
                } else if proc.terminationStatus == 1 {
                    continuation.resume(returning: .noMatch)
                } else {
                    continuation.resume(returning: .unavailable(lastMsg))
                }
            }
        }
    }
}

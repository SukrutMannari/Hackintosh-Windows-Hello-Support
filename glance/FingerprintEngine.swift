//
//  FingerprintEngine.swift
//  glance
//
//  Native Swift bridge uniting:
//   - Hardened static `cvfp_tool` for Broadcom ControlVault 3/3+ (0a5c:5840-5845, 5864-5867)
//   - Hardened `fp_tool` + `libfprint-2.2.dylib` for ~266 USB fingerprint sensors across
//     Synaptics, Goodix MOC, ELAN, EgisTec, FPC, FocalTech, Realtek, Microarray, UPEK,
//     AuthenTec, Validity, DigitalPersona, NextBiometrics, SecuGen, and Veridicom.
//

import Foundation
import os

nonisolated enum FingerprintVerifyResult: Sendable {
    case matched(handle: UInt32)
    case noMatch
    /// The finger was not read well enough to compare it (or the scan was stopped); not a wrong finger.
    case badRead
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
    var backend: String
    var driver: String?
    var deviceId: String?
    var finger: String?

    enum CodingKeys: String, CodingKey {
        case id, name, vid, pid, handle, templateId, stages, enabled, createdAt
        case backend, driver, deviceId, finger
    }

    init(
        id: String,
        name: String,
        vid: String = "0a5c",
        pid: String = "5843",
        handle: UInt32 = 0,
        templateId: String = "",
        stages: Int = 12,
        enabled: Bool = true,
        createdAt: Date = Date(),
        backend: String = "cv3",
        driver: String? = nil,
        deviceId: String? = nil,
        finger: String? = nil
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
        self.backend = backend
        self.driver = driver
        self.deviceId = deviceId
        self.finger = finger
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Fingerprint"
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "cv3"
        driver = try c.decodeIfPresent(String.self, forKey: .driver)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        finger = try c.decodeIfPresent(String.self, forKey: .finger)
        vid = try c.decodeIfPresent(String.self, forKey: .vid) ?? (backend == "cv3" ? "0a5c" : "usb")
        pid = try c.decodeIfPresent(String.self, forKey: .pid) ?? (backend == "cv3" ? "5843" : (driver ?? "fp"))
        handle = try c.decodeIfPresent(UInt32.self, forKey: .handle) ?? 0
        templateId = try c.decodeIfPresent(String.self, forKey: .templateId) ?? ""
        stages = try c.decodeIfPresent(Int.self, forKey: .stages) ?? 12
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        if let ts = try? c.decodeIfPresent(Double.self, forKey: .createdAt) {
            createdAt = Date(timeIntervalSince1970: ts)
        } else {
            createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        }
    }
}

nonisolated struct FingerprintStoreFile: Codable, Sendable {
    var version: Int
    var backend: String?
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
    let backend: String
    let driver: String?
    let deviceId: String?

    enum CodingKeys: String, CodingKey {
        case vid, pid, portPath, product, family, status, claimable, backend, driver, deviceId
    }

    init(
        vid: String, pid: String, portPath: String, product: String, family: String,
        status: String, claimable: Bool, backend: String = "cv3", driver: String? = nil, deviceId: String? = nil
    ) {
        self.vid = vid
        self.pid = pid
        self.portPath = portPath
        self.product = product
        self.family = family
        self.status = status
        self.claimable = claimable
        self.backend = backend
        self.driver = driver
        self.deviceId = deviceId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vid = try c.decodeIfPresent(String.self, forKey: .vid) ?? "0000"
        pid = try c.decodeIfPresent(String.self, forKey: .pid) ?? "0000"
        portPath = try c.decodeIfPresent(String.self, forKey: .portPath) ?? ""
        product = try c.decodeIfPresent(String.self, forKey: .product) ?? "Fingerprint Reader"
        family = try c.decodeIfPresent(String.self, forKey: .family) ?? product
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "READY"
        claimable = try c.decodeIfPresent(Bool.self, forKey: .claimable) ?? true
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "cv3"
        driver = try c.decodeIfPresent(String.self, forKey: .driver)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
    }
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
    let backend: String
    let driver: String?
    let deviceId: String?
    let scanType: String?
    let isMoc: Bool?
    let enrollStages: Int?

    var id: String { "\(backend)-\(vid):\(pid)-\(portPath)-\(bus)-\(address)-\(driver ?? "")" }

    enum CodingKeys: String, CodingKey {
        case vid, pid, bus, address, addr, portPath, manufacturer, product, family, status, supported, claimable, reason
        case backend, driver, deviceId, scanType, isMoc, enrollStages
    }

    init(
        vid: String, pid: String, bus: Int, address: Int, portPath: String,
        manufacturer: String, product: String, family: String, status: String,
        supported: Bool, claimable: Bool, reason: String, backend: String = "cv3",
        driver: String? = nil, deviceId: String? = nil, scanType: String? = nil,
        isMoc: Bool? = nil, enrollStages: Int? = nil
    ) {
        self.vid = vid
        self.pid = pid
        self.bus = bus
        self.address = address
        self.portPath = portPath
        self.manufacturer = manufacturer
        self.product = product
        self.family = family
        self.status = status
        self.supported = supported
        self.claimable = claimable
        self.reason = reason
        self.backend = backend
        self.driver = driver
        self.deviceId = deviceId
        self.scanType = scanType
        self.isMoc = isMoc
        self.enrollStages = enrollStages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vid = try c.decodeIfPresent(String.self, forKey: .vid) ?? "0000"
        pid = try c.decodeIfPresent(String.self, forKey: .pid) ?? "0000"
        bus = try c.decodeIfPresent(Int.self, forKey: .bus) ?? 0
        address = try c.decodeIfPresent(Int.self, forKey: .address)
            ?? (try c.decodeIfPresent(Int.self, forKey: .addr) ?? 0)
        portPath = try c.decodeIfPresent(String.self, forKey: .portPath) ?? "\(bus)-\(address)"
        manufacturer = try c.decodeIfPresent(String.self, forKey: .manufacturer) ?? "Unknown"
        product = try c.decodeIfPresent(String.self, forKey: .product) ?? "Fingerprint Sensor"
        family = try c.decodeIfPresent(String.self, forKey: .family) ?? product
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "UNKNOWN"
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        claimable = try c.decodeIfPresent(Bool.self, forKey: .claimable) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "cv3"
        driver = try c.decodeIfPresent(String.self, forKey: .driver)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        scanType = try c.decodeIfPresent(String.self, forKey: .scanType)
        isMoc = try c.decodeIfPresent(Bool.self, forKey: .isMoc)
        enrollStages = try c.decodeIfPresent(Int.self, forKey: .enrollStages)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(vid, forKey: .vid)
        try c.encode(pid, forKey: .pid)
        try c.encode(bus, forKey: .bus)
        try c.encode(address, forKey: .address)
        try c.encode(portPath, forKey: .portPath)
        try c.encode(manufacturer, forKey: .manufacturer)
        try c.encode(product, forKey: .product)
        try c.encode(family, forKey: .family)
        try c.encode(status, forKey: .status)
        try c.encode(supported, forKey: .supported)
        try c.encode(claimable, forKey: .claimable)
        try c.encode(reason, forKey: .reason)
        try c.encode(backend, forKey: .backend)
        try c.encodeIfPresent(driver, forKey: .driver)
        try c.encodeIfPresent(deviceId, forKey: .deviceId)
        try c.encodeIfPresent(scanType, forKey: .scanType)
        try c.encodeIfPresent(isMoc, forKey: .isMoc)
        try c.encodeIfPresent(enrollStages, forKey: .enrollStages)
    }
}

nonisolated struct USBFingerprintScanReport: Codable, Sendable {
    let summary: String
    let diagNote: String
    let supportedCount: Int
    let unsupportedCount: Int
    let recommended: USBFingerprintRecommended?
    let devices: [USBFingerprintDevice]

    enum CodingKeys: String, CodingKey {
        case summary, diagNote, supportedCount, unsupportedCount, recommended, devices
    }

    init(
        summary: String,
        diagNote: String,
        supportedCount: Int,
        unsupportedCount: Int,
        recommended: USBFingerprintRecommended?,
        devices: [USBFingerprintDevice]
    ) {
        self.summary = summary
        self.diagNote = diagNote
        self.supportedCount = supportedCount
        self.unsupportedCount = unsupportedCount
        self.recommended = recommended
        self.devices = devices
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        diagNote = try c.decodeIfPresent(String.self, forKey: .diagNote) ?? ""
        supportedCount = try c.decodeIfPresent(Int.self, forKey: .supportedCount) ?? 0
        unsupportedCount = try c.decodeIfPresent(Int.self, forKey: .unsupportedCount) ?? 0
        recommended = try c.decodeIfPresent(USBFingerprintRecommended.self, forKey: .recommended)
        devices = try c.decodeIfPresent([USBFingerprintDevice].self, forKey: .devices) ?? []
    }
}

nonisolated struct FingerprintEnrollEvent: Sendable {
    let event: String
    let step: Int
    let target: Int
    let vid: String?
    let pid: String?
    let handle: UInt32?
    let templateId: String?
    let message: String
}

private nonisolated struct CVEnrollJSONEvent: Codable {
    let event: String
    let step: Int?
    let target: Int?
    let vid: String?
    let pid: String?
    let handle: UInt32?
    let templateId: String?
    let message: String?
}

private nonisolated struct FPEnrollJSONEvent: Codable {
    let event: String
    let stage: Int?
    let total: Int?
    let percent: Int?
    let driver: String?
    let deviceId: String?
    let scanType: String?
    let code: String?
    let message: String?
    let profile: FingerprintProfile?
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
    private var lastTotal = 12
    private var lastStep = 0
    private var finalCVEvent: FingerprintEnrollEvent?
    private var finalFPProfile: FingerprintProfile?
    private var lastErrorMsg = "Enrollment stopped."

    func append(_ data: Data, backend: String) -> [FingerprintEnrollEvent] {
        lock.lock()
        defer { lock.unlock() }
        chunkBuffer.append(data)
        var events: [FingerprintEnrollEvent] = []
        while let nl = chunkBuffer.firstIndex(of: 0x0A) {
            let lineData = chunkBuffer.subdata(in: chunkBuffer.startIndex..<nl)
            chunkBuffer.removeSubrange(chunkBuffer.startIndex...nl)

            if backend == "cv3" {
                if let raw = try? JSONDecoder().decode(CVEnrollJSONEvent.self, from: lineData) {
                    let evt = FingerprintEnrollEvent(
                        event: raw.event,
                        step: raw.step ?? lastStep,
                        target: raw.target ?? lastTotal,
                        vid: raw.vid,
                        pid: raw.pid,
                        handle: raw.handle,
                        templateId: raw.templateId,
                        message: raw.message ?? ""
                    )
                    if evt.event == "complete" {
                        finalCVEvent = evt
                    } else if evt.event == "error" {
                        lastErrorMsg = evt.message
                    }
                    events.append(evt)
                }
            } else if let raw = try? JSONDecoder().decode(FPEnrollJSONEvent.self, from: lineData) {
                switch raw.event {
                case "enroll_start":
                    lastTotal = max(1, raw.total ?? 8)
                    lastStep = 0
                    let actionWord = (raw.scanType == "swipe") ? "Swipe" : "Touch and lift"
                    events.append(FingerprintEnrollEvent(
                        event: "step",
                        step: 0,
                        target: lastTotal,
                        vid: nil,
                        pid: nil,
                        handle: nil,
                        templateId: nil,
                        message: "\(actionWord) your finger (\(raw.driver ?? "sensor"))…"
                    ))
                case "enroll_progress":
                    lastStep = raw.stage ?? (lastStep + 1)
                    if let t = raw.total, t > 0 { lastTotal = t }
                    events.append(FingerprintEnrollEvent(
                        event: "step",
                        step: lastStep,
                        target: lastTotal,
                        vid: nil,
                        pid: nil,
                        handle: nil,
                        templateId: nil,
                        message: "Capture \(lastStep)/\(lastTotal) complete — lift & place slightly shifted"
                    ))
                case "retry":
                    events.append(FingerprintEnrollEvent(
                        event: "retry",
                        step: lastStep,
                        target: lastTotal,
                        vid: nil,
                        pid: nil,
                        handle: nil,
                        templateId: nil,
                        message: raw.message ?? "Adjust finger and try again"
                    ))
                case "enrolled":
                    finalFPProfile = raw.profile
                    events.append(FingerprintEnrollEvent(
                        event: "complete",
                        step: lastTotal,
                        target: lastTotal,
                        vid: nil,
                        pid: nil,
                        handle: nil,
                        templateId: nil,
                        message: "Enrolled cleanly."
                    ))
                case "error":
                    lastErrorMsg = raw.message ?? "Enrollment error."
                    events.append(FingerprintEnrollEvent(
                        event: "error",
                        step: lastStep,
                        target: lastTotal,
                        vid: nil,
                        pid: nil,
                        handle: nil,
                        templateId: nil,
                        message: lastErrorMsg
                    ))
                default:
                    break
                }
            }
        }
        return events
    }

    func snapshot() -> (cvEvent: FingerprintEnrollEvent?, fpProfile: FingerprintProfile?, errorMsg: String) {
        lock.lock()
        defer { lock.unlock() }
        return (finalCVEvent, finalFPProfile, lastErrorMsg)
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
        resolvedToolPath(named: "cvfp_tool", extraSystemPaths: ["/usr/local/libexec/glance/cvfp_tool"])
    }

    nonisolated static func resolvedFPToolBinaryPath() -> String? {
        let fm = FileManager.default
        if let p = resolvedToolPath(named: "fp_tool", extraSystemPaths: ["/usr/local/libexec/glance/fp_tool"]) {
            let dylib = URL(fileURLWithPath: p).deletingLastPathComponent().appendingPathComponent("libfprint-2.2.dylib").path
            if fm.fileExists(atPath: dylib) {
                return p
            }
        }
        return nil
    }

    private nonisolated static func resolvedToolPath(named name: String, extraSystemPaths: [String]) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("MacFaceID/\(name)").path)
        }
        candidates.append("/Applications/Glance.app/Contents/Resources/MacFaceID/\(name)")
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/\(name)").path)
        candidates.append(contentsOf: extraSystemPaths)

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

    nonisolated func fpStoreFileURL(username: String = NSUserName()) -> URL {
        let safeUser = sanitizeUsername(username)
        return storeDirectoryURL()
            .appendingPathComponent("fprint", isDirectory: true)
            .appendingPathComponent("\(safeUser).json")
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
        let libFpDir = fpDir.appendingPathComponent("fprint", isDirectory: true)
        for d in [appSupportGlance, fpDir, libFpDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
        }
    }

    nonisolated func cv3Profiles(username: String = NSUserName()) -> [FingerprintProfile] {
        let url = storeFileURL(username: username)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(FingerprintStoreFile.self, from: data) {
                return decoded.profiles.map { p in
                    var m = p
                    m.backend = "cv3"
                    if m.driver == nil { m.driver = "cv3" }
                    return m
                }
            }
            return []
        }

        let migrated = migrateLegacyProfiles(username: username)
        if !migrated.isEmpty {
            saveCV3Profiles(migrated, username: username)
        }
        return migrated
    }

    nonisolated func libfprintProfiles(username: String = NSUserName()) -> [FingerprintProfile] {
        let url = fpStoreFileURL(username: username)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return [] }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(FingerprintStoreFile.self, from: data) else {
            return []
        }
        let safeUser = sanitizeUsername(username)
        return decoded.profiles.map { p in
            var m = p
            m.backend = "libfprint"
            if m.vid == "0a5c" { m.vid = "usb" }
            if m.pid == "5843", let drv = m.driver { m.pid = drv }
            return m
        }.filter { p in
            // Only surface records scoped cleanly to this user & libfprint driver
            (p.driver?.isEmpty == false) && (p.deviceId?.isEmpty == false) && (safeUser == sanitizeUsername(username))
        }
    }

    nonisolated func profiles(username: String = NSUserName()) -> [FingerprintProfile] {
        cv3Profiles(username: username) + libfprintProfiles(username: username)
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
                        enabled: true,
                        backend: "cv3",
                        driver: "cv3"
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
                enabled: true,
                backend: "cv3",
                driver: "cv3"
            )]
        }

        _ = username
        return []
    }

    nonisolated private func saveCV3Profiles(_ list: [FingerprintProfile], username: String) {
        ensureSecureStoreDirectories()
        let url = storeFileURL(username: username)
        let tmp = url.appendingPathExtension("tmp")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(FingerprintStoreFile(version: 1, backend: "cv3", profiles: list)) else { return }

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

    @discardableResult
    nonisolated private func runFPToolSync(_ args: [String]) -> Bool {
        guard let bin = Self.resolvedFPToolBinaryPath() else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = args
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

    nonisolated func activeCV3Profiles(username: String = NSUserName()) -> [FingerprintProfile] {
        cv3Profiles(username: username).filter { $0.enabled && ($0.handle > 0 || $0.templateId.count == 40) }
    }

    nonisolated func activeLibfprintProfiles(username: String = NSUserName()) -> [FingerprintProfile] {
        libfprintProfiles(username: username).filter { $0.enabled }
    }

    nonisolated func activeProfiles(username: String = NSUserName()) -> [FingerprintProfile] {
        activeCV3Profiles(username: username) + activeLibfprintProfiles(username: username)
    }

    nonisolated func hasActiveProfiles(username: String = NSUserName()) -> Bool {
        !activeCV3Profiles(username: username).isEmpty || !activeLibfprintProfiles(username: username).isEmpty
    }

    nonisolated func setProfileEnabled(_ enabled: Bool, id: String, username: String = NSUserName()) {
        var cvList = cv3Profiles(username: username)
        if let idx = cvList.firstIndex(where: { $0.id == id }) {
            cvList[idx].enabled = enabled
            saveCV3Profiles(cvList, username: username)
            return
        }
        let fpStore = fpStoreFileURL(username: username).path
        let safeUser = sanitizeUsername(username)
        if runFPToolSync(["set-enabled", "--user", safeUser, "--store", fpStore, "--id", id, "--enabled", enabled ? "true" : "false", "--json"]) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
            }
        }
    }

    nonisolated func renameProfile(id: String, name: String, username: String = NSUserName()) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var cvList = cv3Profiles(username: username)
        if let idx = cvList.firstIndex(where: { $0.id == id }) {
            cvList[idx].name = trimmed
            saveCV3Profiles(cvList, username: username)
            return
        }
        let fpStore = fpStoreFileURL(username: username).path
        let safeUser = sanitizeUsername(username)
        if runFPToolSync(["rename", "--user", safeUser, "--store", fpStore, "--id", id, "--name", trimmed, "--json"]) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
            }
        }
    }

    nonisolated func deleteProfile(id: String, username: String = NSUserName()) {
        var cvList = cv3Profiles(username: username)
        let before = cvList.count
        cvList.removeAll { $0.id == id }
        if cvList.count != before {
            saveCV3Profiles(cvList, username: username)
            return
        }
        let fpStore = fpStoreFileURL(username: username).path
        let safeUser = sanitizeUsername(username)
        if runFPToolSync(["delete", "--user", safeUser, "--store", fpStore, "--id", id, "--json"]) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
            }
        }
    }

    nonisolated func deleteAll(username: String = NSUserName()) {
        cancel()
        try? FileManager.default.removeItem(at: storeFileURL(username: username))
        try? FileManager.default.removeItem(at: fpStoreFileURL(username: username))
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
        }
    }

    // MARK: - PAM Status

    nonisolated static func isPAMModuleEnabled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: "/usr/local/lib/pam/pam_cvfp.so"),
              (fm.isExecutableFile(atPath: "/usr/local/libexec/glance/cvfp_tool") ||
               fm.isExecutableFile(atPath: "/usr/local/libexec/glance/fp_tool")),
              let contents = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8) else {
            return false
        }
        return contents.contains("pam_cvfp.so")
    }

    nonisolated static func isPAMStoreSynced(username: String = NSUserName()) -> Bool {
        let fm = FileManager.default
        let cvPath = "/Library/Application Support/Glance/pam_fp/\(username).json"
        let fpPath = "/Library/Application Support/Glance/pam_fp/fprint/\(username).json"
        return fm.fileExists(atPath: cvPath) || fm.fileExists(atPath: fpPath)
    }

    // MARK: - Unified USB Hardware Scanner (ControlVault 3 + libfprint)

    nonisolated private static func runJSONScan(binaryPath: String) -> USBFingerprintScanReport? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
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

    nonisolated static func scanUSBReaders() -> USBFingerprintScanReport? {
        let cvReport = resolvedBinaryPath().flatMap { runJSONScan(binaryPath: $0) }
        let fpReport = resolvedFPToolBinaryPath().flatMap { runJSONScan(binaryPath: $0) }

        if cvReport == nil && fpReport == nil { return nil }

        let fpDevices = fpReport?.devices ?? []
        let fpKeySet = Set(fpDevices.map { "\($0.vid.lowercased()):\($0.pid.lowercased())" })

        var mergedDevices: [USBFingerprintDevice] = []
        // 1. Supported CV3/3+ devices first
        if let cvDevs = cvReport?.devices {
            mergedDevices.append(contentsOf: cvDevs.filter { $0.supported })
        }
        // 2. Supported libfprint devices
        mergedDevices.append(contentsOf: fpDevices)
        // 3. Remaining truly unsupported devices (CV2, CV1, closed TLS blobs) not claimed by libfprint
        if let cvDevs = cvReport?.devices {
            for d in cvDevs where !d.supported {
                let key = "\(d.vid.lowercased()):\(d.pid.lowercased())"
                if !fpKeySet.contains(key) {
                    mergedDevices.append(d)
                }
            }
        }

        let supportedList = mergedDevices.filter { $0.supported }
        let unsupportedList = mergedDevices.filter { !$0.supported }

        var rec: USBFingerprintRecommended?
        if let first = supportedList.first(where: { $0.claimable }) ?? supportedList.first {
            rec = USBFingerprintRecommended(
                vid: first.vid,
                pid: first.pid,
                portPath: first.portPath,
                product: first.product,
                family: first.family,
                status: first.status,
                claimable: first.claimable,
                backend: first.backend,
                driver: first.driver,
                deviceId: first.deviceId
            )
        }

        let summary: String
        if let first = rec {
            let drvLabel = first.driver ?? (first.backend == "cv3" ? "ControlVault 3" : "libfprint")
            summary = "Ready: \(first.product) (\(first.vid):\(first.pid) • \(drvLabel))"
        } else if !unsupportedList.isEmpty {
            summary = "Found \(unsupportedList.count) unsupported or closed-firmware fingerprint reader(s) — failing closed."
        } else {
            summary = "No supported ControlVault 3 or libfprint USB fingerprint reader detected."
        }

        return USBFingerprintScanReport(
            summary: summary,
            diagNote: cvReport?.diagNote ?? "",
            supportedCount: supportedList.count,
            unsupportedCount: unsupportedList.count,
            recommended: rec,
            devices: mergedDevices
        )
    }

    nonisolated static func scanUSBReadersTextReport() -> String? {
        var chunks: [String] = []
        if let report = scanUSBReaders() {
            chunks.append(report.summary)
            if !report.diagNote.isEmpty {
                chunks.append("Diagnostics: \(report.diagNote)")
            }
            for d in report.devices {
                let drv = d.driver.map { " [\($0)]" } ?? ""
                chunks.append("- \(d.vid):\(d.pid)\(drv) \(d.product) | \(d.status) | \(d.reason)")
            }
        }
        return chunks.isEmpty ? nil : chunks.joined(separator: "\n")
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
        targetBackend: String? = nil,
        driver: String? = nil,
        deviceId: String? = nil,
        onEvent: @escaping @MainActor @Sendable (FingerprintEnrollEvent) -> Void,
        onComplete: @escaping @MainActor @Sendable (Bool, String) -> Void
    ) {
        let detected = Self.scanUSBReaders()?.recommended
        let backend = targetBackend ?? detected?.backend ?? "cv3"
        let selectedDriver = driver ?? detected?.driver
        let selectedDeviceId = deviceId ?? detected?.deviceId

        let binPath: String?
        if backend == "libfprint" {
            binPath = Self.resolvedFPToolBinaryPath()
        } else {
            binPath = Self.resolvedBinaryPath()
        }

        guard let bin = binPath else {
            Task { @MainActor in onComplete(false, "Required fingerprint helper binary missing.") }
            return
        }
        cancel()
        ensureSecureStoreDirectories()

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileName = trimmedName.isEmpty ? "Finger \(profiles(username: username).count + 1)" : trimmedName
        let safeUser = sanitizeUsername(username)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        if backend == "libfprint" {
            var args = [
                "enroll",
                "--user", safeUser,
                "--store", fpStoreFileURL(username: safeUser).path,
                "--name", profileName,
                "--json"
            ]
            if let selectedDriver, !selectedDriver.isEmpty {
                args.append(contentsOf: ["--driver", selectedDriver])
            }
            if let selectedDeviceId, !selectedDeviceId.isEmpty {
                args.append(contentsOf: ["--device-id", selectedDeviceId])
            }
            proc.arguments = args
        } else {
            proc.arguments = ["enroll", "--json"]
        }

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        processLock.lock()
        activeProcess = proc
        cancelledCurrent = false
        processLock.unlock()

        let streamState = EnrollStreamState()

        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty { return }
            let parsed = streamState.append(data, backend: backend)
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
            if p.terminationStatus == 0 {
                if backend == "libfprint" {
                    if let _ = snap.fpProfile {
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
                        }
                        Task { @MainActor in
                            onComplete(true, "Enrolled \"\(profileName)\" cleanly.")
                        }
                        return
                    }
                } else if let evt = snap.cvEvent {
                    let h = evt.handle ?? 0
                    let tid = evt.templateId ?? ""
                    if h > 0 || tid.count == 40 {
                        var current = self?.cv3Profiles(username: username) ?? []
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
                            enabled: true,
                            backend: "cv3",
                            driver: "cv3"
                        )
                        current.append(added)
                        self?.saveCV3Profiles(current, username: username)
                        Task { @MainActor in
                            onComplete(true, "Enrolled \"\(profileName)\".")
                        }
                        return
                    }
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
        let safeUser = sanitizeUsername(username)
        let hasCV = !activeCV3Profiles(username: safeUser).isEmpty
        let hasFP = !activeLibfprintProfiles(username: safeUser).isEmpty
        guard hasCV || hasFP else {
            return .unavailable("No active enrolled fingerprint profiles.")
        }

        var useCV = hasCV
        var useFP = hasFP
        if hasCV && hasFP {
            // Check quickly which backend has connected hardware right now
            if let rec = Self.scanUSBReaders()?.recommended {
                useCV = (rec.backend == "cv3")
                useFP = (rec.backend == "libfprint")
            }
        }

        if useCV {
            let cvRes = await runCV3Verify(timeoutSeconds: timeoutSeconds, username: safeUser)
            if case .matched = cvRes { return cvRes }
            if case .unavailable = cvRes, useFP {
                return await runLibfprintVerify(timeoutSeconds: timeoutSeconds, username: safeUser)
            }
            return cvRes
        }

        return await runLibfprintVerify(timeoutSeconds: timeoutSeconds, username: safeUser)
    }

    private nonisolated func runCV3Verify(timeoutSeconds: Int, username: String) async -> FingerprintVerifyResult {
        guard let bin = Self.resolvedBinaryPath() else {
            return .unavailable("Bundled cvfp_tool binary missing.")
        }
        let storeURL = storeFileURL(username: username)
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            return .unavailable("ControlVault fingerprint store missing.")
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
                if let prev = self?.activeProcess, prev.isRunning { prev.terminate() }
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
                       let evt = try? JSONDecoder().decode(CVEnrollJSONEvent.self, from: d) {
                        if evt.event == "matched" {
                            matchedHandle = evt.handle ?? 0
                        } else if evt.event == "timeout" {
                            timedOut = true
                        } else if evt.event == "error" {
                            lastMsg = evt.message ?? lastMsg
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

    private nonisolated func runLibfprintVerify(timeoutSeconds: Int, username: String) async -> FingerprintVerifyResult {
        guard let bin = Self.resolvedFPToolBinaryPath() else {
            return .unavailable("Bundled fp_tool / libfprint binary missing.")
        }
        let storeURL = fpStoreFileURL(username: username)
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            return .unavailable("Fingerprint store missing.")
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: bin)
                let sec = max(3, min(120, timeoutSeconds))
                proc.arguments = [
                    "verify",
                    "--user", username,
                    "--store", storeURL.path,
                    "--max-attempts", "1",
                    "--timeout", "\(sec)",
                    "--json"
                ]

                let out = Pipe()
                proc.standardOutput = out
                proc.standardError = out

                self?.processLock.lock()
                if let prev = self?.activeProcess, prev.isRunning { prev.terminate() }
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

                var lastMsg = "USB fingerprint reader unavailable."
                var timedOut = false
                var comparedFinger = false

                for line in text.split(separator: "\n") {
                    if let d = String(line).data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        let ev = obj["event"] as? String ?? ""
                        if ev == "no_match", let to = obj["timedOut"] as? Bool, to {
                            timedOut = true
                        } else if ev == "no_match_scan" {
                            comparedFinger = true
                        } else if ev == "error", let msg = obj["message"] as? String {
                            lastMsg = msg
                        }
                    }
                }

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: .matched(handle: 0))
                } else if timedOut {
                    continuation.resume(returning: .timeout)
                } else if proc.terminationStatus == 1 {
                    continuation.resume(returning: comparedFinger ? .noMatch : .badRead)
                } else {
                    continuation.resume(returning: .unavailable(lastMsg))
                }
            }
        }
    }
}

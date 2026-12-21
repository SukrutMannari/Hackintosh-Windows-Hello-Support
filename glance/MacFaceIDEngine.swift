//
//  MacFaceIDEngine.swift
//  glance
//
//  Bridges Glance's lock-screen coordinator to our OpenCV YuNet + SFace engine.
//

import Foundation
import os

enum MacFaceIDResult: Sendable {
    case matched(profileName: String?)
    case noMatch
    case error(String)
}

nonisolated struct MacFaceIDProfile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var file: String
    var preview: String
    var createdAt: Date
    var isEnabled: Bool
    var cameraSource: String?

    enum CodingKeys: String, CodingKey {
        case id, name, file, preview, createdAt, isEnabled, cameraSource
    }

    init(
        id: String,
        name: String,
        file: String,
        preview: String,
        createdAt: Date = Date(),
        isEnabled: Bool = true,
        cameraSource: String? = nil
    ) {
        self.id = id
        self.name = name
        self.file = file
        self.preview = preview
        self.createdAt = createdAt
        self.isEnabled = isEnabled
        self.cameraSource = cameraSource
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id
        file = try container.decode(String.self, forKey: .file)
        preview = try container.decodeIfPresent(String.self, forKey: .preview) ?? ""
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        cameraSource = try container.decodeIfPresent(String.self, forKey: .cameraSource)
    }
}

nonisolated struct USBIRRecommendedSensor: Codable, Hashable, Sendable {
    let vid: Int
    let pid: Int
    let vidHex: String
    let pidHex: String
    let product: String
    let portPath: String
    let vcIface: Int
    let vsIface: Int
    let vsEp: Int
    let epHex: String
    let width: Int
    let height: Int
    let fps: Double
    let formatName: String
    let formatGuid: String
    let irXuUnit: Int
    let claimable: Bool
}

nonisolated struct USBIRStreamInfo: Identifiable, Codable, Hashable, Sendable {
    let vid: Int
    let pid: Int
    let vidHex: String
    let pidHex: String
    let portPath: String
    let manufacturer: String
    let product: String
    let vcIface: Int
    let vsIface: Int
    let vsEp: Int
    let epHex: String
    let bestAlt: Int
    let bestPacketSize: Int
    let width: Int
    let height: Int
    let fps: Double
    let formatName: String
    let formatGuid: String
    let irXuUnit: Int
    let hasMicrosoftIrXu: Bool
    let openable: Bool
    let claimable: Bool
    let isLikelyIR: Bool
    let score: Int
    let status: String
    let reason: String

    var id: String {
        "\(vidHex):\(pidHex)-\(portPath)-\(vcIface)-\(vsIface)-\(epHex)"
    }
}

nonisolated struct USBIRScanReport: Codable, Sendable {
    let summary: String
    let recommended: USBIRRecommendedSensor?
    let streams: [USBIRStreamInfo]
}

final class MacFaceIDEngine: @unchecked Sendable {
    static let shared = MacFaceIDEngine()
    static let profilesDidChangeNotification = Notification.Name("com.sukrutmannari.glance.macFaceIDProfilesDidChange")
    private nonisolated static let logger = Logger(subsystem: "com.sukrutmannari.glance", category: "MacFaceIDEngine")

    private var resolvedPythonBinary: String {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        #if arch(arm64)
        let archFolder = "python_arm64"
        let fallbackFolder = "python_x86"
        #else
        let archFolder = "python_x86"
        let fallbackFolder = "python_arm64"
        #endif

        var candidateVenvs: [String] = []
        candidateVenvs.append("\(home)/.macfaceid/\(archFolder)/bin/python3")
        candidateVenvs.append("\(home)/.macfaceid/python/bin/python3")
        candidateVenvs.append("\(home)/.macfaceid/venv/bin/python3")
        candidateVenvs.append("/Library/Application Support/MacFaceID/python/bin/python3")
        if let res = Bundle.main.resourceURL {
            candidateVenvs.append(res.appendingPathComponent("MacFaceID/\(archFolder)/bin/python3").path)
            candidateVenvs.append(res.appendingPathComponent("MacFaceID/python/bin/python3").path)
            candidateVenvs.append(res.appendingPathComponent("MacFaceID/venv/bin/python3").path)
            candidateVenvs.append(res.appendingPathComponent("MacFaceID/\(fallbackFolder)/bin/python3").path)
        }
        candidateVenvs.append("/Applications/FaceScanner.app/Contents/Resources/MacFaceID/\(archFolder)/bin/python3")
        candidateVenvs.append("/Applications/FaceScanner.app/Contents/Resources/MacFaceID/python/bin/python3")
        candidateVenvs.append("/Applications/Glance.app/Contents/Resources/MacFaceID/\(archFolder)/bin/python3")
        candidateVenvs.append("/Applications/Glance.app/Contents/Resources/MacFaceID/python/bin/python3")
        candidateVenvs.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/\(archFolder)/bin/python3").path)
        candidateVenvs.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/python/bin/python3").path)
        candidateVenvs.append("/opt/homebrew/bin/python3")
        candidateVenvs.append("/usr/local/bin/python3")

        for py in candidateVenvs {
            if fm.fileExists(atPath: py) {
                return py
            }
        }

        return "/usr/bin/python3"
    }

    private func resolvedScriptPath(named scriptName: String) -> String {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        var candidateScripts: [String] = []
        if let res = Bundle.main.resourceURL {
            candidateScripts.append(res.appendingPathComponent("MacFaceID/\(scriptName)").path)
        }
        candidateScripts.append("/Applications/Glance.app/Contents/Resources/MacFaceID/\(scriptName)")
        candidateScripts.append("/Applications/FaceScanner.app/Contents/Resources/MacFaceID/\(scriptName)")
        candidateScripts.append("\(home)/.macfaceid/\(scriptName)")
        candidateScripts.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/\(scriptName)").path)

        for s in candidateScripts {
            if fm.fileExists(atPath: s) {
                return s
            }
        }

        return "/Applications/Glance.app/Contents/Resources/MacFaceID/\(scriptName)"
    }

    nonisolated static func resolvedIRCaptureBinaryPath() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("MacFaceID/ir_capture").path)
        }
        candidates.append("/Applications/Glance.app/Contents/Resources/MacFaceID/ir_capture")
        candidates.append("\(home)/.macfaceid/ir_capture")
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/ir_capture").path)
        candidates.append("/usr/local/bin/ir_capture")
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated static func probeIRCamera(binaryPath: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = ["--probe"]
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

    nonisolated static func scanUSBCameras(saveConfig: Bool = false) -> USBIRScanReport? {
        guard let bin = resolvedIRCaptureBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = saveConfig ? ["--scan-json", "--save-config"] : ["--scan-json"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !data.isEmpty else { return nil }
            return try JSONDecoder().decode(USBIRScanReport.self, from: data)
        } catch {
            return nil
        }
    }

    nonisolated static func scanUSBCamerasTextReport() -> String? {
        guard let bin = resolvedIRCaptureBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--scan"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe.fileHandleForReading
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    nonisolated static func selectIRSensor(_ stream: USBIRStreamInfo) -> USBIRScanReport? {
        guard let bin = resolvedIRCaptureBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [
            "--vid", "\(stream.vid)",
            "--pid", "\(stream.pid)",
            "--vc", "\(stream.vcIface)",
            "--vs", "\(stream.vsIface)",
            "--ep", "\(stream.vsEp)",
            "--scan-json",
            "--save-config"
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !data.isEmpty else { return nil }
            return try JSONDecoder().decode(USBIRScanReport.self, from: data)
        } catch {
            return nil
        }
    }

    nonisolated static func resetSelectedIRSensor() -> USBIRScanReport? {
        guard let bin = resolvedIRCaptureBinaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["--reset-config", "--scan-json"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !data.isEmpty else { return nil }
            return try JSONDecoder().decode(USBIRScanReport.self, from: data)
        } catch {
            return nil
        }
    }

    func syncConfigFromCameraSettings(username: String = NSUserName()) {
        let pref = CameraDeviceCatalog.resolvedMacFaceIDSourcePreference()
        let homeDir = homeTemplatesDirectory(username: username).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        let configURL = homeDir.appendingPathComponent("config.json")
        let payload: [String: Any] = ["camera_source": pref]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    private var resolvedPaths: (python: String, script: String) {
        (resolvedPythonBinary, resolvedScriptPath(named: "verify_face.py"))
    }

    private nonisolated(unsafe) var activeProcess: Process?
    private nonisolated let lock = NSLock()

    // Persistent warm worker keeps Python + OpenCV + YuNet/SFace loaded in RAM with zero camera/USB use while idle.
    private nonisolated let workerLock = NSLock()
    private nonisolated(unsafe) var workerProcess: Process?
    private nonisolated(unsafe) var workerStdin: FileHandle?
    private nonisolated(unsafe) var workerStdout: FileHandle?
    private nonisolated(unsafe) var workerLineBuffer = Data()
    private nonisolated(unsafe) var workerReady = false
    private nonisolated(unsafe) var workerReadyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private nonisolated(unsafe) var pendingWorkerReqID: String?
    private nonisolated(unsafe) var pendingWorkerContinuation: CheckedContinuation<MacFaceIDResult?, Never>?
    private nonisolated(unsafe) var pendingWorkerDarkHandler: (@Sendable () -> Void)?

    private func setActiveProcess(_ process: Process?) {
        lock.lock()
        activeProcess = process
        lock.unlock()
    }

    func warmUp(username: String = NSUserName()) {
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = self.startWorkerIfNeeded(username: username)
        }
    }

    private func startWorkerIfNeeded(username: String) -> Bool {
        let scriptPath = resolvedScriptPath(named: "verify_worker.py")
        guard FileManager.default.fileExists(atPath: scriptPath) else { return false }

        workerLock.lock()
        if let proc = workerProcess, proc.isRunning {
            workerLock.unlock()
            return true
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolvedPythonBinary)
        proc.arguments = ["-u", "-B", scriptPath, username]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        workerProcess = proc
        workerStdin = inPipe.fileHandleForWriting
        workerStdout = outPipe.fileHandleForReading
        workerLineBuffer.removeAll(keepingCapacity: true)
        workerReady = false
        workerLock.unlock()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                self?.handleWorkerEOF()
                return
            }
            self?.consumeWorkerChunk(chunk)
        }

        proc.terminationHandler = { [weak self] terminated in
            outPipe.fileHandleForReading.readabilityHandler = nil
            self?.handleWorkerExit(process: terminated)
        }

        do {
            try proc.run()
            Self.logger.info("Started warm MacFaceID verification worker (pid \(proc.processIdentifier, privacy: .public))")
            return true
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            Self.logger.error("Failed to start warm MacFaceID worker: \(error.localizedDescription, privacy: .public)")
            handleWorkerExit(process: proc)
            return false
        }
    }

    private nonisolated func consumeWorkerChunk(_ chunk: Data) {
        var lines: [Data] = []
        workerLock.lock()
        workerLineBuffer.append(chunk)
        while let nl = workerLineBuffer.firstIndex(of: 0x0A) {
            let lineData = workerLineBuffer.subdata(in: 0..<nl)
            workerLineBuffer.removeSubrange(0...nl)
            if !lineData.isEmpty {
                lines.append(lineData)
            }
        }
        workerLock.unlock()

        for lineData in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let event = obj["event"] as? String else { continue }

            switch event {
            case "ready":
                var waiters: [CheckedContinuation<Bool, Never>] = []
                workerLock.lock()
                workerReady = true
                waiters = Array(workerReadyWaiters.values)
                workerReadyWaiters.removeAll()
                workerLock.unlock()
                for w in waiters { w.resume(returning: true) }

            case "edge_light":
                let reqID = obj["id"] as? String
                var handler: (@Sendable () -> Void)?
                workerLock.lock()
                if let reqID, reqID == pendingWorkerReqID {
                    handler = pendingWorkerDarkHandler
                }
                workerLock.unlock()
                handler?()

            case "result":
                let reqID = obj["id"] as? String
                let status = (obj["status"] as? Int) ?? (obj["status"] as? NSNumber)?.intValue ?? 2
                let profile = obj["profile"] as? String
                let detail = obj["detail"] as? String ?? ""

                var cont: CheckedContinuation<MacFaceIDResult?, Never>?
                workerLock.lock()
                if let reqID, reqID == pendingWorkerReqID {
                    cont = pendingWorkerContinuation
                    pendingWorkerReqID = nil
                    pendingWorkerContinuation = nil
                    pendingWorkerDarkHandler = nil
                }
                workerLock.unlock()

                if let cont {
                    if status == 0 {
                        let resolved = (profile?.isEmpty == false) ? profile : nil
                        cont.resume(returning: .matched(profileName: resolved))
                    } else if status == 1 || status == 143 {
                        cont.resume(returning: .noMatch)
                    } else {
                        cont.resume(returning: .error(detail.isEmpty ? "Verification error (exit \(status))" : detail))
                    }
                }

            default:
                break
            }
        }
    }

    private func handleWorkerEOF() {
        var waiters: [CheckedContinuation<Bool, Never>] = []
        var cont: CheckedContinuation<MacFaceIDResult?, Never>?
        workerLock.lock()
        workerReady = false
        waiters = Array(workerReadyWaiters.values)
        workerReadyWaiters.removeAll()
        cont = pendingWorkerContinuation
        pendingWorkerReqID = nil
        pendingWorkerContinuation = nil
        pendingWorkerDarkHandler = nil
        workerLock.unlock()
        for w in waiters { w.resume(returning: false) }
        cont?.resume(returning: nil)
    }

    private func handleWorkerExit(process: Process) {
        var waiters: [CheckedContinuation<Bool, Never>] = []
        var cont: CheckedContinuation<MacFaceIDResult?, Never>?
        workerLock.lock()
        if workerProcess === process {
            workerProcess = nil
            workerStdin = nil
            workerStdout = nil
            workerReady = false
        }
        waiters = Array(workerReadyWaiters.values)
        workerReadyWaiters.removeAll()
        cont = pendingWorkerContinuation
        pendingWorkerReqID = nil
        pendingWorkerContinuation = nil
        pendingWorkerDarkHandler = nil
        workerLock.unlock()
        for w in waiters { w.resume(returning: false) }
        cont?.resume(returning: nil)
    }

    private func waitForWorkerReady(username: String, timeoutSeconds: Double = 1.6) async -> Bool {
        if !startWorkerIfNeeded(username: username) { return false }

        let alreadyReady: Bool = workerLock.withLock { workerReady }
        if alreadyReady { return true }

        let gotReady: Bool = await withCheckedContinuation { continuation in
            workerLock.lock()
            if workerReady {
                workerLock.unlock()
                continuation.resume(returning: true)
                return
            }
            if workerProcess?.isRunning != true {
                workerLock.unlock()
                continuation.resume(returning: false)
                return
            }
            let waiterID = UUID()
            workerReadyWaiters[waiterID] = continuation
            workerLock.unlock()

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                var timedOutCont: CheckedContinuation<Bool, Never>?
                self.workerLock.lock()
                timedOutCont = self.workerReadyWaiters.removeValue(forKey: waiterID)
                self.workerLock.unlock()
                timedOutCont?.resume(returning: false)
            }
        }
        return gotReady
    }

    private nonisolated func sendWorkerCancel(reqID: String) {
        guard let stdin = workerLock.withLock({ workerStdin }),
              let data = try? JSONSerialization.data(withJSONObject: ["cmd": "cancel", "id": reqID]) else { return }
        var payload = data
        payload.append(0x0A)
        try? stdin.write(contentsOf: payload)
    }

    func shutdownWorker() {
        var proc: Process?
        var stdin: FileHandle?
        workerLock.lock()
        proc = workerProcess
        stdin = workerStdin
        workerProcess = nil
        workerStdin = nil
        workerStdout = nil
        workerReady = false
        workerLock.unlock()
        if let stdin, let data = try? JSONSerialization.data(withJSONObject: ["cmd": "shutdown"]) {
            var payload = data
            payload.append(0x0A)
            try? stdin.write(contentsOf: payload)
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    nonisolated func cancel() {
        lock.lock()
        let proc = activeProcess
        activeProcess = nil
        lock.unlock()
        if let proc, proc.isRunning {
            Self.logger.info("Cancelling active face verification process")
            proc.terminate()
        }

        var cancelReqID: String?
        var pendingCont: CheckedContinuation<MacFaceIDResult?, Never>?
        var stdin: FileHandle?
        workerLock.lock()
        cancelReqID = pendingWorkerReqID
        pendingCont = pendingWorkerContinuation
        stdin = workerStdin
        pendingWorkerReqID = nil
        pendingWorkerContinuation = nil
        pendingWorkerDarkHandler = nil
        workerLock.unlock()

        if let reqID = cancelReqID, let stdin,
           let data = try? JSONSerialization.data(withJSONObject: ["cmd": "cancel", "id": reqID]) {
            var payload = data
            payload.append(0x0A)
            try? stdin.write(contentsOf: payload)
        }
        pendingCont?.resume(returning: .noMatch)
    }

    private func runViaWarmWorker(
        username: String,
        timeoutSeconds: Double,
        threshold: Double,
        edgeLightThreshold: Double?,
        sourcePref: String,
        onDarkScene: (@Sendable () -> Void)?
    ) async -> MacFaceIDResult? {
        guard await waitForWorkerReady(username: username, timeoutSeconds: 1.5) else {
            return nil
        }

        let reqID = UUID().uuidString
        let cmd: [String: Any] = [
            "cmd": "verify",
            "id": reqID,
            "username": username,
            "timeout": timeoutSeconds,
            "threshold": threshold,
            "edge_light_threshold": (edgeLightThreshold ?? -1.0) > 0 ? (edgeLightThreshold ?? -1.0) : -1.0,
            "camera_source": sourcePref,
        ]
        guard var jsonData = try? JSONSerialization.data(withJSONObject: cmd) else {
            return nil
        }
        jsonData.append(0x0A)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                workerLock.lock()
                guard workerProcess?.isRunning == true,
                      workerReady,
                      let stdin = workerStdin,
                      pendingWorkerContinuation == nil else {
                    workerLock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                pendingWorkerReqID = reqID
                pendingWorkerContinuation = continuation
                pendingWorkerDarkHandler = onDarkScene
                workerLock.unlock()

                do {
                    try stdin.write(contentsOf: jsonData)
                } catch {
                    var failCont: CheckedContinuation<MacFaceIDResult?, Never>?
                    workerLock.lock()
                    if pendingWorkerReqID == reqID {
                        failCont = pendingWorkerContinuation
                        pendingWorkerReqID = nil
                        pendingWorkerContinuation = nil
                        pendingWorkerDarkHandler = nil
                    }
                    workerLock.unlock()
                    failCont?.resume(returning: nil)
                    return
                }

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds + 2.5) { [weak self] in
                    guard let self else { return }
                    var staleCont: CheckedContinuation<MacFaceIDResult?, Never>?
                    self.workerLock.lock()
                    if self.pendingWorkerReqID == reqID {
                        staleCont = self.pendingWorkerContinuation
                        self.pendingWorkerReqID = nil
                        self.pendingWorkerContinuation = nil
                        self.pendingWorkerDarkHandler = nil
                    }
                    self.workerLock.unlock()
                    if let staleCont {
                        self.sendWorkerCancel(reqID: reqID)
                        staleCont.resume(returning: .noMatch)
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func verify(
        username: String = NSUserName(),
        timeoutSeconds: Double = 6.0,
        threshold: Double = 0.30,
        edgeLightThreshold: Double? = nil,
        cameraSourceOverride: String? = nil,
        onDarkScene: (@Sendable () -> Void)? = nil
    ) async -> MacFaceIDResult {
        cancel()
        syncConfigFromCameraSettings(username: username)

        let sourcePref = cameraSourceOverride ?? CameraDeviceCatalog.resolvedMacFaceIDSourcePreference()
        Self.logger.info("Starting MacFaceID verification for \(username, privacy: .public), timeout=\(timeoutSeconds, privacy: .public)s, threshold=\(threshold, privacy: .public), source=\(sourcePref, privacy: .public)")

        if let warmResult = await runViaWarmWorker(
            username: username,
            timeoutSeconds: timeoutSeconds,
            threshold: threshold,
            edgeLightThreshold: edgeLightThreshold,
            sourcePref: sourcePref,
            onDarkScene: onDarkScene
        ) {
            return warmResult
        }

        guard !Task.isCancelled else { return .noMatch }
        return await verifyOneShot(
            username: username,
            timeoutSeconds: timeoutSeconds,
            threshold: threshold,
            edgeLightThreshold: edgeLightThreshold,
            sourcePref: sourcePref,
            onDarkScene: onDarkScene
        )
    }

    private func verifyOneShot(
        username: String,
        timeoutSeconds: Double,
        threshold: Double,
        edgeLightThreshold: Double?,
        sourcePref: String,
        onDarkScene: (@Sendable () -> Void)?
    ) async -> MacFaceIDResult {
        let paths = resolvedPaths
        let process = Process()
        process.executableURL = URL(fileURLWithPath: paths.python)
        process.arguments = [
            "-u", "-B", paths.script,
            username,
            String(format: "%.1f", timeoutSeconds),
            String(format: "%.2f", threshold)
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["GLANCE_REPORT_PROFILE"] = "1"
        env["GLANCE_CAMERA_SOURCE"] = sourcePref
        if let edgeLightThreshold, edgeLightThreshold > 0 {
            env["GLANCE_EDGE_LIGHT_THRESHOLD"] = String(format: "%.3f", edgeLightThreshold)
        } else {
            env["GLANCE_EDGE_LIGHT_THRESHOLD"] = "-1"
        }
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        setActiveProcess(process)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var collectedOutput = ""
                    let outputLock = NSLock()
                    var triggeredEdgeLight = false

                    pipe.fileHandleForReading.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
                        outputLock.lock()
                        collectedOutput += text
                        let shouldTrigger = !triggeredEdgeLight && collectedOutput.contains("EDGE_LIGHT_ON")
                        if shouldTrigger {
                            triggeredEdgeLight = true
                        }
                        outputLock.unlock()
                        if shouldTrigger {
                            onDarkScene?()
                        }
                    }

                    do {
                        try process.run()
                        process.waitUntilExit()

                        pipe.fileHandleForReading.readabilityHandler = nil
                        let remainingData = pipe.fileHandleForReading.readDataToEndOfFile()
                        if !remainingData.isEmpty, let rem = String(data: remainingData, encoding: .utf8) {
                            outputLock.lock()
                            collectedOutput += rem
                            outputLock.unlock()
                        }

                        self.lock.lock()
                        self.activeProcess = nil
                        self.lock.unlock()

                        let status = process.terminationStatus
                        Self.logger.info("MacFaceID process terminated with status \(status, privacy: .public)")

                        outputLock.lock()
                        let finalOutput = collectedOutput
                        outputLock.unlock()

                        if status == 0 {
                            let matchedName = finalOutput
                                .components(separatedBy: .newlines)
                                .first(where: { $0.hasPrefix("MATCHED_PROFILE:") })?
                                .replacingOccurrences(of: "MATCHED_PROFILE:", with: "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let resolvedProfileName = (matchedName?.isEmpty == false) ? matchedName : nil
                            continuation.resume(returning: .matched(profileName: resolvedProfileName))
                        } else if status == 1 {
                            continuation.resume(returning: .noMatch)
                        } else {
                            let errMsg = finalOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                            continuation.resume(returning: .error(errMsg.isEmpty ? "Verification error (exit \(status))" : errMsg))
                        }
                    } catch {
                        pipe.fileHandleForReading.readabilityHandler = nil
                        self.lock.lock()
                        self.activeProcess = nil
                        self.lock.unlock()
                        Self.logger.error("Failed to run MacFaceID process: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(returning: .error(error.localizedDescription))
                    }
                }
            }
        } onCancel: {
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminate()
        }
    }

    // MARK: - Custom Face Scanner & Multi-Profile Management

    private var resolvedEnrollmentPaths: (python: String, script: String) {
        (resolvedPythonBinary, resolvedScriptPath(named: "enroll_face.py"))
    }

    private func homeTemplatesDirectory(username: String = NSUserName()) -> URL {
        let baseHome = NSHomeDirectoryForUser(username) ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: baseHome, isDirectory: true)
            .appendingPathComponent(".macfaceid", isDirectory: true)
            .appendingPathComponent("templates", isDirectory: true)
    }

    private func writableTemplateDirectories(username: String = NSUserName()) -> [URL] {
        [
            homeTemplatesDirectory(username: username),
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/templates", isDirectory: true),
        ]
    }

    private func candidateTemplateDirectories(username: String = NSUserName()) -> [URL] {
        var dirs: [URL] = [
            homeTemplatesDirectory(username: username),
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacFaceID/templates", isDirectory: true),
        ]
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("MacFaceID/templates", isDirectory: true))
        }
        return dirs
    }

    private func manifestURL(in directory: URL, username: String) -> URL {
        directory.appendingPathComponent("profiles_\(username).json")
    }

    private func saveProfiles(_ profiles: [MacFaceIDProfile], for username: String) {
        let homeDir = homeTemplatesDirectory(username: username)
        try? FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(profiles) else { return }
        try? data.write(to: manifestURL(in: homeDir, username: username), options: .atomic)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
        }
    }

    func profiles(for username: String = NSUserName()) -> [MacFaceIDProfile] {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        for dir in candidateTemplateDirectories(username: username) {
            let mURL = manifestURL(in: dir, username: username)
            if fm.fileExists(atPath: mURL.path),
               let data = try? Data(contentsOf: mURL),
               let decoded = try? decoder.decode([MacFaceIDProfile].self, from: data) {
                return decoded
            }
        }

        // Preserve any pre-existing single-face template automatically as the Primary profile.
        let legacyFile = "\(username).npy"
        for dir in candidateTemplateDirectories(username: username) {
            let legacyURL = dir.appendingPathComponent(legacyFile)
            if fm.fileExists(atPath: legacyURL.path) {
                let attrs = try? fm.attributesOfItem(atPath: legacyURL.path)
                let created = (attrs?[.modificationDate] as? Date) ?? Date()
                let migrated = MacFaceIDProfile(
                    id: "primary",
                    name: "Primary",
                    file: legacyFile,
                    preview: "preview_\(username).jpg",
                    createdAt: created,
                    isEnabled: true
                )
                saveProfiles([migrated], for: username)
                return [migrated]
            }
        }

        return []
    }

    func activeProfiles(for username: String = NSUserName()) -> [MacFaceIDProfile] {
        profiles(for: username).filter { $0.isEnabled && templateFileURL(for: $0, username: username) != nil }
    }

    func hasAnyProfiles(username: String = NSUserName()) -> Bool {
        !profiles(for: username).isEmpty
    }

    func templateFileURL(for profile: MacFaceIDProfile, username: String = NSUserName()) -> URL? {
        for dir in candidateTemplateDirectories(username: username) {
            let candidate = dir.appendingPathComponent(profile.file)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    func previewURL(for profile: MacFaceIDProfile, username: String = NSUserName()) -> URL? {
        guard !profile.preview.isEmpty else { return nil }
        for dir in candidateTemplateDirectories(username: username) {
            let candidate = dir.appendingPathComponent(profile.preview)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    func isEnrolled(username: String = NSUserName()) -> Bool {
        !activeProfiles(for: username).isEmpty
    }

    func enrolledPreviewURL(username: String = NSUserName()) -> URL? {
        for profile in activeProfiles(for: username) + profiles(for: username) {
            if let url = previewURL(for: profile, username: username) {
                return url
            }
        }
        return nil
    }

    func enrolledDate(username: String = NSUserName()) -> Date? {
        (activeProfiles(for: username).first ?? profiles(for: username).first)?.createdAt
    }

    func setProfileEnabled(_ enabled: Bool, id: String, username: String = NSUserName()) {
        var list = profiles(for: username)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].isEnabled = enabled
        saveProfiles(list, for: username)
    }

    func renameProfile(id: String, name: String, username: String = NSUserName()) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = profiles(for: username)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].name = trimmed
        saveProfiles(list, for: username)
    }

    @discardableResult
    func deleteProfile(id: String, username: String = NSUserName()) -> Bool {
        let fm = FileManager.default
        var list = profiles(for: username)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return false }
        let removed = list.remove(at: idx)

        for dir in writableTemplateDirectories(username: username) {
            for filename in [removed.file, removed.preview] where !filename.isEmpty {
                let target = dir.appendingPathComponent(filename)
                if fm.fileExists(atPath: target.path) {
                    try? fm.removeItem(at: target)
                }
            }
        }
        saveProfiles(list, for: username)
        return true
    }

    @discardableResult
    func deleteEnrollment(username: String = NSUserName()) -> Bool {
        let fm = FileManager.default
        let existing = profiles(for: username)
        var filenames = Set(["\(username).npy", "preview_\(username).jpg", "profiles_\(username).json"])
        for profile in existing {
            if !profile.file.isEmpty { filenames.insert(profile.file) }
            if !profile.preview.isEmpty { filenames.insert(profile.preview) }
        }
        var deletedAny = false
        for dir in writableTemplateDirectories(username: username) {
            for filename in filenames {
                let target = dir.appendingPathComponent(filename)
                if fm.fileExists(atPath: target.path) {
                    try? fm.removeItem(at: target)
                    deletedAny = true
                }
            }
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
        }
        return deletedAny
    }

    func nextDefaultProfileName(for username: String = NSUserName()) -> String {
        let existing = profiles(for: username)
        if existing.isEmpty { return "Primary" }
        return "Face \(existing.count + 1)"
    }

    @discardableResult
    func launchEnrollment(
        username: String = NSUserName(),
        profileID: String? = nil,
        profileName: String? = nil,
        cameraSource: String? = nil,
        onCompletion: (@Sendable (Bool) -> Void)? = nil
    ) -> Process? {
        let existing = profiles(for: username)
        let resolvedID: String
        if let profileID, !profileID.isEmpty {
            resolvedID = profileID
        } else if existing.isEmpty {
            resolvedID = "primary"
        } else {
            resolvedID = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
        }

        let trimmedName = profileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let trimmedName, !trimmedName.isEmpty {
            resolvedName = trimmedName
        } else if let match = existing.first(where: { $0.id == resolvedID }) {
            resolvedName = match.name
        } else {
            resolvedName = existing.isEmpty && resolvedID == "primary" ? "Primary" : "Face \(existing.count + 1)"
        }

        let resolvedSource = cameraSource ?? CameraDeviceCatalog.resolvedMacFaceIDSourcePreference()
        let paths = resolvedEnrollmentPaths
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: paths.python)
        proc.arguments = [
            "-B", paths.script,
            username,
            "--profile-id", resolvedID,
            "--name", resolvedName,
            "--source", resolvedSource,
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        proc.environment = env

        let logPath = "/tmp/macfaceid_enroll.log"
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        if let logHandle = FileHandle(forWritingAtPath: logPath) {
            logHandle.seekToEndOfFile()
            proc.standardOutput = logHandle
            proc.standardError = logHandle
        }

        proc.terminationHandler = { process in
            let success = process.terminationStatus == 0
            DispatchQueue.main.async {
                if success {
                    NotificationCenter.default.post(name: Self.profilesDidChangeNotification, object: nil)
                }
                onCompletion?(success)
            }
        }

        do {
            try proc.run()
            return proc
        } catch {
            Self.logger.error("Failed to launch enrollment: \(error.localizedDescription, privacy: .public)")
            onCompletion?(false)
            return nil
        }
    }
}

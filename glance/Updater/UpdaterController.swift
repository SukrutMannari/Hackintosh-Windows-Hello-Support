//
//  UpdaterController.swift
//  glance
//
//  Cryptographically verified in-app remote updater powered by GitHub Releases.
//  Downloads only over HTTPS from allowlisted GitHub hosts, verifies SHA-256 against
//  checksums.txt (+ GitHub asset digest when present), verifies Info.plist & strict
//  code signature after extraction, and atomically replaces the running .app bundle
//  with automatic rollback on failure.
//

import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import Observation

nonisolated struct SemanticVersion: Comparable, Hashable, CustomStringConvertible, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String { "\(major).\(minor).\(patch)" }

    init?(parsing raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        // Reject pre-release / build-metadata suffixes for strict release ordering unless exact X.Y or X.Y.Z
        guard !s.isEmpty, !s.contains("-"), !s.contains("+") else { return nil }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        guard let maj = Int(parts[0]), maj >= 0,
              let min = Int(parts[1]), min >= 0 else { return nil }
        let pat: Int
        if parts.count == 3 {
            guard let p = Int(parts[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }
        self.major = maj
        self.minor = min
        self.patch = pat
    }

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

nonisolated struct UpdateRelease: Equatable, Sendable {
    let tagName: String
    let version: SemanticVersion
    let name: String
    let body: String
    let htmlURL: URL
    let zipAssetName: String
    let zipDownloadURL: URL
    let zipSizeBytes: Int64
    let zipAPISHA256: String?
    let checksumsDownloadURL: URL
}

nonisolated enum UpdateSecurityError: LocalizedError, Equatable, Sendable {
    case untrustedURL(String)
    case httpStatus(Int)
    case invalidReleasePayload(String)
    case missingChecksumsAsset
    case checksumsTooLarge
    case checksumEntryMissing(String)
    case digestConflict(checksumFile: String, apiDigest: String)
    case sha256Mismatch(expected: String, actual: String)
    case archiveTooLarge(Int64)
    case unsafeArchiveSymlink(String)
    case invalidExtractedBundle(String)
    case codeSignatureInvalid(String)
    case targetBundleNotUpdatable(String)

    var errorDescription: String? {
        switch self {
        case .untrustedURL(let url):
            return "Blocked untrusted update URL: \(url)"
        case .httpStatus(403), .httpStatus(429):
            return "GitHub API rate limit reached. Try again later or update via GitHub Releases."
        case .httpStatus(let code):
            return "GitHub returned HTTP \(code)."
        case .invalidReleasePayload(let detail):
            return "Invalid release metadata: \(detail)"
        case .missingChecksumsAsset:
            return "Release is missing required checksums.txt verification file."
        case .checksumsTooLarge:
            return "checksums.txt exceeds maximum safe size."
        case .checksumEntryMissing(let name):
            return "checksums.txt has no SHA-256 entry for \(name)."
        case .digestConflict:
            return "checksums.txt disagrees with GitHub's recorded SHA-256 digest."
        case .sha256Mismatch:
            return "Downloaded archive failed SHA-256 verification and was discarded."
        case .archiveTooLarge:
            return "Downloaded archive exceeds maximum safe size limit."
        case .unsafeArchiveSymlink(let path):
            return "Blocked unsafe symbolic link inside archive: \(path)"
        case .invalidExtractedBundle(let reason):
            return "Downloaded app bundle failed integrity validation: \(reason)"
        case .codeSignatureInvalid(let detail):
            return "Downloaded app code signature check failed: \(detail)"
        case .targetBundleNotUpdatable(let reason):
            return reason
        }
    }
}

nonisolated enum UpdateSecurity {
    nonisolated static let expectedOwnerRepo = "SukrutMannari/Hackintosh-Windows-Hello-Support"
    nonisolated static let expectedBundleID = "com.sukrutmannari.glance"
    nonisolated static let expectedExecutable = "glance"
    nonisolated static let maxChecksumsBytes = 64 * 1024
    nonisolated static let maxArchiveBytes: Int64 = 500 * 1024 * 1024

    nonisolated static let allowedAPIHosts: Set<String> = ["api.github.com"]
    nonisolated static let allowedAssetHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    nonisolated static func isAllowedFeedURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedAPIHosts.contains(host),
              url.path.hasPrefix("/repos/\(expectedOwnerRepo)/releases") else {
            return false
        }
        return true
    }

    nonisolated static func isAllowedInitialAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "github.com",
              url.path.hasPrefix("/\(expectedOwnerRepo)/releases/download/") else {
            return false
        }
        return true
    }

    nonisolated static func isAllowedRedirectDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedAssetHosts.contains(host) else {
            return false
        }
        if host == "github.com" {
            return url.path.hasPrefix("/\(expectedOwnerRepo)/releases/download/")
        }
        return true
    }

    nonisolated static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || // 0-9
            (scalar.value >= 97 && scalar.value <= 102) || // a-f
            (scalar.value >= 65 && scalar.value <= 70) // A-F
        }
    }

    nonisolated static func normalizeAPIDigest(_ digest: String?) -> String? {
        guard let raw = digest?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let hex: String
        if raw.lowercased().hasPrefix("sha256:") {
            hex = String(raw.dropFirst("sha256:".count))
        } else {
            hex = raw
        }
        let lowered = hex.lowercased()
        return isValidSHA256Hex(lowered) ? lowered : nil
    }

    nonisolated static func parseChecksum(named assetName: String, from checksumsText: String) throws -> String {
        for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") {
                filename.removeFirst()
            }
            if filename == assetName && isValidSHA256Hex(hash) {
                return hash
            }
        }
        throw UpdateSecurityError.checksumEntryMissing(assetName)
    }

    nonisolated static func resolveExpectedSHA256(
        assetName: String,
        checksumsText: String,
        apiDigest: String?
    ) throws -> String {
        let fromFile = try parseChecksum(named: assetName, from: checksumsText)
        if let rawDigest = apiDigest?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDigest.isEmpty {
            guard let fromAPI = normalizeAPIDigest(rawDigest) else {
                throw UpdateSecurityError.digestConflict(checksumFile: fromFile, apiDigest: rawDigest)
            }
            guard fromAPI == fromFile else {
                throw UpdateSecurityError.digestConflict(checksumFile: fromFile, apiDigest: fromAPI)
            }
        }
        return fromFile
    }

    nonisolated static func parseLatestRelease(from jsonData: Data) throws -> UpdateRelease {
        struct GitHubAsset: Decodable {
            let name: String
            let size: Int64
            let digest: String?
            let browser_download_url: String
        }
        struct GitHubRelease: Decodable {
            let tag_name: String
            let name: String?
            let body: String?
            let draft: Bool
            let prerelease: Bool
            let html_url: String
            let assets: [GitHubAsset]
        }

        let decoded: GitHubRelease
        do {
            decoded = try JSONDecoder().decode(GitHubRelease.self, from: jsonData)
        } catch {
            throw UpdateSecurityError.invalidReleasePayload("JSON decode failed")
        }

        guard !decoded.draft, !decoded.prerelease else {
            throw UpdateSecurityError.invalidReleasePayload("Latest release cannot be draft or prerelease.")
        }
        guard let version = SemanticVersion(parsing: decoded.tag_name) else {
            throw UpdateSecurityError.invalidReleasePayload("Unrecognized release tag '\(decoded.tag_name)'.")
        }
        guard let htmlURL = URL(string: decoded.html_url),
              htmlURL.scheme?.lowercased() == "https",
              htmlURL.host?.lowercased() == "github.com",
              htmlURL.path.hasPrefix("/\(expectedOwnerRepo)/") else {
            throw UpdateSecurityError.untrustedURL(decoded.html_url)
        }

        let expectedNames = Set([
            "Glance-Hackintosh-IR-\(decoded.tag_name)-Intel.zip",
            "Glance-Hackintosh-IR-v\(version.description)-Intel.zip",
        ])
        guard let zipAsset = decoded.assets.first(where: { expectedNames.contains($0.name) }) else {
            throw UpdateSecurityError.invalidReleasePayload("Missing Intel .zip archive for \(decoded.tag_name).")
        }
        guard zipAsset.size > 0, zipAsset.size <= maxArchiveBytes else {
            throw UpdateSecurityError.archiveTooLarge(zipAsset.size)
        }
        guard let zipURL = URL(string: zipAsset.browser_download_url),
              isAllowedInitialAssetURL(zipURL) else {
            throw UpdateSecurityError.untrustedURL(zipAsset.browser_download_url)
        }

        guard let checksumAsset = decoded.assets.first(where: { $0.name == "checksums.txt" }) else {
            throw UpdateSecurityError.missingChecksumsAsset
        }
        guard checksumAsset.size > 0, checksumAsset.size <= Int64(maxChecksumsBytes) else {
            throw UpdateSecurityError.checksumsTooLarge
        }
        guard let checksumURL = URL(string: checksumAsset.browser_download_url),
              isAllowedInitialAssetURL(checksumURL) else {
            throw UpdateSecurityError.untrustedURL(checksumAsset.browser_download_url)
        }

        let apiDigest: String?
        if let rawDigest = zipAsset.digest?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDigest.isEmpty {
            guard let normalized = normalizeAPIDigest(rawDigest) else {
                throw UpdateSecurityError.invalidReleasePayload("Unsupported zip digest format.")
            }
            apiDigest = normalized
        } else {
            apiDigest = nil
        }
        return UpdateRelease(
            tagName: decoded.tag_name,
            version: version,
            name: decoded.name ?? decoded.tag_name,
            body: decoded.body ?? "",
            htmlURL: htmlURL,
            zipAssetName: zipAsset.name,
            zipDownloadURL: zipURL,
            zipSizeBytes: zipAsset.size,
            zipAPISHA256: apiDigest,
            checksumsDownloadURL: checksumURL
        )
    }

    nonisolated static func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func validateNoEscapingSymlinks(inside rootDir: URL) throws {
        let fm = FileManager.default
        let resolvedRoot = rootDir.resolvingSymlinksInPath().path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"

        guard let enumerator = fm.enumerator(
            at: rootDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            throw UpdateSecurityError.invalidExtractedBundle("Could not inspect extracted directory.")
        }

        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                let dest = try fm.destinationOfSymbolicLink(atPath: itemURL.path)
                let resolvedTarget: URL
                if dest.hasPrefix("/") {
                    resolvedTarget = URL(fileURLWithPath: dest).standardizedFileURL
                } else {
                    resolvedTarget = itemURL.deletingLastPathComponent()
                        .appendingPathComponent(dest)
                        .standardizedFileURL
                }
                let resolvedPath = resolvedTarget.path
                if resolvedPath != resolvedRoot && !resolvedPath.hasPrefix(rootPrefix) {
                    throw UpdateSecurityError.unsafeArchiveSymlink(itemURL.lastPathComponent)
                }
            }
        }
    }

    nonisolated static func locateAndValidateApp(
        inside extractDir: URL,
        expectedVersion: SemanticVersion
    ) throws -> URL {
        try validateNoEscapingSymlinks(inside: extractDir)

        let fm = FileManager.default
        var candidateApps: [URL] = []

        let directApp = extractDir.appendingPathComponent("Glance.app")
        if fm.fileExists(atPath: directApp.path) {
            candidateApps.append(directApp)
        } else {
            let topItems = (try? fm.contentsOfDirectory(
                at: extractDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for item in topItems {
                let res = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if res?.isDirectory == true && res?.isSymbolicLink != true {
                    let nestedApp = item.appendingPathComponent("Glance.app")
                    if fm.fileExists(atPath: nestedApp.path) {
                        candidateApps.append(nestedApp)
                    }
                }
            }
        }

        guard candidateApps.count == 1 else {
            throw UpdateSecurityError.invalidExtractedBundle("Expected a single Glance.app inside archive.")
        }
        let appURL = candidateApps[0]

        let appResource = try appURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard appResource.isDirectory == true, appResource.isSymbolicLink != true else {
            throw UpdateSecurityError.invalidExtractedBundle("Extracted Glance.app is not a regular bundle directory.")
        }

        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw UpdateSecurityError.invalidExtractedBundle("Missing or unreadable Contents/Info.plist.")
        }

        guard let bundleID = plist["CFBundleIdentifier"] as? String, bundleID == expectedBundleID else {
            throw UpdateSecurityError.invalidExtractedBundle("Unexpected CFBundleIdentifier.")
        }
        guard let execName = plist["CFBundleExecutable"] as? String, execName == expectedExecutable else {
            throw UpdateSecurityError.invalidExtractedBundle("Unexpected CFBundleExecutable.")
        }
        guard let shortVersion = plist["CFBundleShortVersionString"] as? String,
              let parsedVersion = SemanticVersion(parsing: shortVersion),
              parsedVersion == expectedVersion else {
            throw UpdateSecurityError.invalidExtractedBundle("Bundle version does not match v\(expectedVersion.description).")
        }

        let execURL = appURL.appendingPathComponent("Contents/MacOS/\(execName)")
        guard fm.isExecutableFile(atPath: execURL.path) else {
            throw UpdateSecurityError.invalidExtractedBundle("Missing executable Contents/MacOS/\(execName).")
        }

        return appURL
    }

    nonisolated static func stripQuarantineAndVerifyCodeSignature(appURL: URL) throws {
        // Clear quarantine so URLSession-downloaded updates don't hit Gatekeeper prompts after replacement.
        _ = try? runTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", appURL.path])

        let verifyResult = try runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", appURL.path])
        guard verifyResult.exitCode == 0 else {
            let msg = verifyResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateSecurityError.codeSignatureInvalid(msg.isEmpty ? "exit \(verifyResult.exitCode)" : msg)
        }
    }

    nonisolated static func validateWritableTargetBundle(_ appURL: URL) throws {
        let std = appURL.standardizedFileURL
        guard std.pathExtension == "app" else {
            throw UpdateSecurityError.targetBundleNotUpdatable("Target bundle is not a .app directory.")
        }
        let path = std.path
        if path.hasPrefix("/Volumes/") {
            throw UpdateSecurityError.targetBundleNotUpdatable("Move Glance.app into /Applications before installing updates.")
        }
        if path.contains("/AppTranslocation/") {
            throw UpdateSecurityError.targetBundleNotUpdatable("Glance is running translocated by Gatekeeper. Move Glance.app to /Applications and clear quarantine (`xattr -cr /Applications/Glance.app`) first.")
        }
        let vals = try? std.resourceValues(forKeys: [.isSymbolicLinkKey])
        if vals?.isSymbolicLink == true {
            throw UpdateSecurityError.targetBundleNotUpdatable("Refusing in-place update on a symlinked app bundle.")
        }
        let parent = std.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateSecurityError.targetBundleNotUpdatable("Install folder '\(parent.path)' is read-only. Update manually or via Homebrew.")
        }
    }

    nonisolated static func runTool(_ executablePath: String, arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

private nonisolated final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url,
              UpdateSecurity.isAllowedRedirectDownloadURL(targetURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > UpdateSecurity.maxArchiveBytes {
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Required by URLSessionDownloadDelegate; file is handled synchronously/via async wrapper before return.
    }
}

@Observable
@MainActor
final class UpdaterController {
    enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate(version: String)
        case available(UpdateRelease)
        case downloading(version: String, progress: Double)
        case verifying(version: String)
        case installing(version: String)
        case failed(String)
    }

    private static let autoCheckKey = "GlanceSettings.automaticallyChecksForUpdates"
    private static let lastAutoCheckKey = "GlanceSettings.lastAutoUpdateCheckTimestamp"
    private static let autoCheckCooldown: TimeInterval = 6 * 60 * 60
    private static let periodicCheckInterval: UInt64 = 12 * 60 * 60 * 1_000_000_000

    private let onPrepareForRelaunch: @MainActor () -> Void
    private let currentVersionProvider: () -> SemanticVersion
    private let targetAppURLProvider: () -> URL
    private let session: URLSession

    private var backgroundLoopTask: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?
    private var hasStarted = false

    var state: UpdateState = .idle
    var availableRelease: UpdateRelease?
    var isPresentingUpdateUI: Bool = false

    var automaticallyChecksForUpdates: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoCheckKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey) }
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .available, .failed:
            return false
        }
    }

    var canCheckForUpdates: Bool { !isBusy }

    var downloadProgress: Double? {
        switch state {
        case .downloading(_, let progress):
            return progress
        case .verifying, .installing:
            return 1.0
        default:
            return nil
        }
    }

    var statusSubtitle: String {
        switch state {
        case .idle:
            return "SHA-256 verified updates from GitHub Releases"
        case .checking:
            return "Checking GitHub Releases…"
        case .upToDate(let version):
            return "Up to date (v\(version))"
        case .available(let release):
            let mb = String(format: "%.1f MB", Double(release.zipSizeBytes) / (1024 * 1024))
            return "v\(release.version.description) available (\(mb))"
        case .downloading(let version, let progress):
            return "Downloading v\(version) (\(Int((progress * 100).rounded()))%)…"
        case .verifying(let version):
            return "Verifying v\(version) SHA-256 & signature…"
        case .installing(let version):
            return "Installing v\(version) & relaunching…"
        case .failed(let message):
            return message
        }
    }

    init(
        onPrepareForRelaunch: @escaping @MainActor () -> Void = {},
        currentVersionProvider: @escaping @MainActor () -> SemanticVersion = {
            let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            return SemanticVersion(parsing: raw) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        },
        targetAppURLProvider: @escaping @MainActor () -> URL = { Bundle.main.bundleURL }
    ) {
        self.onPrepareForRelaunch = onPrepareForRelaunch
        self.currentVersionProvider = currentVersionProvider
        self.targetAppURLProvider = targetAppURLProvider

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)

        UserDefaults.standard.register(defaults: [Self.autoCheckKey: true])
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        backgroundLoopTask?.cancel()
        backgroundLoopTask = Task { @MainActor [weak self] in
            // Let launch finish before touching the network.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                if self.automaticallyChecksForUpdates && !self.isBusy && !self.isPresentingUpdateUI {
                    let last = UserDefaults.standard.double(forKey: Self.lastAutoCheckKey)
                    let elapsed = Date().timeIntervalSince1970 - last
                    if last <= 0 || elapsed >= Self.autoCheckCooldown {
                        await self.performCheck(interactive: false)
                    }
                }
                try? await Task.sleep(nanoseconds: Self.periodicCheckInterval)
            }
        }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        if let availableRelease {
            presentUpdateAvailableAlert(for: availableRelease)
            return
        }
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            await self?.performCheck(interactive: true)
        }
    }

    func installAvailableUpdate() {
        guard let release = availableRelease, !isBusy else { return }
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            await self?.downloadVerifyAndInstall(release: release)
        }
    }

    private func performCheck(interactive: Bool) async {
        state = .checking
        let feedURLString = "https://api.github.com/repos/\(UpdateSecurity.expectedOwnerRepo)/releases/latest"
        guard let feedURL = URL(string: feedURLString), UpdateSecurity.isAllowedFeedURL(feedURL) else {
            state = .failed("Invalid update feed URL.")
            return
        }

        do {
            var request = URLRequest(url: feedURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Glance/\(currentVersionProvider().description)", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdateSecurityError.invalidReleasePayload("Missing HTTP response.")
            }
            guard http.statusCode == 200 else {
                throw UpdateSecurityError.httpStatus(http.statusCode)
            }
            if !interactive {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey)
            }

            let release = try UpdateSecurity.parseLatestRelease(from: data)
            let current = currentVersionProvider()

            if release.version > current {
                availableRelease = release
                state = .available(release)
                if !Self.isScreenLocked() {
                    presentUpdateAvailableAlert(for: release)
                }
            } else {
                availableRelease = nil
                state = .upToDate(version: current.description)
                if interactive {
                    presentUpToDateAlert(currentVersion: current)
                }
            }
        } catch is CancellationError {
            state = .idle
        } catch {
            let msg = error.localizedDescription
            state = .failed(msg)
            if interactive {
                presentErrorAlert(title: "Update Check Failed", message: msg)
            }
        }
    }

    private func downloadVerifyAndInstall(release: UpdateRelease) async {
        let targetAppURL = targetAppURLProvider().standardizedFileURL
        do {
            try UpdateSecurity.validateWritableTargetBundle(targetAppURL)
        } catch {
            let msg = error.localizedDescription
            state = .failed(msg)
            presentErrorAlert(title: "Cannot Update In Place", message: msg)
            return
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.sukrutmannari.glance.updater.\(UUID().uuidString)", isDirectory: true)
        var handoffToSwapScript = false
        defer {
            if !handoffToSwapScript {
                try? FileManager.default.removeItem(at: workDir)
            }
        }

        do {
            try FileManager.default.createDirectory(
                at: workDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            // 1. Download and validate checksums.txt over HTTPS GitHub CDN
            state = .downloading(version: release.version.description, progress: 0)
            let checksumsText = try await fetchChecksumsText(from: release.checksumsDownloadURL)
            let expectedSHA256 = try UpdateSecurity.resolveExpectedSHA256(
                assetName: release.zipAssetName,
                checksumsText: checksumsText,
                apiDigest: release.zipAPISHA256
            )

            // 2. Download the release .zip via hardened redirect-enforcing delegate
            let zipLocalURL = workDir.appendingPathComponent(release.zipAssetName)
            try await downloadArchiveWithProgress(
                from: release.zipDownloadURL,
                to: zipLocalURL,
                version: release.version.description
            )

            // 3. Verify streaming SHA-256 against checksums.txt & GitHub digest
            state = .verifying(version: release.version.description)
            let actualSHA256 = try await Task.detached(priority: .userInitiated) {
                try UpdateSecurity.sha256Hex(fileURL: zipLocalURL)
            }.value
            guard actualSHA256 == expectedSHA256 else {
                throw UpdateSecurityError.sha256Mismatch(expected: expectedSHA256, actual: actualSHA256)
            }

            // 4. Extract archive safely using Apple's ditto, validate symlinks, Info.plist & codesign
            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

            let stagedAppURL = try await Task.detached(priority: .userInitiated) {
                let unzip = try UpdateSecurity.runTool(
                    "/usr/bin/ditto",
                    arguments: ["-xk", zipLocalURL.path, extractDir.path]
                )
                guard unzip.exitCode == 0 else {
                    let msg = unzip.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw UpdateSecurityError.invalidExtractedBundle("Archive extraction failed: \(msg)")
                }
                let appURL = try UpdateSecurity.locateAndValidateApp(
                    inside: extractDir,
                    expectedVersion: release.version
                )
                try UpdateSecurity.stripQuarantineAndVerifyCodeSignature(appURL: appURL)
                return appURL
            }.value

            // 5. Move staged .app onto the same filesystem parent directory for atomic rename(2) swap
            state = .installing(version: release.version.description)
            let parentDir = targetAppURL.deletingLastPathComponent()
            let pid = ProcessInfo.processInfo.processIdentifier
            let inPlaceStaged = parentDir.appendingPathComponent(".Glance-update-\(pid).app")
            let backupApp = parentDir.appendingPathComponent(".Glance-backup-\(pid).app")

            try? FileManager.default.removeItem(at: inPlaceStaged)
            try? FileManager.default.removeItem(at: backupApp)
            try FileManager.default.moveItem(at: stagedAppURL, to: inPlaceStaged)

            // 6. Release active camera/fingerprint USB claims cleanly before terminating
            onPrepareForRelaunch()

            // 7. Spawn detached atomic swap + rollback + relaunch helper
            try spawnAtomicReplaceAndRelaunch(
                oldPID: pid,
                targetAppPath: targetAppURL.path,
                stagedAppPath: inPlaceStaged.path,
                backupAppPath: backupApp.path,
                workDirPath: workDir.path
            )
            handoffToSwapScript = true
            NSApp.terminate(nil)
        } catch is CancellationError {
            state = .available(release)
        } catch {
            let msg = error.localizedDescription
            state = .failed(msg)
            presentErrorAlert(title: "Update Installation Failed", message: msg)
        }
    }

    private func fetchChecksumsText(from url: URL) async throws -> String {
        guard UpdateSecurity.isAllowedInitialAssetURL(url) else {
            throw UpdateSecurityError.untrustedURL(url.absoluteString)
        }
        let redirectGuard = UpdateDownloadDelegate { _ in }
        let guardSession = URLSession(configuration: session.configuration, delegate: redirectGuard, delegateQueue: nil)
        defer { guardSession.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("Glance/\(currentVersionProvider().description)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await guardSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateSecurityError.missingChecksumsAsset
        }
        guard http.statusCode == 200 else {
            throw UpdateSecurityError.httpStatus(http.statusCode)
        }
        guard data.count <= UpdateSecurity.maxChecksumsBytes,
              let text = String(data: data, encoding: .utf8) else {
            throw UpdateSecurityError.checksumsTooLarge
        }
        return text
    }

    private func downloadArchiveWithProgress(from url: URL, to destinationURL: URL, version: String) async throws {
        guard UpdateSecurity.isAllowedInitialAssetURL(url) else {
            throw UpdateSecurityError.untrustedURL(url.absoluteString)
        }
        let delegate = UpdateDownloadDelegate { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .downloading = self.state {
                    self.state = .downloading(version: version, progress: fraction)
                }
            }
        }
        let downloadSession = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
        defer { downloadSession.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("Glance/\(currentVersionProvider().description)", forHTTPHeaderField: "User-Agent")

        let (tempFileURL, response) = try await downloadSession.download(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateSecurityError.invalidReleasePayload("Missing download HTTP response.")
        }
        guard http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tempFileURL)
            throw UpdateSecurityError.httpStatus(http.statusCode)
        }
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)
    }

    private nonisolated func spawnAtomicReplaceAndRelaunch(
        oldPID: Int32,
        targetAppPath: String,
        stagedAppPath: String,
        backupAppPath: String,
        workDirPath: String
    ) throws {
        // Parameters passed strictly as argv ($1..$5) — zero shell string interpolation.
        let swapScript = #"""
        OLD_PID="$1"
        TARGET="$2"
        STAGED="$3"
        BACKUP="$4"
        WORKDIR="$5"
        i=0
        while kill -0 "$OLD_PID" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -ge 150 ]; then
            rm -rf "$STAGED" "$WORKDIR"
            exit 1
          fi
          sleep 0.1
        done
        if mv "$TARGET" "$BACKUP"; then
          if mv "$STAGED" "$TARGET"; then
            rm -rf "$BACKUP" "$WORKDIR"
            exec /usr/bin/open -n "$TARGET"
          else
            mv "$BACKUP" "$TARGET" 2>/dev/null || true
            rm -rf "$STAGED" "$WORKDIR"
            /usr/bin/open -n "$TARGET" 2>/dev/null || true
            exit 1
          fi
        else
          rm -rf "$STAGED" "$WORKDIR"
          exit 1
        fi
        """#

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [
            "-c", swapScript, "glance-updater",
            String(oldPID), targetAppPath, stagedAppPath, backupAppPath, workDirPath,
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private func presentUpdateAvailableAlert(for release: UpdateRelease) {
        isPresentingUpdateUI = true
        defer { isPresentingUpdateUI = false }

        NSApp.activate(ignoringOtherApps: true)
        let current = currentVersionProvider().description
        let mb = String(format: "%.1f MB", Double(release.zipSizeBytes) / (1024 * 1024))
        let trimmedNotes = release.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmedNotes.count > 650 ? String(trimmedNotes.prefix(650)) + "…" : trimmedNotes

        let alert = NSAlert()
        alert.messageText = "Glance v\(release.version.description) is available"
        alert.informativeText = """
        You have Glance v\(current). Ready to download v\(release.version.description) (\(mb)), verify its SHA-256 checksum & code signature, and relaunch.
        \(preview.isEmpty ? "" : "\n\n\(preview)")
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Install & Relaunch")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "View on GitHub")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            installAvailableUpdate()
        case .alertThirdButtonReturn:
            NSWorkspace.shared.open(release.htmlURL)
        default:
            break
        }
    }

    private func presentUpToDateAlert(currentVersion: SemanticVersion) {
        isPresentingUpdateUI = true
        defer { isPresentingUpdateUI = false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "You're up to date"
        alert.informativeText = "Glance v\(currentVersion.description) is the latest release on GitHub."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func presentErrorAlert(title: String, message: String) {
        isPresentingUpdateUI = true
        defer { isPresentingUpdateUI = false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open GitHub Releases")
        if alert.runModal() == .alertSecondButtonReturn,
           let url = URL(string: "https://github.com/\(UpdateSecurity.expectedOwnerRepo)/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}

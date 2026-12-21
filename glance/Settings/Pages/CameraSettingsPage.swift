//
//  CameraSettingsPage.swift
//  glance
//

import AppKit
import SwiftUI

struct CameraSettingsPage: View {
    @Bindable var pocController: POCController
    /// Seeded from the last discovery, then refreshed off the main thread in
    /// `.task` — a discovery (and an `AVCaptureSession`) built in a `@State`
    /// initializer runs synchronously every time this view is constructed,
    /// which stalled the swipe onto this page.
    @State private var devices: [CameraDevice] = CameraDeviceCatalog.lastKnownDevices
    @Bindable private var settings = GlanceSettings.shared
    /// Created on first "Show preview", not up front — see `devices`.
    @State private var previewCamera: CameraManager?
    @State private var isPreviewShown = false
    @State private var usbScanReport: USBIRScanReport?
    @State private var isScanningUSB = false
    @State private var usbCopiedFeedback = false

    @State private var isUnlocking = false
    @State private var sessionError: String?

    private var isSessionUnlocked: Bool { pocController.isSessionUnlocked }

    var body: some View {
        ZStack(alignment: .top) {
            lockedState
                .opacity(isSessionUnlocked ? 0 : 1)
                .allowsHitTesting(!isSessionUnlocked)
                .accessibilityHidden(isSessionUnlocked)

            unlockedState
                .opacity(isSessionUnlocked ? 1 : 0)
                .allowsHitTesting(isSessionUnlocked)
                .accessibilityHidden(!isSessionUnlocked)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: isSessionUnlocked)
        // Gated on isSessionUnlocked so the header's refresh icon doesn't
        // show while this page is displaying the locked prompt.
        .preference(
            key: HeaderTrailingActionKey.self,
            value: isSessionUnlocked ? HeaderAction(perform: refreshDevices) : nil
        )
        .onAppear { pocController.refreshCredentialStatus() }
        .task {
            devices = await CameraDeviceCatalog.loadAvailableDevices()
            if usbScanReport == nil {
                runUSBScan()
            }
        }
        .onChange(of: isSessionUnlocked) { _, unlocked in
            guard !unlocked else { return }
            hidePreview()
        }
        .onDisappear { hidePreview() }
        // Password/name/enrollment flows run in the notch, outside this
        // window, so nothing else prompts a re-check once one closes.
        .onChange(of: NotchOverlayController.shared.phase) { _, newPhase in
            guard newPhase == .closed else { return }
            pocController.refreshCredentialStatus()
        }
    }

    // MARK: - Locked

    private var lockedState: some View {
        GlanceOffStateView(isUnlocking: isUnlocking, error: sessionError, action: unlock)
    }

    // MARK: - Unlocked

    private var unlockedState: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsGroup {
                cameraPicker(title: "Default", selection: $settings.defaultCameraID)
                SettingsGroupDivider()
                cameraPicker(title: "Built-in display", selection: $settings.builtInDisplayCameraID)
                SettingsGroupDivider()
                cameraPicker(title: "External display", selection: $settings.externalDisplayCameraID)
            }

            SettingsSectionTitle(text: "Preview")
            .padding(.bottom, -4)
            previewArea
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: SettingsMetrics.rowRadius)
                        .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
                )

            if isPreviewShown, let error = previewCamera?.errorMessage {
                SettingsCaption(text: error)
            }

            usbIRCheckerSection
        }
        .onChange(of: settings.defaultCameraID) { restartPreview() }
        .onChange(of: settings.builtInDisplayCameraID) { restartPreview() }
        .onChange(of: settings.externalDisplayCameraID) { restartPreview() }
    }

    // MARK: - On-Device USB IR Sensor Checker

    private var usbIRCheckerSection: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsSectionTitle(text: "USB IR Sensor Checker")
                .padding(.bottom, -4)

            SettingsGroup {
                SettingsActionRowContent(
                    title: "USB Bus Scanner",
                    subtitle: usbScanReport?.summary ?? "Check all USB buses for an unclaimed Windows Hello IR stream",
                    buttonTitle: isScanningUSB ? "Scanning…" : "Scan USB",
                    isEnabled: !isScanningUSB
                ) {
                    runUSBScan()
                }

                if let report = usbScanReport {
                    if report.streams.isEmpty {
                        SettingsGroupDivider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No USB Video Class (UVC) cameras found.")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SettingsMetrics.textPrimary)
                            Text("On a Hackintosh, ensure USBToolBox / USBMap includes the internal HSxx port for your webcam.")
                                .font(.system(size: 11))
                                .foregroundStyle(SettingsMetrics.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                        .padding(.vertical, 10)
                    } else {
                        ForEach(report.streams) { stream in
                            SettingsGroupDivider()
                            usbStreamRow(stream, recommended: report.recommended)
                        }
                    }

                    SettingsGroupDivider()

                    HStack(spacing: 10) {
                        Text(report.recommended != nil
                             ? "Sensor ready for Glance unlock & sudo PAM."
                             : "RGB webcam still works if no IR sensor is available.")
                            .font(.system(size: 11))
                            .foregroundStyle(SettingsMetrics.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 8)

                        if report.streams.contains(where: \.isLikelyIR) {
                            Button("Auto") {
                                resetSelectedSensor()
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(SettingsMetrics.neutralButtonFill, in: Capsule())
                        }

                        Button(usbCopiedFeedback ? "Copied!" : "Copy Report") {
                            copyUSBReportToClipboard()
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(GlanceTheme.accent)
                        .buttonStyle(.plain)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(GlanceTheme.accent.opacity(0.14), in: Capsule())
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                    .padding(.vertical, 9)
                }
            }
        }
    }

    private func usbStreamRow(_ stream: USBIRStreamInfo, recommended: USBIRRecommendedSensor?) -> some View {
        let isSelected = recommended?.vid == stream.vid
            && recommended?.pid == stream.pid
            && recommended?.vsIface == stream.vsIface

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(stream.product)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .lineLimit(1)

                    Text("\(stream.vidHex):\(stream.pidHex)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(SettingsMetrics.neutralButtonFill, in: Capsule())

                    Text("Port \(stream.portPath)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                }

                let xuNote = stream.hasMicrosoftIrXu ? " • IR XU #\(stream.irXuUnit)" : ""
                Text("VC IF#\(stream.vcIface) → VS IF#\(stream.vsIface) • EP \(stream.epHex) • \(stream.formatName) \(stream.width)×\(stream.height) @ \(Int(stream.fps.rounded()))fps\(xuNote)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    usbStatusBadge(for: stream)
                    Text(stream.reason)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsMetrics.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 6)

            if stream.isLikelyIR && stream.claimable {
                Button {
                    selectIRSensor(stream)
                } label: {
                    Text(isSelected ? "Active" : "Use")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isSelected ? GlanceTheme.statusGranted : .white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? GlanceTheme.statusGranted.opacity(0.16) : GlanceTheme.accent,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func usbStatusBadge(for stream: USBIRStreamInfo) -> some View {
        let (title, color): (String, Color) = {
            switch stream.status {
            case "IR_READY": return ("IR Ready", GlanceTheme.statusGranted)
            case "IR_BUSY", "LOCKED": return ("Busy", SettingsMetrics.cautionColor)
            default: return ("RGB Webcam", SettingsMetrics.textSecondary)
            }
        }()

        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }

    /// Live feed, or a placeholder until "Show preview" is tapped — opening
    /// this page alone should never request camera access.
    @ViewBuilder
    private var previewArea: some View {
        if isPreviewShown, let previewCamera {
            CameraPreviewView(
                session: previewCamera.session,
                irImage: previewCamera.currentFrame?.image,
                isIRMode: previewCamera.isUsingIRCamera,
                faces: []
            )
            .overlay(alignment: .bottomLeading) {
                if previewCamera.isUsingIRCamera {
                    Label("Windows Hello IR • 640×360", systemImage: "camera.metering.spot")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                }
            }
        } else {
            ZStack {
                SettingsMetrics.rowColor
                SettingsPrimaryButton(title: "Show preview", action: showPreview)
            }
        }
    }

    private func showPreview() {
        let camera = previewCamera ?? CameraManager()
        previewCamera = camera
        isPreviewShown = true
        Task { await camera.start() }
    }

    private func hidePreview() {
        guard isPreviewShown else { return }
        previewCamera?.stop()
        isPreviewShown = false
    }

    /// `CameraManager` only re-resolves its device on `start()`, so restart
    /// it to reflect a new pick. No-op while hidden — picking a camera must
    /// not be what quietly turns it on.
    private func restartPreview() {
        guard isPreviewShown, let previewCamera else { return }
        previewCamera.stop()
        Task { await previewCamera.start() }
    }

    private func cameraPicker(title: String, selection: Binding<String?>) -> some View {
        SettingsRowContent(title: title) {
            if isContinuityCamera(selection.wrappedValue) {
                SettingsInfoButton(text: Self.continuityCameraWarning, style: .warning)
                    .padding(.trailing, 2)
            }
            SettingsMenuPickerPill(label: cameraLabel(for: selection.wrappedValue)) {
                Button(defaultCameraTitle) { selection.wrappedValue = nil }
                ForEach(devices) { device in
                    Button(device.name) { selection.wrappedValue = device.id }
                }
            }
        }
    }

    /// Fired by the header's refresh icon (see `HeaderTrailingActionKey`).
    private func refreshDevices() {
        Task { devices = await CameraDeviceCatalog.loadAvailableDevices() }
        runUSBScan()
    }

    private func runUSBScan() {
        guard !isScanningUSB else { return }
        isScanningUSB = true
        let wasShowingIRPreview = isPreviewShown && (previewCamera?.isUsingIRCamera == true)
        if wasShowingIRPreview {
            previewCamera?.stop()
        }

        Task {
            let report = await Task.detached(priority: .userInitiated) {
                MacFaceIDEngine.scanUSBCameras(saveConfig: false)
            }.value
            let updatedDevices = await CameraDeviceCatalog.loadAvailableDevices()
            usbScanReport = report
            devices = updatedDevices
            isScanningUSB = false
            if wasShowingIRPreview, isPreviewShown, let previewCamera {
                await previewCamera.start()
            }
        }
    }

    private func selectIRSensor(_ stream: USBIRStreamInfo) {
        let wasShowingIRPreview = isPreviewShown && (previewCamera?.isUsingIRCamera == true)
        if wasShowingIRPreview {
            previewCamera?.stop()
        }
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                MacFaceIDEngine.selectIRSensor(stream)
            }.value
            if let report {
                usbScanReport = report
            }
            settings.defaultCameraID = CameraDeviceCatalog.windowsHelloIRCameraID
            MacFaceIDEngine.shared.syncConfigFromCameraSettings()
            devices = await CameraDeviceCatalog.loadAvailableDevices()
            if wasShowingIRPreview, isPreviewShown, let previewCamera {
                await previewCamera.start()
            }
        }
    }

    private func resetSelectedSensor() {
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                MacFaceIDEngine.resetSelectedIRSensor()
            }.value
            if let report {
                usbScanReport = report
            }
            settings.defaultCameraID = nil
            MacFaceIDEngine.shared.syncConfigFromCameraSettings()
            devices = await CameraDeviceCatalog.loadAvailableDevices()
        }
    }

    private func copyUSBReportToClipboard() {
        let wasShowingIRPreview = isPreviewShown && (previewCamera?.isUsingIRCamera == true)
        if wasShowingIRPreview {
            previewCamera?.stop()
        }
        Task {
            let text = await Task.detached(priority: .userInitiated) {
                MacFaceIDEngine.scanUSBCamerasTextReport()
            }.value
            let output = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? usbScanReport?.summary ?? "No USB report available."
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(output, forType: .string)
            usbCopiedFeedback = true
            if wasShowingIRPreview, isPreviewShown, let previewCamera {
                await previewCamera.start()
            }
            try? await Task.sleep(for: .seconds(1.5))
            usbCopiedFeedback = false
        }
    }

    /// An iPhone pick works for the preview and Face Lab, but never on the lock screen (see `CameraDeviceCatalog.isUsable`).
    private func isContinuityCamera(_ id: String?) -> Bool {
        guard let id else { return false }
        return devices.contains { $0.id == id && $0.isContinuityCamera }
    }

    private static let continuityCameraWarning =
        "MacOS doesn't allow an iPhone camera start while your Mac is locked, so Glance uses another camera on the lock screen."

        private var defaultCameraTitle: String {
            devices.contains { $0.isIRCamera } ? "System default (Auto: IR)" : "System default"
        }

        private func cameraLabel(for id: String?) -> String {
        guard let id, let device = devices.first(where: { $0.id == id }) else {
            return defaultCameraTitle
        }
        return device.name
    }

    // MARK: - Actions

    private func unlock() {
        isUnlocking = true
        sessionError = nil
        Task {
            await pocController.unlockSession()
            sessionError = pocController.sessionError
            isUnlocking = false
        }
    }
}

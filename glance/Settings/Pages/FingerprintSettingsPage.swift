//
//  FingerprintSettingsPage.swift
//  glance
//
//  Universal Touch ID management for Broadcom ControlVault 3/3+ and ~266
//  libfprint USB sensors, multi-finger enrollment, scanner, and hardened PAM sudo.
//

import AppKit
import SwiftUI

struct FingerprintSettingsPage: View {
    let environment: AppEnvironment
    @Bindable private var settings = GlanceSettings.shared

    private enum ActivePopup {
        case addFinger
        case rename(FingerprintProfile)
    }

    @State private var profiles: [FingerprintProfile] = FingerprintEngine.shared.profiles()
    @State private var usbReport: USBFingerprintScanReport?
    @State private var isScanningUSB = false
    @State private var copiedTextFeedback = false
    @State private var pamEnabled = FingerprintEngine.isPAMModuleEnabled()
    @State private var pamSynced = FingerprintEngine.isPAMStoreSynced()

    @State private var isEnrolling = false
    @State private var enrollStep = 0
    @State private var enrollTarget = 12
    @State private var enrollMessage = "Place center of finger firmly on sensor"
    @State private var enrollError: String?

    @State private var isTesting = false
    @State private var testStatusMessage: String?
    @State private var testDidMatch: Bool?

    @State private var activePopup: ActivePopup?
    @State private var labelDraft = ""
    @State private var profilePendingDelete: FingerprintProfile?

    @State private var isUnlocking = false
    @State private var sessionError: String?

    private var isSessionUnlocked: Bool { environment.pocController.isSessionUnlocked }
    private var activeCount: Int { profiles.filter { $0.enabled }.count }

    private var isPopupPresented: Binding<Bool> {
        Binding(
            get: { activePopup != nil },
            set: { newValue in
                if !newValue {
                    activePopup = nil
                    labelDraft = ""
                }
            }
        )
    }

    private var pamInstallCommand: String {
        let scriptPath = FingerprintEngine.resolvedPAMInstallScriptPath()
            ?? "/Applications/Glance.app/Contents/Resources/MacFaceID/pam/install_cvfp_pam.sh"
        return "sudo bash \"\(scriptPath)\""
    }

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
        .preference(
            key: HeaderTrailingActionKey.self,
            value: isSessionUnlocked ? HeaderAction(perform: refreshAll) : nil
        )
        .onAppear {
            refreshAll()
        }
        .onDisappear {
            if isEnrolling || isTesting {
                FingerprintEngine.shared.cancel()
                environment.fingerprintUnlockCoordinator.setSettingsSessionActive(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: FingerprintEngine.profilesDidChangeNotification)) { _ in
            profiles = FingerprintEngine.shared.profiles()
            pamSynced = FingerprintEngine.isPAMStoreSynced()
        }
        .settingsPopup(isPresented: isPopupPresented) {
            switch activePopup {
            case .addFinger:
                FingerprintLabelPopup(
                    icon: "touchid",
                    title: "Add Fingerprint",
                    subtitle: "Give this finger a label (e.g. Right Index or Left Thumb).",
                    placeholder: "Finger \(profiles.count + 1)",
                    buttonTitle: usbReport?.recommended?.backend == "libfprint"
                        ? "Start Fingerprint Capture"
                        : "Start 12-Tap Capture",
                    name: $labelDraft,
                    onConfirm: confirmAddFinger
                )
            case .rename(let profile):
                FingerprintLabelPopup(
                    icon: "pencil.circle.fill",
                    title: "Rename Fingerprint",
                    subtitle: "Choose a label for this enrolled finger.",
                    placeholder: profile.name,
                    buttonTitle: "Save Label",
                    name: $labelDraft,
                    onConfirm: { confirmRename(profile) }
                )
            case nil:
                EmptyView()
            }
        }
        .alert(
            "Remove \"\(profilePendingDelete?.name ?? "Fingerprint")\"?",
            isPresented: Binding(
                get: { profilePendingDelete != nil },
                set: { if !$0 { profilePendingDelete = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                profilePendingDelete = nil
            }
            Button("Remove", role: .destructive) {
                if let target = profilePendingDelete {
                    withAnimation(SettingsMetrics.rowTransitionAnimation) {
                        FingerprintEngine.shared.deleteProfile(id: target.id)
                        profiles = FingerprintEngine.shared.profiles()
                        testStatusMessage = nil
                        testDidMatch = nil
                    }
                }
                profilePendingDelete = nil
            }
        } message: {
            Text("Glance immediately blocks removed fingers from unlocking your Mac (fail-closed handle allowlist). Re-sync PAM if using sudo fingerprint unlock.")
        }
    }

    private var lockedState: some View {
        GlanceOffStateView(isUnlocking: isUnlocking, error: sessionError, action: unlock)
    }

    private var unlockedState: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            headerCard

            if isEnrolling {
                enrollmentProgressCard
            }

            if profiles.isEmpty && !isEnrolling {
                emptyStateCard
            } else if !profiles.isEmpty {
                fingersSection
                verificationCard
            }

            usbCheckerSection
            pamSection

            SettingsCaption(
                text: "Supports ControlVault 3/3+ (0a5c:5840–5845, 5864–5867) ECDH P-256 + libfprint Match-on-Chip & NBIS USB readers (Synaptics, Goodix MOC, ELAN, EgisTec, FPC, FocalTech, Realtek, UPEK, AuthenTec, Validity) with strict 0600 stores and fail-closed verification."
            )
            .padding(.horizontal, SettingsMetrics.sectionTitleHorizontalInset)
            .padding(.top, 2)
        }
    }

    // MARK: - Header

    private var headerCard: some View {
        SettingsGroup {
            HStack(spacing: 12) {
                Image(systemName: "touchid")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(usbReport?.supportedCount ?? 0 > 0 ? GlanceTheme.accent : SettingsMetrics.textTertiary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(usbReport?.recommended?.product ?? "USB Fingerprint Sensors")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)

                    Text(headerSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                }

                Spacer(minLength: 8)

                let rec = usbReport?.recommended
                let ready = (usbReport?.supportedCount ?? 0) > 0
                let badgeText = ready ? (rec?.backend == "libfprint" ? (rec?.driver ?? "libfprint").uppercased() : "CV3 Ready") : "No Reader"
                Text(badgeText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(ready ? GlanceTheme.statusGranted : SettingsMetrics.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (ready ? GlanceTheme.statusGranted.opacity(0.14) : SettingsMetrics.neutralButtonFill),
                        in: Capsule()
                    )
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 12)

            SettingsGroupDivider()

            SettingsRowContent(
                title: "Enable Fingerprint Unlock",
                subtitle: FingerprintPolicy.shared.blockMessage
                    ?? "Works alongside Face ID — whichever authenticates first unlocks your Mac"
            ) {
                GlanceToggle(isOn: Binding(
                    get: { environment.fingerprintUnlockCoordinator.isEnabled },
                    set: { environment.fingerprintUnlockCoordinator.isEnabled = $0 }
                ))
            }

            SettingsGroupDivider()

            SettingsRowContent(
                title: "Answer macOS Password Windows",
                subtitle: "Touch the sensor when macOS asks for your Mac password. Only answer windows you expected"
            ) {
                GlanceToggle(isOn: Binding(
                    get: { environment.systemPromptCoordinator.isEnabled },
                    set: { environment.systemPromptCoordinator.isEnabled = $0 }
                ))
            }
        }
    }

    private var headerSubtitle: String {
        if profiles.isEmpty {
            return "ControlVault 3/3+ & 266+ libfprint USB sensors"
        }
        let unit = activeCount == 1 ? "finger" : "fingers"
        let backendTag = profiles.contains(where: { $0.backend == "libfprint" })
            ? (profiles.contains(where: { $0.backend == "cv3" }) ? "CV3 + libfprint" : "libfprint hardware/NBIS")
            : "ECDH P-256 hardware match"
        return "\(activeCount) of \(profiles.count) \(unit) active • \(backendTag)"
    }

    // MARK: - Live Enrollment Progress

    private var enrollmentProgressCard: some View {
        SettingsGroup {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .stroke(SettingsMetrics.neutralButtonFill, lineWidth: 5)
                        .frame(width: 58, height: 58)

                    Circle()
                        .trim(from: 0, to: CGFloat(enrollStep) / CGFloat(max(enrollTarget, 1)))
                        .stroke(GlanceTheme.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .frame(width: 58, height: 58)
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.25), value: enrollStep)

                    Image(systemName: "touchid")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(GlanceTheme.accent)
                }

                Text("Enrolling Fingerprint (\(enrollStep)/\(enrollTarget))")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)

                Text(enrollMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .multilineTextAlignment(.center)

                Button("Cancel") {
                    FingerprintEngine.shared.cancel()
                    isEnrolling = false
                    environment.fingerprintUnlockCoordinator.setSettingsSessionActive(false)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsMetrics.textSecondary)
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(SettingsMetrics.neutralButtonFill, in: Capsule())
            }
            .frame(maxWidth: .infinity)
            .padding(16)
        }
    }

    // MARK: - Empty State

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            SettingsGroup {
                SettingsEmptyStateView(
                    icon: "touchid",
                    message: "No fingerprints enrolled yet",
                    buttonTitle: "Add Fingerprint",
                    isButtonEnabled: (usbReport?.supportedCount ?? 0) > 0 && !isTesting,
                    caption: enrollError ?? ((usbReport?.supportedCount ?? 0) > 0
                        ? "Requires multiple clean touches/swipes shifting center, tip, and edges."
                        : "Connect a ControlVault 3/3+ or supported libfprint USB reader first.")
                ) {
                    presentAddFingerPopup()
                }
                .padding(.vertical, 16)
            }
        }
    }

    // MARK: - Enrolled Fingers List

    private var fingersSection: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            HStack {
                SettingsSectionTitle(text: "Fingerprints")
                Spacer()
                Button(action: presentAddFingerPopup) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SettingsMetrics.neutralButtonFill))
                        .overlay(
                            Circle()
                                .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isEnrolling || isTesting)
                .opacity((isEnrolling || isTesting) ? 0.45 : 1)
                .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
                .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
            }
            .padding(.bottom, -4)

            if let enrollError {
                SettingsCaption(text: enrollError)
                    .foregroundStyle(GlanceTheme.statusDenied)
                    .padding(.horizontal, SettingsMetrics.sectionTitleHorizontalInset)
            }

            SettingsGroup {
                ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                    if index > 0 { SettingsGroupDivider() }
                    fingerRow(profile)
                }
            }
        }
    }

    private func fingerRow(_ profile: FingerprintProfile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "touchid")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(profile.enabled ? GlanceTheme.accent : SettingsMetrics.textTertiary)
                .frame(width: 34, height: 34)
                .background(
                    (profile.enabled ? GlanceTheme.accent.opacity(0.14) : SettingsMetrics.neutralButtonFill),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(profile.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(profile.enabled ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)

                    Button {
                        presentRenamePopup(for: profile)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10.5))
                            .foregroundStyle(SettingsMetrics.textTertiary)
                    }
                    .buttonStyle(.plain)
                }

                let idTag = profile.backend == "libfprint"
                    ? "libfprint • \(profile.driver ?? "usb")"
                    : (profile.handle > 0
                        ? String(format: "CV3 • %@:%@ • 0x%x", profile.vid, profile.pid, profile.handle)
                        : "CV3 • \(profile.vid):\(profile.pid)")
                Text(idTag)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsMetrics.textTertiary)
            }

            Spacer(minLength: 8)

            Button {
                profilePendingDelete = profile
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .help("Remove fingerprint")

            GlanceToggle(isOn: Binding(
                get: { profile.enabled },
                set: { enabled in
                    withAnimation(SettingsMetrics.rowTransitionAnimation) {
                        FingerprintEngine.shared.setProfileEnabled(enabled, id: profile.id)
                        profiles = FingerprintEngine.shared.profiles()
                    }
                }
            ))
        }
        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
        .padding(.vertical, 10)
    }

    // MARK: - Verification Test Card

    private var verificationCard: some View {
        SettingsGroup {
            SettingsActionRowContent(
                title: "Verify Enrolled Finger",
                subtitle: testStatusMessage ?? "Run a live hardware match against active fingerprints",
                buttonTitle: isTesting ? "Touch Sensor…" : "Test Match",
                isEnabled: !isTesting && !isEnrolling && activeCount > 0 && (usbReport?.supportedCount ?? 0) > 0
            ) {
                runTestMatch()
            }
        }
    }

    // MARK: - On-Device USB Fingerprint Checker

    private var usbCheckerSection: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsSectionTitle(text: "On-Device USB Fingerprint Checker")
                .padding(.bottom, -4)

            SettingsGroup {
                SettingsActionRowContent(
                    title: "USB Biometric Scanner",
                    subtitle: usbReport?.summary ?? "Check USB buses for ControlVault 3/3+, Synaptics, Goodix MOC, ELAN, EgisTec, FPC & more",
                    buttonTitle: isScanningUSB ? "Scanning…" : "Scan USB",
                    isEnabled: !isScanningUSB
                ) {
                    runUSBScan()
                }

                if let report = usbReport {
                    if !report.diagNote.isEmpty {
                        SettingsGroupDivider()
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(SettingsMetrics.cautionColor)
                                .font(.system(size: 13))
                            Text(report.diagNote)
                                .font(.system(size: 11))
                                .foregroundStyle(SettingsMetrics.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                        .padding(.vertical, 10)
                    }

                    ForEach(report.devices) { dev in
                        SettingsGroupDivider()
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(dev.product)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(SettingsMetrics.textPrimary)
                                    Text("\(dev.vid):\(dev.pid)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(SettingsMetrics.textSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(SettingsMetrics.neutralButtonFill, in: Capsule())
                                    Text("Port \(dev.portPath)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(SettingsMetrics.textTertiary)
                                }
                                Text(dev.reason)
                                    .font(.system(size: 11))
                                    .foregroundStyle(SettingsMetrics.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Text(dev.supported ? "Supported" : "Fail-Closed")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(dev.supported ? GlanceTheme.statusGranted : GlanceTheme.statusDenied)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    (dev.supported ? GlanceTheme.statusGranted : GlanceTheme.statusDenied).opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                        .padding(.vertical, 10)
                    }

                    SettingsGroupDivider()

                    HStack {
                        Button("Reset Stuck Sensor State") {
                            _ = FingerprintEngine.shared.resetHardwareState()
                            runUSBScan()
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .buttonStyle(.plain)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(SettingsMetrics.neutralButtonFill, in: Capsule())
                        .disabled(isEnrolling || isTesting || report.supportedCount == 0)

                        Spacer()

                        Button("Copy Report") {
                            copyUSBReport()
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

    // MARK: - Hardened PAM sudo Setup

    private var pamSection: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsSectionTitle(text: "Terminal sudo PAM")
                .padding(.bottom, -4)

            SettingsGroup {
                SettingsActionRowContent(
                    title: pamEnabled
                        ? (pamSynced ? "Hardened PAM Active" : "PAM Installed (Needs Template Sync)")
                        : "Install Hardened PAM for sudo",
                    subtitle: "Uses immutable root-owned verifier and 0600 root template allowlist (never runs user scripts as root)",
                    buttonTitle: copiedTextFeedback ? "Copied!" : "Copy Install Cmd"
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pamInstallCommand, forType: .string)
                    copiedTextFeedback = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedTextFeedback = false
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func refreshAll() {
        profiles = FingerprintEngine.shared.profiles()
        pamEnabled = FingerprintEngine.isPAMModuleEnabled()
        pamSynced = FingerprintEngine.isPAMStoreSynced()
        runUSBScan()
    }

    private func runUSBScan() {
        guard !isScanningUSB else { return }
        isScanningUSB = true
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                FingerprintEngine.scanUSBReaders()
            }.value
            usbReport = report
            isScanningUSB = false
        }
    }

    private func presentAddFingerPopup() {
        labelDraft = ""
        enrollError = nil
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = .addFinger
        }
    }

    private func presentRenamePopup(for profile: FingerprintProfile) {
        labelDraft = profile.name
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = .rename(profile)
        }
    }

    private func confirmAddFinger() {
        let chosen = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = chosen.isEmpty ? "Finger \(profiles.count + 1)" : chosen
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = nil
        }
        labelDraft = ""

        environment.fingerprintUnlockCoordinator.setSettingsSessionActive(true)
        isEnrolling = true
        enrollStep = 0
        enrollTarget = usbReport?.recommended?.backend == "libfprint" ? 8 : 12
        enrollMessage = "Connecting to fingerprint sensor…"
        enrollError = nil
        testStatusMessage = nil

        let rec = usbReport?.recommended
        FingerprintEngine.shared.enroll(
            name: name,
            targetBackend: rec?.backend,
            driver: rec?.driver,
            deviceId: rec?.deviceId,
            onEvent: { evt in
                enrollStep = evt.step
                enrollTarget = max(1, evt.target)
                enrollMessage = evt.message
            },
            onComplete: { ok, msg in
                isEnrolling = false
                environment.fingerprintUnlockCoordinator.setSettingsSessionActive(false)
                profiles = FingerprintEngine.shared.profiles()
                if !ok {
                    enrollError = msg
                }
                pamSynced = FingerprintEngine.isPAMStoreSynced()
            }
        )
    }

    private func confirmRename(_ profile: FingerprintProfile) {
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = nil
        }
        labelDraft = ""
        guard !trimmed.isEmpty else { return }
        FingerprintEngine.shared.renameProfile(id: profile.id, name: trimmed)
        profiles = FingerprintEngine.shared.profiles()
    }

    private func runTestMatch() {
        guard !isTesting && !isEnrolling && activeCount > 0 else { return }
        environment.fingerprintUnlockCoordinator.setSettingsSessionActive(true)
        isTesting = true
        testDidMatch = nil
        testStatusMessage = "Touch your fingerprint sensor now…"

        Task {
            let outcome = await FingerprintEngine.shared.verify(timeoutSeconds: 15)
            isTesting = false
            environment.fingerprintUnlockCoordinator.setSettingsSessionActive(false)
            switch outcome {
            case .matched(let h):
                testDidMatch = true
                testStatusMessage = h > 0
                    ? String(format: "Matched enrolled handle 0x%x!", h)
                    : "Matched enrolled template!"
            case .noMatch:
                testDidMatch = false
                testStatusMessage = "Finger did not match any enabled enrolled template."
            case .badRead:
                testDidMatch = false
                testStatusMessage = "Finger not read well. Lay it flat and try again."
            case .timeout:
                testDidMatch = false
                testStatusMessage = "Timed out waiting for touch."
            case .unavailable(let err):
                testDidMatch = false
                testStatusMessage = err
            }
        }
    }

    private func copyUSBReport() {
        Task {
            let txt = await Task.detached(priority: .userInitiated) {
                FingerprintEngine.scanUSBReadersTextReport()
            }.value
            let text = txt?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? usbReport?.summary
                ?? "No USB fingerprint report available."
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    private func unlock() {
        isUnlocking = true
        sessionError = nil
        Task {
            await environment.pocController.unlockSession()
            sessionError = environment.pocController.sessionError
            isUnlocking = false
        }
    }
}

private struct FingerprintLabelPopup: View {
    let icon: String
    let title: String
    let subtitle: String
    let placeholder: String
    let buttonTitle: String
    @Binding var name: String
    let onConfirm: () -> Void

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(GlanceTheme.accent)

                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsMetrics.textPrimary)

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsMetrics.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsGroup {
                SettingsRowContent(title: "Label") {
                    TextField("", text: $name, prompt: Text(placeholder))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .font(SettingsMetrics.rowFont)
                        .frame(maxWidth: 160)
                        .focused($isFieldFocused)
                        .onSubmit(onConfirm)
                }
            }

            Button(action: onConfirm) {
                Text(buttonTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(GlanceTheme.accent))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
        .defaultFocus($isFieldFocused, true)
        .task {
            for delay in [30, 250] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                if !isFieldFocused { isFieldFocused = true }
            }
        }
    }
}

//
//  YourFaceSettingsPage.swift
//  glance
//
//  Face Enrollment & Multi-Face Profile Management via OpenCV YuNet + SFace.
//

import AppKit
import SwiftUI

struct YourFaceSettingsPage: View {
    let environment: AppEnvironment

    private enum ActivePopup {
        case addFace
        case rename(MacFaceIDProfile)
    }

    @State private var profiles: [MacFaceIDProfile] = MacFaceIDEngine.shared.profiles()
    @State private var isEnrolling = false
    @State private var isTesting = false
    @State private var testStatusMessage: String?
    @State private var testDidMatch: Bool?
    @State private var profilePendingDelete: MacFaceIDProfile?
    @State private var activePopup: ActivePopup?
    @State private var labelDraft = ""
    @State private var previewRefreshToken = UUID()
    @State private var isIRAvailable: Bool = CameraDeviceCatalog.isIRCameraAvailable()
    @State private var enrollCameraSource: String = CameraDeviceCatalog.shouldUseIRForCapture() ? "ir" : "rgb"

    private var activeCount: Int {
        profiles.filter { $0.isEnabled }.count
    }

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

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            biometricsHeaderCard

            if profiles.isEmpty {
                emptyStateCard
            } else {
                identitiesSection
                verificationCard
            }

            SettingsCaption(
                text: "All face templates are stored locally in ~/.macfaceid/templates as 128-D SFace vectors. Glance checks every active face during lock-screen unlock and sudo."
            )
            .padding(.horizontal, SettingsMetrics.sectionTitleHorizontalInset)
            .padding(.top, 2)
        }
        .onAppear {
            refreshState()
        }
        .onReceive(NotificationCenter.default.publisher(for: MacFaceIDEngine.profilesDidChangeNotification)) { _ in
            refreshState()
        }
        .settingsPopup(isPresented: isPopupPresented) {
            switch activePopup {
            case .addFace:
                FaceLabelPopup(
                    icon: "person.crop.circle.badge.plus",
                    title: "Add Face",
                    subtitle: "Give this face a label (e.g. Glasses, Low Light, or another person).",
                    placeholder: MacFaceIDEngine.shared.nextDefaultProfileName(),
                    buttonTitle: "Continue to Camera",
                    name: $labelDraft,
                    cameraSource: isIRAvailable ? $enrollCameraSource : nil,
                    onConfirm: confirmAddFace
                )
            case .rename(let profile):
                FaceLabelPopup(
                    icon: "pencil.circle.fill",
                    title: "Rename Face",
                    subtitle: "Choose a label for this enrolled face.",
                    placeholder: profile.name,
                    buttonTitle: "Save Label",
                    name: $labelDraft,
                    cameraSource: nil,
                    onConfirm: { confirmRename(profile) }
                )
            case nil:
                EmptyView()
            }
        }
        .alert(
            "Delete \"\(profilePendingDelete?.name ?? "Face")\"?",
            isPresented: Binding(
                get: { profilePendingDelete != nil },
                set: { if !$0 { profilePendingDelete = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                profilePendingDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let target = profilePendingDelete {
                    withAnimation(SettingsMetrics.rowTransitionAnimation) {
                        MacFaceIDEngine.shared.deleteProfile(id: target.id)
                        testStatusMessage = nil
                        testDidMatch = nil
                        refreshState()
                    }
                }
                profilePendingDelete = nil
            }
        } message: {
            Text("This permanently removes this face template from Glance and PAM sudo unlock.")
        }
    }

    // MARK: - Header Card

    private var biometricsHeaderCard: some View {
        SettingsGroup {
            HStack(spacing: 12) {
                Image(systemName: headerIconName)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(headerIconColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Glance-V2 Biometrics Engine")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)

                    Text(headerSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                }

                Spacer(minLength: 8)

                Text(isIRAvailable ? "IR Ready" : "RGB Only")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isIRAvailable ? GlanceTheme.statusGranted : SettingsMetrics.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isIRAvailable ? GlanceTheme.statusGranted.opacity(0.14) : SettingsMetrics.neutralButtonFill),
                        in: Capsule()
                    )
                    .help(isIRAvailable
                          ? "Windows Hello IR USB sensor ready (inspect in Settings -> Camera)"
                          : "No unclaimed Windows Hello IR USB sensor found; check Settings -> Camera -> Scan USB")
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 12)
        }
    }

    private var headerIconName: String {
        if activeCount > 0 { return "checkmark.shield.fill" }
        if !profiles.isEmpty { return "pause.circle.fill" }
        return "person.crop.circle.badge.exclamationmark"
    }

    private var headerIconColor: Color {
        if activeCount > 0 { return GlanceTheme.statusGranted }
        if !profiles.isEmpty { return SettingsMetrics.cautionColor }
        return SettingsMetrics.textTertiary
    }

    private var headerSubtitle: String {
        let engineLabel = isIRAvailable ? "Windows Hello IR + YuNet" : "YuNet + SFace"
        if profiles.isEmpty {
            return "No faces enrolled yet • \(engineLabel) ready"
        }
        if activeCount == 0 {
            return "\(profiles.count) enrolled, all paused • Turn on a face below"
        }
        let unit = activeCount == 1 ? "face" : "faces"
        return "\(activeCount) of \(profiles.count) \(unit) active • \(engineLabel)"
    }

    // MARK: - Identities Section

    private var identitiesSection: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            HStack(alignment: .center) {
                SettingsSectionTitle(text: "Identities")
                Spacer()
                Button(action: presentAddFacePopup) {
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
                .help("Add another face")
                .padding(.trailing, SettingsMetrics.sectionTitleHorizontalInset)
                .padding(.top, SettingsMetrics.sectionTitleVerticalPadding)
            }
            .padding(.bottom, -4)

            ForEach(profiles) { profile in
                profileCard(profile)
            }

            if !profiles.isEmpty && activeCount == 0 {
                SettingsCaption(text: "Face Unlock and PAM sudo are paused until at least one face is turned on.")
                    .padding(.horizontal, SettingsMetrics.sectionTitleHorizontalInset)
            }
        }
    }

    private func profileCard(_ profile: MacFaceIDProfile) -> some View {
        SettingsGroup {
            HStack(spacing: 14) {
                profileThumbnail(profile)
                    .id("\(profile.id)-\(previewRefreshToken)")

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(profile.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(profile.isEnabled ? SettingsMetrics.textPrimary : SettingsMetrics.textSecondary)
                            .lineLimit(1)

                        Button {
                            presentRenamePopup(for: profile)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(SettingsMetrics.textTertiary)
                                .padding(4)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Rename face")
                    }

                    HStack(spacing: 6) {
                        if let source = profile.cameraSource?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !source.isEmpty {
                            let badge = source.uppercased()
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(badge == "IR" ? GlanceTheme.accent : SettingsMetrics.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    (badge == "IR" ? GlanceTheme.accent.opacity(0.14) : Color.secondary.opacity(0.12)),
                                    in: Capsule()
                                )
                        }
                        Text("5 Vectors • \(formattedDate(profile.createdAt))")
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsMetrics.textSecondary)
                    }

                    if !profile.isEnabled {
                        Text("Paused")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(SettingsMetrics.cautionColor)
                    }
                }

                Spacer(minLength: 8)

                GlanceToggle(
                    isOn: Binding(
                        get: { profile.isEnabled },
                        set: { enabled in
                            withAnimation(SettingsMetrics.rowTransitionAnimation) {
                                MacFaceIDEngine.shared.setProfileEnabled(enabled, id: profile.id)
                                refreshState()
                            }
                        }
                    )
                )
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 12)

            SettingsGroupDivider()

            HStack(spacing: 10) {
                Button {
                    launchScanner(profileID: profile.id, profileName: profile.name)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "camera.viewfinder")
                        Text(isEnrolling ? "Scanner Open…" : "Recapture")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsMetrics.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(SettingsMetrics.neutralButtonFill)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isEnrolling || isTesting)
                .opacity((isEnrolling || isTesting) ? 0.45 : 1)

                Spacer()

                Button {
                    profilePendingDelete = profile
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                        Text("Delete")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(GlanceTheme.statusDenied)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(GlanceTheme.statusDenied.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isEnrolling || isTesting)
                .opacity((isEnrolling || isTesting) ? 0.45 : 1)
            }
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private func profileThumbnail(_ profile: MacFaceIDProfile) -> some View {
        if let url = MacFaceIDEngine.shared.previewURL(for: profile),
           let nsImage = NSImage(contentsOf: url) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 52, height: 52)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(
                            profile.isEnabled ? GlanceTheme.accent.opacity(0.65) : SettingsMetrics.rowBorder,
                            lineWidth: 1.5
                        )
                )
                .opacity(profile.isEnabled ? 1 : 0.55)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(SettingsMetrics.textTertiary)
                .frame(width: 52, height: 52)
        }
    }

    // MARK: - Empty State & Verification

    private var emptyStateCard: some View {
        SettingsGroup {
            VStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(GlanceTheme.accent)
                    .padding(.top, 8)

                VStack(spacing: 4) {
                    Text("No Faces Enrolled")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SettingsMetrics.textPrimary)

                    Text("Enroll your primary face, plus extra looks like glasses, hat, or low-light angles for fast recognition.")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }

                SettingsPrimaryButton(
                    title: isEnrolling ? "Face Scanner Open…" : "Add First Face",
                    isEnabled: !isEnrolling,
                    action: presentAddFacePopup
                )
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
            .padding(.vertical, 16)
        }
    }

    private var verificationCard: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            SettingsGroup {
                SettingsRowContent(
                    title: "Test Face Recognition",
                    subtitle: isTesting
                        ? "Scanning against \(activeCount) active \(activeCount == 1 ? "face" : "faces")…"
                        : "Verify unlock works cleanly with your current active faces"
                ) {
                    SettingsActionButton(
                        title: isTesting ? "Scanning…" : "Test Scan",
                        isEnabled: activeCount > 0 && !isEnrolling && !isTesting,
                        action: runTestScan
                    )
                }
            }

            if let msg = testStatusMessage {
                SettingsGroup {
                    HStack(spacing: 10) {
                        Image(systemName: testDidMatch == true ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(testDidMatch == true ? GlanceTheme.statusGranted : GlanceTheme.statusDenied)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Test Scan Result")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(SettingsMetrics.textPrimary)
                            Text(msg)
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsMetrics.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, SettingsMetrics.rowHorizontalInset)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Actions

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func refreshState() {
        profiles = MacFaceIDEngine.shared.profiles()
        isIRAvailable = CameraDeviceCatalog.isIRCameraAvailable()
        previewRefreshToken = UUID()
    }

    private func presentAddFacePopup() {
        labelDraft = ""
        isIRAvailable = CameraDeviceCatalog.isIRCameraAvailable()
        enrollCameraSource = CameraDeviceCatalog.shouldUseIRForCapture() ? "ir" : "rgb"
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = .addFace
        }
    }

    private func presentRenamePopup(for profile: MacFaceIDProfile) {
        labelDraft = profile.name
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = .rename(profile)
        }
    }

    private func confirmAddFace() {
        let chosenName = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = chosenName.isEmpty ? MacFaceIDEngine.shared.nextDefaultProfileName() : chosenName
        let selectedSource = isIRAvailable ? enrollCameraSource : nil
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = nil
        }
        labelDraft = ""
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            launchScanner(profileID: nil, profileName: resolvedName, cameraSource: selectedSource)
        }
    }

    private func confirmRename(_ profile: MacFaceIDProfile) {
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        withAnimation(SettingsMetrics.popupAnimation) {
            activePopup = nil
        }
        labelDraft = ""
        guard !trimmed.isEmpty else { return }
        MacFaceIDEngine.shared.renameProfile(id: profile.id, name: trimmed)
        refreshState()
    }

    private func launchScanner(profileID: String?, profileName: String?, cameraSource: String? = nil) {
        guard !isEnrolling else { return }
        isEnrolling = true
        testStatusMessage = nil
        testDidMatch = nil

        MacFaceIDEngine.shared.launchEnrollment(profileID: profileID, profileName: profileName, cameraSource: cameraSource) { _ in
            isEnrolling = false
            withAnimation(SettingsMetrics.rowTransitionAnimation) {
                refreshState()
            }
        }
    }

    private func runTestScan() {
        guard !isTesting && !isEnrolling && activeCount > 0 else { return }
        isTesting = true
        testStatusMessage = CameraDeviceCatalog.shouldUseIRForCapture()
            ? "Looking for your face with Windows Hello IR…"
            : "Looking for your face with webcam…"
        testDidMatch = nil

        Task {
            let result = await MacFaceIDEngine.shared.verify(timeoutSeconds: 5.0)
            isTesting = false
            switch result {
            case .matched(let profileName):
                testDidMatch = true
                if let profileName {
                    testStatusMessage = "Matched \"\(profileName)\" — Ready for instant lock-screen & PAM sudo unlock."
                } else {
                    testStatusMessage = "Match confirmed! Ready for instant lock-screen & PAM sudo unlock."
                }
            case .noMatch:
                testDidMatch = false
                testStatusMessage = "No active enrolled face matched within 5s. Try better lighting or recapture."
            case .error(let err):
                testDidMatch = false
                testStatusMessage = "Scanner error: \(err)"
            }
        }
    }
}

private struct FaceLabelPopup: View {
    let icon: String
    let title: String
    let subtitle: String
    let placeholder: String
    let buttonTitle: String
    @Binding var name: String
    let cameraSource: Binding<String>?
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
                        .frame(maxWidth: 150)
                        .focused($isFieldFocused)
                        .onSubmit(onConfirm)
                }

                if let cameraSource {
                    SettingsGroupDivider()
                    SettingsRowContent(title: "Sensor") {
                        Picker("", selection: cameraSource) {
                            Text("Windows Hello IR").tag("ir")
                            Text("RGB Webcam").tag("rgb")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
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

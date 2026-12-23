//
//  FingerprintIndicator.swift
//  glance
//
//  The fingerprint shown on the lock screen and next to macOS password windows while the reader is waiting: it shakes on a
//  wrong finger and turns into a check mark on a match.
//
//  Purely informative. The window never takes the keyboard or the mouse, so the password field underneath keeps working.
//

import AppKit
import SwiftUI

@Observable
@MainActor
final class FingerprintIndicatorModel {
    enum Phase: Equatable {
        case waiting
        /// Seen but not usable: too short, too dry, too much to the side.
        case unclear
        case wrongFinger
        case matched
        case passwordRequired
    }

    var phase: Phase = .waiting
    var isLockScreen = false
    var shakeOffset: CGFloat = 0
}

@MainActor
final class FingerprintIndicator {
    static let shared = FingerprintIndicator()

    enum Place: Equatable {
        case lockScreen
        case prompt(pid_t)
    }

    private let model = FingerprintIndicatorModel()
    private var window: NSPanel?
    private(set) var place: Place?
    private var isSkyLightDelegated = false
    private var followTask: Task<Void, Never>?
    private var shakeTask: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    /// Tells a fade-out that finishes late that the window has been shown again.
    private var showCount = 0
    /// The lock screen's window level is also above the screen saver, where nothing should be drawn.
    private var isScreenSaverRunning = false

    private init() {
        let center = DistributedNotificationCenter.default()
        for (name, running) in [("com.apple.screensaver.didstart", true), ("com.apple.screensaver.didstop", false)] {
            center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screenSaverChanged(running: running) }
            }
        }
    }

    private func screenSaverChanged(running: Bool) {
        isScreenSaverRunning = running
        if place != nil { window?.alphaValue = running ? 0 : 1 }
    }

    var isEnabled: Bool { GlanceSettings.shared.showsFingerprintIndicator }

    // MARK: - Driving it

    /// Shows the waiting print. Safe to call again for the same place: it only brings the window back to the front.
    func show(_ newPlace: Place) {
        guard isEnabled else { return }
        let isSame = place == newPlace && hideTask == nil
        hideTask?.cancel()
        hideTask = nil

        if !isSame {
            cancelTransientEffects()
            place = newPlace
            model.phase = .waiting
            model.isLockScreen = newPlace == .lockScreen
        }
        showCount += 1

        let window = windowIfNeeded()
        reposition()
        if !window.isVisible { window.alphaValue = 0 }
        window.orderFrontRegardless()
        updateLockScreenDelegation()
        let alpha: CGFloat = isScreenSaverRunning ? 0 : 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            window.animator().alphaValue = alpha
        }
        if !isSame { followPromptWindow() }
    }

    func update(_ phase: FingerprintIndicatorModel.Phase) {
        guard place != nil, hideTask == nil else { return }
        cancelTransientEffects()
        model.phase = phase

        switch phase {
        case .wrongFinger:
            shake()
            returnToWaiting(after: .milliseconds(1600))
        case .unclear:
            returnToWaiting(after: .milliseconds(1600))
        case .waiting, .matched, .passwordRequired:
            break
        }
    }

    /// Leaves the check mark up just long enough to be seen.
    func finish() {
        guard place != nil, hideTask == nil else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            self?.fadeOut()
        }
    }

    /// Hides it now, unless a check mark is already on its way out.
    func hide(_ target: Place) {
        guard place == target, hideTask == nil else { return }
        fadeOut()
    }

    /// For the lock screen: the reader has stopped waiting. An explanation stays up, a print asking for a finger does not.
    func stopWaiting() {
        guard place == .lockScreen, model.phase != .passwordRequired, model.phase != .matched else { return }
        hide(.lockScreen)
    }

    private func fadeOut() {
        hideTask = nil
        place = nil
        followTask?.cancel()
        followTask = nil
        cancelTransientEffects()
        guard let window else { return }
        let count = showCount
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.showCount == count else { return }
                if self.isSkyLightDelegated {
                    NotchSkyLight.shared?.undelegate(window)
                    self.isSkyLightDelegated = false
                }
                window.orderOut(nil)
            }
        })
    }

    // MARK: - Effects

    private func cancelTransientEffects() {
        shakeTask?.cancel()
        messageTask?.cancel()
        model.shakeOffset = 0
    }

    private func shake() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        shakeTask = Task { [weak self] in
            for offset in [-11, 10, -8, 6, -3, 0] as [CGFloat] {
                guard let self, !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.07)) { self.model.shakeOffset = offset }
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    private func returnToWaiting(after delay: Duration) {
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.model.phase = .waiting
        }
    }

    // MARK: - Window

    private func windowIfNeeded() -> NSPanel {
        if let window { return window }
        let panel = FingerprintIndicatorPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let hostingView = NSHostingView(rootView: FingerprintIndicatorView(model: model))
        // The window's size is set by `reposition`, never by its content.
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        window = panel
        return panel
    }

    /// Above the lock screen only while it is really up, like the notch overlay.
    private func updateLockScreenDelegation() {
        guard let window, let skyLight = NotchSkyLight.shared else { return }
        let shouldDelegate = place == .lockScreen && LockMonitor.isScreenActuallyLocked()
        if shouldDelegate, !isSkyLightDelegated {
            skyLight.delegate(window)
            isSkyLightDelegated = true
        } else if !shouldDelegate, isSkyLightDelegated {
            skyLight.undelegate(window)
            isSkyLightDelegated = false
        }
    }

    private func reposition() {
        guard let window, let place else { return }
        let origin: CGPoint
        let size: CGSize
        switch place {
        case .lockScreen:
            guard let screen = NotchGeometry.preferredScreen() ?? NSScreen.screens.first else { return }
            size = FingerprintIndicatorLayout.lockSize
            origin = FingerprintIndicatorLayout.lockOrigin(screen: screen.frame)
        case .prompt(let pid):
            size = FingerprintIndicatorLayout.promptSize
            if let frame = Self.promptFrame(of: pid) {
                let center = CGPoint(x: frame.midX, y: frame.midY)
                guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main else { return }
                origin = FingerprintIndicatorLayout.promptOrigin(window: frame, visible: screen.visibleFrame)
            } else {
                guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
                origin = FingerprintIndicatorLayout.fallbackOrigin(visible: screen.visibleFrame)
            }
        }
        let margin = FingerprintIndicatorLayout.margin
        let frame = CGRect(origin: origin, size: size).insetBy(dx: -margin, dy: -margin)
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    /// Password windows can be dragged, and some slide into place.
    private func followPromptWindow() {
        followTask?.cancel()
        followTask = nil
        guard case .prompt = place else { return }
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.reposition()
            }
        }
    }

    /// Frame of the password window, in AppKit coordinates. Some prompts are drawn by a helper that owns no window itself:
    /// they appear on the frontmost app's window, which is used instead.
    private static func promptFrame(of pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
              let primary = NSScreen.screens.first else { return nil }

        func frontWindow(ownedBy owner: pid_t) -> CGRect? {
            for info in list {
                guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner,
                      ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0,
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                      rect.width >= 150, rect.height >= 90 else { continue }
                return rect
            }
            return nil
        }

        var found = frontWindow(ownedBy: pid)
        if found == nil, let front = NSWorkspace.shared.frontmostApplication {
            found = frontWindow(ownedBy: front.processIdentifier)
        }
        return found.map { FingerprintIndicatorLayout.flipped($0, primaryHeight: primary.frame.height) }
    }
}

private final class FingerprintIndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Views

private struct FingerprintIndicatorView: View {
    let model: FingerprintIndicatorModel

    var body: some View {
        Group {
            if model.isLockScreen {
                lockScreenContent
            } else {
                promptContent
            }
        }
        .offset(x: model.shakeOffset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: model.phase)
    }

    private var lockScreenContent: some View {
        VStack(spacing: 12) {
            glyph(size: 60, color: .white, trackColor: .white.opacity(0.3))
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
        .frame(width: FingerprintIndicatorLayout.lockSize.width, height: FingerprintIndicatorLayout.lockSize.height)
    }

    private var promptContent: some View {
        HStack(spacing: 12) {
            glyph(size: 38, color: FingerprintGlyphView.ridgeColor, trackColor: Color.gray.opacity(0.35))
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(width: FingerprintIndicatorLayout.promptSize.width, height: FingerprintIndicatorLayout.promptSize.height)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.28), radius: 9, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    private func glyph(size: CGFloat, color: Color, trackColor: Color) -> some View {
        FingerprintGlyphView(
            size: size,
            progress: model.phase == .passwordRequired ? 0 : 1,
            showsCheckmark: model.phase == .matched,
            color: color,
            trackColor: trackColor
        )
    }

    private var message: String {
        FingerprintIndicatorText.message(for: model.phase, french: FingerprintIndicatorText.isFrench)
    }
}

enum FingerprintIndicatorText {
    /// Follows the system language: these sentences sit next to macOS's own windows.
    static let isFrench = Locale.preferredLanguages.first?.hasPrefix("fr") ?? false

    static func message(for phase: FingerprintIndicatorModel.Phase, french: Bool) -> String {
        switch phase {
        case .waiting:
            return french ? "Posez le doigt ou saisissez le mot de passe" : "Touch the sensor or enter your password"
        case .unclear:
            return french ? "Mal lu. Reposez le doigt bien à plat" : "Not read clearly. Place your finger flat again"
        case .wrongFinger:
            return french ? "Empreinte non reconnue. Réessayez" : "Fingerprint not recognized. Try again"
        case .matched:
            return french ? "Empreinte reconnue" : "Fingerprint recognized"
        case .passwordRequired:
            return french ? "Saisissez votre mot de passe" : "Enter your password"
        }
    }
}

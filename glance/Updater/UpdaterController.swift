//
//  UpdaterController.swift
//  glance
//
//  Self-compiled build updater controller (replaces Sparkle auto-updates so
//  upstream releases cannot accidentally overwrite the custom MacFaceID engine).
//

import AppKit
import Foundation
import Observation

@Observable
@MainActor
final class UpdaterController {
    private static let autoCheckKey = "GlanceSettings.selfCompiledAutoCheckPlaceholder"

    var canCheckForUpdates: Bool { true }

    var automaticallyChecksForUpdates: Bool {
        get { UserDefaults.standard.bool(forKey: Self.autoCheckKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey) }
    }

    var isPresentingUpdateUI: Bool = false

    func start() {}

    func checkForUpdates() {
        isPresentingUpdateUI = true
        defer { isPresentingUpdateUI = false }

        let alert = NSAlert()
        alert.messageText = "Glance-V2 Self-Compiled Build"
        alert.informativeText = "This build merges Glance 1.3 features with the custom offline YuNet + SFace Face ID engine (MacFaceID).\n\nUpstream auto-updates are disabled so your custom face enrollment and biometrics system cannot be overwritten."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

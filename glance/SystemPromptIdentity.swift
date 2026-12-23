//
//  SystemPromptIdentity.swift
//  glance
//
//  Finds out which process owns the password field that has the keyboard, and whether it is a genuine macOS prompt for the
//  Mac password. Anything else (web pages, other apps, terminals) is refused.
//

import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit
import Security

nonisolated enum SystemPromptIdentity {
    /// Apple processes that exist only to ask for authentication.
    static let dedicatedAgents: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.LocalAuthenticationRemoteService",
    ]
    /// Asks for the Mac password in its own window, but also has fields for the user's saved passwords.
    static let passwordsApp = "com.apple.Passwords"

    enum Verdict: Equatable, Sendable {
        case eligible(String)
        case refused(String)
    }

    /// The process holding secure keyboard entry, i.e. the one whose password field is focused.
    static func secureInputPID() -> pid_t? {
        guard IsSecureEventInputEnabled() else { return nil }
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           let pid = pid(in: session) {
            return pid
        }
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]] else { return nil }
        for user in users where (user["kCGSSessionOnConsoleKey"] as? Bool) == true {
            if let pid = pid(in: user) { return pid }
        }
        return nil
    }

    private static func pid(in session: [String: Any]) -> pid_t? {
        guard let number = session["kCGSSessionSecureInputPID"] as? NSNumber, number.int32Value > 0 else { return nil }
        return number.int32Value
    }

    /// The code signing identifier of a running process, only if it is part of macOS itself.
    static func appleIdentifier(of pid: pid_t) -> String? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return nil }

        // "anchor apple" is Apple's own software; App Store and Developer ID apps do not satisfy it.
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }

        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoIdentifier as String] as? String
    }

    static func evaluate(_ pid: pid_t) -> Verdict {
        guard let identifier = appleIdentifier(of: pid) else {
            return .refused("not part of macOS")
        }
        if dedicatedAgents.contains(identifier) { return .eligible(identifier) }
        if identifier == passwordsApp {
            return isLockedPasswordsWindow(pid) ? .eligible(identifier) : .refused("\(identifier), not its unlock screen")
        }
        return .refused(identifier)
    }

    // MARK: - Passwords app

    /// The unlock screen of the Passwords app has one secure field and no list or sidebar. Once unlocked, or when anything
    /// is unclear, this returns false, so the Mac password can't end up in one of the user's saved entries.
    private static func isLockedPasswordsWindow(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let focused = element(app, kAXFocusedUIElementAttribute),
              string(focused, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String),
              let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else { return false }

        let listRoles: Set<String> = [
            kAXSplitGroupRole as String, kAXOutlineRole as String, kAXTableRole as String, kAXListRole as String,
            kAXBrowserRole as String, "AXCollection",
        ]
        var queue = windows
        var visited = 0
        var textFields = 0
        while !queue.isEmpty {
            let current = queue.removeFirst()
            visited += 1
            guard visited <= 400, let role = string(current, kAXRoleAttribute) else { return false }
            if listRoles.contains(role) { return false }
            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) { textFields += 1 }
            if let children = attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return textFields == 1
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(parent, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}

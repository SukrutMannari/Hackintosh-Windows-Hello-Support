//
//  FingerprintIndicatorLayout.swift
//  glance
//
//  Where the fingerprint indicator goes. Pure geometry in AppKit coordinates (origin bottom left).
//

import CoreGraphics

enum FingerprintIndicatorLayout {
    static let promptSize = CGSize(width: 290, height: 64)
    static let lockSize = CGSize(width: 360, height: 128)
    /// Transparent border of the window, so that the shake and the shadow are not cut off.
    static let margin: CGFloat = 24
    private static let gap: CGFloat = 12

    /// Next to a password window: below, else above, else beside it. A window too large for that gets it inside, at the bottom.
    static func promptOrigin(window: CGRect, visible: CGRect) -> CGPoint {
        let size = promptSize
        let centeredX = window.midX - size.width / 2
        let isDialog = window.width < 640 && window.height < 640

        let candidates = [
            CGPoint(x: centeredX, y: window.minY - gap - size.height),
            CGPoint(x: centeredX, y: window.maxY + gap),
            CGPoint(x: window.maxX + gap, y: window.midY - size.height / 2),
            CGPoint(x: window.minX - gap - size.width, y: window.midY - size.height / 2),
        ]
        if isDialog {
            // Slide along the edge first: a dialog near the side of the screen still gets it below.
            for (index, candidate) in candidates.enumerated() {
                var origin = candidate
                if index < 2 { origin.x = clamp(origin.x, visible.minX + 8, visible.maxX - size.width - 8) }
                if visible.contains(CGRect(origin: origin, size: size)) { return origin }
            }
        }
        return CGPoint(
            x: clamp(centeredX, visible.minX + 8, visible.maxX - size.width - 8),
            y: clamp(window.minY + 2 * gap, visible.minY + 8, visible.maxY - size.height - 8)
        )
    }

    /// When the password window can't be located.
    static func fallbackOrigin(visible: CGRect) -> CGPoint {
        CGPoint(x: visible.midX - promptSize.width / 2, y: visible.minY + visible.height * 0.14)
    }

    /// Centered, clear of the clock at the top and of the password field at the bottom.
    static func lockOrigin(screen: CGRect) -> CGPoint {
        CGPoint(x: screen.midX - lockSize.width / 2, y: screen.minY + screen.height * 0.36)
    }

    /// Window Server rectangles have their origin at the top left of the primary display.
    static func flipped(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        max(low, min(value, high))
    }
}

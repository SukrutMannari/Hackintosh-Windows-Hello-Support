//
//  FingerprintGlyph.swift
//  glance
//
//  Glance's own fingerprint drawing: nested arches with uneven legs and a few breaks, built from plain geometry.
//

import CoreGraphics
import Foundation

enum FingerprintGlyph {
    /// One nested arch. Lengths are fractions of the glyph's square; `gaps` are fractions of the ridge left blank.
    private struct Arch {
        let radiusX: Double
        let radiusY: Double
        let leftLeg: Double
        let rightLeg: Double
        var gaps: [ClosedRange<Double>] = []
    }

    /// Stroke width for a glyph of side 1.
    static let lineWidth = 0.048

    private static let center = (x: 0.5, y: 0.47)
    /// Inside out, so that an enrollment fills up from the core of the finger.
    private static let arches: [Arch] = [
        Arch(radiusX: 0.055, radiusY: 0.075, leftLeg: 0.16, rightLeg: 0.27),
        Arch(radiusX: 0.140, radiusY: 0.165, leftLeg: 0.30, rightLeg: 0.20, gaps: [0.80...0.90]),
        Arch(radiusX: 0.225, radiusY: 0.255, leftLeg: 0.20, rightLeg: 0.36, gaps: [0.10...0.19]),
        Arch(radiusX: 0.310, radiusY: 0.345, leftLeg: 0.27, rightLeg: 0.24, gaps: [0.62...0.69]),
        Arch(radiusX: 0.395, radiusY: 0.435, leftLeg: 0.10, rightLeg: 0.12, gaps: [0.27...0.33]),
    ]

    /// Every continuous stroke as points in a unit square, y pointing down.
    static let strokes: [[CGPoint]] = arches.flatMap(strokes(of:))

    private static func strokes(of arch: Arch) -> [[CGPoint]] {
        let samples = 120
        var points: [CGPoint] = []
        let curve = Double.pi * (arch.radiusX + arch.radiusY) / 2
        let total = arch.leftLeg + curve + arch.rightLeg
        for index in 0...samples {
            points.append(point(on: arch, at: Double(index) / Double(samples) * total, curve: curve))
        }

        var result: [[CGPoint]] = []
        var current: [CGPoint] = []
        for (index, point) in points.enumerated() {
            let position = Double(index) / Double(samples)
            if arch.gaps.contains(where: { $0.contains(position) }) {
                if current.count > 1 { result.append(current) }
                current = []
            } else {
                current.append(point)
            }
        }
        if current.count > 1 { result.append(current) }
        return result
    }

    private static func point(on arch: Arch, at distance: Double, curve: Double) -> CGPoint {
        /// Legs lean slightly towards the middle, like the sides of a fingertip.
        func lean(_ drop: Double) -> Double { drop * drop * 0.45 * (arch.radiusX / 0.395) }

        if distance < arch.leftLeg {
            let drop = arch.leftLeg - distance
            return CGPoint(x: center.x - arch.radiusX + lean(drop), y: center.y + drop)
        }
        if distance <= arch.leftLeg + curve {
            let angle = Double.pi * (1 - (distance - arch.leftLeg) / curve)
            return CGPoint(x: center.x + arch.radiusX * cos(angle), y: center.y - arch.radiusY * sin(angle))
        }
        let drop = distance - arch.leftLeg - curve
        return CGPoint(x: center.x + arch.radiusX - lean(drop), y: center.y + drop)
    }

    /// How much of each stroke is filled when `progress` (0...1) of the whole print is, inside out.
    static func fill(for progress: Double) -> [Double] {
        let lengths = strokes.map(length)
        var remaining = min(max(progress, 0), 1) * lengths.reduce(0, +)
        return lengths.map { length in
            let part = min(max(remaining / length, 0), 1)
            remaining -= length
            return part
        }
    }

    private static func length(_ points: [CGPoint]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// Points of the check mark shown on success, same unit square.
    static let checkmark = [CGPoint(x: 0.27, y: 0.53), CGPoint(x: 0.44, y: 0.69), CGPoint(x: 0.75, y: 0.33)]
}

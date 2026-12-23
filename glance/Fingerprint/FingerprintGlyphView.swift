//
//  FingerprintGlyphView.swift
//  glance
//
//  SwiftUI drawing of `FingerprintGlyph`: a dim print filled from its core outwards, or a check mark once matched.
//

import SwiftUI

/// Open line through points given in a unit square.
private struct UnitPolyline: Shape {
    let points: [CGPoint]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        func place(_ point: CGPoint) -> CGPoint {
            CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
        }
        path.move(to: place(first))
        for point in points.dropFirst() { path.addLine(to: place(point)) }
        return path
    }
}

struct FingerprintGlyphView: View {
    static let ridgeColor = Color(red: 1.0, green: 0.33, blue: 0.42)

    let size: CGFloat
    /// 0 is an empty print, 1 a complete one.
    var progress: Double = 1
    var showsCheckmark = false
    var color: Color = FingerprintGlyphView.ridgeColor
    var trackColor: Color = Color.gray.opacity(0.35)

    var body: some View {
        let fill = FingerprintGlyph.fill(for: progress)
        let ridge = StrokeStyle(lineWidth: size * FingerprintGlyph.lineWidth, lineCap: .round, lineJoin: .round)

        ZStack {
            ZStack {
                ForEach(FingerprintGlyph.strokes.indices, id: \.self) { index in
                    let line = UnitPolyline(points: FingerprintGlyph.strokes[index])
                    line.stroke(trackColor, style: ridge)
                    line.trim(from: 0, to: CGFloat(fill[index]))
                        .stroke(color, style: ridge)
                        // A round cap would leave a dot at the start of an empty ridge.
                        .opacity(fill[index] > 0 ? 1 : 0)
                }
            }
            .opacity(showsCheckmark ? 0 : 1)
            .scaleEffect(showsCheckmark ? 0.85 : 1)

            UnitPolyline(points: FingerprintGlyph.checkmark)
                .trim(from: 0, to: showsCheckmark ? 1 : 0)
                .stroke(color, style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round, lineJoin: .round))
                .opacity(showsCheckmark ? 1 : 0)
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.3), value: progress)
        .animation(.easeOut(duration: 0.28), value: showsCheckmark)
        .accessibilityHidden(true)
    }
}

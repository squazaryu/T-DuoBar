import SwiftUI

/// A still twilight landscape. Keep the valley in the middle clear for the scan and instructions.
struct LabBackdrop: View {
    var body: some View {
        Canvas(opaque: true) { context, size in
            let scale = max(size.width / 1000, size.height / 700)
            context.translateBy(x: (size.width - 1000 * scale) / 2, y: (size.height - 700 * scale) / 2)
            context.scaleBy(x: scale, y: scale)

            let sky = Path(CGRect(x: 0, y: 0, width: 1000, height: 700))
            func wash(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Color) {
                context.fill(sky, with: .radialGradient(
                    Gradient(colors: [color, color.opacity(0)]),
                    center: CGPoint(x: x, y: y), startRadius: 0, endRadius: radius
                ))
            }

            context.fill(sky, with: .linearGradient(
                Gradient(colors: [Color(labRGB: 0x090e24), Color(labRGB: 0x13274d), Color(labRGB: 0x050917)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: 650)
            ))
            wash(0, 355, 485, Color(labRGB: 0x009fa4).opacity(0.67))
            wash(990, 315, 495, Color(labRGB: 0x5551db).opacity(0.7))

            // The fixed points avoid a changing sky on window resize.
            for i in 1...95 {
                let x = CGFloat((i * 757) % 1000)
                let y = CGFloat((i * i * 13) % 310)
                let side: CGFloat = i.isMultiple(of: 7) ? 1.5 : 0.9
                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: side, height: side)),
                             with: .color(.white.opacity(0.15 + Double(i % 4) * 0.065)))
            }

            // Each ribbon has a bright lower edge and a long diffuse veil above it.
            func aurora(edge: Path, color: Color, origin: CGPoint) {
                let extent = edge.boundingRect
                var veil = edge
                veil.addLine(to: CGPoint(x: extent.maxX, y: -300))
                veil.addLine(to: CGPoint(x: extent.minX, y: -300))
                veil.closeSubpath()
                let light = GraphicsContext.Shading.radialGradient(
                    Gradient(colors: [color, color.opacity(0.28), color.opacity(0)]),
                    center: origin, startRadius: 0, endRadius: 323
                )
                context.fill(veil, with: light)
                context.stroke(edge, with: light, lineWidth: 1.25)
            }

            var left = Path()
            left.move(to: CGPoint(x: -20, y: 120))
            left.addCurve(to: CGPoint(x: 1020, y: 510), control1: CGPoint(x: 160, y: 416),
                          control2: CGPoint(x: 221, y: 48))
            let green = Color(labRGB: 0x5dffe3)
            aurora(edge: left, color: green.opacity(0.61), origin: CGPoint(x: 73, y: 245))
            var right = Path()
            right.move(to: CGPoint(x: -20, y: 530))
            right.addCurve(to: CGPoint(x: 1020, y: 89), control1: CGPoint(x: 598, y: 57),
                           control2: CGPoint(x: 821, y: 456))
            aurora(edge: right, color: Color(labRGB: 0xc298ff).opacity(0.7), origin: CGPoint(x: 910, y: 270))

            var horizon = Path()
            horizon.move(to: CGPoint(x: -20, y: 182))
            horizon.addCurve(to: CGPoint(x: 487, y: 373), control1: CGPoint(x: 142, y: 263),
                             control2: CGPoint(x: 132, y: 387))
            horizon.addCurve(to: CGPoint(x: 1020, y: 202), control1: CGPoint(x: 800, y: 356),
                             control2: CGPoint(x: 827, y: 99))
            aurora(edge: horizon, color: Color(labRGB: 0x70dfff).opacity(0.4), origin: CGPoint(x: 943, y: 215))
            aurora(edge: horizon, color: green.opacity(0.34), origin: CGPoint(x: 145, y: 312))
            wash(61, 225, 155, green.opacity(0.32))
            wash(867, 225, 203, Color(labRGB: 0x78c5ff).opacity(0.34))

            func ridge(_ points: [CGPoint], top: UInt32, bottom: UInt32) {
                var shape = Path()
                // Subdivide each slope with a little deterministic relief.
                shape.move(to: points[0])
                for (a, b) in zip(points, points.dropFirst()) {
                    let steps = max(1, Int((b.x - a.x) / 5))
                    for step in 1...steps {
                        let t = CGFloat(step) / CGFloat(steps)
                        let x = a.x + t * (b.x - a.x)
                        let relief = sin(t * .pi) * (3 * sin(0.18 * x) + 1.8 * sin(1.48 * x))
                        shape.addLine(to: CGPoint(x: x, y: a.y + t * (b.y - a.y) + relief))
                    }
                }
                let summit = shape.boundingRect.minY
                shape.addLine(to: CGPoint(x: 1000, y: 700))
                shape.addLine(to: CGPoint(x: 0, y: 700))
                shape.closeSubpath()
                context.fill(shape, with: .linearGradient(
                    Gradient(colors: [Color(labRGB: top), Color(labRGB: bottom)]),
                    startPoint: CGPoint(x: 0, y: summit), endPoint: CGPoint(x: 0, y: summit + 230)
                ))
            }
            ridge([
                .init(x: 0, y: 355), .init(x: 81, y: 386), .init(x: 150, y: 348), .init(x: 165, y: 351),
                .init(x: 194, y: 337), .init(x: 247, y: 372), .init(x: 270, y: 379), .init(x: 312, y: 408),
                .init(x: 504, y: 427), .init(x: 665, y: 404), .init(x: 761, y: 364), .init(x: 780, y: 366),
                .init(x: 842, y: 329), .init(x: 879, y: 346), .init(x: 912, y: 353), .init(x: 1000, y: 311)
            ], top: 0x294572, bottom: 0x0f1932)
            ridge([
                .init(x: 0, y: 302), .init(x: 51, y: 335), .init(x: 65, y: 335), .init(x: 157, y: 393),
                .init(x: 209, y: 411), .init(x: 235, y: 406), .init(x: 341, y: 450), .init(x: 529, y: 493),
                .init(x: 693, y: 426), .init(x: 753, y: 409), .init(x: 794, y: 390), .init(x: 857, y: 406),
                .init(x: 922, y: 377), .init(x: 1000, y: 334)
            ], top: 0x123153, bottom: 0x0a1027)
            ridge([
                .init(x: 0, y: 392), .init(x: 134, y: 454), .init(x: 167, y: 457), .init(x: 315, y: 512),
                .init(x: 500, y: 549), .init(x: 830, y: 457), .init(x: 875, y: 420), .init(x: 920, y: 412),
                .init(x: 1000, y: 371)
            ], top: 0x0b1c38, bottom: 0x060a17)

            wash(502, 380, 497, Color(labRGB: 0x050b1b))
            wash(500, 324, 411, Color(labRGB: 0x050b1b))
            wash(500, 325, 367, Color(labRGB: 0x071128).opacity(0.78))
        }
        .accessibilityHidden(true)
    }
}

/// The sweep ends in a bright tracking point, leaving the expression unobstructed.
struct LabGlyph: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: side / 100, y: side / 100)
            let small = side <= 32

            let arcs = CGMutablePath()
            for (start, end) in [(8, 82), (98, 172), (188, 262), (278, 302), (338, 352)] {
                let arc = CGMutablePath()
                arc.addArc(center: .zero, radius: 44, startAngle: CGFloat(start) * .pi / 180,
                           endAngle: CGFloat(end) * .pi / 180, clockwise: false)
                arcs.addPath(arc)
            }
            context.stroke(Path(arcs), with: .linearGradient(
                Gradient(colors: [Color(labRGB: 0x63f7dd), Color(labRGB: 0x86dfff), Color(labRGB: 0xa9a8ff)]),
                startPoint: CGPoint(x: -23, y: -39), endPoint: CGPoint(x: 26, y: 42)
            ), style: StrokeStyle(lineWidth: small ? 6 : 4, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: 27, y: -34, width: 13, height: 13)),
                         with: .color(Color(labRGB: 0xa4fff1)))

            var face = Path()
            for x in [-17.0, 17.0] {
                face.move(to: CGPoint(x: x, y: -13))
                face.addLine(to: CGPoint(x: x, y: -7))
            }
            face.move(to: CGPoint(x: 2, y: -14))
            face.addQuadCurve(to: CGPoint(x: -3, y: 2), control: CGPoint(x: 2, y: -7))
            face.addQuadCurve(to: CGPoint(x: 2, y: 5), control: CGPoint(x: -5, y: 6))
            face.move(to: CGPoint(x: -15, y: 15))
            face.addCurve(to: CGPoint(x: 15, y: 15), control1: CGPoint(x: -8, y: 23), control2: CGPoint(x: 8, y: 23))
            context.stroke(face, with: .color(.white), style: StrokeStyle(lineWidth: small ? 6.5 : 5, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

private extension Color {
    init(labRGB rgb: UInt32) {
        self.init(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

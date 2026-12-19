import SwiftUI

enum LabStyle {
    static let ice = Color(red: 0.46, green: 0.95, blue: 0.91)
    static let periwinkle = Color(red: 0.69, green: 0.79, blue: 1)
    static let text = Color.white.opacity(0.80)
    static let quiet = Color.white.opacity(0.66)
    static let surface = Color(red: 0.042, green: 0.075, blue: 0.145)
    static let border = Color.white.opacity(0.13)
    static let number = Font.system(size: 13, weight: .medium, design: .rounded).monospacedDigit()
    static func value(_ number: Float?, places: Int = 3) -> String {
        number?.formatted(.number.precision(.fractionLength(places))) ?? "—"
    }
}

struct LabAction: ButtonStyle {
    var primary = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 14, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, compact ? 13 : 22)
            .frame(height: compact ? 32 : 43)
            .foregroundStyle(primary ? Color(red: 0.02, green: 0.11, blue: 0.19) : .white)
            .background {
                if primary {
                    Capsule().fill(LinearGradient(colors: [LabStyle.ice, Color(red: 0.53, green: 0.81, blue: 1)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Capsule().fill(Color.white.opacity(0.10))
                }
            }
            .overlay(Capsule().stroke(.white.opacity(primary ? 0.34 : 0.15), lineWidth: 0.8))
            .shadow(color: primary ? .cyan.opacity(0.14) : .clear, radius: 14, y: 3)
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.44)
            .scaleEffect(!reduce && configuration.isPressed ? 0.975 : 1)
            .contentShape(Capsule())
    }
}

extension View {
    func labSurface(padding: CGFloat = 18) -> some View {
        self.padding(padding)
            .background {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .fill(LabStyle.surface.opacity(0.76))
                    .overlay {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .stroke(LabStyle.border, lineWidth: 0.8)
                    }
            }
    }
}

struct StageRing: View, Animatable {
    let progress: Double
    var directions: Set<FaceLabDirection>?
    var fractions: [FaceLabDirection: Double] = [:]
    var activeDirection: FaceLabDirection? = nil
    var resting = false
    var finished = false

    static let marksPerSector = 21
    static let marks = marksPerSector * FaceLabDirection.allCases.count
    enum Tick: Equatable { case empty, guide, partial, complete }

    private func fraction(_ direction: FaceLabDirection) -> Double {
        guard let value = fractions[direction], value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    // Interpolate only the four sampled fractions. The set of completed sectors
    // and the current hint always reflect the latest camera observation.
    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get {
            .init(.init(fraction(.up), fraction(.right)), .init(fraction(.down), fraction(.left)))
        }
        set {
            fractions = [.up: newValue.first.first, .right: newValue.first.second,
                         .down: newValue.second.first, .left: newValue.second.second]
        }
    }

    func tick(at index: Int) -> Tick {
        guard let directions else {
            return Double(index) < Double(Self.marks) * progress ? .complete : .empty
        }
        let half = Self.marksPerSector / 2
        let shifted = (index + half) % Self.marks
        let direction = FaceLabDirection.allCases[shifted / Self.marksPerSector]
        if directions.contains(direction) { return .complete }

        // Grow from the cardinal mark in both directions, including across 83 → 0.
        let offset = shifted % Self.marksPerSector - half
        let rank = 2 * abs(offset) - (offset > 0 ? 1 : 0)
        let amount = fraction(direction)
        if amount > 0 {
            let count = min(Self.marksPerSector - 1, max(1, Int((amount * Double(Self.marksPerSector)).rounded())))
            if rank < count { return .partial }
        }
        return activeDirection == direction ? .guide : .empty
    }

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(center.x, center.y) - 3
            let base = Color.white.opacity(resting ? 0.22 : 0.18)
            var inactive = Path(), guide = Path(), partial = Path(), lit = Path()
            for index in 0..<Self.marks {
                let state = tick(at: index)
                let on = state == .complete || state == .partial
                let angle = Double(index) * 2 * .pi / Double(Self.marks) - .pi / 2
                func point(_ r: CGFloat) -> CGPoint {
                    CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
                }
                let length: CGFloat = index.isMultiple(of: Self.marksPerSector) ? 14 : (on ? 10 : 8)
                var mark = Path()
                mark.move(to: point(radius - length))
                mark.addLine(to: point(radius))
                switch state {
                case .empty: inactive.addPath(mark)
                case .guide: guide.addPath(mark)
                case .partial: partial.addPath(mark)
                case .complete: lit.addPath(mark)
                }
            }
            context.stroke(inactive, with: .color(base), style: .init(lineWidth: 2.1, lineCap: .round))
            context.stroke(guide, with: .color(LabStyle.periwinkle.opacity(0.44)), style: .init(lineWidth: 2.1, lineCap: .round))
            context.stroke(partial, with: .color(LabStyle.periwinkle), style: .init(lineWidth: 2.7, lineCap: .round))
            let colors = finished || directions != nil ? [LabStyle.ice, Color.mint] : [LabStyle.ice, .cyan, LabStyle.periwinkle]
            context.stroke(lit, with: .linearGradient(Gradient(colors: colors), startPoint: .zero,
                                                      endPoint: CGPoint(x: size.width, y: size.height)),
                           style: .init(lineWidth: 3, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

struct CameraSurface: View {
    let preview: ScanPreview
    let drawPoints: Bool

    var body: some View {
        GeometryReader { box in
            ZStack {
                Image(decorative: preview.frame, scale: 1)
                    .resizable().scaledToFill()
                    .frame(width: box.size.width, height: box.size.height)
                    .scaleEffect(x: FaceLabDirection.previewIsMirrored ? -1 : 1, y: 1)
                    .clipped()
                if let mesh = preview.mesh, drawPoints {
                    MeshOverlay(map: mesh, imageSize: preview.size, live: true)
                }
                if let extra = preview.detections?.extra {
                    let x = FaceLabDirection.previewIsMirrored ? 1 - extra.midX : extra.midX
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.orange, style: StrokeStyle(lineWidth: 2.5, dash: [5, 3]))
                        .frame(width: box.size.width * extra.width, height: box.size.height * extra.height)
                        .position(x: x * box.size.width, y: extra.midY * box.size.height)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.45), lineWidth: 1))
        }
        .accessibilityLabel("Предпросмотр камеры")
    }
}

struct ScanOrb<Content: View>: View {
    let size: CGFloat
    var progress = 0.0
    var directions: Set<FaceLabDirection>?
    var fractions: [FaceLabDirection: Double] = [:]
    var activeDirection: FaceLabDirection? = nil
    var resting = false
    var finished = false
    var showRing = true
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Color(red: 0.055, green: 0.14, blue: 0.23), .black.opacity(0.5)],
                                     center: .center, startRadius: 0, endRadius: size / 2))
                .overlay(Circle().stroke(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06)],
                                                        startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .cyan.opacity(0.12), radius: 25)
                .padding(19)
            content()
                .frame(width: size - 38, height: size - 38)
            if showRing {
                StageRing(progress: progress, directions: directions, fractions: fractions,
                          activeDirection: activeDirection, resting: resting, finished: finished)
                    .animation(reduceMotion || directions == nil || fractions.isEmpty ? nil : .easeOut(duration: 0.13),
                               value: fractions)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size, height: size)
    }
}

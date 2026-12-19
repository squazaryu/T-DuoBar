import MediaPipeTasksCommon
import MediaPipeTasksVision
import SwiftUI

/// Projection is shared by rendering and hit testing. Never compact the array:
/// MediaPipe connections, distances and selection all refer to original indices.
struct MeshProjection {
    struct Vertex {
        let point: CGPoint
        let depth: CGFloat
    }

    let vertices: [Vertex?]

    init(points: [SIMD3<Float>], imageSize: CGSize, size: CGSize, live: Bool,
         mirrored: Bool = FaceLabDirection.previewIsMirrored, rotation: CGSize = .zero) {
        guard [imageSize.width, imageSize.height, size.width, size.height].allSatisfy({
            $0.isFinite && $0 > 0
        }), rotation.width.isFinite, rotation.height.isFinite else {
            vertices = []
            return
        }

        // The raw image and Canvas both start at top left. Mirror x exactly once.
        // MediaPipe z grows away from the viewer, in units of the image width.
        let scale = max(size.width / imageSize.width, size.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        guard width.isFinite, height.isFinite else {
            vertices = []
            return
        }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let cy = cos(rotation.width), sy = sin(rotation.width)
        let cp = cos(rotation.height), sp = sin(rotation.height)
        let projected: [Vertex?] = points.map { p in
            guard (0...1).contains(p.x), (0...1).contains(p.y), p.z.isFinite else { return nil }
            let x = (CGFloat(p.x) - 0.5) * width * (mirrored ? -1 : 1)
            let y = (CGFloat(p.y) - 0.5) * height
            let z = CGFloat(p.z) * width
            if live {
                return Vertex(point: CGPoint(x: x + center.x, y: y + center.y), depth: z)
            }
            // Orthographic yaw followed by pitch. Dragging right moves the nose right.
            let turned = x * sy + z * cy
            let point = CGPoint(x: x * cy - z * sy, y: y * cp - turned * sp)
            return Vertex(point: point, depth: y * sp + turned * cp)
        }
        if live {
            vertices = projected
            return
        }

        var bounds = CGRect.null
        var nearest = CGFloat.infinity, farthest = -CGFloat.infinity
        for case let vertex? in projected {
            bounds = bounds.union(CGRect(origin: vertex.point, size: .zero))
            nearest = min(nearest, vertex.depth)
            farthest = max(farthest, vertex.depth)
        }
        guard !bounds.isNull, bounds.width.isFinite, bounds.height.isFinite else {
            vertices = []
            return
        }
        let padding = min(16, min(size.width, size.height) * 0.08)
        let fit = min((size.width - 2 * padding) / max(bounds.width, 0.001),
                      (size.height - 2 * padding) / max(bounds.height, 0.001))
        vertices = projected.map { vertex in
            guard let vertex else { return nil }
            let point = CGPoint(x: center.x + (vertex.point.x - bounds.midX) * fit,
                                y: center.y + (vertex.point.y - bounds.midY) * fit)
            let depth = farthest > nearest ? (vertex.depth - nearest) / (farthest - nearest) : 0.5
            return Vertex(point: point, depth: depth)
        }
    }

    subscript(index: Int) -> CGPoint? {
        vertices.indices.contains(index) ? vertices[index]?.point : nil
    }

    func nearest(to location: CGPoint, radius: CGFloat = 10) -> Int? {
        guard radius.isFinite, radius >= 0 else { return nil }
        var best: Int?
        var closest = radius * radius
        var depth = CGFloat.infinity
        for (index, vertex) in vertices.enumerated() {
            guard let vertex else { continue }
            let dx = vertex.point.x - location.x, dy = vertex.point.y - location.y
            let distance = dx * dx + dy * dy
            if distance < closest || (distance == closest && vertex.depth < depth) {
                best = index
                closest = distance
                depth = vertex.depth
            }
        }
        return best
    }
}

struct MeshOverlay: View {
    let map: MeshMap
    let imageSize: CGSize
    let live: Bool
    @Binding private var selectedIndex: Int?
    @State private var pinned: Int?
    @State private var hovered: Int?
    @State private var rotation = CGSize.zero
    @GestureState private var drag = CGSize.zero

    init(map: MeshMap, imageSize: CGSize, live: Bool, selectedIndex: Binding<Int?> = .constant(nil)) {
        self.map = map
        self.imageSize = imageSize
        self.live = live
        _selectedIndex = selectedIndex
    }

    static func color(for band: MatchBand) -> Color {
        switch band {
        case .close: Color(red: 0.26, green: 1, blue: 0.63)
        case .partial: Color(red: 1, green: 0.76, blue: 0.23)
        case .far: Color(red: 1, green: 0.34, blue: 0.35)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let projection = MeshProjection(points: map.points, imageSize: imageSize, size: proxy.size,
                                            live: live, rotation: angles(drag, in: proxy.size))
            let canvas = Canvas { context, size in
                draw(projection, context: &context, size: size)
            }
            if live {
                canvas.clipShape(Circle()).allowsHitTesting(false).accessibilityHidden(true)
            } else {
                canvas.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard pinned == nil, drag == .zero else { return }
                        switch phase {
                        case .active(let location): select(projection.nearest(to: location))
                        case .ended: select(nil)
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 3)
                        .updating($drag) { value, delta, _ in delta = value.translation }
                        .onChanged { _ in if pinned == nil { select(nil) } }
                        .onEnded { rotation = angles($0.translation, in: proxy.size) })
                    .gesture(SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture())
                        .onEnded { tap in
                            switch tap {
                            case .first: reset()
                            case .second(let value):
                                let index = projection.nearest(to: value.location)
                                pinned = pinned == index ? nil : index
                                select(pinned)
                            }
                        })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Карта точек лица")
                    .accessibilityValue(selectionDescription)
                    .accessibilityAdjustableAction { direction in
                        let indices = projection.vertices.indices.filter { projection[$0] != nil }
                        guard !indices.isEmpty else { return }
                        let current = selectedIndex ?? hovered
                        if direction == .increment {
                            pinned = indices.first { $0 > (current ?? -1) } ?? indices.first
                        } else {
                            pinned = indices.last { $0 < (current ?? Int.max) } ?? indices.last
                        }
                        select(pinned)
                    }
                    .accessibilityAction(named: "Вернуть исходный ракурс") { reset() }
                    .help("Наведите на точку или выберите её щелчком. Перетаскивайте для поворота. Двойной щелчок сбрасывает ракурс.")
            }
        }
    }

    private var selectionDescription: String {
        guard let index = selectedIndex ?? hovered, map.points.indices.contains(index) else {
            return "Точка не выбрана"
        }
        guard let distance = map.distance(at: index) else { return "Точка \(index + 1), без оценки" }
        return "Точка \(index + 1), \(MatchBand.classify(distance).title)"
    }

    private func select(_ index: Int?) {
        if hovered != index { hovered = index }
        if selectedIndex != index { selectedIndex = index }
    }

    private func reset() {
        rotation = .zero
        pinned = nil
        select(nil)
    }

    private func angles(_ delta: CGSize, in size: CGSize) -> CGSize {
        let scale = 2 / max(1, min(size.width, size.height))
        return CGSize(width: min(0.85, max(-0.85, rotation.width + delta.width * scale)),
                      height: min(0.55, max(-0.55, rotation.height + delta.height * scale)))
    }

    // Adjacent triangles share edges. Stroke each edge only once in the large view.
    private static let edges: [Connection] = {
        var seen = Set<Connection>()
        return FaceLandmarker.tesselationConnections.filter { edge in
            let key = Connection(start: min(edge.start, edge.end), end: max(edge.start, edge.end))
            return seen.insert(key).inserted
        }
    }()

    private func draw(_ projection: MeshProjection, context: inout GraphicsContext, size: CGSize) {
        // Cap marks in dense areas such as the eyelids and lips. Measure only
        // edges we already traverse for drawing, never all pairs of points.
        var spacing = Array(repeating: CGFloat.infinity, count: projection.vertices.count)
        func lines(_ connections: [Connection]) -> Path {
            var path = Path()
            for edge in connections {
                guard let a = projection[edge.start], let b = projection[edge.end] else { continue }
                let distance = hypot(a.x - b.x, a.y - b.y)
                spacing[edge.start] = min(spacing[edge.start], distance)
                spacing[edge.end] = min(spacing[edge.end], distance)
                path.move(to: a)
                path.addLine(to: b)
            }
            return path
        }

        let ice = Color(red: 0.77, green: 0.93, blue: 1)
        if !live {
            context.stroke(lines(Self.edges), with: .color(ice.opacity(0.16)), lineWidth: 0.55)
        }
        let contours = lines(FaceLandmarker.contoursConnections)
        if live {
            context.stroke(contours, with: .color(.black.opacity(0.38)), lineWidth: 1.8)
        }
        context.stroke(contours, with: .color(ice.opacity(live ? 0.7 : 0.53)), lineWidth: 0.85)

        // One path per shape, including a neutral path for unmeasured points.
        var circles = Path(), diamonds = Path(), triangles = Path(), neutral = Path()
        let unit = min(size.width, size.height)
        let base = live ? min(1.65, max(1.15, unit / 226)) : min(3, max(1.55, unit / 197))
        for (index, vertex) in projection.vertices.enumerated() {
            guard let vertex else { continue }
            let p = vertex.point
            let preferred = base * (live ? 1 : 1.18 - vertex.depth * 0.36)
            let radius = min(preferred, max(base * 0.74, spacing[index] * 0.38))
            let bounds = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            guard let distance = map.distance(at: index) else {
                neutral.addEllipse(in: bounds)
                continue
            }
            switch MatchBand.classify(distance) {
            case .close:
                circles.addEllipse(in: bounds)
            case .partial:
                let r = radius * 1.36
                diamonds.move(to: CGPoint(x: p.x, y: p.y - r))
                diamonds.addLine(to: CGPoint(x: p.x + r, y: p.y))
                diamonds.addLine(to: CGPoint(x: p.x, y: p.y + r))
                diamonds.addLine(to: CGPoint(x: p.x - r, y: p.y))
                diamonds.closeSubpath()
            case .far:
                let r = radius * 1.45
                triangles.move(to: CGPoint(x: p.x, y: p.y - r))
                triangles.addLine(to: CGPoint(x: p.x + r, y: p.y + radius))
                triangles.addLine(to: CGPoint(x: p.x - r, y: p.y + radius))
                triangles.closeSubpath()
            }
        }

        for (path, color) in [(neutral, Color.white), (circles, Self.color(for: .close)),
                              (diamonds, Self.color(for: .partial)), (triangles, Self.color(for: .far))]
            where !path.isEmpty {
            context.stroke(path, with: .color(.black.opacity(live ? 0.68 : 0.5)),
                           style: StrokeStyle(lineWidth: live ? 1.6 : 1.2, lineJoin: .round))
            context.fill(path, with: .color(color))
        }

        if !live, let index = selectedIndex ?? hovered, let p = projection[index] {
            let ring = Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16))
            context.stroke(ring, with: .color(.black.opacity(0.75)), lineWidth: 4)
            context.stroke(ring, with: .color(.white), lineWidth: 1.6)
        }
    }
}

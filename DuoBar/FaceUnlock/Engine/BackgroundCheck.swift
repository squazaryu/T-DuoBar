import Foundation

/// Short-lived detector rectangles in normalized top-left camera coordinates.
/// Drawn in the visible preview only. No biometric matching or file I/O.
struct BackgroundDetections: Sendable {
    let vision: [CGRect]
    let mesh: [CGRect]

    init(visionBoxes: [CGRect], meshBoxes: [CGRect]) {
        let boxes = visionBoxes.map { CGRect(x: $0.minX, y: 1 - $0.maxY, width: $0.width, height: $0.height) }
        vision = Self.sorted(boxes)
        mesh = Self.sorted(meshBoxes)
    }

    private static func sorted(_ boxes: [CGRect]) -> [CGRect] {
        func priority(_ box: CGRect) -> CGFloat {
            box.width * box.height / (1 + hypot(box.midX - 0.5, box.midY - 0.5))
        }
        return boxes.sorted { priority($0) > priority($1) }
    }

    var extra: CGRect? {
        if mesh.count > 1 { return mesh[1] }
        return vision.count > 1 ? vision[1] : nil
    }

    enum Position: String, CaseIterable {
        case same = "в области главного лица"
        case topLeft = "сверху слева", top = "сверху", topRight = "сверху справа"
        case left = "слева", center = "в центре", right = "справа"
        case bottomLeft = "снизу слева", bottom = "снизу", bottomRight = "снизу справа"
    }

    var position: Position? {
        guard let extra, let main = (mesh.count > 1 ? mesh : vision).first else { return nil }
        if main.contains(CGPoint(x: extra.midX, y: extra.midY)) { return .same }
        let x = FaceLabDirection.previewIsMirrored ? 1 - extra.midX : extra.midX
        let column = x < 0.36 ? 0 : (x > 0.64 ? 2 : 1)
        let row = extra.midY < 0.36 ? 0 : (extra.midY > 0.64 ? 2 : 1)
        return Position.allCases[1 + row * 3 + column]
    }
}

struct BackgroundCheck {
    enum Stage { case visible, cover, hidden, finished }
    static let duration: TimeInterval = 35
    private(set) var stage = Stage.visible
    private(set) var secondsLeft = 15
    private(set) var lastArea: CGRect?
    private var lastHit: TimeInterval?
    private var start: TimeInterval?
    private var visible = Stats(), hidden = Stats()
    private(set) var lastConflict = "Дополнительных рамок пока нет"

    private struct Stats {
        var frames = 0, single = 0, vision = 0, mesh = 0, both = 0
        var missingVision = 0, missingMesh = 0, empty = 0
        var currentRun = 0, longest = 0
        var positions: [BackgroundDetections.Position: Int] = [:]
        var hits: Int { vision + mesh + both }
        mutating func add(_ detections: BackgroundDetections) {
            frames += 1
            let v = detections.vision.count, m = detections.mesh.count
            if v == 1 && m == 1 { single += 1 }
            if v == 0 && m == 0 { empty += 1 }
            if v == 0 && m == 1 { missingVision += 1 }
            if v == 1 && m == 0 { missingMesh += 1 }
            if v > 1 && m > 1 { both += 1 }
            else if v > 1 { vision += 1 }
            else if m > 1 { mesh += 1 }
            guard let position = detections.position else { currentRun = 0; return }
            currentRun += 1
            longest = max(longest, currentRun)
            positions[position, default: 0] += 1
        }

        var label: String {
            guard frames > 0 else { return "Нет кадров" }
            let counts = "Кадров с дополнительной рамкой — \(hits) из \(frames). По одной области у обоих детекторов — \(single)."
            var text = counts
            if hits > 0 { text += " Доп. рамки у MediaPipe · \(mesh), у Vision · \(vision), у обоих · \(both). Подряд до \(longest)." }
            if missingVision + missingMesh + empty > 0 {
                text += " Нет рамки Vision · \(missingVision), MediaPipe · \(missingMesh), у обоих · \(empty)."
            }
            return text
        }
    }

    var prompt: String {
        switch stage {
        case .visible: "Оставьте фон открытым. Смотрите в камеру и слегка поверните голову."
        case .cover: "Теперь прикройте предмет на фоне. Сохраните угол камеры."
        case .hidden: "Оставьте предмет закрытым. Повторите те же движения."
        case .finished: "Проверка завершена"
        }
    }
    var visibleSummary: String { visible.label }
    var hiddenSummary: String { hidden.label }
    var summary: String {
        guard visible.frames > 0, hidden.frames > 0 else { return "Проверяем обе области детекции" }
        guard visible.single + visible.hits >= 15, hidden.single + hidden.hits >= 15 else {
            return "Для сравнения условий не хватило кадров с лицом."
        }
        guard visible.hits + hidden.hits > 0 else { return "За время проверки второй области не обнаружено." }
        let position = visible.positions.merging(hidden.positions, uniquingKeysWith: +).max { $0.value < $1.value }?.key
        return "Дополнительная рамка чаще всего появлялась \(position?.rawValue ?? "в круге"). " +
            (visible.hits > 0 && hidden.hits == 0 ? "Во второй части она не появлялась." :
             "Сравните этапы. Рамка показывает область, но не определяет предмет.")
    }

    mutating func observe(_ detections: BackgroundDetections, at time: TimeInterval) {
        guard stage != .finished, time.isFinite else { return }
        if start == nil { start = time }
        let elapsed = max(0, time - (start ?? time))
        guard elapsed < Self.duration else { finish(); return }
        let next: Stage = elapsed < 15 ? .visible : (elapsed < 20 ? .cover : .hidden)
        if stage != next || lastHit.map({ time - $0 > 1 }) == true { lastArea = nil }
        stage = next
        secondsLeft = Int(ceil((stage == .visible ? 15 : (stage == .cover ? 20 : 35)) - elapsed))
        switch stage {
        case .visible: visible.add(detections)
        case .hidden: hidden.add(detections)
        case .cover, .finished: return
        }
        if let area = detections.extra, let place = detections.position {
            lastHit = time
            lastArea = area
            let source = detections.vision.count > 1 ?
                (detections.mesh.count > 1 ? "Оба детектора" : "Vision") : "MediaPipe"
            lastConflict = "Последняя рамка · \(source) · \(place.rawValue)"
        }
    }

    mutating func finish() {
        stage = .finished
        secondsLeft = 0
        lastArea = nil
        lastHit = nil
        start = nil
    }
}

import Foundation

/// Cardinal direction emitted by virtual cursor trackpad gestures (spacebar hold or screen long-press drag).
enum TrackpadDirection: Equatable {
    case left
    case right
    case up
    case down

    var glyph: String {
        switch self {
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        }
    }
}

/// Termius-style 3-speed-gear state computed from drag displacement away from the long-press origin.
struct TrackpadGearState: Equatable {
    let direction: TrackpadDirection
    let gear: Int
    let intervalSeconds: Double

    var hudLabel: String {
        gear > 1 ? "\(direction.glyph) · \(gear)x" : direction.glyph
    }
}

/// Evaluates long-press drag offsets into directional cursor gears with a center deadzone.
enum TrackpadGestureModel {
    static let deadzone: Double = 14.0
    static let gear2Threshold: Double = 48.0
    static let gear3Threshold: Double = 96.0

    static func evaluate(dx: Double, dy: Double) -> TrackpadGearState? {
        let dist = hypot(dx, dy)
        guard dist >= deadzone else { return nil }

        let dir: TrackpadDirection
        if abs(dx) >= abs(dy) {
            dir = dx < 0 ? .left : .right
        } else {
            dir = dy < 0 ? .up : .down
        }

        let gear: Int
        let interval: Double
        if dist >= gear3Threshold {
            gear = 3
            interval = 0.031
        } else if dist >= gear2Threshold {
            gear = 2
            interval = 0.062
        } else {
            gear = 1
            interval = 0.140
        }
        return TrackpadGearState(direction: dir, gear: gear, intervalSeconds: interval)
    }
}

/// Converts continuous 2D iOS floating-cursor (spacebar-hold trackpad) movement into discrete
/// arrow steps while preserving sub-step remainders so slow drags never drop input.
struct FloatingCursorStepper {
    let stepX: Double
    let stepY: Double
    private var lastX: Double = 0
    private var lastY: Double = 0
    private var accumX: Double = 0
    private var accumY: Double = 0
    private(set) var isActive: Bool = false

    init(stepX: Double = 12.0, stepY: Double = 20.0) {
        self.stepX = stepX
        self.stepY = stepY
    }

    mutating func begin(x: Double, y: Double) {
        lastX = x
        lastY = y
        accumX = 0
        accumY = 0
        isActive = true
    }

    mutating func update(x: Double, y: Double) -> [TrackpadDirection] {
        guard isActive else { return [] }
        let dx = x - lastX
        let dy = y - lastY
        lastX = x
        lastY = y
        accumX += dx
        accumY += dy

        var steps: [TrackpadDirection] = []
        while accumX <= -stepX {
            steps.append(.left)
            accumX += stepX
        }
        while accumX >= stepX {
            steps.append(.right)
            accumX -= stepX
        }
        while accumY <= -stepY {
            steps.append(.up)
            accumY += stepY
        }
        while accumY >= stepY {
            steps.append(.down)
            accumY -= stepY
        }
        return steps
    }

    mutating func end() {
        isActive = false
        accumX = 0
        accumY = 0
    }
}

/// Safe classification for opening terminal links and image paths without crashing
/// `SFSafariViewController` on non-HTTP(S) schemes.
enum TerminalLinkAction: Equatable {
    case safari(URL)
    case external(URL)
    case remoteImagePath(String)
    case remoteImageURL(URL)
    case copyOnly(String)

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff", "svg"
    ]

    static func isImagePath(_ path: String) -> Bool {
        let base = path.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? path
        let name = (base as NSString).lastPathComponent
        guard !name.isEmpty, let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return false
        }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        return imageExtensions.contains(ext)
    }

    static func classify(_ rawUri: String) -> TerminalLinkAction {
        let trimmed = rawUri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .copyOnly("") }

        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            return isImagePath(trimmed) ? .remoteImagePath(trimmed) : .copyOnly(trimmed)
        }

        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return .copyOnly(trimmed)
        }
        switch scheme {
        case "http", "https":
            if let host = url.host, !host.isEmpty {
                if isImagePath(url.path) {
                    return .remoteImageURL(url)
                }
                return .safari(url)
            }
            return .copyOnly(trimmed)
        case "file":
            let filePath = url.path
            if !filePath.isEmpty && isImagePath(filePath) {
                return .remoteImagePath(filePath)
            }
            return .copyOnly(trimmed)
        case "mailto", "muxed", "zjm":
            return .external(url)
        default:
            return .copyOnly(trimmed)
        }
    }
}

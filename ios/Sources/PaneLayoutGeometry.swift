import Foundation

public struct PaneRectInput: Equatable {
    public let id: UInt32
    public let x: UInt16
    public let y: UInt16
    public let cols: UInt16
    public let rows: UInt16
    public let floating: Bool

    public init(id: UInt32, x: UInt16, y: UInt16, cols: UInt16, rows: UInt16, floating: Bool) {
        self.id = id
        self.x = x
        self.y = y
        self.cols = cols
        self.rows = rows
        self.floating = floating
    }
}

public struct NormalizedPaneRect: Equatable, Identifiable {
    public let id: UInt32
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(id: UInt32, x: Double, y: Double, width: Double, height: Double) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct TabPaneLayout: Equatable {
    public let tiled: [NormalizedPaneRect]
    public let floatingIds: [UInt32]
    public let visualAspectRatio: Double

    public init(tiled: [NormalizedPaneRect], floatingIds: [UInt32], visualAspectRatio: Double) {
        self.tiled = tiled
        self.floatingIds = floatingIds
        self.visualAspectRatio = visualAspectRatio
    }
}

public enum PaneLayoutGeometry {
    /// Normalize a tab's terminal panes into [0, 1] bounding-box rects for 2D rendering.
    /// Floating panes are separated out so they never occlude tiled splits.
    /// Degenerate or overlapping coordinates (e.g. pre-sync MobileState or zoomed overlaps)
    /// fall back to an even column/grid arrangement so every pane stays tappable.
    public static func layout(for panes: [PaneRectInput]) -> TabPaneLayout {
        var tiledInputs: [PaneRectInput] = []
        var floatingIds: [UInt32] = []
        for pane in panes {
            if pane.floating {
                floatingIds.append(pane.id)
            } else {
                tiledInputs.append(pane)
            }
        }

        guard !tiledInputs.isEmpty else {
            return TabPaneLayout(tiled: [], floatingIds: floatingIds, visualAspectRatio: 16.0 / 9.0)
        }

        if tiledInputs.count == 1 {
            let only = tiledInputs[0]
            let visualW = max(Double(only.cols), 1.0)
            let visualH = max(Double(only.rows), 1.0) * 2.0
            let aspect = clamp(visualW / visualH, min: 1.2, max: 3.0)
            return TabPaneLayout(
                tiled: [NormalizedPaneRect(id: only.id, x: 0, y: 0, width: 1, height: 1)],
                floatingIds: floatingIds,
                visualAspectRatio: aspect
            )
        }

        let minX = tiledInputs.map { Double($0.x) }.min() ?? 0
        let minY = tiledInputs.map { Double($0.y) }.min() ?? 0
        let maxX = tiledInputs.map { Double($0.x) + max(Double($0.cols), 1.0) }.max() ?? 1
        let maxY = tiledInputs.map { Double($0.y) + max(Double($0.rows), 1.0) }.max() ?? 1
        let spanX = max(maxX - minX, 1.0)
        let spanY = max(maxY - minY, 1.0)

        let normalized = tiledInputs.map { pane in
            NormalizedPaneRect(
                id: pane.id,
                x: (Double(pane.x) - minX) / spanX,
                y: (Double(pane.y) - minY) / spanY,
                width: max(Double(pane.cols), 1.0) / spanX,
                height: max(Double(pane.rows), 1.0) / spanY
            )
        }

        if hasSignificantOverlap(normalized) {
            return TabPaneLayout(
                tiled: fallbackGrid(for: tiledInputs),
                floatingIds: floatingIds,
                visualAspectRatio: 1.8
            )
        }

        let sorted = normalized.sorted { a, b in
            if abs(a.y - b.y) > 0.01 { return a.y < b.y }
            if abs(a.x - b.x) > 0.01 { return a.x < b.x }
            return a.id < b.id
        }
        let aspect = clamp(spanX / (spanY * 2.0), min: 1.15, max: 3.0)
        return TabPaneLayout(tiled: sorted, floatingIds: floatingIds, visualAspectRatio: aspect)
    }

    private static func hasSignificantOverlap(_ rects: [NormalizedPaneRect]) -> Bool {
        for i in 0..<rects.count {
            let a = rects[i]
            let areaA = a.width * a.height
            for j in (i + 1)..<rects.count {
                let b = rects[j]
                let ox = max(0.0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
                let oy = max(0.0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
                let overlapArea = ox * oy
                let smaller = min(areaA, b.width * b.height)
                if smaller > 0 && (overlapArea / smaller) > 0.35 {
                    return true
                }
            }
        }
        return false
    }

    private static func fallbackGrid(for panes: [PaneRectInput]) -> [NormalizedPaneRect] {
        let count = panes.count
        if count <= 3 {
            let w = 1.0 / Double(count)
            return panes.enumerated().map { idx, pane in
                NormalizedPaneRect(id: pane.id, x: Double(idx) * w, y: 0, width: w, height: 1)
            }
        }
        let cols = 2
        let rows = (count + cols - 1) / cols
        let rowH = 1.0 / Double(rows)
        return panes.enumerated().map { idx, pane in
            let r = idx / cols
            let c = idx % cols
            let isLastOdd = (idx == count - 1) && (count % cols == 1)
            let w = isLastOdd ? 1.0 : (1.0 / Double(cols))
            let x = isLastOdd ? 0.0 : (Double(c) * w)
            return NormalizedPaneRect(id: pane.id, x: x, y: Double(r) * rowH, width: w, height: rowH)
        }
    }

    private static func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, v))
    }
}

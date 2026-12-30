import Foundation

struct TerminalGridSize: Equatable {
    let cols: UInt16
    let rows: UInt16

    static func clamped(
        viewportWidthPx: Double,
        viewportHeightPx: Double,
        cellWidthPx: Int,
        cellHeightPx: Int
    ) -> TerminalGridSize? {
        guard viewportWidthPx > 0, viewportHeightPx > 0, cellWidthPx > 0, cellHeightPx > 0 else {
            return nil
        }
        let cols = UInt16(max(10, min(500, Int(floor(viewportWidthPx / Double(cellWidthPx))))))
        let rows = UInt16(max(4, min(200, Int(floor(viewportHeightPx / Double(cellHeightPx))))))
        return TerminalGridSize(cols: cols, rows: rows)
    }
}

/// Single-authority debounce and reconciliation state machine for terminal viewport resizes.
/// Cancels stale pending resizes when layout returns to the last emitted size, always emits
/// the latest live viewport size rather than a captured stale value, and self-heals persistent
/// mismatches between rendered grid dimensions and visible viewport dimensions.
struct TerminalResizeCoordinator {
    enum Action: Equatable {
        case none
        case cancelPending
        case emitNow(TerminalGridSize)
        case schedule(generation: UInt64, delaySeconds: Double)
    }

    let debounceSeconds: Double
    let reconcileCooldownSeconds: Double
    let maxReconcileAttempts: Int

    private(set) var latestTarget: TerminalGridSize?
    private(set) var lastEmitted: TerminalGridSize?
    private(set) var pendingGeneration: UInt64 = 0
    private(set) var hasPendingEmit: Bool = false
    private(set) var suspended: Bool = false
    private var lastEmitTime: Double = -1e9
    private var reconcileAttempts: Int = 0

    init(
        debounceSeconds: Double = 0.06,
        reconcileCooldownSeconds: Double = 0.35,
        maxReconcileAttempts: Int = 4
    ) {
        self.debounceSeconds = debounceSeconds
        self.reconcileCooldownSeconds = reconcileCooldownSeconds
        self.maxReconcileAttempts = maxReconcileAttempts
    }

    mutating func noteViewport(_ size: TerminalGridSize, immediate: Bool, now: Double) -> Action {
        latestTarget = size

        if suspended {
            return cancelPendingIfNeeded()
        }

        if size == lastEmitted {
            return cancelPendingIfNeeded()
        }

        if immediate || lastEmitted == nil {
            pendingGeneration &+= 1
            hasPendingEmit = false
            lastEmitted = size
            lastEmitTime = now
            reconcileAttempts = 0
            return .emitNow(size)
        }

        pendingGeneration &+= 1
        hasPendingEmit = true
        return .schedule(generation: pendingGeneration, delaySeconds: debounceSeconds)
    }

    mutating func setSuspended(_ nextSuspended: Bool, now: Double) -> Action {
        guard suspended != nextSuspended else { return .none }
        suspended = nextSuspended
        if suspended {
            return cancelPendingIfNeeded()
        }
        guard let target = latestTarget, target != lastEmitted else {
            return .none
        }
        pendingGeneration &+= 1
        hasPendingEmit = true
        return .schedule(generation: pendingGeneration, delaySeconds: debounceSeconds)
    }

    mutating func fireScheduled(generation: UInt64, now: Double) -> TerminalGridSize? {
        guard hasPendingEmit, generation == pendingGeneration, !suspended else {
            return nil
        }
        hasPendingEmit = false
        guard let target = latestTarget, target != lastEmitted else {
            return nil
        }
        lastEmitted = target
        lastEmitTime = now
        reconcileAttempts = 0
        return target
    }

    mutating func reconcile(
        grid: TerminalGridSize,
        viewport: TerminalGridSize,
        fitEnabled: Bool,
        now: Double
    ) -> TerminalGridSize? {
        latestTarget = viewport
        if !fitEnabled || suspended || hasPendingEmit {
            return nil
        }
        if grid == viewport {
            reconcileAttempts = 0
            return nil
        }
        if now - lastEmitTime < reconcileCooldownSeconds || reconcileAttempts >= maxReconcileAttempts {
            return nil
        }
        reconcileAttempts += 1
        lastEmitted = viewport
        lastEmitTime = now
        return viewport
    }

    private mutating func cancelPendingIfNeeded() -> Action {
        guard hasPendingEmit else { return .none }
        hasPendingEmit = false
        pendingGeneration &+= 1
        return .cancelPending
    }
}

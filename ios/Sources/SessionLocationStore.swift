import Foundation

/// Remembered workspace location (host, session, multiplexer, tab, and pane).
/// Pure Foundation so it can be unit-tested on Linux with `swift` as well as iOS.
struct LastActiveWorkspace: Codable, Equatable, Hashable {
    var hostId: UUID
    var session: String
    var muxRaw: String
    var tabPosition: UInt32?
    var paneId: UInt32?
    var tabName: String?
    var paneTitle: String?
    var updatedAt: Date

    var sessionKey: String {
        Self.makeKey(hostId: hostId, session: session, muxRaw: muxRaw)
    }

    static func makeKey(hostId: UUID, session: String, muxRaw: String) -> String {
        "\(hostId.uuidString)|\(muxRaw)|\(session)"
    }
}

/// Persists the last active `(tabPosition, paneId)` per `(hostId, mux, session)` in `UserDefaults`,
/// enabling 1-tap Resume on launch and restoring exact tab/pane when backing out and re-entering.
final class SessionLocationStore {
    private let defaults: UserDefaults
    private let storageKey: String
    private var bySession: [String: LastActiveWorkspace] = [:]

    init(defaults: UserDefaults = .standard, storageKey: String = "zjm.session_locations.v1") {
        self.defaults = defaults
        self.storageKey = storageKey
        load()
    }

    var globalLastWorkspace: LastActiveWorkspace? {
        bySession.values.max(by: { $0.updatedAt < $1.updatedAt })
    }

    func lastWorkspace(forHost hostId: UUID) -> LastActiveWorkspace? {
        bySession.values
            .filter { $0.hostId == hostId }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    func location(hostId: UUID, session: String, muxRaw: String) -> LastActiveWorkspace? {
        let key = LastActiveWorkspace.makeKey(hostId: hostId, session: session, muxRaw: muxRaw)
        return bySession[key]
    }

    @discardableResult
    func record(
        hostId: UUID,
        session: String,
        muxRaw: String,
        tabPosition: UInt32?,
        paneId: UInt32?,
        tabName: String? = nil,
        paneTitle: String? = nil,
        updatedAt: Date = Date()
    ) -> LastActiveWorkspace {
        let entry = LastActiveWorkspace(
            hostId: hostId,
            session: session,
            muxRaw: muxRaw,
            tabPosition: tabPosition,
            paneId: paneId,
            tabName: tabName,
            paneTitle: paneTitle,
            updatedAt: updatedAt
        )
        bySession[entry.sessionKey] = entry
        pruneIfNeeded(limit: 128)
        save()
        return entry
    }

    func removeHost(_ hostId: UUID) {
        let before = bySession.count
        bySession = bySession.filter { $0.value.hostId != hostId }
        if bySession.count != before {
            save()
        }
    }

    /// Resolve a remembered `(tabPosition, paneId)` against currently live tabs/panes on the server:
    /// 1. If `paneId` still exists, focus that exact pane (and its tab).
    /// 2. Else if `tabPosition` still exists, fall back to that tab with `paneId = nil`.
    /// 3. Else fall back cleanly to `(nil, nil)` (server's active tab/pane).
    static func resolveAttachTarget(
        remembered: LastActiveWorkspace?,
        availableTabPositions: [UInt32],
        availablePaneIds: [UInt32]
    ) -> (tabPosition: UInt32?, paneId: UInt32?) {
        guard let remembered else { return (nil, nil) }
        if let pid = remembered.paneId, availablePaneIds.contains(pid) {
            let tabPos = remembered.tabPosition.flatMap { availableTabPositions.contains($0) ? $0 : nil }
            return (tabPos, pid)
        }
        if let tabPos = remembered.tabPosition, availableTabPositions.contains(tabPos) {
            return (tabPos, nil)
        }
        return (nil, nil)
    }

    private func pruneIfNeeded(limit: Int) {
        guard bySession.count > limit else { return }
        let sorted = bySession.values.sorted(by: { $0.updatedAt > $1.updatedAt })
        var kept: [String: LastActiveWorkspace] = [:]
        for item in sorted.prefix(limit) {
            kept[item.sessionKey] = item
        }
        bySession = kept
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: LastActiveWorkspace].self, from: data) else {
            bySession = [:]
            return
        }
        bySession = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(bySession) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

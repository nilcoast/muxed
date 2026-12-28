import Foundation
import Network
import SwiftUI

enum HostAuthMode: String, Codable, CaseIterable, Identifiable, Hashable {
    case deviceKey = "device_key"
    case importedKey = "imported_key"
    case password = "password"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .deviceKey: return "Device Key"
        case .importedKey: return "Import Key"
        case .password: return "Password"
        }
    }
}

struct SavedHost: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var port: UInt16 = 22
    var user: String
    var sockDir: String? = nil
    var authMode: HostAuthMode = .deviceKey

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, user, sockDir, authMode
    }

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: UInt16 = 22,
        user: String,
        sockDir: String? = nil,
        authMode: HostAuthMode = .deviceKey
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.sockDir = sockDir
        self.authMode = authMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 22
        user = try c.decode(String.self, forKey: .user)
        sockDir = try c.decodeIfPresent(String.self, forKey: .sockDir)
        authMode = try c.decodeIfPresent(HostAuthMode.self, forKey: .authMode) ?? .deviceKey
    }

    func toHostConfig(keyPem: String?, resolvedHostOverride: String? = nil) -> HostConfig {
        let resolvedKeyPem: String?
        let resolvedPassphrase: String?
        let resolvedPassword: String?

        switch authMode {
        case .deviceKey:
            resolvedKeyPem = keyPem
            resolvedPassphrase = nil
            resolvedPassword = KeychainStore.hostPassword(hostId: id)
        case .importedKey:
            resolvedKeyPem = KeychainStore.hostCustomPrivateKey(hostId: id) ?? keyPem
            resolvedPassphrase = KeychainStore.hostKeyPassphrase(hostId: id)
            resolvedPassword = KeychainStore.hostPassword(hostId: id)
        case .password:
            resolvedKeyPem = nil
            resolvedPassphrase = nil
            resolvedPassword = KeychainStore.hostPassword(hostId: id)
        }

        return HostConfig(
            host: resolvedHostOverride ?? host,
            port: port,
            user: user,
            keyPem: resolvedKeyPem,
            keyPassphrase: resolvedPassphrase,
            password: resolvedPassword,
            expectedHostKeySha256: KeychainStore.pinnedHostKey(host: host, port: port),
            sockDir: sockDir
        )
    }

    /// Resolves hostnames through Apple's Network.framework (`NWConnection`) so `.local` mDNS,
    /// iOS Local Network permission prompts, and search domains work before Rust dials TCP.
    /// Keeps TOFU host-key pinning keyed by the configured `host:port`, not the ephemeral IP.
    func resolvedHostConfig(keyPem: String?, forceRefresh: Bool = false) async -> HostConfig {
        let connectHost = await HostResolver.resolve(host: host, port: port, forceRefresh: forceRefresh)
        return toHostConfig(keyPem: keyPem, resolvedHostOverride: connectHost)
    }
}
extension FfiMuxKind {
    var storageKey: String {
        switch self {
        case .zellij: return "zellij"
        case .tmux: return "tmux"
        }
    }

    static func fromStorageKey(_ raw: String) -> FfiMuxKind {
        raw == "tmux" ? .tmux : .zellij
    }
}

extension LastActiveWorkspace {
    var muxKind: FfiMuxKind {
        FfiMuxKind.fromStorageKey(muxRaw)
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var hosts: [SavedHost] = []
    @Published var deviceKey: KeychainStore.DeviceKey?
    @Published var keyError: String?
    @Published var networkGeneration: UInt64 = 0
    @Published var resolvedEndpoints: [UUID: HostResolver.Outcome] = [:]
    @Published private(set) var lastWorkspace: LastActiveWorkspace?

    private let defaultsKey = "zjm.saved_hosts.v1"
    private let locationStore = SessionLocationStore()
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.nilcoast.muxed.nwpath")
    private var clients: [UUID: HostClient] = [:]
    private var warmingIds: Set<UUID> = []
    private var lastPathFingerprint: String?

    init() {
        loadHosts()
        lastWorkspace = locationStore.globalLastWorkspace
        do {
            let key = try KeychainStore.loadOrCreateDeviceKey()
            deviceKey = key
            #if DEBUG
            print("ZJM_DEVICE_PUBKEY \(key.publicKeyOpenSSH)")
            #endif
        } catch {
            keyError = error.localizedDescription
        }
        startPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let ifaceNames = path.availableInterfaces.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
            let fingerprint = "\(path.status)|\(ifaceNames)|\(path.isExpensive)|\(path.isConstrained)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathFingerprint
                self.lastPathFingerprint = fingerprint
                // Ignore the initial path delivery on launch and duplicate no-op callbacks.
                guard let prev, prev != fingerprint else { return }
                // Only bump networkGeneration when we have a usable path or transition off one.
                await HostResolver.clearCache()
                self.networkGeneration &+= 1
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }
    /// Return or create the pooled `HostClient` for `host`, updating its resolved IP if needed.
    func client(
        for host: SavedHost,
        forceResolve: Bool = false
    ) async -> (HostClient, HostResolver.Outcome) {
        let outcome = await HostResolver.resolveWithDiagnostics(
            host: host.host,
            port: host.port,
            forceRefresh: forceResolve
        )
        resolvedEndpoints[host.id] = outcome

        if let existing = clients[host.id] {
            await existing.updateResolvedHost(resolvedHost: outcome.resolvedHost)
            return (existing, outcome)
        }

        let cfg = host.toHostConfig(
            keyPem: deviceKey?.privateKeyOpenSSH,
            resolvedHostOverride: outcome.resolvedHost
        )
        let created = HostClient(config: cfg)
        clients[host.id] = created
        return (created, outcome)
    }

    /// Pre-warm DNS/mDNS/MagicDNS + SSH handshake for a host in the background.
    func prewarm(host: SavedHost) {
        guard !warmingIds.contains(host.id) else { return }
        warmingIds.insert(host.id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.warmingIds.remove(host.id) }
            let (hc, _) = await self.client(for: host, forceResolve: false)
            if let fp = try? await hc.connect(),
               KeychainStore.pinnedHostKey(host: host.host, port: host.port) == nil {
                KeychainStore.pinHostKey(fp, host: host.host, port: host.port)
            }
        }
    }

    /// Drop any cached `HostClient` for `host` (e.g. after editing host config or trusting a new TOFU key).
    func invalidateClient(for host: SavedHost) {
        if let existing = clients.removeValue(forKey: host.id) {
            Task { await existing.disconnect() }
        }
        Task { await HostResolver.invalidate(host: host.host, port: host.port) }
    }

    func addHost(_ host: SavedHost) {
        hosts.append(host)
        saveHosts()
    }

    func updateHost(_ host: SavedHost) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
            invalidateClient(for: host)
            saveHosts()
        }
    }

    func recordSessionLocation(
        hostId: UUID,
        session: String,
        mux: FfiMuxKind,
        tabPosition: UInt32?,
        paneId: UInt32?,
        tabName: String? = nil,
        paneTitle: String? = nil
    ) {
        let entry = locationStore.record(
            hostId: hostId,
            session: session,
            muxRaw: mux.storageKey,
            tabPosition: tabPosition,
            paneId: paneId,
            tabName: tabName,
            paneTitle: paneTitle
        )
        lastWorkspace = entry
    }

    func rememberedLocation(
        hostId: UUID,
        session: String,
        mux: FfiMuxKind
    ) -> LastActiveWorkspace? {
        locationStore.location(hostId: hostId, session: session, muxRaw: mux.storageKey)
    }

    func lastWorkspace(for host: SavedHost) -> LastActiveWorkspace? {
        locationStore.lastWorkspace(forHost: host.id)
    }

    func deleteHosts(at offsets: IndexSet) {
        for idx in offsets where hosts.indices.contains(idx) {
            let removed = hosts[idx]
            invalidateClient(for: removed)
            KeychainStore.deleteHostSecrets(hostId: removed.id)
            locationStore.removeHost(removed.id)
        }
        hosts.remove(atOffsets: offsets)
        lastWorkspace = locationStore.globalLastWorkspace
        saveHosts()
    }

    private func loadHosts() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            hosts = decoded
        } else {
            hosts = []
        }
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

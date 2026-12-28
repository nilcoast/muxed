import SwiftUI

struct AgentStatusBadge: View {
    let status: FfiAgentStatus

    var body: some View {
        if let (text, color) = badge {
            ZjmBadge(text: text, color: color)
        }
    }

    private var badge: (String, Color)? {
        switch status {
        case .working: return ("working", ZjmTheme.accentMauve)
        case .waiting: return ("waiting", ZjmTheme.accentAmber)
        case .done: return ("done", ZjmTheme.accentOlive)
        case .exitedOk: return ("exited", ZjmTheme.textMuted)
        case .exitedError: return ("failed", ZjmTheme.accentDanger)
        case .unknown: return nil
        }
    }
}

private struct SessionLaunchDestination: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let mux: FfiMuxKind
    let initialTabPosition: UInt32?
    let initialPaneId: UInt32?
}

struct HostDetailView: View {
    @EnvironmentObject private var app: AppModel
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue
    let host: SavedHost

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }
    @State private var sessions: [FfiSession] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var hostKeyMismatch: (expected: String, actual: String)?
    @State private var resolvedOutcome: HostResolver.Outcome?
    @State private var showCreateSession = false
    @State private var newSessionName = ""
    @State private var newSessionMux: FfiMuxKind = .zellij
    @State private var creatingSession = false
    @State private var activeDestination: SessionLaunchDestination?

    var body: some View {
        ZStack {
            ZjmTheme.bgBase.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                    // Connection Telemetry Strip
                    telemetryStrip

                    // TOFU Host-Key Mismatch or Error Banner
                    if let mismatch = hostKeyMismatch {
                        tofuMismatchBanner(expected: mismatch.expected, actual: mismatch.actual)
                    } else if let errorText {
                        ZjmBanner(
                            kind: .danger,
                            title: "Connection Error",
                            detail: errorText,
                            actionLabel: "Retry"
                        ) {
                            Task { await loadSessions(forceResolve: true) }
                        }
                    }

                    // Sessions list
                    VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                        ZjmSectionHeader(
                            "Sessions",
                            trailing: sessions.isEmpty ? nil : "\(sessions.count) active"
                        )

                        if loading && sessions.isEmpty {
                            HStack(spacing: ZjmMetrics.md) {
                                ProgressView()
                                    .tint(ZjmTheme.accentCrimson)
                                Text("Connecting to \(host.host)…")
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                                Spacer()
                            }
                            .zjmCard(padding: ZjmMetrics.lg)
                        } else if sessions.isEmpty {
                            emptySessionsCard
                        } else {
                            VStack(spacing: ZjmMetrics.sm) {
                                ForEach(sessions, id: \.sessionKey) { sess in
                                    sessionCard(sess)
                                }
                            }
                        }
                    }
                }
                .padding(ZjmMetrics.lg)
            }
            .refreshable {
                await loadSessions(forceResolve: true)
            }
        }
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    ZjmHaptics.light()
                    newSessionName = ""
                    showCreateSession = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(ZjmTheme.accentCrimson)
                }
                .accessibilityLabel("Create Session")
            }
        }
        .navigationDestination(item: $activeDestination) { dest in
            SessionWorkspaceView(
                host: host,
                session: dest.name,
                mux: dest.mux,
                initialTabPosition: dest.initialTabPosition,
                initialPaneId: dest.initialPaneId
            )
        }
        .sheet(isPresented: $showCreateSession) {
            CreateSessionSheet(
                hostName: host.name,
                sessionName: $newSessionName,
                mux: $newSessionMux,
                creating: creatingSession,
                onCancel: { showCreateSession = false },
                onCreate: { Task { await createSession() } }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
            .tint(ZjmTheme.accentCrimson)
            .presentationDetents([.medium])
        }
        .task {
            await loadSessions(forceResolve: false)
        }
        .onChange(of: app.networkGeneration) { _, _ in
            Task { await loadSessions(forceResolve: true) }
        }
    }

    private var telemetryStrip: some View {
        let outcome = resolvedOutcome ?? app.resolvedEndpoints[host.id]
        let ip = outcome?.lastResolvedIP
        let kind = outcome?.linkKind

        return HStack(spacing: ZjmMetrics.sm) {
            Circle()
                .fill(ip != nil ? (kind?.badgeColor ?? ZjmTheme.accentOlive) : ZjmTheme.textMuted)
                .frame(width: 8, height: 8)

            if let kind, let ip {
                Text("\(kind.rawValue) · \(ip)")
                    .font(ZjmType.rowSubtitle)
                    .foregroundStyle(kind.badgeColor)
                    .lineLimit(1)
            } else {
                Text("\(host.user)@\(host.host):\(host.port)")
                    .font(ZjmType.rowSubtitle)
                    .foregroundStyle(ZjmTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if !sessions.isEmpty {
                Text("\(sessions.count)s")
                    .font(ZjmType.micro)
                    .foregroundStyle(ZjmTheme.textMuted)
            }

            Button {
                ZjmHaptics.light()
                Task { await loadSessions(forceResolve: true) }
            } label: {
                Group {
                    if loading {
                        ProgressView()
                            .tint(ZjmTheme.accentAmber)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ZjmTheme.textSecondary)
                    }
                }
                .frame(width: 30, height: 30)
                .background(ZjmTheme.surfaceRaised)
                .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .accessibilityLabel("Re-resolve and Refresh")
        }
        .zjmCard(padding: 10)
    }

    private func tofuMismatchBanner(expected: String, actual: String) -> some View {
        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
            HStack(spacing: ZjmMetrics.sm) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ZjmTheme.accentAmber)
                Text("SSH Host Key Changed")
                    .font(ZjmType.rowTitle)
                    .foregroundStyle(ZjmTheme.textPrimary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Text("EXPECTED")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.textMuted)
                        .frame(width: 64, alignment: .leading)
                    Text(expected)
                        .font(ZjmType.previewCode)
                        .foregroundStyle(ZjmTheme.textSecondary)
                        .textSelection(.enabled)
                }
                HStack(alignment: .top, spacing: 8) {
                    Text("RECEIVED")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.accentAmber)
                        .frame(width: 64, alignment: .leading)
                    Text(actual)
                        .font(ZjmType.previewCode)
                        .foregroundStyle(ZjmTheme.accentAmber)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ZjmTheme.bgTerminal)
            .overlay(
                RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                    .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))

            Button {
                ZjmHaptics.success()
                KeychainStore.pinHostKey(actual, host: host.host, port: host.port)
                app.invalidateClient(for: host)
                hostKeyMismatch = nil
                Task { await loadSessions(forceResolve: true) }
            } label: {
                Text("Trust New Key & Retry")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ZjmPrimaryButtonStyle(fill: ZjmTheme.accentCrimson))
        }
        .padding(ZjmMetrics.md)
        .background(ZjmTheme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous)
                .stroke(ZjmTheme.accentAmber.opacity(0.7), lineWidth: 1.25)
        )
        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous))
    }

    private func sessionCard(_ sess: FfiSession) -> some View {
        let remembered = app.rememberedLocation(hostId: host.id, session: sess.name, mux: sess.mux)
        let lastForHost = app.lastWorkspace(for: host)
        let isMostRecent = lastForHost?.session == sess.name && lastForHost?.muxKind == sess.mux

        return Button {
            ZjmHaptics.light()
            activeDestination = SessionLaunchDestination(
                name: sess.name,
                mux: sess.mux,
                initialTabPosition: remembered?.tabPosition,
                initialPaneId: remembered?.paneId
            )
        } label: {
            HStack(spacing: ZjmMetrics.md) {
                Circle()
                    .fill(sess.attached ? ZjmTheme.accentOlive : ZjmTheme.textMuted.opacity(0.65))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(sess.name)
                            .font(ZjmType.rowTitle)
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .lineLimit(1)
                        if isMostRecent {
                            ZjmBadge(text: "last", color: ZjmTheme.accentCrimson)
                        }
                    }

                    if let hint = rememberedHint(remembered) {
                        Text(hint)
                            .font(ZjmType.rowSubtitle)
                            .foregroundStyle(ZjmTheme.textSecondary)
                            .lineLimit(1)
                    } else if let windows = sess.windowCount {
                        Text("\(windows) \(windows == 1 ? "window" : "windows")\(sess.attached ? " · attached" : "")")
                            .font(ZjmType.rowSubtitle)
                            .foregroundStyle(sess.attached ? ZjmTheme.accentAmber : ZjmTheme.textSecondary)
                            .lineLimit(1)
                    } else if sess.attached {
                        Text("attached")
                            .font(ZjmType.rowSubtitle)
                            .foregroundStyle(ZjmTheme.accentAmber)
                    }
                }

                Spacer(minLength: 8)

                MuxBadge(mux: sess.mux)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ZjmTheme.textMuted)
            }
            .frame(minHeight: ZjmMetrics.minNavTarget)
            .zjmCard(highlighted: isMostRecent, padding: ZjmMetrics.md)
        }
        .buttonStyle(ZjmCardButtonStyle())
    }

    private func rememberedHint(_ loc: LastActiveWorkspace?) -> String? {
        guard let loc else { return nil }
        var parts: [String] = []
        if let tabPos = loc.tabPosition {
            if let tabName = loc.tabName, !tabName.isEmpty {
                parts.append("Tab \(tabPos + 1): \(tabName)")
            } else {
                parts.append("Tab \(tabPos + 1)")
            }
        }
        if let paneTitle = loc.paneTitle, !paneTitle.isEmpty {
            parts.append(paneTitle)
        } else if let paneId = loc.paneId {
            parts.append(loc.muxKind == .tmux ? "%\(paneId)" : "pane \(paneId)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var emptySessionsCard: some View {
        VStack(alignment: .leading, spacing: ZjmMetrics.md) {
            HStack(spacing: ZjmMetrics.sm) {
                Image(systemName: "rectangle.stack.badge.plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ZjmTheme.accentAmber)
                Text("No active Zellij or Tmux sessions")
                    .font(ZjmType.rowTitle)
                    .foregroundStyle(ZjmTheme.textPrimary)
            }
            Text("Spin up a fresh Zellij or Tmux session on \(host.name) and attach immediately.")
                .font(ZjmType.rowSubtitle)
                .foregroundStyle(ZjmTheme.textSecondary)

            Button {
                ZjmHaptics.light()
                newSessionName = ""
                showCreateSession = true
            } label: {
                Label("Create Session", systemImage: "plus")
            }
            .buttonStyle(ZjmPrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .zjmCard(padding: ZjmMetrics.lg)
    }

    private func loadSessions(forceResolve: Bool = false) async {
        loading = true
        let hadError = errorText != nil
        errorText = nil
        hostKeyMismatch = nil
        defer { loading = false }

        let (hc, outcome) = await app.client(for: host, forceResolve: forceResolve || hadError)
        resolvedOutcome = outcome
        do {
            let snap = try await hc.listSessions()
            if let fp = snap.hostKeySha256,
               KeychainStore.pinnedHostKey(host: host.host, port: host.port) == nil {
                KeychainStore.pinHostKey(fp, host: host.host, port: host.port)
            }
            sessions = snap.sessions
        } catch let FfiError.HostKeyMismatch(expected, actual) {
            ZjmHaptics.warning()
            hostKeyMismatch = (expected, actual)
        } catch {
            if let diag = outcome.diagnostic {
                errorText = "\(error)\n[\(diag)]"
            } else {
                errorText = String(describing: error)
            }
        }
    }

    private func createSession() async {
        let name = newSessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let selectedMux = newSessionMux
        creatingSession = true
        defer { creatingSession = false }
        let (hc, _) = await app.client(for: host, forceResolve: false)
        do {
            try await hc.createSession(name: name, mux: selectedMux)
            ZjmHaptics.success()
            showCreateSession = false
            await loadSessions(forceResolve: false)
            activeDestination = SessionLaunchDestination(
                name: name,
                mux: selectedMux,
                initialTabPosition: nil,
                initialPaneId: nil
            )
        } catch {
            ZjmHaptics.warning()
            errorText = String(describing: error)
            showCreateSession = false
        }
    }
}

private struct CreateSessionSheet: View {
    let hostName: String
    @Binding var sessionName: String
    @Binding var mux: FfiMuxKind
    let creating: Bool
    let onCancel: () -> Void
    let onCreate: () -> Void

    @FocusState private var nameFocused: Bool

    private var canCreate: Bool {
        !creating && !sessionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()

                VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                    VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                        ZjmSectionHeader("Session Name", trailing: hostName)
                        TextField(
                            "",
                            text: $sessionName,
                            prompt: Text("e.g. phone, dev, prod").foregroundStyle(ZjmTheme.textMuted)
                        )
                        .font(ZjmType.rowTitle)
                        .foregroundStyle(ZjmTheme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($nameFocused)
                        .onSubmit {
                            if canCreate { onCreate() }
                        }
                        .zjmCard(highlighted: nameFocused, padding: ZjmMetrics.md)
                    }

                    VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                        ZjmSectionHeader("Multiplexer")
                        HStack(spacing: ZjmMetrics.sm) {
                            muxOptionButton(title: "Zellij", badge: "zj", kind: .zellij, accent: ZjmTheme.accentCrimson)
                            muxOptionButton(title: "Tmux", badge: "tm", kind: .tmux, accent: ZjmTheme.accentOlive)
                        }
                    }

                    Button {
                        if canCreate { onCreate() }
                    } label: {
                        HStack(spacing: 8) {
                            if creating {
                                ProgressView()
                                    .tint(ZjmTheme.textOnAccent)
                                    .scaleEffect(0.8)
                            }
                            Text(creating ? "Creating…" : "Create & Attach")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ZjmPrimaryButtonStyle())
                    .disabled(!canCreate)
                    .opacity(canCreate ? 1.0 : 0.45)

                    Spacer()
                }
                .padding(ZjmMetrics.lg)
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .foregroundStyle(ZjmTheme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: onCreate)
                        .foregroundStyle(canCreate ? ZjmTheme.accentCrimson : ZjmTheme.textMuted)
                        .disabled(!canCreate)
                }
            }
            .onAppear {
                nameFocused = true
            }
        }
    }

    private func muxOptionButton(title: String, badge: String, kind: FfiMuxKind, accent: Color) -> some View {
        let selected = mux == kind
        return Button {
            ZjmHaptics.light()
            mux = kind
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(ZjmType.rowTitle)
                    .foregroundStyle(selected ? ZjmTheme.textOnAccent : ZjmTheme.textPrimary)
                Spacer()
                Text(badge)
                    .font(ZjmType.micro)
                    .foregroundStyle(selected ? ZjmTheme.textOnAccent.opacity(0.85) : accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(selected ? accent : ZjmTheme.surfaceRaised)
            .overlay(
                RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                    .stroke(selected ? accent : ZjmTheme.borderSubtle, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private extension FfiSession {
    var sessionKey: String {
        "\(mux)-\(name)"
    }
}

/// Secondary overview sheet showing all tabs and panes in the active session with agent status badges.
struct SessionOverviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let host: SavedHost
    let session: String
    let mux: FfiMuxKind
    let tabs: [FfiTab]
    let panes: [FfiPane]
    let onSelectPane: (FfiPane) -> Void
    let onLaunchAgent: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                        if tabs.isEmpty {
                            HStack(spacing: ZjmMetrics.md) {
                                ProgressView()
                                    .tint(ZjmTheme.accentCrimson)
                                Text("Loading tabs & panes…")
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                                Spacer()
                            }
                            .zjmCard(padding: ZjmMetrics.lg)
                        }

                        ForEach(tabs, id: \.tabId) { tab in
                            let tabPanes = panes.filter { $0.tabPosition == tab.position }
                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                HStack(spacing: ZjmMetrics.sm) {
                                    ZjmSectionHeader(
                                        "Tab \(tab.position + 1): \(tab.name.isEmpty ? "tab" : tab.name)",
                                        trailing: "\(tabPanes.count) \(tabPanes.count == 1 ? "pane" : "panes")"
                                    )
                                    if tab.isShared {
                                        ZjmBadge(text: "desktop", color: ZjmTheme.accentAmber)
                                    }
                                }

                                VStack(spacing: ZjmMetrics.sm) {
                                    ForEach(tabPanes, id: \.id) { pane in
                                        Button {
                                            ZjmHaptics.light()
                                            onSelectPane(pane)
                                            dismiss()
                                        } label: {
                                            HStack(spacing: ZjmMetrics.md) {
                                                Circle()
                                                    .fill(pane.focused ? ZjmTheme.accentOlive : ZjmTheme.textMuted.opacity(0.55))
                                                    .frame(width: 7, height: 7)

                                                VStack(alignment: .leading, spacing: 3) {
                                                    HStack(spacing: 6) {
                                                        Text(pane.title.isEmpty ? (mux == .tmux ? "%\(pane.id)" : "pane \(pane.id)") : pane.title)
                                                            .font(ZjmType.rowTitle)
                                                            .foregroundStyle(ZjmTheme.textPrimary)
                                                            .lineLimit(1)
                                                        AgentStatusBadge(status: pane.agentStatus)
                                                    }
                                                    Text("\(pane.cols)×\(pane.rows)  \(pane.command)")
                                                        .font(ZjmType.rowSubtitle)
                                                        .foregroundStyle(ZjmTheme.textSecondary)
                                                        .lineLimit(1)
                                                }

                                                Spacer(minLength: 4)

                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(ZjmTheme.textMuted)
                                            }
                                            .zjmCard(highlighted: pane.focused, padding: ZjmMetrics.md)
                                        }
                                        .buttonStyle(ZjmCardButtonStyle())
                                    }
                                }
                            }
                        }
                    }
                    .padding(ZjmMetrics.lg)
                }
            }
            .navigationTitle("\(session) · Overview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ZjmTheme.textSecondary)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        ZjmHaptics.light()
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(ZjmTheme.textPrimary)
                    }
                    Button {
                        ZjmHaptics.light()
                        onLaunchAgent()
                    } label: {
                        Image(systemName: "play.circle")
                            .foregroundStyle(ZjmTheme.accentCrimson)
                    }
                }
            }
        }
    }
}

struct LaunchAgentSheet: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss

    let host: SavedHost
    let defaultSession: String
    let mux: FfiMuxKind
    let onLaunched: () -> Void

    @State private var presets: [FfiAgentPreset] = []
    @State private var loading = true
    @State private var launching = false
    @State private var errorText: String?
    @State private var customName = ""
    @State private var customCwd = ""
    @State private var customCmd = "claude"

    private static let quickChips: [(label: String, cmd: String)] = [
        ("claude", "claude"),
        ("pi", "pi"),
        ("zsh", "zsh"),
        ("htop", "htop"),
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                        if let errorText {
                            ZjmBanner(kind: .danger, title: "Launch Failed", detail: errorText)
                        }

                        // 1-Tap Quick Launch Chips
                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Quick Spawn", trailing: defaultSession)
                            HStack(spacing: ZjmMetrics.sm) {
                                ForEach(Self.quickChips, id: \.cmd) { chip in
                                    Button {
                                        ZjmHaptics.light()
                                        Task { await runQuickCommand(chip.cmd) }
                                    } label: {
                                        Text(chip.label)
                                            .font(ZjmType.pill)
                                            .foregroundStyle(ZjmTheme.textPrimary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                    }
                                    .buttonStyle(ZjmKeycapButtonStyle(cornerRadius: ZjmMetrics.radiusControl))
                                    .disabled(launching)
                                }
                            }
                        }

                        // Host Presets
                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Host Presets", trailing: "presets.kdl")

                            if loading {
                                HStack(spacing: ZjmMetrics.md) {
                                    ProgressView()
                                        .tint(ZjmTheme.accentCrimson)
                                    Text("Loading presets…")
                                        .font(ZjmType.rowSubtitle)
                                        .foregroundStyle(ZjmTheme.textSecondary)
                                    Spacer()
                                }
                                .zjmCard(padding: ZjmMetrics.md)
                            } else if presets.isEmpty {
                                Text("No presets configured in ~/.config/zj-mobile/presets.kdl on \(host.name).")
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.textMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .zjmCard(padding: ZjmMetrics.md)
                            } else {
                                VStack(spacing: ZjmMetrics.sm) {
                                    ForEach(presets, id: \.name) { preset in
                                        Button {
                                            ZjmHaptics.light()
                                            Task { await runPreset(preset) }
                                        } label: {
                                            HStack(spacing: ZjmMetrics.md) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(preset.name)
                                                        .font(ZjmType.rowTitle)
                                                        .foregroundStyle(ZjmTheme.textPrimary)
                                                    Text(preset.cmd.joined(separator: " "))
                                                        .font(ZjmType.rowSubtitle)
                                                        .foregroundStyle(ZjmTheme.accentAmber)
                                                        .lineLimit(1)
                                                    if let cwd = preset.cwd {
                                                        Text(cwd)
                                                            .font(ZjmType.micro)
                                                            .foregroundStyle(ZjmTheme.textMuted)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                Spacer()
                                                Image(systemName: "play.fill")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(ZjmTheme.accentCrimson)
                                            }
                                            .zjmCard(padding: ZjmMetrics.md)
                                        }
                                        .buttonStyle(ZjmCardButtonStyle())
                                        .disabled(launching)
                                    }
                                }
                            }
                        }

                        // Custom Command
                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Custom Command", trailing: defaultSession)

                            VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                                customField("PANE NAME (OPTIONAL)", placeholder: "agent-1", text: $customName)
                                Divider().overlay(ZjmTheme.borderSubtle)
                                customField("WORKING DIRECTORY (OPTIONAL)", placeholder: "~/dev/project", text: $customCwd)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                Divider().overlay(ZjmTheme.borderSubtle)
                                customField("COMMAND", placeholder: "claude", text: $customCmd)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.go)
                                    .onSubmit {
                                        if !customCmd.trimmingCharacters(in: .whitespaces).isEmpty {
                                            Task { await runCustom() }
                                        }
                                    }

                                Button {
                                    Task { await runCustom() }
                                } label: {
                                    HStack(spacing: 8) {
                                        if launching {
                                            ProgressView()
                                                .tint(ZjmTheme.textOnAccent)
                                                .scaleEffect(0.8)
                                        }
                                        Text(launching ? "Launching…" : "Launch Pane")
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(ZjmPrimaryButtonStyle())
                                .disabled(launching || customCmd.trimmingCharacters(in: .whitespaces).isEmpty)
                                .opacity(launching || customCmd.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1.0)
                            }
                            .zjmCard(padding: ZjmMetrics.md)
                        }
                    }
                    .padding(ZjmMetrics.lg)
                }
            }
            .navigationTitle("Launch Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(ZjmTheme.textSecondary)
                }
            }
            .task {
                await loadPresets()
            }
        }
    }

    private func customField(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(ZjmType.micro)
                .tracking(0.8)
                .foregroundStyle(ZjmTheme.textSecondary)
            TextField(
                "",
                text: text,
                prompt: Text(placeholder).foregroundStyle(ZjmTheme.textMuted)
            )
            .font(ZjmType.rowTitle)
            .foregroundStyle(ZjmTheme.textPrimary)
        }
    }

    private func loadPresets() async {
        loading = true
        errorText = nil
        defer { loading = false }
        let (hc, _) = await app.client(for: host, forceResolve: false)
        do {
            presets = try await hc.listPresets()
        } catch {
            errorText = String(describing: error)
        }
    }

    private func runPreset(_ preset: FfiAgentPreset) async {
        launching = true
        errorText = nil
        defer { launching = false }
        let (hc, _) = await app.client(for: host, forceResolve: false)
        do {
            _ = try await hc.launchPreset(preset: preset, sessionOverride: defaultSession, mux: mux)
            ZjmHaptics.success()
            onLaunched()
            dismiss()
        } catch {
            ZjmHaptics.warning()
            errorText = String(describing: error)
        }
    }

    private func runQuickCommand(_ cmd: String) async {
        launching = true
        errorText = nil
        defer { launching = false }
        let (hc, _) = await app.client(for: host, forceResolve: false)
        do {
            try await hc.runCommand(
                session: defaultSession,
                mux: mux,
                name: cmd,
                cwd: nil,
                command: [cmd]
            )
            ZjmHaptics.success()
            onLaunched()
            dismiss()
        } catch {
            ZjmHaptics.warning()
            errorText = String(describing: error)
        }
    }

    private func runCustom() async {
        launching = true
        errorText = nil
        defer { launching = false }
        let parts = customCmd.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return }
        let (hc, _) = await app.client(for: host, forceResolve: false)
        do {
            try await hc.runCommand(
                session: defaultSession,
                mux: mux,
                name: customName.isEmpty ? nil : customName,
                cwd: customCwd.isEmpty ? nil : customCwd,
                command: parts
            )
            ZjmHaptics.success()
            onLaunched()
            dismiss()
        } catch {
            ZjmHaptics.warning()
            errorText = String(describing: error)
        }
    }
}

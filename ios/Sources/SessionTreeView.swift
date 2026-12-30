import SwiftUI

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

    private var connectionFooter: String {
        let outcome = resolvedOutcome ?? app.resolvedEndpoints[host.id]
        if let kind = outcome?.linkKind, let ip = outcome?.lastResolvedIP {
            return "\(kind.rawValue) · \(ip)"
        }
        return host.port == 22 ? "\(host.user)@\(host.host)" : "\(host.user)@\(host.host):\(host.port)"
    }

    var body: some View {
        List {
            if let mismatch = hostKeyMismatch {
                tofuMismatchSection(expected: mismatch.expected, actual: mismatch.actual)
            } else if let errorText {
                Section("Connection Error") {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Retry") {
                        ZjmHaptics.light()
                        Task { await loadSessions(forceResolve: true) }
                    }
                }
            }

            if loading && sessions.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Connecting to \(host.host)…")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(connectionFooter)
                }
            } else if !sessions.isEmpty {
                Section {
                    ForEach(sessions, id: \.sessionKey) { sess in
                        sessionRow(sess)
                    }
                } header: {
                    Text("Sessions")
                } footer: {
                    Text(connectionFooter)
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if !loading && sessions.isEmpty && errorText == nil && hostKeyMismatch == nil {
                ContentUnavailableView {
                    Label("No Active Sessions", systemImage: "rectangle.stack")
                } description: {
                    Text("No zellij or tmux sockets found on \(host.name).")
                } actions: {
                    Button("New Session") {
                        ZjmHaptics.light()
                        newSessionName = ""
                        showCreateSession = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .refreshable {
            await loadSessions(forceResolve: true)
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
                }
                .accessibilityLabel("New Session")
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
            .presentationDetents([.medium])
        }
        .task {
            await loadSessions(forceResolve: false)
        }
        .onChange(of: app.networkGeneration) { _, _ in
            Task { await loadSessions(forceResolve: true) }
        }
    }

    private func tofuMismatchSection(expected: String, actual: String) -> some View {
        Section {
            Label("SSH Host Key Changed", systemImage: "exclamationmark.shield.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 4) {
                Text("Expected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(expected)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Received")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(actual)
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            Button("Trust New Key & Retry") {
                ZjmHaptics.success()
                KeychainStore.pinHostKey(actual, host: host.host, port: host.port)
                app.invalidateClient(for: host)
                hostKeyMismatch = nil
                Task { await loadSessions(forceResolve: true) }
            }
            .foregroundStyle(.red)
        }
    }

    private func sessionRow(_ sess: FfiSession) -> some View {
        let remembered = app.rememberedLocation(hostId: host.id, session: sess.name, mux: sess.mux)
        let lastForHost = app.lastWorkspace(for: host)
        let isMostRecent = lastForHost?.session == sess.name && lastForHost?.muxKind == sess.mux

        return NavigationLink {
            SessionWorkspaceView(
                host: host,
                session: sess.name,
                mux: sess.mux,
                initialTabPosition: remembered?.tabPosition,
                initialPaneId: remembered?.paneId
            )
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(sess.name)
                            .font(.body.weight(isMostRecent ? .semibold : .regular))
                            .lineLimit(1)
                        if sess.attached {
                            Circle()
                                .fill(.green)
                                .frame(width: 6, height: 6)
                        }
                    }

                    if let hint = rememberedHint(remembered) {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let windows = sess.windowCount {
                        Text("\(windows) \(windows == 1 ? "window" : "windows")\(sess.attached ? " · attached" : "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if sess.attached {
                        Text("attached")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                Text(sess.mux == .tmux ? "tm" : "zj")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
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
            Form {
                Section {
                    TextField("Session name (e.g. main, dev)", text: $sessionName)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($nameFocused)
                        .onSubmit {
                            if canCreate { onCreate() }
                        }
                } header: {
                    Text("Session")
                } footer: {
                    Text("Created on \(hostName).")
                }

                Section("Multiplexer") {
                    Picker("Multiplexer", selection: $mux) {
                        Text("Zellij").tag(FfiMuxKind.zellij)
                        Text("Tmux").tag(FfiMuxKind.tmux)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView()
                    } else {
                        Button("Create", action: onCreate)
                            .disabled(!canCreate)
                    }
                }
            }
            .onAppear {
                nameFocused = true
            }
        }
    }
}

private extension FfiSession {
    var sessionKey: String {
        "\(mux)-\(name)"
    }
}

/// Tab & pane switcher: pins the active tab's 2D split layout at the top,
/// with all tabs below as compact rows (1-tap switch, wireframe button to peek panes inline).
struct VerticalTabsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let session: String
    let mux: FfiMuxKind
    let tabs: [FfiTab]
    let panes: [FfiPane]
    let activeTabPosition: UInt32
    let activePaneId: UInt32?
    let onSelectTab: (FfiTab) -> Void
    let onSelectPane: (FfiPane) -> Void
    let onNewTab: () -> Void
    let onSplitRight: (FfiTab, FfiPane?) -> Void
    let onSplitDown: (FfiTab, FfiPane?) -> Void
    let onRenameTab: (FfiTab) -> Void
    let onCloseTab: (FfiTab) -> Void
    let onRenamePane: (FfiPane) -> Void
    let onClosePane: (FfiPane) -> Void
    let onRefresh: () -> Void

    @State private var expandedTabPositions: Set<UInt32> = []

    private var sortedTabs: [FfiTab] {
        tabs.sorted { $0.position < $1.position }
    }

    private var currentTab: FfiTab? {
        sortedTabs.first(where: { $0.position == activeTabPosition }) ?? sortedTabs.first
    }

    private func panes(in tab: FfiTab) -> [FfiPane] {
        panes.filter { $0.tabPosition == tab.position }
    }

    var body: some View {
        NavigationStack {
            List {
                if sortedTabs.isEmpty {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading tabs…")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    if let currentTab {
                        let currentPanes = panes(in: currentTab)
                        Section {
                            if currentPanes.isEmpty {
                                Button {
                                    ZjmHaptics.light()
                                    dismiss()
                                } label: {
                                    HStack(spacing: 10) {
                                        activeCheckmark(true)
                                        Text(tabLabel(currentTab))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                    }
                                }
                                .tint(.primary)
                            } else {
                                TabPaneMapView(
                                    panes: currentPanes,
                                    mux: mux,
                                    isActiveTab: true,
                                    activePaneId: activePaneId,
                                    canClosePane: currentPanes.count > 1 || sortedTabs.count > 1,
                                    onSelectPane: { pane in
                                        onSelectPane(pane)
                                        dismiss()
                                    },
                                    onRenamePane: { pane in
                                        onRenamePane(pane)
                                    },
                                    onSplitRight: { pane in
                                        onSplitRight(currentTab, pane)
                                        dismiss()
                                    },
                                    onSplitDown: { pane in
                                        onSplitDown(currentTab, pane)
                                        dismiss()
                                    },
                                    onClosePane: { pane in
                                        onClosePane(pane)
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                            }
                        } header: {
                            tabSectionHeader(currentTab)
                        }
                    }

                    if sortedTabs.count > 1 {
                        Section("Tabs") {
                            ForEach(sortedTabs, id: \.position) { tab in
                                let tabPanes = panes(in: tab)
                                let isActive = tab.position == currentTab?.position
                                let isExpanded = !isActive && expandedTabPositions.contains(tab.position)

                                tabListRow(tab, tabPanes: tabPanes, isActive: isActive, isExpanded: isExpanded)

                                if isExpanded && !tabPanes.isEmpty {
                                    TabPaneMapView(
                                        panes: tabPanes,
                                        mux: mux,
                                        isActiveTab: false,
                                        activePaneId: nil,
                                        canClosePane: tabPanes.count > 1 || sortedTabs.count > 1,
                                        onSelectPane: { pane in
                                            onSelectPane(pane)
                                            dismiss()
                                        },
                                        onRenamePane: { pane in
                                            onRenamePane(pane)
                                        },
                                        onSplitRight: { pane in
                                            onSplitRight(tab, pane)
                                            dismiss()
                                        },
                                        onSplitDown: { pane in
                                            onSplitDown(tab, pane)
                                            dismiss()
                                        },
                                        onClosePane: { pane in
                                            onClosePane(pane)
                                        }
                                    )
                                    .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 10, trailing: 10))
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable {
                onRefresh()
            }
            .navigationTitle(session)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ZjmHaptics.light()
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh Layout")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        ZjmHaptics.light()
                        onNewTab()
                        dismiss()
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }

                    Spacer()

                    Text(summaryLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer()

                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var summaryLabel: String {
        let t = "\(tabs.count) \(tabs.count == 1 ? "Tab" : "Tabs")"
        let p = "\(panes.count) \(panes.count == 1 ? "Pane" : "Panes")"
        return "\(t) · \(p)"
    }

    private func tabLabel(_ tab: FfiTab) -> String {
        let name = tab.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Tab \(tab.position + 1)" : "\(tab.position + 1): \(name)"
    }

    private func tabSectionHeader(_ tab: FfiTab) -> some View {
        HStack(spacing: 6) {
            Text(tabLabel(tab))
            if tab.hasBell {
                Image(systemName: "bell.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Spacer()
            Menu {
                tabMenuActions(tab)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .textCase(nil)
        }
    }

    private func tabListRow(
        _ tab: FfiTab,
        tabPanes: [FfiPane],
        isActive: Bool,
        isExpanded: Bool
    ) -> some View {
        HStack(spacing: 10) {
            Button {
                ZjmHaptics.light()
                if !isActive {
                    onSelectTab(tab)
                }
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    activeCheckmark(isActive)

                    Text(tabLabel(tab))
                        .font(.body.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if tab.hasBell {
                        Image(systemName: "bell.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isActive {
                TabWireframeGlyph(
                    panes: tabPanes,
                    isActiveTab: true,
                    activePaneId: activePaneId
                )
            } else if !tabPanes.isEmpty {
                Button {
                    ZjmHaptics.light()
                    withAnimation(.snappy(duration: 0.2)) {
                        if expandedTabPositions.contains(tab.position) {
                            expandedTabPositions.remove(tab.position)
                        } else {
                            expandedTabPositions.insert(tab.position)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        TabWireframeGlyph(
                            panes: tabPanes,
                            isActiveTab: false,
                            activePaneId: nil
                        )
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .padding(.leading, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isExpanded ? "Hide panes for \(tabLabel(tab))" : "Show panes for \(tabLabel(tab))")
            }
        }
        .tint(.primary)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if sortedTabs.count > 1 {
                Button(role: .destructive) {
                    ZjmHaptics.warning()
                    onCloseTab(tab)
                } label: {
                    Label("Close", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            tabMenuActions(tab)
        }
    }

    @ViewBuilder
    private func tabMenuActions(_ tab: FfiTab) -> some View {
        Button {
            ZjmHaptics.light()
            onSplitDown(tab, nil)
            dismiss()
        } label: {
            Label("Split Down", systemImage: "rectangle.split.1x2")
        }
        Button {
            ZjmHaptics.light()
            onSplitRight(tab, nil)
            dismiss()
        } label: {
            Label("Split Right", systemImage: "rectangle.split.2x1")
        }
        Button {
            ZjmHaptics.light()
            onRenameTab(tab)
        } label: {
            Label("Rename Tab", systemImage: "pencil")
        }
        if sortedTabs.count > 1 {
            Divider()
            Button(role: .destructive) {
                ZjmHaptics.warning()
                onCloseTab(tab)
            } label: {
                Label("Close Tab", systemImage: "trash")
            }
        }
    }

    private func activeCheckmark(_ active: Bool) -> some View {
        Image(systemName: "checkmark")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .opacity(active ? 1 : 0)
            .frame(width: 14)
    }
}

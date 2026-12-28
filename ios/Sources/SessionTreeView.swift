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

/// Stock iOS vertical tab & pane switcher for the active multiplexer session.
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
    let onSplitRight: (FfiTab) -> Void
    let onSplitDown: (FfiTab) -> Void
    let onRenameTab: (FfiTab) -> Void
    let onCloseTab: (FfiTab) -> Void
    let onRenamePane: (FfiPane) -> Void
    let onClosePane: (FfiPane) -> Void
    let onRefresh: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if tabs.isEmpty {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading tabs…")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ForEach(tabs, id: \.tabId) { tab in
                        let tabPanes = panes.filter { $0.tabPosition == tab.position }
                        Section {
                            if tabPanes.isEmpty {
                                let isActiveTab = tab.position == activeTabPosition
                                Button {
                                    ZjmHaptics.light()
                                    onSelectTab(tab)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 10) {
                                        activeCheckmark(isActiveTab)
                                        Text(tabLabel(tab))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                    }
                                }
                                .tint(.primary)
                            } else {
                                ForEach(tabPanes, id: \.id) { pane in
                                    paneRow(pane, in: tab, siblingCount: tabPanes.count)
                                }
                            }
                        } header: {
                            tabSectionHeader(tab)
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
                Button {
                    ZjmHaptics.light()
                    onSplitDown(tab)
                    dismiss()
                } label: {
                    Label("Split Down", systemImage: "rectangle.split.1x2")
                }
                Button {
                    ZjmHaptics.light()
                    onSplitRight(tab)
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
                if tabs.count > 1 {
                    Divider()
                    Button(role: .destructive) {
                        ZjmHaptics.warning()
                        onCloseTab(tab)
                    } label: {
                        Label("Close Tab", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .textCase(nil)
        }
    }

    private func paneRow(_ pane: FfiPane, in tab: FfiTab, siblingCount: Int) -> some View {
        let isFocused = tab.position == activeTabPosition
            && ((activePaneId != nil && pane.id == activePaneId)
                || (activePaneId == nil && pane.focused))
        let title = paneTitle(pane)
        let cmd = pane.command.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmdShort = cmd.isEmpty ? nil : (cmd as NSString).lastPathComponent
        let detail = cmdShort.map { "\($0) · \(pane.cols)×\(pane.rows)" } ?? "\(pane.cols)×\(pane.rows)"

        return Button {
            ZjmHaptics.light()
            onSelectPane(pane)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                activeCheckmark(isFocused)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(isFocused ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(detail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if pane.agentStatus == .exitedOk {
                            Text("exited")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if pane.agentStatus == .exitedError {
                            Text("exited")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if siblingCount > 1 || tabs.count > 1 {
                Button(role: .destructive) {
                    ZjmHaptics.warning()
                    onClosePane(pane)
                } label: {
                    Label("Close", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            Button {
                ZjmHaptics.light()
                onRenamePane(pane)
            } label: {
                Label("Rename Pane", systemImage: "pencil")
            }
            Button {
                ZjmHaptics.light()
                onSplitRight(tab)
                dismiss()
            } label: {
                Label("Split Right", systemImage: "rectangle.split.2x1")
            }
            Button {
                ZjmHaptics.light()
                onSplitDown(tab)
                dismiss()
            } label: {
                Label("Split Down", systemImage: "rectangle.split.1x2")
            }
            if siblingCount > 1 || tabs.count > 1 {
                Divider()
                Button(role: .destructive) {
                    ZjmHaptics.warning()
                    onClosePane(pane)
                } label: {
                    Label("Close Pane", systemImage: "trash")
                }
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

    private func paneTitle(_ pane: FfiPane) -> String {
        let t = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let c = pane.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { return (c as NSString).lastPathComponent }
        return mux == .tmux ? "%\(pane.id)" : "pane \(pane.id)"
    }
}

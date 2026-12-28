import SwiftUI
import UIKit

@main
struct ZjMobileApp: App {
    @StateObject private var app = AppModel()
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue

    init() {
        ZjmTheme.configureAppearance()
    }

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(app)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .tint(ZjmTheme.accentCrimson)
        }
    }
}

struct DeepLinkTarget: Identifiable, Hashable {
    let id = UUID()
    let host: SavedHost
    let session: String
    let mux: FfiMuxKind
    let tabPosition: UInt32?
    let paneId: UInt32?
}

struct HostListView: View {
    @EnvironmentObject private var app: AppModel
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue
    @State private var showAddHost = false
    @State private var editingHost: SavedHost?
    @State private var showDeviceKey = false
    @State private var selectedHost: SavedHost?
    @State private var showAbout = false
    @State private var hostKeyResetToast: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var deepLinkTarget: DeepLinkTarget?

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }
    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                ZjmTheme.bgBase
                    .ignoresSafeArea()

                List {
                    if let keyError = app.keyError {
                        Section {
                            ZjmBanner(
                                kind: .danger,
                                title: "Keychain Error",
                                detail: keyError
                            )
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                    }

                    if let last = app.lastWorkspace,
                       let resumeHost = app.hosts.first(where: { $0.id == last.hostId }) {
                        Section {
                            resumeCard(host: resumeHost, workspace: last)
                                .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        } header: {
                            ZjmSectionHeader("Resume")
                                .textCase(nil)
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                        }
                    }

                    Section {
                        if app.hosts.isEmpty {
                            emptyHostsCard
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        } else {
                            ForEach(app.hosts) { host in
                                hostCardRow(host)
                                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                        Button {
                                            ZjmHaptics.light()
                                            editingHost = host
                                        } label: {
                                            Label("Edit", systemImage: "pencil")
                                        }
                                        .tint(ZjmTheme.accentAmber)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            ZjmHaptics.warning()
                                            deleteHost(host)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                        .tint(ZjmTheme.accentDanger)
                                    }
                                    .contextMenu {
                                        Button {
                                            ZjmHaptics.light()
                                            selectedHost = host
                                        } label: {
                                            Label("Connect", systemImage: "terminal")
                                        }
                                        Button {
                                            ZjmHaptics.light()
                                            editingHost = host
                                        } label: {
                                            Label("Edit Host", systemImage: "pencil")
                                        }
                                        Button {
                                            ZjmHaptics.warning()
                                            KeychainStore.clearPinnedHostKey(host: host.host, port: host.port)
                                            app.invalidateClient(for: host)
                                            showToast("Pinned key cleared for \(host.name)")
                                        } label: {
                                            Label("Reset Pinned Host Key", systemImage: "key.slash")
                                        }
                                        Divider()
                                        Button(role: .destructive) {
                                            ZjmHaptics.warning()
                                            deleteHost(host)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                    } header: {
                        ZjmSectionHeader(
                            "Hosts",
                            trailing: app.hosts.isEmpty ? nil : "\(app.hosts.count) configured"
                        )
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                    }

                    if app.hosts.isEmpty || app.hosts.count == 1 {
                        Section {
                            quickDeviceKeyCard
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 12, trailing: 16))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        } header: {
                            ZjmSectionHeader("SSH Auth")
                                .textCase(nil)
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(ZjmTheme.bgBase)

                if let toast = hostKeyResetToast {
                    ZjmToast(text: toast, icon: "key.fill", accent: ZjmTheme.accentAmber)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationTitle("Muxed")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        ZjmHaptics.light()
                        showDeviceKey = true
                    } label: {
                        Image(systemName: "key")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(ZjmTheme.textPrimary)
                    }
                    .accessibilityLabel("Device SSH Key")

                    Button {
                        ZjmHaptics.light()
                        showAbout = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(ZjmTheme.textSecondary)
                    }
                    .accessibilityLabel("About & Privacy")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        ForEach(ZjmAppearanceMode.allCases) { mode in
                            Button {
                                ZjmHaptics.light()
                                appearanceRaw = mode.rawValue
                            } label: {
                                Label(
                                    mode.label,
                                    systemImage: mode == appearanceMode ? "checkmark" : mode.icon
                                )
                            }
                        }
                    } label: {
                        Image(systemName: appearanceMode.icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(ZjmTheme.textPrimary)
                    }
                    .accessibilityLabel("Appearance: \(appearanceMode.label)")

                    Button {
                        ZjmHaptics.light()
                        showAddHost = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(ZjmTheme.accentCrimson)
                    }
                    .accessibilityLabel("Add Host")
                }
            }
            .sheet(isPresented: $showAddHost) {
                HostEditorSheet(existing: nil) { newHost in
                    app.addHost(newHost)
                    app.prewarm(host: newHost)
                }
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .tint(ZjmTheme.accentCrimson)
            }
            .sheet(item: $editingHost) { host in
                HostEditorSheet(existing: host) { updated in
                    app.updateHost(updated)
                    app.prewarm(host: updated)
                }
                .preferredColorScheme(appearanceMode.preferredColorScheme)
                .tint(ZjmTheme.accentCrimson)
            }
            .sheet(isPresented: $showDeviceKey) {
                DeviceKeySheet(key: app.deviceKey)
                    .preferredColorScheme(appearanceMode.preferredColorScheme)
                    .tint(ZjmTheme.accentCrimson)
            }
            .sheet(isPresented: $showAbout) {
                AboutAppSheet()
                    .preferredColorScheme(appearanceMode.preferredColorScheme)
                    .tint(ZjmTheme.accentCrimson)
            }
            .navigationDestination(item: $selectedHost) { host in
                HostDetailView(host: host)
            }
            .navigationDestination(item: $deepLinkTarget) { target in
                SessionWorkspaceView(
                    host: target.host,
                    session: target.session,
                    mux: target.mux,
                    initialTabPosition: target.tabPosition,
                    initialPaneId: target.paneId
                )
            }
            .onOpenURL { url in
                openDeepLink(url.absoluteString)
            }
            .onAppear {
                for host in app.hosts.prefix(3) {
                    app.prewarm(host: host)
                }
            }
            #if DEBUG
            .onAppear {
                if deepLinkTarget == nil,
                   let raw = ProcessInfo.processInfo.environment["ZJM_OPEN_URL"],
                   !raw.isEmpty {
                    openDeepLink(raw)
                }
            }
            #endif
        }
    }

    private func resumeCard(host: SavedHost, workspace: LastActiveWorkspace) -> some View {
        Button {
            ZjmHaptics.light()
            deepLinkTarget = DeepLinkTarget(
                host: host,
                session: workspace.session,
                mux: workspace.muxKind,
                tabPosition: workspace.tabPosition,
                paneId: workspace.paneId
            )
        } label: {
            HStack(spacing: ZjmMetrics.md) {
                Image(systemName: "arrow.uturn.forward.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(ZjmTheme.accentCrimson)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("\(host.name) · \(workspace.session)")
                            .font(ZjmType.rowTitle)
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .lineLimit(1)
                    }
                    Text(resumeSubtitle(workspace))
                        .font(ZjmType.rowSubtitle)
                        .foregroundStyle(ZjmTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                MuxBadge(mux: workspace.muxKind)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ZjmTheme.textMuted)
            }
            .frame(minHeight: ZjmMetrics.minNavTarget)
            .zjmCard(highlighted: true, padding: ZjmMetrics.md)
        }
        .buttonStyle(ZjmCardButtonStyle())
    }

    private func resumeSubtitle(_ workspace: LastActiveWorkspace) -> String {
        var parts: [String] = []
        if let tabPos = workspace.tabPosition {
            if let tabName = workspace.tabName, !tabName.isEmpty {
                parts.append("Tab \(tabPos + 1): \(tabName)")
            } else {
                parts.append("Tab \(tabPos + 1)")
            }
        }
        if let paneTitle = workspace.paneTitle, !paneTitle.isEmpty {
            parts.append(paneTitle)
        } else if let paneId = workspace.paneId {
            parts.append(workspace.muxKind == .tmux ? "%\(paneId)" : "pane \(paneId)")
        }
        return parts.isEmpty ? "Resume last session" : parts.joined(separator: " · ")
    }

    private func hostCardRow(_ host: SavedHost) -> some View {
        let outcome = app.resolvedEndpoints[host.id]
        let resolvedIP = outcome?.lastResolvedIP
        let kind = outcome?.linkKind
        let lastOnHost = app.lastWorkspace(for: host)

        return Button {
            ZjmHaptics.light()
            selectedHost = host
        } label: {
            HStack(spacing: ZjmMetrics.md) {
                Circle()
                    .fill(resolvedIP != nil ? ZjmTheme.accentOlive : ZjmTheme.textMuted.opacity(0.6))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 3) {
                    Text(host.name)
                        .font(ZjmType.rowTitle)
                        .foregroundStyle(ZjmTheme.textPrimary)
                        .lineLimit(1)

                    Text("\(host.user)@\(host.host):\(host.port)")
                        .font(ZjmType.rowSubtitle)
                        .foregroundStyle(ZjmTheme.textSecondary)
                        .lineLimit(1)

                    if let lastOnHost {
                        Text("Last: \(lastOnHost.session)\(lastOnHost.tabPosition.map { " · Tab \($0 + 1)" } ?? "")")
                            .font(ZjmType.micro)
                            .foregroundStyle(ZjmTheme.accentAmber)
                            .lineLimit(1)
                    } else if let resolvedIP {
                        Text(resolvedIP)
                            .font(ZjmType.micro)
                            .foregroundStyle(ZjmTheme.textMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let kind {
                    ZjmBadge(text: kind.shortBadgeLabel, color: kind.badgeColor)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ZjmTheme.textMuted)
            }
            .frame(minHeight: ZjmMetrics.minNavTarget)
            .zjmCard(highlighted: false, padding: ZjmMetrics.md)
        }
        .buttonStyle(ZjmCardButtonStyle())
    }

    private var emptyHostsCard: some View {
        VStack(alignment: .leading, spacing: ZjmMetrics.md) {
            HStack(spacing: ZjmMetrics.sm) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ZjmTheme.accentCrimson)
                Text("No hosts configured")
                    .font(ZjmType.rowTitle)
                    .foregroundStyle(ZjmTheme.textPrimary)
            }

            Text("Add a Linux/macOS host over Tailscale or LAN to attach to Zellij and Tmux sessions.")
                .font(ZjmType.rowSubtitle)
                .foregroundStyle(ZjmTheme.textSecondary)

            Button {
                ZjmHaptics.light()
                showAddHost = true
            } label: {
                Label("Add Host", systemImage: "plus")
            }
            .buttonStyle(ZjmPrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .zjmCard(padding: ZjmMetrics.lg)
    }

    private var quickDeviceKeyCard: some View {
        Button {
            ZjmHaptics.light()
            showDeviceKey = true
        } label: {
            HStack(spacing: ZjmMetrics.md) {
                Image(systemName: "key.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ZjmTheme.accentAmber)
                    .frame(width: 30, height: 30)
                    .background(ZjmTheme.surfaceRaised)
                    .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Device Ed25519 SSH Key")
                        .font(ZjmType.rowTitle)
                        .foregroundStyle(ZjmTheme.textPrimary)
                    Text(app.deviceKey?.fingerprintSha256 ?? "Tap to view authorized_keys snippet")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ZjmTheme.textMuted)
            }
            .zjmCard(padding: ZjmMetrics.md)
        }
        .buttonStyle(ZjmCardButtonStyle())
    }

    private func deleteHost(_ host: SavedHost) {
        if let idx = app.hosts.firstIndex(where: { $0.id == host.id }) {
            app.deleteHosts(at: IndexSet(integer: idx))
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            hostKeyResetToast = text
        }
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.16)) {
                        hostKeyResetToast = nil
                    }
                }
            }
        }
    }

    private func openDeepLink(_ urlString: String) {
        guard let parsed = parseZjmDeepLink(url: urlString) else { return }
        let matchedHost = app.hosts.first {
            $0.name == parsed.host || $0.host == parsed.host
        } ?? SavedHost(name: parsed.host, host: parsed.host, port: 22, user: "root")
        deepLinkTarget = DeepLinkTarget(
            host: matchedHost,
            session: parsed.session,
            mux: .zellij,
            tabPosition: nil,
            paneId: parsed.paneId
        )
    }
}
struct HostEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let existing: SavedHost?
    let onSave: (SavedHost) -> Void

    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var authMode: HostAuthMode
    @State private var password: String
    @State private var customKeyPem: String
    @State private var keyPassphrase: String
    @State private var keyValidationMsg: String?
    @State private var keyValidationOk = false

    @FocusState private var focusedField: Field?

    private enum Field {
        case label, address, user, port, password, keyPem, keyPassphrase
    }

    init(existing: SavedHost?, onSave: @escaping (SavedHost) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _host = State(initialValue: existing?.host ?? "")
        _port = State(initialValue: String(existing?.port ?? 22))
        _user = State(initialValue: existing?.user ?? "")
        _authMode = State(initialValue: existing?.authMode ?? .deviceKey)
        let existingPw = existing.flatMap { KeychainStore.hostPassword(hostId: $0.id) } ?? ""
        let existingPem = existing.flatMap { KeychainStore.hostCustomPrivateKey(hostId: $0.id) } ?? ""
        let existingPass = existing.flatMap { KeychainStore.hostKeyPassphrase(hostId: $0.id) } ?? ""
        _password = State(initialValue: existingPw)
        _customKeyPem = State(initialValue: existingPem)
        _keyPassphrase = State(initialValue: existingPass)
    }

    private var canSave: Bool {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !u.isEmpty else { return false }
        if authMode == .importedKey {
            return !customKeyPem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if authMode == .password {
            return !password.isEmpty
        }
        return true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                        VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                            ZjmSectionHeader("Connection Target")

                            VStack(spacing: ZjmMetrics.md) {
                                labeledField("LABEL", placeholder: "my-workstation", text: $name, field: .label)
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .address }

                                Divider().overlay(ZjmTheme.borderSubtle)

                                labeledField("ADDRESS", placeholder: "devbox.local or 100.x.y.z", text: $host, field: .address)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .user }

                                Divider().overlay(ZjmTheme.borderSubtle)

                                HStack(spacing: ZjmMetrics.md) {
                                    labeledField("USER", placeholder: "username", text: $user, field: .user)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .submitLabel(.next)
                                        .onSubmit { focusedField = .port }

                                    labeledField("PORT", placeholder: "22", text: $port, field: .port)
                                        .keyboardType(.numberPad)
                                        .frame(width: 90)
                                        .submitLabel(.done)
                                }
                            }
                            .zjmCard(padding: ZjmMetrics.md)
                        }

                        // Authentication selector
                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Authentication")

                            VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                                Picker("Auth Mode", selection: $authMode) {
                                    ForEach(HostAuthMode.allCases) { mode in
                                        Text(mode.label).tag(mode)
                                    }
                                }
                                .pickerStyle(.segmented)

                                switch authMode {
                                case .deviceKey:
                                    Text("Uses this device's Keychain Ed25519 keypair. Tap the key icon on the Hosts screen to copy the one-liner for ~/.ssh/authorized_keys.")
                                        .font(ZjmType.rowSubtitle)
                                        .foregroundStyle(ZjmTheme.textSecondary)

                                case .importedKey:
                                    VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                        HStack {
                                            Text("PRIVATE KEY (OPENSSH / PEM)")
                                                .font(ZjmType.micro)
                                                .tracking(0.8)
                                                .foregroundStyle(ZjmTheme.textSecondary)
                                            Spacer()
                                            Button {
                                                if let clip = UIPasteboard.general.string {
                                                    ZjmHaptics.light()
                                                    customKeyPem = clip
                                                    validateImportedKey()
                                                }
                                            } label: {
                                                Label("Paste", systemImage: "doc.on.clipboard")
                                                    .font(ZjmType.micro)
                                                    .foregroundStyle(ZjmTheme.accentCrimson)
                                            }
                                            .buttonStyle(.plain)
                                        }

                                        TextEditor(text: $customKeyPem)
                                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                                            .foregroundStyle(ZjmTheme.textPrimary)
                                            .scrollContentBackground(.hidden)
                                            .frame(minHeight: 96, maxHeight: 140)
                                            .padding(8)
                                            .background(ZjmTheme.bgTerminal)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                                                    .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
                                            )
                                            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                                            .autocorrectionDisabled()
                                            .textInputAutocapitalization(.never)
                                            .focused($focusedField, equals: .keyPem)

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("PASSPHRASE (OPTIONAL)")
                                                .font(ZjmType.micro)
                                                .tracking(0.8)
                                                .foregroundStyle(ZjmTheme.textSecondary)
                                            SecureField(
                                                "",
                                                text: $keyPassphrase,
                                                prompt: Text("Leave blank if unencrypted").foregroundStyle(ZjmTheme.textMuted)
                                            )
                                            .font(ZjmType.rowTitle)
                                            .foregroundStyle(ZjmTheme.textPrimary)
                                            .focused($focusedField, equals: .keyPassphrase)
                                        }

                                        if let msg = keyValidationMsg {
                                            Text(msg)
                                                .font(ZjmType.micro)
                                                .foregroundStyle(keyValidationOk ? ZjmTheme.accentOlive : ZjmTheme.accentDanger)
                                        }
                                    }

                                case .password:
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("SSH PASSWORD (STORED IN KEYCHAIN)")
                                            .font(ZjmType.micro)
                                            .tracking(0.8)
                                            .foregroundStyle(ZjmTheme.textSecondary)
                                        SecureField(
                                            "",
                                            text: $password,
                                            prompt: Text("Password or keyboard-interactive").foregroundStyle(ZjmTheme.textMuted)
                                        )
                                        .font(ZjmType.rowTitle)
                                        .foregroundStyle(ZjmTheme.textPrimary)
                                        .focused($focusedField, equals: .password)
                                    }
                                }
                            }
                            .zjmCard(padding: ZjmMetrics.md)
                        }

                        ZjmBanner(
                            kind: .info,
                            title: "Tailscale MagicDNS & LAN",
                            detail: "With Tailscale active on iPhone, a bare hostname races MagicDNS off-LAN and .local mDNS on LAN automatically."
                        )

                        Button {
                            saveIfValid()
                        } label: {
                            Text(existing == nil ? "Save Host" : "Update Host")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(ZjmPrimaryButtonStyle())
                        .disabled(!canSave)
                        .opacity(canSave ? 1.0 : 0.45)
                    }
                    .padding(ZjmMetrics.lg)
                }
            }
            .navigationTitle(existing == nil ? "Add Host" : "Edit Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(ZjmTheme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveIfValid() }
                        .foregroundStyle(canSave ? ZjmTheme.accentCrimson : ZjmTheme.textMuted)
                        .disabled(!canSave)
                }
            }
            .onAppear {
                focusedField = existing == nil ? .label : .address
            }
        }
    }

    private func labeledField(
        _ label: String,
        placeholder: String,
        text: Binding<String>,
        field: Field
    ) -> some View {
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
            .focused($focusedField, equals: field)
        }
    }

    private func validateImportedKey() {
        let trimmed = customKeyPem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            keyValidationMsg = nil
            keyValidationOk = false
            return
        }
        do {
            let fp = try validatePrivateKey(
                privateKeyPem: trimmed,
                passphrase: keyPassphrase.isEmpty ? nil : keyPassphrase
            )
            keyValidationMsg = "Valid key · \(fp)"
            keyValidationOk = true
        } catch {
            keyValidationMsg = error.localizedDescription
            keyValidationOk = false
        }
    }

    private func saveIfValid() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedUser.isEmpty else { return }
        if authMode == .importedKey {
            validateImportedKey()
            guard keyValidationOk else { return }
        }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22
        var saved = existing ?? SavedHost(name: "", host: "", port: 22, user: "")
        saved.name = label.isEmpty ? trimmedHost : label
        saved.host = trimmedHost
        saved.port = p
        saved.user = trimmedUser
        saved.authMode = authMode

        switch authMode {
        case .deviceKey:
            KeychainStore.saveHostPassword(nil, hostId: saved.id)
            KeychainStore.saveHostCustomPrivateKey(nil, hostId: saved.id)
            KeychainStore.saveHostKeyPassphrase(nil, hostId: saved.id)
        case .importedKey:
            KeychainStore.saveHostCustomPrivateKey(customKeyPem.trimmingCharacters(in: .whitespacesAndNewlines), hostId: saved.id)
            KeychainStore.saveHostKeyPassphrase(keyPassphrase.isEmpty ? nil : keyPassphrase, hostId: saved.id)
            KeychainStore.saveHostPassword(nil, hostId: saved.id)
        case .password:
            KeychainStore.saveHostPassword(password, hostId: saved.id)
            KeychainStore.saveHostCustomPrivateKey(nil, hostId: saved.id)
            KeychainStore.saveHostKeyPassphrase(nil, hostId: saved.id)
        }

        ZjmHaptics.success()
        onSave(saved)
        dismiss()
    }
}

private struct AboutAppSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("zjm.experimental.nested_sessions") private var nestedSessionsEnabled: Bool = false

    private var versionString: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "v\(ver) (\(build))"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            Text("Muxed")
                                .font(ZjmType.screenTitle)
                                .foregroundStyle(ZjmTheme.textPrimary)
                            Text("Native Zellij & Tmux SSH Terminal · \(versionString)")
                                .font(ZjmType.rowSubtitle)
                                .foregroundStyle(ZjmTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .zjmCard(padding: ZjmMetrics.lg)

                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Privacy & Security")
                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                Text("• Zero telemetry, analytics, cloud accounts, or third-party servers.")
                                Text("• SSH connections go directly from your device to your host over LAN, Tailscale, or SSH.")
                                Text("• Private keys, passwords, and TOFU host fingerprints stay exclusively in your iOS Keychain.")
                            }
                            .font(ZjmType.rowSubtitle)
                            .foregroundStyle(ZjmTheme.textSecondary)
                            .zjmCard(padding: ZjmMetrics.md)
                        }

                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Open Source")
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Powered by libghostty-vt, russh, UniFFI, Metal, and Symbols Nerd Font Mono (MIT).")
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                            }
                            .zjmCard(padding: ZjmMetrics.md)
                        }

                        VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                            ZjmSectionHeader("Experimental")
                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                Toggle(isOn: $nestedSessionsEnabled) {
                                    Text("Nested Zellij Controls")
                                        .font(ZjmType.rowTitle)
                                        .foregroundStyle(ZjmTheme.textPrimary)
                                }
                                Text("Shows Enter/Exit/Fullscreen menu items for Zellij 0.45+ nested sessions. Not used by Tmux.")
                                    .font(ZjmType.micro)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                            }
                            .zjmCard(padding: ZjmMetrics.md)
                        }
                    }
                    .padding(ZjmMetrics.lg)
                }
            }
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ZjmTheme.accentCrimson)
                }
            }
        }
    }
}
struct DeviceKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let key: KeychainStore.DeviceKey?

    @State private var copiedKey = false
    @State private var copiedCmd = false

    private func installCommand(for pubKey: String) -> String {
        let escaped = pubKey.replacingOccurrences(of: "'", with: "'\\''")
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(escaped)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ZjmTheme.bgBase.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: ZjmMetrics.lg) {
                        if let key {
                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                ZjmSectionHeader("Authorized Keys Public Key", trailing: "ED25519")
                                VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                                    Text(key.publicKeyOpenSSH)
                                        .font(ZjmType.rowSubtitle)
                                        .foregroundStyle(ZjmTheme.textPrimary)
                                        .textSelection(.enabled)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(ZjmTheme.bgTerminal)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                                                .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))

                                    Button {
                                        UIPasteboard.general.string = key.publicKeyOpenSSH
                                        ZjmHaptics.success()
                                        withAnimation(.easeOut(duration: 0.15)) {
                                            copiedKey = true
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                            withAnimation(.easeOut(duration: 0.15)) {
                                                copiedKey = false
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: copiedKey ? "checkmark" : "doc.on.doc")
                                            Text(copiedKey ? "COPIED" : "COPY PUBLIC KEY")
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(ZjmPrimaryButtonStyle(fill: copiedKey ? ZjmTheme.accentOlive : ZjmTheme.accentCrimson))
                                }
                                .zjmCard(padding: ZjmMetrics.md)
                            }

                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                ZjmSectionHeader("SHA-256 Fingerprint")
                                Text(key.fingerprintSha256)
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.accentAmber)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .zjmCard(padding: ZjmMetrics.md)
                            }

                            VStack(alignment: .leading, spacing: ZjmMetrics.sm) {
                                ZjmSectionHeader("One-Liner Install Command")
                                let cmd = installCommand(for: key.publicKeyOpenSSH)
                                VStack(alignment: .leading, spacing: ZjmMetrics.md) {
                                    Text(cmd)
                                        .font(ZjmType.previewCode)
                                        .foregroundStyle(ZjmTheme.textSecondary)
                                        .textSelection(.enabled)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(ZjmTheme.bgTerminal)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                                                .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))

                                    Button {
                                        UIPasteboard.general.string = cmd
                                        ZjmHaptics.success()
                                        withAnimation(.easeOut(duration: 0.15)) {
                                            copiedCmd = true
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                            withAnimation(.easeOut(duration: 0.15)) {
                                                copiedCmd = false
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: copiedCmd ? "checkmark" : "terminal")
                                            Text(copiedCmd ? "COPIED ONE-LINER" : "COPY AUTHORIZED_KEYS COMMAND")
                                        }
                                        .font(ZjmType.pill)
                                        .foregroundStyle(copiedCmd ? ZjmTheme.textOnAccent : ZjmTheme.textPrimary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 9)
                                    }
                                    .buttonStyle(ZjmKeycapButtonStyle(
                                        activeFill: copiedCmd ? ZjmTheme.accentOlive : nil,
                                        cornerRadius: ZjmMetrics.radiusControl
                                    ))
                                }
                                .zjmCard(padding: ZjmMetrics.md)
                            }
                        } else {
                            ZjmBanner(
                                kind: .warning,
                                title: "No Device Key",
                                detail: "No device Ed25519 key was generated yet. Check Keychain permissions and relaunch."
                            )
                        }
                    }
                    .padding(ZjmMetrics.lg)
                }
            }
            .navigationTitle("Device SSH Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ZjmTheme.accentCrimson)
                }
            }
        }
    }
}

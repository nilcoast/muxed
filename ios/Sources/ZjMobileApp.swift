import SwiftUI
import UIKit

@main
struct ZjMobileApp: App {
    @StateObject private var app = AppModel()
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(app)
                .preferredColorScheme(appearanceMode.preferredColorScheme)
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
    @State private var showSettings = false
    @State private var selectedHost: SavedHost?
    @State private var deepLinkTarget: DeepLinkTarget?
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                if app.hosts.isEmpty && app.keyError == nil {
                    ContentUnavailableView {
                        Label("No Hosts", systemImage: "terminal")
                    } description: {
                        Text("Nothing in the host table yet. Point at a box on your tailnet or LAN with zellij or tmux running.")
                    } actions: {
                        Button("Add Host") {
                            ZjmHaptics.light()
                            showAddHost = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        if let keyError = app.keyError {
                            Section {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Keychain Error")
                                            .font(.headline)
                                        Text(keyError)
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                }
                            }
                        }

                        if let last = app.lastWorkspace,
                           let resumeHost = app.hosts.first(where: { $0.id == last.hostId }) {
                            Section("Resume") {
                                NavigationLink {
                                    SessionWorkspaceView(
                                        host: resumeHost,
                                        session: last.session,
                                        mux: last.muxKind,
                                        initialTabPosition: last.tabPosition,
                                        initialPaneId: last.paneId
                                    )
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(resumeHost.name) · \(last.session)")
                                                .font(.body.weight(.medium))
                                                .lineLimit(1)
                                            Text(resumeSubtitle(last))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        Text(last.muxKind == .tmux ? "tm" : "zj")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        Section("Hosts") {
                            ForEach(app.hosts) { host in
                                hostRow(host)
                                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                        Button {
                                            ZjmHaptics.light()
                                            editingHost = host
                                        } label: {
                                            Label("Edit", systemImage: "pencil")
                                        }
                                        .tint(.orange)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            ZjmHaptics.warning()
                                            deleteHost(host)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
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
                    }
                    .listStyle(.insetGrouped)
                }

                if let toastText {
                    ZjmToast(text: toastText, icon: "key.fill", tint: .orange)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationTitle("Muxed")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        ZjmHaptics.light()
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ZjmHaptics.light()
                        showAddHost = true
                    } label: {
                        Image(systemName: "plus")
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
            }
            .sheet(item: $editingHost) { host in
                HostEditorSheet(existing: host) { updated in
                    app.updateHost(updated)
                    app.prewarm(host: updated)
                }
                .preferredColorScheme(appearanceMode.preferredColorScheme)
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet()
                    .environmentObject(app)
                    .preferredColorScheme(appearanceMode.preferredColorScheme)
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

    private func hostRow(_ host: SavedHost) -> some View {
        let outcome = app.resolvedEndpoints[host.id]
        let kind = outcome?.linkKind
        let resolvedIP = outcome?.lastResolvedIP
        let lastOnHost = app.lastWorkspace(for: host)
        let address = host.port == 22 ? "\(host.user)@\(host.host)" : "\(host.user)@\(host.host):\(host.port)"

        return NavigationLink {
            HostDetailView(host: host)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(.body)
                        .lineLimit(1)

                    Text(address)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let lastOnHost {
                        Text("Last: \(lastOnHost.session)\(lastOnHost.tabPosition.map { " · Tab \($0 + 1)" } ?? "")")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let kind {
                    HStack(spacing: 5) {
                        if resolvedIP != nil {
                            Circle()
                                .fill(.green)
                                .frame(width: 6, height: 6)
                        }
                        Text(kind.shortLabel)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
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

    private func deleteHost(_ host: SavedHost) {
        if let idx = app.hosts.firstIndex(where: { $0.id == host.id }) {
            app.deleteHosts(at: IndexSet(integer: idx))
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            toastText = text
        }
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.16)) {
                        toastText = nil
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
            Form {
                Section {
                    TextField("Label (optional)", text: $name)
                        .submitLabel(.next)
                        .focused($focusedField, equals: .label)
                        .onSubmit { focusedField = .address }

                    TextField("Address (host or IP)", text: $host)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .address)
                        .onSubmit { focusedField = .user }

                    TextField("User", text: $user)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .user)
                        .onSubmit { focusedField = .port }

                    TextField("Port", text: $port)
                        .font(.body.monospaced())
                        .keyboardType(.numberPad)
                        .focused($focusedField, equals: .port)
                } header: {
                    Text("Connection")
                } footer: {
                    Text("Bare hostnames race Tailscale MagicDNS and .local mDNS.")
                }

                Section {
                    Picker("Method", selection: $authMode) {
                        ForEach(HostAuthMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch authMode {
                    case .deviceKey:
                        EmptyView()

                    case .importedKey:
                        Button {
                            if let clip = UIPasteboard.general.string {
                                ZjmHaptics.light()
                                customKeyPem = clip
                                validateImportedKey()
                            }
                        } label: {
                            Label("Paste Private Key", systemImage: "doc.on.clipboard")
                        }

                        TextEditor(text: $customKeyPem)
                            .font(.caption.monospaced())
                            .frame(minHeight: 96, maxHeight: 150)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($focusedField, equals: .keyPem)

                        SecureField("Passphrase (optional)", text: $keyPassphrase)
                            .focused($focusedField, equals: .keyPassphrase)

                        if let msg = keyValidationMsg {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(keyValidationOk ? .green : .red)
                        }

                    case .password:
                        SecureField("SSH Password", text: $password)
                            .focused($focusedField, equals: .password)
                    }
                } header: {
                    Text("Authentication")
                } footer: {
                    switch authMode {
                    case .deviceKey:
                        Text("Uses the device Ed25519 key (Settings > Device SSH Key).")
                    case .importedKey:
                        Text("Stored in Keychain.")
                    case .password:
                        Text("Stored in Keychain. Password or keyboard-interactive.")
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add Host" : "Edit Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveIfValid() }
                        .disabled(!canSave)
                }
            }
            .onAppear {
                focusedField = existing == nil ? .label : .address
            }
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

private struct SettingsSheet: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue
    @AppStorage("zjm.terminal.font_size") private var fontSize: Double = 13.0
    @AppStorage("zjm.input.autocorrect") private var autocorrectEnabled: Bool = true

    private var versionString: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(ver) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $appearanceRaw) {
                        ForEach(ZjmAppearanceMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Stepper(value: $fontSize, in: 8.0...22.0, step: 0.5) {
                        LabeledContent("Font Size") {
                            Text(String(format: "%.1f pt", fontSize))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("Autocorrect & Swipe Typing", isOn: $autocorrectEnabled)
                } header: {
                    Text("Terminal")
                } footer: {
                    Text("Pinch inside any session to resize terminal text live.")
                }

                Section("SSH") {
                    NavigationLink {
                        DeviceKeyView(key: app.deviceKey)
                    } label: {
                        LabeledContent("Device SSH Key") {
                            Text(app.deviceKey != nil ? "Ed25519" : "Unavailable")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    LabeledContent("Version", value: versionString)
                } header: {
                    Text("About")
                } footer: {
                    Text("Talks SSH straight to your box. No daemon, no relay, no account, no telemetry. Keys and host fingerprints stay in Keychain. Built on libghostty-vt, russh, and Metal.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct DeviceKeyView: View {
    let key: KeychainStore.DeviceKey?

    @State private var copiedKey = false
    @State private var copiedCmd = false

    private func installCommand(for pubKey: String) -> String {
        let escaped = pubKey.replacingOccurrences(of: "'", with: "'\\''")
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(escaped)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    }

    var body: some View {
        Form {
            if let key {
                Section("Public Key (Ed25519)") {
                    Text(key.publicKeyOpenSSH)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)

                    Button {
                        UIPasteboard.general.string = key.publicKeyOpenSSH
                        ZjmHaptics.success()
                        copiedKey = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            copiedKey = false
                        }
                    } label: {
                        Label(
                            copiedKey ? "Copied Public Key" : "Copy Public Key",
                            systemImage: copiedKey ? "checkmark" : "doc.on.doc"
                        )
                    }
                }

                Section("SHA-256 Fingerprint") {
                    Text(key.fingerprintSha256)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Section("Install Command") {
                    let cmd = installCommand(for: key.publicKeyOpenSSH)
                    Text(cmd)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Button {
                        UIPasteboard.general.string = cmd
                        ZjmHaptics.success()
                        copiedCmd = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            copiedCmd = false
                        }
                    } label: {
                        Label(
                            copiedCmd ? "Copied Command" : "Copy authorized_keys Command",
                            systemImage: copiedCmd ? "checkmark" : "terminal"
                        )
                    }
                }
            } else {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No Device Key")
                                .font(.headline)
                            Text("Check Keychain permissions and relaunch.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .navigationTitle("Device SSH Key")
        .navigationBarTitleDisplayMode(.inline)
    }
}

import AVFoundation
import PhotosUI
import QuickLook
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LinkStatusPill: View {
    let state: FfiLinkState
    var onReconnect: (() -> Void)? = nil

    var body: some View {
        Button {
            ZjmHaptics.medium()
            onReconnect?()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reconnect session (\(label))")
    }

    private var color: Color {
        switch state {
        case .connecting, .stale: return .orange
        case .live: return .green
        case .reconnecting: return .red
        }
    }

    private var label: String {
        switch state {
        case .connecting: return "Connecting"
        case .live: return "Live"
        case .stale: return "Stale"
        case .reconnecting: return "Reconnecting"
        }
    }
}

/// Single-pane phone terminal workspace for Zellij and Tmux sessions.
/// Tabs and panes live in a stock vertical sheet plus horizontal title-bar swipe.
struct SessionWorkspaceView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue
    @AppStorage("zjm.terminal.font_size") private var fontSize: Double = 13.0
    @AppStorage("zjm.input.autocorrect") private var autocorrectEnabled: Bool = true

    let host: SavedHost
    let session: String
    let mux: FfiMuxKind
    let initialTabPosition: UInt32?
    let initialPaneId: UInt32?

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    @State private var handle: DriveHandle?
    @State private var linkState: FfiLinkState = .connecting
    @State private var errorText: String?
    @State private var layout: FfiSessionLayout?
    @State private var lastLayoutGen: UInt64 = 0

    // Optimistic selection avoids UI flapping while async layout updates arrive.
    @State private var optimisticTabPosition: UInt32?
    @State private var optimisticPaneId: UInt32?
    @State private var optimisticDeadline: Date?

    @State private var keyboardActive = true
    @State private var keyboardWasActiveBeforeTabs = false
    @State private var ctrlActive = false
    @State private var altActive = false
    @StateObject private var inputController = TerminalInputController()

    @State private var showTabsSheet = false
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var uploadingPhoto = false
    @State private var loadingPreviewImage = false
    @State private var previewImageFile: IdentifiableURL?
    @State private var activeSafariURL: IdentifiableURL?
    @State private var trackpadHUD: String?

    @State private var toastState: (text: String, icon: String, tint: Color)?
    @State private var toastHideTask: Task<Void, Never>?

    @State private var renameTarget: RenameTarget?
    @State private var renameDraft = ""
    @State private var pendingInitialGeometry: (cols: UInt16, rows: UInt16)?
    @State private var copySheetScreen: String?
    @State private var showStdinEditor = false
    @State private var stdinEditorDraft = ""
    @State private var stdinEditorCapturedPrefixCount = 0
    @State private var lastViewportSize: CGSize = .zero
    @State private var lastSentGridSize: (cols: UInt16, rows: UInt16) = (0, 0)
    @State private var statusTimer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    private enum RenameTarget: Identifiable {
        case tab(id: UInt32, current: String)
        case pane(id: UInt32, current: String)

        var id: String {
            switch self {
            case .tab(let id, _): return "tab-\(id)"
            case .pane(let id, _): return "pane-\(id)"
            }
        }

        var title: String {
            switch self {
            case .tab: return "Rename Tab"
            case .pane: return "Rename Pane"
            }
        }
    }

    init(
        host: SavedHost,
        session: String,
        mux: FfiMuxKind,
        initialTabPosition: UInt32? = nil,
        initialPaneId: UInt32? = nil
    ) {
        self.host = host
        self.session = session
        self.mux = mux
        self.initialTabPosition = initialTabPosition
        self.initialPaneId = initialPaneId
    }

    private var activeTabPosition: UInt32 {
        optimisticTabPosition ?? layout?.activeTabPosition ?? 0
    }

    private var effectiveActivePaneId: UInt32? {
        optimisticPaneId ?? layout?.activePaneId
    }

    private var activeTab: FfiTab? {
        layout?.tabs.first(where: { $0.position == activeTabPosition }) ?? layout?.tabs.first
    }

    private var activeTabPanes: [FfiPane] {
        guard let layout else { return [] }
        return layout.panes.filter { $0.tabPosition == activeTabPosition }
    }

    private var focusedPane: FfiPane? {
        if let activeId = effectiveActivePaneId,
           let match = activeTabPanes.first(where: { $0.id == activeId }) {
            return match
        }
        return activeTabPanes.first(where: { $0.focused }) ?? activeTabPanes.first
    }

    private var hasAnyTabBell: Bool {
        layout?.tabs.contains(where: { $0.hasBell }) ?? false
    }

    private var navSubtitle: String? {
        var parts: [String] = []
        if let tab = activeTab {
            let name = tab.name.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(name.isEmpty ? "Tab \(tab.position + 1)" : "\(tab.position + 1): \(name)")
        }
        if let pane = focusedPane {
            let label = paneDisplayLabel(pane)
            if !label.isEmpty && label != activeTab?.name {
                parts.append(label)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    TerminalPalette.bg

                    if let handle {
                        TerminalKeyInput(
                            isFirstResponder: $keyboardActive,
                            ctrlActive: $ctrlActive,
                            altActive: $altActive,
                            autocorrectEnabled: autocorrectEnabled,
                            controller: inputController,
                            onOps: { ops in dispatchInputOps(ops, to: handle) },
                            onSpecial: { key, mods in
                                inputController.resetShadowBuffer()
                                handle.sendSpecialKey(key: key, modMask: mods)
                            },
                            onPasteImage: { pasteClipboardImage() },
                            onTrackpadHUD: { hud in trackpadHUD = hud }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(0.01)

                        MetalTerminalView(
                            pointSize: CGFloat(fontSize),
                            isDarkMode: colorScheme == .dark,
                            pollGrid: { lastGen in handle.pollGrid(lastSeenGen: lastGen) },
                            onGridGeometryChanged: { cols, rows in
                                sendResizeIfNeeded(cols: cols, rows: rows)
                            },
                            onFontSizeChanged: { newSize in
                                let clamped = Double(max(8.0, min(22.0, newSize)))
                                if abs(clamped - fontSize) >= 0.45 {
                                    fontSize = clamped
                                    showToast(
                                        String(format: "%.1f pt", clamped),
                                        icon: "textformat.size",
                                        tint: .secondary
                                    )
                                }
                            },
                            onTap: {
                                keyboardActive = true
                            },
                            onTapLink: { uri in
                                openTerminalLink(uri)
                            },
                            onCopyLink: { uri in
                                copyTerminalLink(uri)
                            },
                            onTapCell: { col, row, mouseReporting in
                                if mux == .zellij || mouseReporting {
                                    handle.sendMouse(eventType: .press, button: .left, col: col, row: row, modMask: 0)
                                    handle.sendMouse(eventType: .release, button: .left, col: col, row: row, modMask: 0)
                                }
                            },
                            onTwoFingerTapCell: { col, row, mouseReporting in
                                if mux == .zellij || mouseReporting {
                                    ZjmHaptics.light()
                                    handle.sendMouse(eventType: .press, button: .right, col: col, row: row, modMask: 0)
                                    handle.sendMouse(eventType: .release, button: .right, col: col, row: row, modMask: 0)
                                }
                            },
                            onTrackpadStep: { dir in
                                dispatchTrackpadStep(dir, to: handle)
                            },
                            onTrackpadHUD: { hud in
                                trackpadHUD = hud
                            },
                            onPaste: {
                                pasteClipboard()
                            },
                            onPasteImage: {
                                pasteClipboardImage()
                            },
                            onOpenCopySheet: {
                                openCopySheet()
                            },
                            onCopyScreen: {
                                copyEntireScreen()
                            },
                            onOpenEditor: {
                                openStdinEditor()
                            },
                            onScrollLines: { lines, col, row in
                                handle.scrollLines(lines: lines, col: col, row: row)
                            }
                        )
                    } else {
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("Attaching \(session)…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    VStack(spacing: 8) {
                        if let hud = trackpadHUD {
                            ZjmToast(
                                text: hud,
                                icon: "arrow.up.and.down.and.arrow.left.and.right",
                                tint: .accentColor
                            )
                            .transition(.opacity)
                        } else if let toast = toastState {
                            ZjmToast(text: toast.text, icon: toast.icon, tint: toast.tint)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let errorText, linkState != .live {
                            reconnectBanner(detail: errorText)
                                .padding(.horizontal, 16)
                                .transition(.opacity)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.top, 8)
                    .allowsHitTesting(errorText != nil && linkState != .live)
                }
                .onAppear {
                    lastViewportSize = geo.size
                    maybeStartHandle(containerSize: geo.size)
                }
                .onChange(of: geo.size) { _, newSize in
                    lastViewportSize = newSize
                    if handle == nil {
                        maybeStartHandle(containerSize: newSize)
                    } else {
                        reflowForContainerSize(newSize)
                    }
                }
                .onChange(of: fontSize) { _, _ in
                    reflowForContainerSize(lastViewportSize)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)

            if let handle {
                TerminalKeyboardBar(
                    ctrlActive: $ctrlActive,
                    altActive: $altActive,
                    keyboardActive: keyboardActive,
                    hasTabBell: hasAnyTabBell,
                    onSpecial: { key, mods in
                        if mods == 0 && key == .left {
                            inputController.recordArrowLeft { dispatchInputOps($0, to: handle) }
                        } else if mods == 0 && key == .right {
                            inputController.recordArrowRight { dispatchInputOps($0, to: handle) }
                        } else {
                            inputController.resetShadowBuffer()
                            handle.sendSpecialKey(key: key, modMask: mods)
                        }
                    },
                    onSendChar: { ch, mods in
                        inputController.resetShadowBuffer()
                        handle.sendChar(ch: ch, modMask: mods)
                    },
                    onSendText: { text in
                        inputController.recordExternalText(text) { dispatchInputOps($0, to: handle) }
                    },
                    onOpenTabs: { openVerticalTabs() },
                    onOpenEditor: { openStdinEditor() },
                    onPasteClipboard: { pasteClipboard() },
                    onToggleKeyboard: { keyboardActive.toggle() }
                )
            }
        }
        .background(TerminalPalette.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    openVerticalTabs()
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 4) {
                            Text(session)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        if let subtitle = navSubtitle {
                            Text(subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onEnded { value in
                            guard abs(value.translation.width) > abs(value.translation.height) else { return }
                            stepTab(delta: value.translation.width < 0 ? 1 : -1)
                        }
                )
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if linkState != .live {
                    LinkStatusPill(state: linkState) {
                        forceReconnect()
                    }
                }

                Menu {
                    Button {
                        openVerticalTabs()
                    } label: {
                        Label("Tabs & Panes", systemImage: "square.on.square")
                    }

                    Divider()

                    Button {
                        openCopySheet()
                    } label: {
                        Label("Select & Copy Screen", systemImage: "text.viewfinder")
                    }

                    Menu {
                        Button {
                            openCameraPicker()
                        } label: {
                            Label("Take Photo", systemImage: "camera")
                        }
                        Button {
                            showPhotoPicker = true
                        } label: {
                            Label("Photo Library", systemImage: "photo.on.rectangle")
                        }
                        Button {
                            pasteClipboardImage()
                        } label: {
                            Label("Paste Clipboard Image", systemImage: "doc.on.clipboard")
                        }
                    } label: {
                        Label("Attach Image", systemImage: "photo")
                    }

                    Divider()

                    Button {
                        ZjmHaptics.medium()
                        forceReconnect()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showTabsSheet, onDismiss: {
            if renameTarget == nil && keyboardWasActiveBeforeTabs {
                keyboardActive = true
            }
            keyboardWasActiveBeforeTabs = false
        }) {
            VerticalTabsSheet(
                session: session,
                mux: mux,
                tabs: layout?.tabs ?? [],
                panes: layout?.panes ?? [],
                activeTabPosition: activeTabPosition,
                activePaneId: effectiveActivePaneId,
                onSelectTab: { tab in
                    selectTab(tab)
                },
                onSelectPane: { pane in
                    selectPane(pane)
                },
                onNewTab: {
                    handle?.newTab(name: nil)
                },
                onSplitRight: { tab in
                    if tab.position != activeTabPosition {
                        handle?.focusTab(tabPosition: tab.position, tabId: tab.tabId)
                    }
                    handle?.newPane(direction: 1, name: nil)
                },
                onSplitDown: { tab in
                    if tab.position != activeTabPosition {
                        handle?.focusTab(tabPosition: tab.position, tabId: tab.tabId)
                    }
                    handle?.newPane(direction: 3, name: nil)
                },
                onRenameTab: { tab in
                    presentRename(.tab(id: tab.tabId, current: tab.name), draft: tab.name)
                },
                onCloseTab: { tab in
                    handle?.closeTab(tabId: tab.tabId)
                },
                onRenamePane: { pane in
                    presentRename(.pane(id: pane.id, current: pane.title), draft: pane.title)
                },
                onClosePane: { pane in
                    handle?.closePane(paneId: pane.id)
                },
                onRefresh: {
                    handle?.refreshLayout()
                }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(
            get: { copySheetScreen != nil },
            set: { if !$0 { copySheetScreen = nil } }
        )) {
            TerminalScreenCopySheet(
                screenText: copySheetScreen ?? "",
                onCopy: { copied in
                    UIPasteboard.general.string = copied
                    ZjmHaptics.success()
                    showToast("Copied \(copied.count) chars", icon: "doc.on.doc", tint: .green)
                },
                onDismiss: { copySheetScreen = nil }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
        }
        .sheet(isPresented: $showStdinEditor) {
            TerminalStdinEditorSheet(
                draft: $stdinEditorDraft,
                onPasteImage: { await uploadClipboardImagePath() },
                onCommit: { text, submitEnter in
                    commitStdinEditor(text: text, submitEnter: submitEnter)
                },
                onDismiss: {
                    showStdinEditor = false
                    stdinEditorCapturedPrefixCount = 0
                }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
        }
        .sheet(item: $activeSafariURL) { item in
            SafariLinkSheet(url: item.url)
                .ignoresSafeArea()
        }
        .sheet(item: $previewImageFile, onDismiss: {
            cleanupTempPreviewFiles()
        }) { item in
            QuickLookPreviewSheet(fileURL: item.url) {
                previewImageFile = nil
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showCameraPicker) {
            CameraImagePicker(
                onCapture: { image in
                    showCameraPicker = false
                    uploadCapturedImage(image)
                },
                onCancel: {
                    showCameraPicker = false
                }
            )
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItem,
            matching: .images
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            uploadPickedPhoto(newItem)
        }
        .alert(
            renameTarget?.title ?? "Rename",
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )
        ) {
            TextField("Name", text: $renameDraft)
            Button("Save") {
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let target = renameTarget {
                    ZjmHaptics.success()
                    switch target {
                    case .tab(let id, _):
                        handle?.renameTab(tabId: id, name: trimmed)
                    case .pane(let id, _):
                        handle?.renamePane(paneId: id, name: trimmed)
                    }
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) {
                renameTarget = nil
            }
        }
        .onDisappear {
            persistCurrentLocation()
            toastHideTask?.cancel()
            handle?.stop()
            handle = nil
        }
        .onReceive(statusTimer) { _ in
            guard let handle else { return }
            linkState = handle.linkState()
            errorText = handle.lastError()
            let lg = handle.layoutGeneration()
            if lg > lastLayoutGen, let snap = handle.layoutSnapshot() {
                lastLayoutGen = lg
                layout = snap
                if let optTab = optimisticTabPosition {
                    let matchesTab = snap.activeTabPosition == optTab
                    let matchesPane = optimisticPaneId == nil || snap.activePaneId == optimisticPaneId
                    let expired = optimisticDeadline.map { Date() >= $0 } ?? true
                    if (matchesTab && matchesPane) || expired {
                        optimisticTabPosition = nil
                        optimisticPaneId = nil
                        optimisticDeadline = nil
                    }
                } else {
                    optimisticPaneId = nil
                    optimisticDeadline = nil
                }
                if optimisticTabPosition == nil {
                    persistCurrentLocation()
                }
            }
            var latestClip: String?
            while let clip = handle.takeClipboardText() {
                if !clip.isEmpty {
                    latestClip = clip
                }
            }
            if let clip = latestClip {
                UIPasteboard.general.string = clip
                ZjmHaptics.success()
                showToast("Copied to clipboard", icon: "doc.on.doc", tint: .green)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || phase == .inactive {
                persistCurrentLocation()
            } else if phase == .active {
                Task {
                    let (_, outcome) = await app.client(for: host, forceResolve: false)
                    handle?.wakeWithHost(signal: .foregroundResume, resolvedHost: outcome.resolvedHost)
                }
            }
        }
        .onChange(of: app.networkGeneration) { _, _ in
            Task {
                let (_, outcome) = await app.client(for: host, forceResolve: true)
                handle?.wakeWithHost(signal: .networkPathChanged, resolvedHost: outcome.resolvedHost)
            }
        }
    }

    private func reconnectBanner(detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Connection Interrupted", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Reconnect") {
                ZjmHaptics.medium()
                forceReconnect()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func openVerticalTabs() {
        ZjmHaptics.light()
        keyboardWasActiveBeforeTabs = keyboardActive
        keyboardActive = false
        handle?.refreshLayout()
        showTabsSheet = true
    }

    private func presentRename(_ target: RenameTarget, draft: String) {
        showTabsSheet = false
        renameDraft = draft
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            renameTarget = target
        }
    }

    private func stepTab(delta: Int) {
        guard let tabs = layout?.tabs, tabs.count > 1 else { return }
        let sorted = tabs.sorted { $0.position < $1.position }
        guard let currentIdx = sorted.firstIndex(where: { $0.position == activeTabPosition }) else { return }
        let nextIdx = (currentIdx + delta + sorted.count) % sorted.count
        let target = sorted[nextIdx]
        selectTab(target)
        let label = target.name.trimmingCharacters(in: .whitespacesAndNewlines)
        showToast(
            label.isEmpty ? "Tab \(target.position + 1)" : "\(target.position + 1): \(label)",
            icon: "square.on.square",
            tint: .accentColor
        )
    }

    private func selectTab(_ tab: FfiTab) {
        ZjmHaptics.light()
        inputController.resetShadowBuffer()
        optimisticTabPosition = tab.position
        optimisticPaneId = nil
        optimisticDeadline = Date().addingTimeInterval(1.5)
        handle?.focusTab(tabPosition: tab.position, tabId: tab.tabId)
        persistCurrentLocation(tabPosition: tab.position, paneId: nil)
        lastSentGridSize = (0, 0)
        reflowForContainerSize(lastViewportSize)
    }

    private func selectPane(_ pane: FfiPane) {
        inputController.resetShadowBuffer()
        optimisticTabPosition = pane.tabPosition
        optimisticPaneId = pane.id
        optimisticDeadline = Date().addingTimeInterval(1.5)
        handle?.focusPane(paneId: pane.id)
        persistCurrentLocation(tabPosition: pane.tabPosition, paneId: pane.id)
        lastSentGridSize = (0, 0)
        reflowForContainerSize(lastViewportSize)
    }

    private func dispatchInputOps(_ ops: [TerminalInputOp], to handle: DriveHandle) {
        for op in ops {
            switch op {
            case .text(let s):
                handle.sendText(text: s)
            case .paste(let s):
                handle.pasteText(text: s)
            case .charWithMod(let c, let mask):
                handle.sendChar(ch: c, modMask: mask)
            case .backspace(let count):
                for _ in 0..<count {
                    handle.sendSpecialKey(key: .backspace, modMask: 0)
                }
            case .moveLeft(let count):
                for _ in 0..<count {
                    handle.sendSpecialKey(key: .left, modMask: 0)
                }
            case .moveRight(let count):
                for _ in 0..<count {
                    handle.sendSpecialKey(key: .right, modMask: 0)
                }
            case .enter:
                handle.sendSpecialKey(key: .enter, modMask: 0)
            case .special(let keyName, let mask):
                if keyName == "backspace" {
                    handle.sendSpecialKey(key: .backspace, modMask: mask)
                }
            }
        }
    }

    private func dispatchTrackpadStep(_ dir: TrackpadDirection, to handle: DriveHandle) {
        switch dir {
        case .left:
            inputController.recordArrowLeft { dispatchInputOps($0, to: handle) }
        case .right:
            inputController.recordArrowRight { dispatchInputOps($0, to: handle) }
        case .up:
            inputController.resetShadowBuffer()
            handle.sendSpecialKey(key: .up, modMask: 0)
        case .down:
            inputController.resetShadowBuffer()
            handle.sendSpecialKey(key: .down, modMask: 0)
        }
    }

    private func openTerminalLink(_ rawUri: String) {
        switch TerminalLinkAction.classify(rawUri) {
        case .safari(let url):
            ZjmHaptics.light()
            keyboardActive = false
            activeSafariURL = IdentifiableURL(url: url)
        case .external(let url):
            ZjmHaptics.light()
            UIApplication.shared.open(url)
        case .remoteImagePath(let path):
            previewRemoteImagePath(path)
        case .remoteImageURL(let url):
            previewRemoteImageURL(url)
        case .copyOnly(let text):
            guard !text.isEmpty else { return }
            UIPasteboard.general.string = text
            ZjmHaptics.light()
            showToast("Copied link", icon: "link", tint: .green)
        }
    }

    private func previewRemoteImagePath(_ path: String) {
        guard !loadingPreviewImage else { return }
        ZjmHaptics.light()
        loadingPreviewImage = true
        showToast("Loading image…", icon: "photo", tint: .secondary)
        Task {
            defer {
                Task { @MainActor in
                    loadingPreviewImage = false
                }
            }
            let (hc, _) = await app.client(for: host, forceResolve: false)
            do {
                let bytes = try await hc.downloadFile(remotePath: path, maxBytes: 15 * 1024 * 1024)
                guard !bytes.isEmpty else {
                    await MainActor.run {
                        showToast("Image is empty", icon: "photo", tint: .orange)
                    }
                    return
                }
                let filename = (path as NSString).lastPathComponent
                let tempURL = try writePreviewTempFile(data: bytes, suggestedName: filename)
                await MainActor.run {
                    keyboardActive = false
                    toastState = nil
                    previewImageFile = IdentifiableURL(url: tempURL)
                }
            } catch {
                await MainActor.run {
                    ZjmHaptics.warning()
                    showToast("Could not load image", icon: "xmark.octagon", tint: .red)
                }
            }
        }
    }

    private func previewRemoteImageURL(_ url: URL) {
        guard !loadingPreviewImage else { return }
        ZjmHaptics.light()
        loadingPreviewImage = true
        showToast("Loading image…", icon: "photo", tint: .secondary)
        Task {
            defer {
                Task { @MainActor in
                    loadingPreviewImage = false
                }
            }
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                let okStatus = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
                guard okStatus, !data.isEmpty, data.count <= 15 * 1024 * 1024 else {
                    await MainActor.run {
                        keyboardActive = false
                        activeSafariURL = IdentifiableURL(url: url)
                    }
                    return
                }
                let filename = url.lastPathComponent.isEmpty ? "image.png" : url.lastPathComponent
                let tempURL = try writePreviewTempFile(data: data, suggestedName: filename)
                await MainActor.run {
                    keyboardActive = false
                    toastState = nil
                    previewImageFile = IdentifiableURL(url: tempURL)
                }
            } catch {
                await MainActor.run {
                    keyboardActive = false
                    activeSafariURL = IdentifiableURL(url: url)
                }
            }
        }
    }

    private func previewTempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("zjm-image-preview", isDirectory: true)
    }

    private func writePreviewTempFile(data: Data, suggestedName: String) throws -> URL {
        let dir = previewTempDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cleanName = suggestedName.isEmpty ? "image.png" : (suggestedName as NSString).lastPathComponent
        let fileURL = dir.appendingPathComponent(cleanName)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func cleanupTempPreviewFiles() {
        try? FileManager.default.removeItem(at: previewTempDirectory())
    }

    private func copyTerminalLink(_ rawUri: String) {
        guard !rawUri.isEmpty else { return }
        UIPasteboard.general.string = rawUri
        ZjmHaptics.success()
        showToast("Copied link", icon: "link", tint: .green)
    }

    private func copyEntireScreen() {
        let text = handle?.viewportPlainText() ?? ""
        guard !text.isEmpty else {
            showToast("Screen is empty", icon: "doc.plaintext", tint: .orange)
            return
        }
        UIPasteboard.general.string = text
        ZjmHaptics.success()
        showToast("Copied \(text.count) chars", icon: "doc.on.doc", tint: .green)
    }

    private func pasteClipboard() {
        if let text = UIPasteboard.general.string, !text.isEmpty {
            guard let handle else { return }
            ZjmHaptics.light()
            inputController.recordExternalPaste(text) { ops in
                dispatchInputOps(ops, to: handle)
            }
            showToast("Pasted \(text.count) chars", icon: "doc.on.clipboard", tint: .green)
            return
        }
        if UIPasteboard.general.hasImages {
            pasteClipboardImage()
            return
        }
        showToast("Clipboard is empty", icon: "doc.on.clipboard", tint: .orange)
    }

    private func readClipboardImagePayload() -> (Data, String)? {
        let pb = UIPasteboard.general
        if let png = pb.data(forPasteboardType: UTType.png.identifier), !png.isEmpty {
            return (png, "png")
        }
        if let jpg = pb.data(forPasteboardType: UTType.jpeg.identifier), !jpg.isEmpty {
            return (jpg, "jpg")
        }
        if let img = pb.image {
            if let jpg = img.jpegData(compressionQuality: 0.88), !jpg.isEmpty {
                return (jpg, "jpg")
            }
            if let png = img.pngData(), !png.isEmpty {
                return (png, "png")
            }
        }
        return nil
    }

    private func pasteClipboardImage() {
        guard let (payload, ext) = readClipboardImagePayload() else {
            showToast("No image on clipboard", icon: "photo", tint: .orange)
            return
        }
        uploadImagePayload(payload, ext: ext, prefix: "paste")
    }

    private func uploadClipboardImagePath() async -> String? {
        guard let (payload, ext) = readClipboardImagePayload() else { return nil }
        let ts = Int(Date().timeIntervalSince1970)
        let filename = "paste_\(ts).\(ext)"
        let (hc, _) = await app.client(for: host, forceResolve: false)
        return try? await hc.uploadFile(filename: filename, data: payload)
    }

    private func openCameraPicker() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            showToast("Camera unavailable", icon: "camera.slash", tint: .orange)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            keyboardActive = false
            showCameraPicker = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted {
                        keyboardActive = false
                        showCameraPicker = true
                    } else {
                        showToast("Camera access denied", icon: "camera.slash", tint: .red)
                    }
                }
            }
        case .denied, .restricted:
            showToast("Enable Camera in Settings", icon: "camera.slash", tint: .red)
        @unknown default:
            showToast("Camera unavailable", icon: "camera.slash", tint: .orange)
        }
    }

    private func uploadCapturedImage(_ image: UIImage) {
        guard let jpg = image.jpegData(compressionQuality: 0.86), !jpg.isEmpty else {
            showToast("Could not encode photo", icon: "xmark.octagon", tint: .red)
            return
        }
        uploadImagePayload(jpg, ext: "jpg", prefix: "cam")
    }

    private func uploadImagePayload(_ payload: Data, ext: String, prefix: String) {
        guard !uploadingPhoto else { return }
        uploadingPhoto = true
        showToast("Uploading image…", icon: "arrow.up.circle", tint: .orange)
        Task {
            defer {
                Task { @MainActor in
                    uploadingPhoto = false
                }
            }
            let ts = Int(Date().timeIntervalSince1970)
            let filename = "\(prefix)_\(ts).\(ext)"
            let (hc, _) = await app.client(for: host, forceResolve: false)
            do {
                let remotePath = try await hc.uploadFile(filename: filename, data: payload)
                await MainActor.run {
                    ZjmHaptics.success()
                    if let handle {
                        inputController.recordExternalPaste(remotePath) { ops in
                            dispatchInputOps(ops, to: handle)
                        }
                    }
                    showToast("Uploaded -- path pasted", icon: "checkmark.circle.fill", tint: .green)
                }
            } catch {
                await MainActor.run {
                    showToast("Upload failed", icon: "xmark.octagon", tint: .red)
                }
            }
        }
    }

    private func uploadPickedPhoto(_ item: PhotosPickerItem) {
        guard !uploadingPhoto else { return }
        Task {
            defer {
                Task { @MainActor in
                    selectedPhotoItem = nil
                }
            }
            guard let rawData = try? await item.loadTransferable(type: Data.self), !rawData.isEmpty else {
                await MainActor.run {
                    showToast("Could not read photo", icon: "xmark.octagon", tint: .red)
                }
                return
            }
            let (payload, ext): (Data, String) = {
                if let img = UIImage(data: rawData), let jpg = img.jpegData(compressionQuality: 0.86) {
                    return (jpg, "jpg")
                }
                return (rawData, "png")
            }()
            await MainActor.run {
                uploadImagePayload(payload, ext: ext, prefix: "img")
            }
        }
    }

    private func openCopySheet() {
        let text = handle?.viewportPlainText() ?? ""
        guard !text.isEmpty else {
            showToast("Screen is empty", icon: "doc.plaintext", tint: .orange)
            return
        }
        ZjmHaptics.light()
        keyboardActive = false
        copySheetScreen = text
    }

    private func openStdinEditor() {
        ZjmHaptics.light()
        let activeLine = inputController.buffer.text
        if stdinEditorDraft.isEmpty && !activeLine.isEmpty {
            stdinEditorDraft = activeLine
            stdinEditorCapturedPrefixCount = activeLine.count
        } else {
            stdinEditorCapturedPrefixCount = 0
        }
        keyboardActive = false
        showStdinEditor = true
    }

    private func commitStdinEditor(text: String, submitEnter: Bool) {
        guard let handle else {
            showStdinEditor = false
            return
        }
        ZjmHaptics.light()
        if stdinEditorCapturedPrefixCount > 0 {
            for _ in 0..<stdinEditorCapturedPrefixCount {
                handle.sendSpecialKey(key: .backspace, modMask: 0)
            }
        }
        stdinEditorCapturedPrefixCount = 0
        inputController.resetShadowBuffer()

        if !text.isEmpty {
            if text.contains("\n") || text.contains("\r") {
                handle.pasteText(text: text)
            } else {
                inputController.recordExternalPaste(text) { ops in
                    dispatchInputOps(ops, to: handle)
                }
            }
        }
        if submitEnter {
            inputController.resetShadowBuffer()
            handle.sendSpecialKey(key: .enter, modMask: 0)
        }
        stdinEditorDraft = ""
        showStdinEditor = false
        keyboardActive = true
    }

    private func forceReconnect() {
        inputController.resetShadowBuffer()
        showToast("Reconnecting…", icon: "arrow.clockwise", tint: .orange)
        Task {
            let (_, outcome) = await app.client(for: host, forceResolve: true)
            handle?.wakeWithHost(signal: .forceReconnect, resolvedHost: outcome.resolvedHost)
        }
    }

    private func persistCurrentLocation(
        tabPosition overrideTab: UInt32? = nil,
        paneId overridePane: UInt32? = nil
    ) {
        let tabPos = overrideTab ?? optimisticTabPosition ?? layout?.activeTabPosition ?? initialTabPosition
        let paneId = overridePane ?? effectiveActivePaneId ?? initialPaneId
        let tabName = tabPos.flatMap { pos in
            layout?.tabs.first(where: { $0.position == pos })?.name
        }
        let paneTitle = paneId.flatMap { pid in
            layout?.panes.first(where: { $0.id == pid }).map { paneDisplayLabel($0) }
        }
        app.recordSessionLocation(
            hostId: host.id,
            session: session,
            mux: mux,
            tabPosition: tabPos,
            paneId: paneId,
            tabName: tabName,
            paneTitle: paneTitle
        )
    }

    private func paneDisplayLabel(_ pane: FfiPane) -> String {
        let t = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let c = pane.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { return (c as NSString).lastPathComponent }
        return mux == .tmux ? "%\(pane.id)" : "pane \(pane.id)"
    }

    private func showToast(
        _ text: String,
        icon: String = "checkmark.circle.fill",
        tint: Color = .secondary
    ) {
        withAnimation(.easeOut(duration: 0.16)) {
            toastState = (text, icon, tint)
        }
        toastHideTask?.cancel()
        toastHideTask = Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.16)) {
                        toastState = nil
                    }
                }
            }
        }
    }

    private func sendResizeIfNeeded(cols: UInt16, rows: UInt16) {
        guard let handle, cols >= 10, rows >= 4 else { return }
        if (cols, rows) == lastSentGridSize { return }
        lastSentGridSize = (cols, rows)
        handle.resize(cols: cols, rows: rows)
    }

    private func reflowForContainerSize(_ containerSize: CGSize) {
        guard containerSize.width > 20, containerSize.height > 20 else { return }
        let scale = UIScreen.main.scale
        let cell = GlyphAtlas.cellMetrics(pointSize: CGFloat(fontSize), contentScale: scale)
        let cols = UInt16(max(10, min(500, Int(floor(containerSize.width * scale / CGFloat(cell.width))))))
        let rows = UInt16(max(4, min(200, Int(floor(containerSize.height * scale / CGFloat(cell.height))))))
        sendResizeIfNeeded(cols: cols, rows: rows)
    }

    private func maybeStartHandle(containerSize: CGSize) {
        guard handle == nil, pendingInitialGeometry == nil,
              containerSize.width > 20, containerSize.height > 20 else { return }

        let scale = UIScreen.main.scale
        let cell = GlyphAtlas.cellMetrics(pointSize: CGFloat(fontSize), contentScale: scale)
        let cols = UInt16(max(10, min(500, Int(floor(containerSize.width * scale / CGFloat(cell.width))))))
        let rows = UInt16(max(4, min(200, Int(floor(containerSize.height * scale / CGFloat(cell.height))))))
        pendingInitialGeometry = (cols, rows)
        lastSentGridSize = (cols, rows)

        Task {
            let (hc, _) = await app.client(for: host, forceResolve: false)
            guard !Task.isCancelled else { return }
            let h = hc.openDrive(
                session: session,
                mux: mux,
                cols: cols,
                rows: rows,
                tabPosition: initialTabPosition,
                paneId: initialPaneId,
                singlePane: true
            )
            await MainActor.run {
                self.handle = h
                if self.lastViewportSize.width > 20, self.lastViewportSize.height > 20 {
                    self.reflowForContainerSize(self.lastViewportSize)
                }
            }
        }
    }
}

private struct SelectableTerminalTextView: UIViewRepresentable {
    let text: String
    @Binding var selectedText: String

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedText: $selectedText)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.dataDetectorTypes = .link
        tv.backgroundColor = .systemBackground
        tv.textColor = .label
        tv.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        tv.alwaysBounceVertical = true
        tv.delegate = context.coordinator
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var selectedText: String

        init(selectedText: Binding<String>) {
            _selectedText = selectedText
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            if range.length > 0, let ns = textView.text as NSString?,
               range.location + range.length <= ns.length {
                selectedText = ns.substring(with: range)
            } else {
                selectedText = ""
            }
        }
    }
}

private struct TerminalScreenCopySheet: View {
    let screenText: String
    let onCopy: (String) -> Void
    let onDismiss: () -> Void

    @State private var selectedText = ""

    var body: some View {
        NavigationStack {
            SelectableTerminalTextView(text: screenText, selectedText: $selectedText)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Select & Copy")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { onDismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(selectedText.isEmpty ? "Copy All" : "Copy Selection") {
                            let target = selectedText.isEmpty ? screenText : selectedText
                            guard !target.isEmpty else { return }
                            onCopy(target)
                            onDismiss()
                        }
                    }
                }
        }
    }
}

private struct TerminalStdinEditorSheet: View {
    @Binding var draft: String
    var onPasteImage: (() async -> String?)? = nil
    let onCommit: (String, Bool) -> Void
    let onDismiss: () -> Void

    @FocusState private var editorFocused: Bool
    @State private var uploadingPasteImage = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $draft)
                    .font(.body.monospaced())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .textInputAutocapitalization(.never)
                    .focused($editorFocused)

                Divider()

                HStack(spacing: 8) {
                    Button {
                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                            ZjmHaptics.light()
                            draft.append(clip)
                        } else if UIPasteboard.general.hasImages, let onPasteImage, !uploadingPasteImage {
                            ZjmHaptics.light()
                            uploadingPasteImage = true
                            Task {
                                let path = await onPasteImage()
                                await MainActor.run {
                                    uploadingPasteImage = false
                                    if let path {
                                        ZjmHaptics.success()
                                        draft.append(path)
                                    }
                                }
                            }
                        }
                    } label: {
                        if uploadingPasteImage {
                            ProgressView()
                        } else {
                            Image(systemName: "doc.on.clipboard")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(uploadingPasteImage)
                    .accessibilityLabel("Paste Clipboard into Editor")

                    Button("Insert") {
                        onCommit(draft, false)
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                    .disabled(draft.isEmpty)

                    Button {
                        onCommit(draft, true)
                    } label: {
                        Label("Send", systemImage: "return")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
            }
            .navigationTitle("Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !draft.isEmpty {
                        Button("Clear", role: .destructive) {
                            ZjmHaptics.light()
                            draft = ""
                        }
                    }
                }
            }
            .onAppear {
                editorFocused = true
            }
        }
    }
}

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct SafariLinkSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

private struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let fileURL: URL
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(fileURL: fileURL, onDismiss: onDismiss)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        preview.navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: context.coordinator,
            action: #selector(Coordinator.dismissTapped)
        )
        return UINavigationController(rootViewController: preview)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let fileURL: URL
        let onDismiss: () -> Void

        init(fileURL: URL, onDismiss: @escaping () -> Void) {
            self.fileURL = fileURL
            self.onDismiss = onDismiss
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            fileURL as NSURL
        }

        @objc func dismissTapped() {
            onDismiss()
        }
    }
}

private struct CameraImagePicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (UIImage) -> Void
        let onCancel: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}

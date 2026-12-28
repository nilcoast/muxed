import AVFoundation
import PhotosUI
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers
struct LinkStatusPill: View {
    let state: FfiLinkState
    var onReconnect: (() -> Void)? = nil

    var body: some View {
        Group {
            if state != .live, let onReconnect {
                Button {
                    ZjmHaptics.medium()
                    onReconnect()
                } label: {
                    pillBody
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reconnect session (\(label))")
            } else {
                pillBody
            }
        }
    }

    private var pillBody: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            if state != .live {
                Text(label)
                    .font(ZjmType.micro)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, state == .live ? 7 : 8)
        .padding(.vertical, 4)
        .background(ZjmTheme.surfaceRaised)
        .overlay(
            Capsule()
                .stroke(state == .live ? ZjmTheme.borderSubtle : color.opacity(0.6), lineWidth: 1)
        )
        .clipShape(Capsule())
    }

    private var color: Color {
        switch state {
        case .connecting: return ZjmTheme.accentAmber
        case .live: return ZjmTheme.accentOlive
        case .stale: return ZjmTheme.accentAmber
        case .reconnecting: return ZjmTheme.accentDanger
        }
    }

    private var label: String {
        switch state {
        case .connecting: return "conn"
        case .live: return "live"
        case .stale: return "stale"
        case .reconnecting: return "reconn"
        }
    }
}

struct MuxBadge: View {
    let mux: FfiMuxKind

    var body: some View {
        ZjmBadge(
            text: mux == .tmux ? "tm" : "zj",
            color: mux == .tmux ? ZjmTheme.accentOlive : ZjmTheme.accentRose
        )
    }
}

/// Exposé-style grid overview overlay shown whenever a tab is tapped (or triggered from the toolbar),
/// with an in-overlay horizontal tab switcher, live terminal text previews, and quick split/rename/close actions.
struct PaneExposeOverlay: View {
    let allTabs: [FfiTab]
    let tab: FfiTab
    let activeTabPosition: UInt32
    let panes: [FfiPane]
    let activePaneId: UInt32?
    let mux: FfiMuxKind
    let previews: [UInt32: String]
    let loadingPreviews: Bool
    let onSelectTab: (FfiTab) -> Void
    let onSelectPane: (FfiPane) -> Void
    let onSplitRight: () -> Void
    let onSplitDown: () -> Void
    let onLaunchAgent: () -> Void
    let onRenamePane: (FfiPane) -> Void
    let onClosePane: (FfiPane) -> Void
    let onDismiss: () -> Void

    private var columns: [GridItem] {
        let count = panes.count <= 1 ? 1 : 2
        return Array(repeating: GridItem(.flexible(), spacing: ZjmMetrics.md), count: count)
    }

    var body: some View {
        ZStack {
            ZjmTheme.scrim
                .ignoresSafeArea()
                .onTapGesture {
                    ZjmHaptics.light()
                    onDismiss()
                }

            VStack(spacing: ZjmMetrics.md) {
                // Header
                HStack(spacing: ZjmMetrics.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tab \(tab.position + 1): \(tab.name.isEmpty ? "tab" : tab.name)")
                            .font(ZjmType.screenTitle)
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .lineLimit(1)
                        Text("\(panes.count) \(panes.count == 1 ? "pane" : "panes") · tap card to focus · hold for actions")
                            .font(ZjmType.micro)
                            .foregroundStyle(ZjmTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if loadingPreviews {
                        ProgressView()
                            .tint(ZjmTheme.accentAmber)
                            .scaleEffect(0.8)
                    }
                    Menu {
                        Button {
                            ZjmHaptics.light()
                            onSplitDown()
                        } label: {
                            Label("Split Down", systemImage: "rectangle.split.1x2")
                        }
                        Button {
                            ZjmHaptics.light()
                            onSplitRight()
                        } label: {
                            Label("Split Right", systemImage: "rectangle.split.2x1")
                        }
                        Divider()
                        Button {
                            ZjmHaptics.light()
                            onLaunchAgent()
                        } label: {
                            Label("Launch Agent…", systemImage: "play.circle")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(ZjmTheme.textOnAccent)
                            .frame(width: 32, height: 32)
                            .background(ZjmTheme.accentCrimson)
                            .clipShape(Circle())
                    }
                    Button {
                        ZjmHaptics.light()
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .frame(width: 32, height: 32)
                            .background(ZjmTheme.surfaceRaised)
                            .overlay(Circle().stroke(ZjmTheme.borderSubtle, lineWidth: 1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, ZjmMetrics.lg)
                .padding(.top, 14)

                // In-overlay horizontal tab switcher
                if allTabs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(allTabs, id: \.tabId) { candidate in
                                let isInspected = candidate.tabId == tab.tabId
                                let isCurrentActive = candidate.position == activeTabPosition
                                Button {
                                    ZjmHaptics.light()
                                    onSelectTab(candidate)
                                } label: {
                                    HStack(spacing: 5) {
                                        if isCurrentActive {
                                            Circle()
                                                .fill(isInspected ? ZjmTheme.textOnAccent : ZjmTheme.accentOlive)
                                                .frame(width: 6, height: 6)
                                        }
                                        Text("\(candidate.position + 1): \(candidate.name.isEmpty ? "tab" : candidate.name)")
                                            .font(ZjmType.pill)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                        if candidate.tiledPanes > 1 {
                                            Text("\(candidate.tiledPanes)p")
                                                .font(ZjmType.micro)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(
                                                    isInspected
                                                        ? ZjmTheme.textOnAccent.opacity(0.18)
                                                        : ZjmTheme.surface
                                                )
                                                .clipShape(Capsule())
                                        }
                                        if candidate.hasBell {
                                            Circle()
                                                .fill(ZjmTheme.accentAmber)
                                                .frame(width: 6, height: 6)
                                        }
                                    }
                                    .foregroundStyle(isInspected ? ZjmTheme.textOnAccent : ZjmTheme.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(isInspected ? ZjmTheme.accentCrimson : ZjmTheme.surfaceRaised)
                                    .overlay(
                                        Capsule()
                                            .stroke(isInspected ? ZjmTheme.accentCrimson : ZjmTheme.borderSubtle, lineWidth: 1)
                                    )
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, ZjmMetrics.lg)
                    }
                }

                // Exposé card grid
                ScrollView {
                    LazyVGrid(columns: columns, spacing: ZjmMetrics.md) {
                        ForEach(panes, id: \.id) { pane in
                            let isFocused = (activePaneId != nil && pane.id == activePaneId)
                                || (activePaneId == nil && pane.focused)
                            exposeCard(pane: pane, isFocused: isFocused)
                        }
                    }
                    .padding(.horizontal, ZjmMetrics.lg)
                    .padding(.bottom, 22)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private func exposeCard(pane: FfiPane, isFocused: Bool) -> some View {
        Button {
            ZjmHaptics.light()
            onSelectPane(pane)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                // Card title bar
                HStack(spacing: 6) {
                    Circle()
                        .fill(isFocused ? ZjmTheme.accentOlive : ZjmTheme.textMuted.opacity(0.6))
                        .frame(width: 7, height: 7)
                    Text(cardTitle(pane))
                        .font(ZjmType.pill)
                        .foregroundStyle(ZjmTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    AgentStatusBadge(status: pane.agentStatus)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(ZjmTheme.surface)

                // Terminal preview body
                ZStack(alignment: .topLeading) {
                    ZjmTheme.bgTerminal
                    let preview = previews[pane.id] ?? ""
                    if !preview.isEmpty {
                        Text(preview)
                            .font(ZjmType.previewCode)
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    } else if loadingPreviews {
                        Text("Loading preview…")
                            .font(ZjmType.previewCode)
                            .foregroundStyle(ZjmTheme.textMuted)
                            .padding(8)
                    } else {
                        Text(pane.command.isEmpty ? "(empty)" : pane.command)
                            .font(ZjmType.previewCode)
                            .foregroundStyle(ZjmTheme.textMuted)
                            .padding(8)
                    }
                }
                .frame(minHeight: 112, maxHeight: 148, alignment: .topLeading)

                // Footer metadata
                HStack {
                    Text(pane.command.isEmpty ? (mux == .tmux ? "%\(pane.id)" : "pane \(pane.id)") : (pane.command as NSString).lastPathComponent)
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(pane.cols)×\(pane.rows)")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.textMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ZjmTheme.surface)
            }
            .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: ZjmMetrics.radiusCard, style: .continuous)
                    .stroke(
                        isFocused ? ZjmTheme.accentCrimson : ZjmTheme.borderSubtle,
                        lineWidth: isFocused ? 2 : 1
                    )
            )
            .shadow(
                color: isFocused ? ZjmTheme.accentCrimson.opacity(0.28) : Color.black.opacity(0.45),
                radius: isFocused ? 10 : 6,
                y: 3
            )
        }
        .buttonStyle(ZjmCardButtonStyle())
        .contextMenu {
            Button {
                ZjmHaptics.light()
                onRenamePane(pane)
            } label: {
                Label("Rename Pane", systemImage: "pencil")
            }
            Button {
                ZjmHaptics.light()
                onSplitRight()
            } label: {
                Label("Split Right", systemImage: "rectangle.split.2x1")
            }
            Button {
                ZjmHaptics.light()
                onSplitDown()
            } label: {
                Label("Split Down", systemImage: "rectangle.split.1x2")
            }
            if panes.count > 1 {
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

    private func cardTitle(_ pane: FfiPane) -> String {
        let t = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let c = pane.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { return (c as NSString).lastPathComponent }
        return mux == .tmux ? "%\(pane.id)" : "pane \(pane.id)"
    }
}

/// Unified Prod Console Drive workspace for both Zellij and Tmux sessions.
/// Features:
/// - Minimalist single 34pt Tab Strip (redundant Pane Strip removed to maximize terminal rows)
/// - Tapping any tab or principal header opens Exposé with in-overlay tab switcher + live previews
/// - Nested session controls (Descend into Guest / Ascend to Host / Toggle Host Fullscreen)
/// - Single-Pane vs All-Splits + Fit-Phone vs Desktop-Size (pan/zoom) toggles
/// - Dynamic Metal grid sizing + tactile hardware-style shell keyboard accessory bar + floating restore pill
struct SessionWorkspaceView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("zjm.appearance_mode") private var appearanceRaw: String = ZjmAppearanceMode.system.rawValue

    let host: SavedHost
    let session: String
    let mux: FfiMuxKind
    let initialTabPosition: UInt32?
    let initialPaneId: UInt32?

    @AppStorage("zjm.terminal.font_size") private var fontSize: Double = 13.0

    private var appearanceMode: ZjmAppearanceMode {
        ZjmAppearanceMode(rawValue: appearanceRaw) ?? .system
    }
    @State private var handle: DriveHandle?
    @State private var linkState: FfiLinkState = .connecting
    @State private var errorText: String?
    @State private var layout: FfiSessionLayout?
    @State private var lastLayoutGen: UInt64 = 0

    // Optimistic selection tracking prevents tab pill flapping while async layout poll returns.
    @State private var optimisticTabPosition: UInt32?
    @State private var optimisticPaneId: UInt32?
    @State private var optimisticDeadline: Date?

    // Exposé pane selector state
    @State private var exposeTab: FfiTab?
    @State private var keyboardWasActiveBeforeExpose = false
    @State private var panePreviews: [UInt32: String] = [:]
    @State private var loadingPreviews = false
    @State private var previewFetchTask: Task<Void, Never>?

    @State private var singlePane = true
    @State private var fitPhone = true
    @State private var mouseDragMode = false
    @State private var keyboardActive = true
    @State private var ctrlActive = false
    @State private var altActive = false
    @AppStorage("zjm.input.autocorrect") private var autocorrectEnabled: Bool = true
    @AppStorage("zjm.input.double_space_period") private var doubleSpacePeriod: Bool = true
    @AppStorage("zjm.experimental.nested_sessions") private var nestedSessionsEnabled: Bool = false
    @StateObject private var inputController = TerminalInputController()
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var uploadingPhoto = false
    @State private var activeSafariURL: IdentifiableURL?
    @State private var trackpadHUD: String?

    @State private var toastState: (text: String, icon: String, accent: Color)?
    @State private var toastHideTask: Task<Void, Never>?

    @State private var showOverviewSheet = false
    @State private var showLaunchSheet = false
    @State private var renameTarget: RenameTarget?
    @State private var renameDraft = ""
    @State private var pendingInitialGeometry: (cols: UInt16, rows: UInt16)?
    @State private var copySheetScreen: String?
    @State private var showStdinEditor = false
    @State private var stdinEditorDraft = ""
    @State private var stdinEditorCapturedPrefixCount = 0
    @State private var lastViewportSize: CGSize = .zero
    @State private var lastSentGridSize: (cols: UInt16, rows: UInt16) = (0, 0)
    @State private var dismissedRowCapTabPosition: UInt32?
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

    private var canToggleDesktopSize: Bool {
        guard let layout else { return false }
        return layout.desktopClientConnected || !singlePane
    }

    /// Non-nil only when another (much shorter) desktop client leaves an obvious empty gap
    /// (>= 10 rows and >= 28% of viewport height) below the shared tab's bottom edge.
    private var sharedTabRowCapNotice: String? {
        guard mux == .zellij, fitPhone, let layout, layout.desktopClientConnected else { return nil }
        guard dismissedRowCapTabPosition != activeTabPosition else { return nil }
        let activeTab = layout.tabs.first(where: { $0.position == activeTabPosition })
        guard let tabRows = activeTab?.viewportRows, tabRows > 0, lastSentGridSize.rows > 0 else {
            return nil
        }
        let gapRows = Int(lastSentGridSize.rows) - Int(tabRows)
        if gapRows >= 10 && Double(tabRows) <= Double(lastSentGridSize.rows) * 0.72 {
            return "Shared tab capped at \(tabRows)r by desktop window"
        }
        return nil
    }

    var body: some View {
        ZStack {
            ZjmTheme.bgBase
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 1. Minimalist Single 34pt Tab Strip (redundant Pane Strip removed)
                if let layout, !layout.tabs.isEmpty {
                    tabBar(tabs: layout.tabs)
                }
                // 2. Terminal Viewport (measured before attach so initial cols×rows is exact)
                GeometryReader { geo in
                    ZStack {
                        ZjmTheme.bgTerminal

                        if let handle {
                            TerminalKeyInput(
                                isFirstResponder: $keyboardActive,
                                ctrlActive: $ctrlActive,
                                altActive: $altActive,
                                autocorrectEnabled: autocorrectEnabled,
                                doubleSpacePeriod: doubleSpacePeriod,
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
                                allowPanZoom: !fitPhone,
                                pointSize: CGFloat(fontSize),
                                isDarkMode: colorScheme == .dark,
                                mouseDragMode: mouseDragMode,
                                panResetKey: "\(activeTabPosition)-\(effectiveActivePaneId ?? 0)",
                                pollGrid: { lastGen in handle.pollGrid(lastSeenGen: lastGen) },
                                onGridGeometryChanged: { cols, rows in
                                    sendResizeIfNeeded(cols: cols, rows: rows)
                                },
                                onFontSizeChanged: { newSize in
                                    let clamped = Double(max(8.0, min(22.0, newSize)))
                                    if abs(clamped - fontSize) >= 0.45 {
                                        fontSize = clamped
                                        showToast(
                                            String(format: "%.1fpt", clamped),
                                            icon: "textformat.size",
                                            accent: ZjmTheme.accentAmber
                                        )
                                    }
                                },
                                onZoomScaleChanged: { scale in
                                    showToast(
                                        String(format: "%.1fx zoom", scale),
                                        icon: "magnifyingglass",
                                        accent: ZjmTheme.accentAmber
                                    )
                                },
                                onTap: {
                                    if exposeTab == nil {
                                        keyboardActive = true
                                    }
                                },
                                onTapLink: { uri in
                                    guard exposeTab == nil else { return }
                                    openTerminalLink(uri)
                                },
                                onCopyLink: { uri in
                                    copyTerminalLink(uri)
                                },
                                onTapCell: { col, row, mouseReporting in
                                    guard exposeTab == nil else { return }
                                    if mux == .zellij || mouseReporting {
                                        handle.sendMouse(eventType: .press, button: .left, col: col, row: row, modMask: 0)
                                        handle.sendMouse(eventType: .release, button: .left, col: col, row: row, modMask: 0)
                                    }
                                },
                                onTwoFingerTapCell: { col, row, mouseReporting in
                                    guard exposeTab == nil else { return }
                                    if mux == .zellij || mouseReporting {
                                        ZjmHaptics.light()
                                        handle.sendMouse(eventType: .press, button: .right, col: col, row: row, modMask: 0)
                                        handle.sendMouse(eventType: .release, button: .right, col: col, row: row, modMask: 0)
                                    }
                                },
                                onMouseDrag: { eventType, col, row, mouseReporting in
                                    guard exposeTab == nil else { return }
                                    if mux == .zellij || mouseReporting {
                                        handle.sendMouse(eventType: eventType, button: .left, col: col, row: row, modMask: 0)
                                    }
                                },
                                onTrackpadStep: { dir in
                                    guard exposeTab == nil else { return }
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
                                    if exposeTab == nil {
                                        openCopySheet()
                                    }
                                },
                                onCopyScreen: {
                                    copyEntireScreen()
                                },
                                onOpenEditor: {
                                    if exposeTab == nil {
                                        openStdinEditor()
                                    }
                                },
                                onScrollLines: { lines, col, row in
                                    if exposeTab == nil {
                                        handle.scrollLines(lines: lines, col: col, row: row)
                                    }
                                }
                            )
                        } else {
                            VStack(spacing: ZjmMetrics.sm) {
                                ProgressView()
                                    .tint(ZjmTheme.accentCrimson)
                                Text("Attaching \(session)…")
                                    .font(ZjmType.rowSubtitle)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }

                        // Top-center floating toast, trackpad HUD, and actionable error banner
                        VStack(spacing: ZjmMetrics.sm) {
                            if let hud = trackpadHUD {
                                ZjmToast(
                                    text: hud,
                                    icon: "arrow.up.and.down.and.arrow.left.and.right",
                                    accent: ZjmTheme.accentAmber
                                )
                                .transition(.opacity)
                            } else if let toast = toastState {
                                ZjmToast(text: toast.text, icon: toast.icon, accent: toast.accent)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }

                            if let errorText, linkState != .live {
                                ZjmBanner(
                                    kind: .danger,
                                    title: "Session Link Interrupted",
                                    detail: errorText,
                                    actionLabel: "Reconnect"
                                ) {
                                    forceReconnect()
                                }
                                .padding(.horizontal, ZjmMetrics.md)
                                .transition(.opacity)
                            }

                            Spacer(minLength: 0)

                            if let capNote = sharedTabRowCapNotice {
                                Button {
                                    ZjmHaptics.light()
                                    dismissedRowCapTabPosition = activeTabPosition
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "desktopcomputer")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(ZjmTheme.accentAmber)
                                        Text(capNote)
                                            .font(ZjmType.micro)
                                            .foregroundStyle(ZjmTheme.textSecondary)
                                            .lineLimit(1)
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(ZjmTheme.textMuted)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(ZjmTheme.surfaceRaised.opacity(0.92))
                                    .overlay(
                                        Capsule()
                                            .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
                                    )
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .padding(.bottom, 6)
                            }
                        }
                        .padding(.top, ZjmMetrics.sm)
                        .allowsHitTesting((errorText != nil && linkState != .live) || sharedTabRowCapNotice != nil)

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

                // 3. Single Clean Shell Accessory Bar (native UITextInput handles swipe/autocorrect/dictation directly)
                if let handle, exposeTab == nil {
                    TerminalKeyboardBar(
                        ctrlActive: $ctrlActive,
                        altActive: $altActive,
                        keyboardActive: keyboardActive,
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
                        onPasteClipboard: { pasteClipboard() },
                        onOpenEditor: { openStdinEditor() },
                        onOpenCopySheet: { openCopySheet() },
                        onPickPhoto: { showPhotoPicker = true },
                        onTakePhoto: { openCameraPicker() },
                        onPasteImage: { pasteClipboardImage() },
                        onToggleKeyboard: { keyboardActive.toggle() }
                    )
                }
            }

            // 4. Exposé Pane Selector Overlay (with in-overlay tab switcher)
            if let tab = exposeTab, let layout {
                let tabPanes = layout.panes.filter { $0.tabPosition == tab.position }
                PaneExposeOverlay(
                    allTabs: layout.tabs,
                    tab: tab,
                    activeTabPosition: activeTabPosition,
                    panes: tabPanes,
                    activePaneId: effectiveActivePaneId,
                    mux: mux,
                    previews: panePreviews,
                    loadingPreviews: loadingPreviews,
                    onSelectTab: { nextTab in
                        switchExposeTab(to: nextTab)
                    },
                    onSelectPane: { pane in
                        selectPane(pane)
                        dismissExpose(restoreKeyboard: true)
                    },
                    onSplitRight: {
                        if tab.position != activeTabPosition {
                            handle?.focusTab(tabPosition: tab.position, tabId: tab.tabId)
                        }
                        handle?.newPane(direction: 1, name: nil)
                        dismissExpose(restoreKeyboard: true)
                    },
                    onSplitDown: {
                        if tab.position != activeTabPosition {
                            handle?.focusTab(tabPosition: tab.position, tabId: tab.tabId)
                        }
                        handle?.newPane(direction: 3, name: nil)
                        dismissExpose(restoreKeyboard: true)
                    },
                    onLaunchAgent: {
                        exposeTab = nil
                        showLaunchSheet = true
                    },
                    onRenamePane: { pane in
                        renameDraft = pane.title
                        renameTarget = .pane(id: pane.id, current: pane.title)
                    },
                    onClosePane: { pane in
                        handle?.closePane(paneId: pane.id)
                    },
                    onDismiss: {
                        dismissExpose(restoreKeyboard: false)
                    }
                )
                .zIndex(50)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    if let currentTab = layout?.tabs.first(where: { $0.position == activeTabPosition }) ?? layout?.tabs.first {
                        openExpose(for: currentTab)
                    } else {
                        ZjmHaptics.light()
                        showOverviewSheet = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session)
                                .font(ZjmType.rowTitle)
                                .foregroundStyle(ZjmTheme.textPrimary)
                                .lineLimit(1)
                            if let pane = focusedPane {
                                Text(paneDisplayLabel(pane))
                                    .font(ZjmType.micro)
                                    .foregroundStyle(ZjmTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        MuxBadge(mux: mux)
                    }
                }
                .buttonStyle(.plain)
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                // Single-pane vs All-splits toggle
                Button {
                    ZjmHaptics.medium()
                    singlePane.toggle()
                    handle?.setViewPrefs(singlePane: singlePane, fit: fitPhone)
                    showToast(
                        singlePane ? "Single pane" : "All splits",
                        icon: singlePane ? "rectangle" : "rectangle.split.2x1",
                        accent: singlePane ? ZjmTheme.accentOlive : ZjmTheme.accentAmber
                    )
                } label: {
                    Image(systemName: singlePane ? "rectangle" : "rectangle.split.2x1")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(singlePane ? ZjmTheme.textPrimary : ZjmTheme.accentAmber)
                }
                .help(singlePane ? "Show all splits" : "Focus single pane")

                // Fit Phone vs Desktop Size (pan/zoom) toggle
                if canToggleDesktopSize {
                    Button {
                        ZjmHaptics.medium()
                        fitPhone.toggle()
                        handle?.setViewPrefs(singlePane: singlePane, fit: fitPhone)
                        if fitPhone {
                            lastSentGridSize = (0, 0)
                            reflowForContainerSize(lastViewportSize)
                        }
                        showToast(
                            fitPhone ? "Fit phone" : "Desktop size (pinch/pan)",
                            icon: fitPhone ? "iphone" : "desktopcomputer",
                            accent: fitPhone ? ZjmTheme.accentOlive : ZjmTheme.accentAmber
                        )
                    } label: {
                        Image(systemName: fitPhone ? "iphone" : "desktopcomputer")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(fitPhone ? ZjmTheme.textPrimary : ZjmTheme.accentAmber)
                    }
                    .help(fitPhone ? "Switch to desktop size (pan/zoom)" : "Fit to phone screen")
                }
                Menu {
                    Button {
                        if let currentTab = layout?.tabs.first(where: { $0.position == activeTabPosition }) ?? layout?.tabs.first {
                            openExpose(for: currentTab)
                        } else {
                            showOverviewSheet = true
                        }
                    } label: {
                        Label("Pane Exposé", systemImage: "square.grid.2x2")
                    }
                    Button {
                        showOverviewSheet = true
                    } label: {
                        Label("All Tabs & Panes", systemImage: "list.bullet.rectangle")
                    }
                    Button {
                        showLaunchSheet = true
                    } label: {
                        Label("Launch Agent…", systemImage: "play.circle")
                    }

                    if mux == .zellij && nestedSessionsEnabled {
                        Divider()
                        Button {
                            ZjmHaptics.medium()
                            handle?.focusGuestSession()
                            showToast("Entered nested session", icon: "arrow.down.right.square", accent: ZjmTheme.accentAmber)
                        } label: {
                            Label("Enter Nested Session", systemImage: "arrow.down.right.square")
                        }
                        Button {
                            ZjmHaptics.medium()
                            handle?.focusHostSession()
                            showToast("Returned to host session", icon: "arrow.up.left.square", accent: ZjmTheme.accentOlive)
                        } label: {
                            Label("Exit Nested Session", systemImage: "arrow.up.left.square")
                        }
                        Button {
                            ZjmHaptics.light()
                            handle?.toggleHostFullscreen()
                        } label: {
                            Label("Toggle Nested Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    Divider()
                    Toggle(isOn: $mouseDragMode) {
                        Label("Mouse Drag Mode", systemImage: "cursorarrow.motionlines")
                    }
                    Button {
                        openStdinEditor()
                    } label: {
                        Label("Open Stdin Editor ($EDITOR)…", systemImage: "square.and.pencil")
                    }
                    Button {
                        openCopySheet()
                    } label: {
                        Label("Select & Copy Screen…", systemImage: "text.viewfinder")
                    }
                    Button {
                        pasteClipboard()
                    } label: {
                        Label("Paste Clipboard", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        openCameraPicker()
                    } label: {
                        Label("Take Photo…", systemImage: "camera")
                    }
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label("Upload Photo to Host…", systemImage: "photo.badge.plus")
                    }
                    Toggle(isOn: $autocorrectEnabled) {
                        Label("Autocorrect & Swipe Typing", systemImage: "text.badge.checkmark")
                    }
                    Toggle(isOn: $doubleSpacePeriod) {
                        Label("Double-Space for Period", systemImage: "character.textbox")
                    }
                    Divider()
                    Button {
                        ZjmHaptics.light()
                        fontSize = min(22.0, fontSize + 1.0)
                        showToast("\(Int(fontSize))pt", icon: "textformat.size.larger", accent: ZjmTheme.accentAmber)
                    } label: {
                        Label("Larger Text (\(Int(fontSize))pt)", systemImage: "textformat.size.larger")
                    }
                    Button {
                        ZjmHaptics.light()
                        fontSize = max(8.0, fontSize - 1.0)
                        showToast("\(Int(fontSize))pt", icon: "textformat.size.smaller", accent: ZjmTheme.accentAmber)
                    } label: {
                        Label("Smaller Text (\(Int(fontSize))pt)", systemImage: "textformat.size.smaller")
                    }
                    Button {
                        ZjmHaptics.light()
                        fontSize = 13.0
                        showToast("13pt (reset)", icon: "arrow.counterclockwise", accent: ZjmTheme.accentAmber)
                    } label: {
                        Label("Reset Text Size (13pt)", systemImage: "arrow.counterclockwise")
                    }

                    Button {
                        ZjmHaptics.light()
                        handle?.scrollToBottom()
                        showToast("Jumped to bottom", icon: "arrow.down.to.line", accent: ZjmTheme.accentOlive)
                    } label: {
                        Label("Jump to Bottom", systemImage: "arrow.down.to.line")
                    }
                    Divider()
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
                        Label("Theme (\(appearanceMode.label))", systemImage: appearanceMode.icon)
                    }
                    Button {
                        ZjmHaptics.medium()
                        forceReconnect()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ZjmTheme.textPrimary)
                }

                LinkStatusPill(state: linkState) {
                    forceReconnect()
                }
            }
        }
        .sheet(isPresented: $showOverviewSheet) {
            SessionOverviewSheet(
                host: host,
                session: session,
                mux: mux,
                tabs: layout?.tabs ?? [],
                panes: layout?.panes ?? [],
                onSelectPane: { pane in
                    selectPane(pane)
                },
                onLaunchAgent: {
                    showOverviewSheet = false
                    showLaunchSheet = true
                },
                onRefresh: {
                    handle?.refreshLayout()
                }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
            .tint(ZjmTheme.accentCrimson)
        }
        .sheet(isPresented: $showLaunchSheet) {
            LaunchAgentSheet(host: host, defaultSession: session, mux: mux) {
                handle?.refreshLayout()
            }
            .preferredColorScheme(appearanceMode.preferredColorScheme)
            .tint(ZjmTheme.accentCrimson)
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
                    showToast("Copied \(copied.count) chars", icon: "doc.on.doc", accent: ZjmTheme.accentOlive)
                },
                onDismiss: { copySheetScreen = nil }
            )
            .preferredColorScheme(appearanceMode.preferredColorScheme)
            .tint(ZjmTheme.accentCrimson)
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
            .tint(ZjmTheme.accentCrimson)
        }
        .sheet(item: $activeSafariURL) { item in
            SafariLinkSheet(url: item.url)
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
            previewFetchTask?.cancel()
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
                singlePane = snap.singlePane
                fitPhone = snap.fit
                if let openTab = exposeTab {
                    if let updated = snap.tabs.first(where: { $0.tabId == openTab.tabId })
                        ?? snap.tabs.first(where: { $0.position == openTab.position }) {
                        exposeTab = updated
                    } else {
                        exposeTab = nil
                    }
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
                showToast("Copied to clipboard", icon: "doc.on.doc", accent: ZjmTheme.accentOlive)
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

    // MARK: - Single Compact 34pt Tab Strip

    private func tabBar(tabs: [FfiTab]) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tabs, id: \.tabId) { tab in
                        let isActive = tab.position == activeTabPosition
                        Button {
                            handleTabTap(tab)
                        } label: {
                            HStack(spacing: 5) {
                                Text("\(tab.position + 1): \(tab.name.isEmpty ? "tab" : tab.name)")
                                    .font(ZjmType.pill)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)

                                let paneCount = paneCountForTab(tab)
                                if paneCount > 1 {
                                    Text("\(paneCount)p")
                                        .font(ZjmType.micro)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            isActive
                                                ? ZjmTheme.textOnAccent.opacity(0.18)
                                                : ZjmTheme.surface
                                        )
                                        .foregroundStyle(isActive ? ZjmTheme.textOnAccent : ZjmTheme.textSecondary)
                                        .clipShape(Capsule())
                                } else if isActive, let focusedPane {
                                    let snippet = paneDisplayLabel(focusedPane)
                                    if !snippet.isEmpty && snippet != tab.name {
                                        Text("· \(snippet)")
                                            .font(ZjmType.micro)
                                            .foregroundStyle(ZjmTheme.textOnAccent.opacity(0.78))
                                            .lineLimit(1)
                                            .frame(maxWidth: 84, alignment: .leading)
                                    }
                                }

                                if tab.hasBell {
                                    Circle()
                                        .fill(ZjmTheme.accentAmber)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .foregroundStyle(isActive ? ZjmTheme.textOnAccent : ZjmTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(isActive ? ZjmTheme.accentCrimson : ZjmTheme.surfaceRaised)
                            .overlay(
                                Capsule()
                                    .stroke(isActive ? ZjmTheme.accentCrimson : ZjmTheme.borderSubtle, lineWidth: 1)
                            )
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(tab.tabId)
                        .contextMenu {
                            Button {
                                openExpose(for: tab)
                            } label: {
                                Label("Pane Exposé", systemImage: "square.grid.2x2")
                            }
                            Button {
                                ZjmHaptics.light()
                                renameDraft = tab.name
                                renameTarget = .tab(id: tab.tabId, current: tab.name)
                            } label: {
                                Label("Rename Tab", systemImage: "pencil")
                            }
                            if tabs.count > 1 {
                                Divider()
                                Button(role: .destructive) {
                                    ZjmHaptics.warning()
                                    handle?.closeTab(tabId: tab.tabId)
                                } label: {
                                    Label("Close Tab", systemImage: "xmark.circle")
                                }
                            }
                        }
                    }

                    Button {
                        ZjmHaptics.light()
                        handle?.newTab(name: nil)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(ZjmTheme.textPrimary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(ZjmKeycapButtonStyle(cornerRadius: ZjmMetrics.radiusPill))
                    .accessibilityLabel("New Tab")
                }
                .padding(.horizontal, ZjmMetrics.sm)
                }
                .onAppear {
                    if let active = tabs.first(where: { $0.position == activeTabPosition }) {
                        proxy.scrollTo(active.tabId, anchor: .center)
                    }
                }
                .onChange(of: activeTabPosition) { _, newPos in
                    if let active = tabs.first(where: { $0.position == newPos }) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(active.tabId, anchor: .center)
                        }
                    }
                }
            }
            .frame(height: 34)
            .background(ZjmTheme.bgBase)

            Rectangle()
                .fill(ZjmTheme.borderSubtle)
                .frame(height: 1)
        }
    }

    // MARK: - Actions

    private func paneCountForTab(_ tab: FfiTab) -> Int {
        let fromPanes = layout?.panes.filter { $0.tabPosition == tab.position }.count ?? 0
        return max(Int(tab.tiledPanes), fromPanes)
    }

    private func handleTabTap(_ tab: FfiTab) {
        let isActive = tab.position == activeTabPosition
        if isActive || paneCountForTab(tab) > 1 {
            // Active tab or multi-pane tab: open Exposé to pick a pane or split.
            openExpose(for: tab)
        } else {
            // Single-pane inactive tab: 1-tap instant switch without modal friction.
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
        case .copyOnly(let text):
            guard !text.isEmpty else { return }
            UIPasteboard.general.string = text
            ZjmHaptics.light()
            showToast("Copied link", icon: "link", accent: ZjmTheme.accentOlive)
        }
    }

    private func copyTerminalLink(_ rawUri: String) {
        guard !rawUri.isEmpty else { return }
        UIPasteboard.general.string = rawUri
        ZjmHaptics.success()
        showToast("Copied link", icon: "link", accent: ZjmTheme.accentOlive)
    }

    private func copyEntireScreen() {
        let text = handle?.viewportPlainText() ?? ""
        guard !text.isEmpty else {
            showToast("Screen is empty", icon: "doc.plaintext", accent: ZjmTheme.accentAmber)
            return
        }
        UIPasteboard.general.string = text
        ZjmHaptics.success()
        showToast("Copied \(text.count) chars", icon: "doc.on.doc", accent: ZjmTheme.accentOlive)
    }

    private func pasteClipboard() {
        if let text = UIPasteboard.general.string, !text.isEmpty {
            guard let handle else { return }
            ZjmHaptics.light()
            inputController.recordExternalPaste(text) { ops in
                dispatchInputOps(ops, to: handle)
            }
            showToast("Pasted \(text.count) chars", icon: "doc.on.clipboard", accent: ZjmTheme.accentOlive)
            return
        }
        if UIPasteboard.general.hasImages {
            pasteClipboardImage()
            return
        }
        showToast("Clipboard is empty", icon: "doc.on.clipboard", accent: ZjmTheme.accentAmber)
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
            showToast("No image on clipboard", icon: "photo", accent: ZjmTheme.accentAmber)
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
            showToast("Camera unavailable", icon: "camera.slash", accent: ZjmTheme.accentAmber)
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
                        showToast("Camera access denied", icon: "camera.slash", accent: ZjmTheme.accentDanger)
                    }
                }
            }
        case .denied, .restricted:
            showToast("Enable Camera in Settings", icon: "camera.slash", accent: ZjmTheme.accentDanger)
        @unknown default:
            showToast("Camera unavailable", icon: "camera.slash", accent: ZjmTheme.accentAmber)
        }
    }

    private func uploadCapturedImage(_ image: UIImage) {
        guard let jpg = image.jpegData(compressionQuality: 0.86), !jpg.isEmpty else {
            showToast("Could not encode photo", icon: "xmark.octagon", accent: ZjmTheme.accentDanger)
            return
        }
        uploadImagePayload(jpg, ext: "jpg", prefix: "cam")
    }

    private func uploadImagePayload(_ payload: Data, ext: String, prefix: String) {
        guard !uploadingPhoto else { return }
        uploadingPhoto = true
        showToast("Uploading image…", icon: "arrow.up.circle", accent: ZjmTheme.accentAmber)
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
                    showToast("Uploaded -- path pasted", icon: "checkmark.circle.fill", accent: ZjmTheme.accentOlive)
                }
            } catch {
                await MainActor.run {
                    showToast("Upload failed", icon: "xmark.octagon", accent: ZjmTheme.accentDanger)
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
                    showToast("Could not read photo", icon: "xmark.octagon", accent: ZjmTheme.accentDanger)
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
            showToast("Screen is empty", icon: "doc.plaintext", accent: ZjmTheme.accentAmber)
            return
        }
        ZjmHaptics.light()
        keyboardActive = false
        copySheetScreen = text
    }
    /// Open the full-screen `$EDITOR`-style stdin scratchpad (like `Ctrl-X Ctrl-E` in bash/zsh).
    /// If you already started typing on the current line, pulls it into the editor automatically.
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

    /// Flush the `$EDITOR` scratchpad back into terminal stdin (either staged at prompt or submitted with Enter).
    private func commitStdinEditor(text: String, submitEnter: Bool) {
        guard let handle else {
            showStdinEditor = false
            return
        }
        ZjmHaptics.light()
        // If we pulled an in-progress line from the prompt, erase it before inserting the edited version.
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
        showToast("Reconnecting…", icon: "arrow.clockwise", accent: ZjmTheme.accentAmber)
        Task {
            let (_, outcome) = await app.client(for: host, forceResolve: true)
            handle?.wakeWithHost(signal: .forceReconnect, resolvedHost: outcome.resolvedHost)
        }
    }

    private func openExpose(for tab: FfiTab) {
        ZjmHaptics.medium()
        keyboardWasActiveBeforeExpose = keyboardActive
        keyboardActive = false
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            exposeTab = tab
        }
        handle?.refreshLayout()
        fetchPreviews(for: tab)
    }

    private func switchExposeTab(to tab: FfiTab) {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
            exposeTab = tab
        }
        fetchPreviews(for: tab)
    }

    private func dismissExpose(restoreKeyboard: Bool) {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            exposeTab = nil
        }
        if restoreKeyboard && keyboardWasActiveBeforeExpose {
            keyboardActive = true
        }
    }

    private func fetchPreviews(for tab: FfiTab) {
        let paneIds = (layout?.panes ?? [])
            .filter { $0.tabPosition == tab.position }
            .map(\.id)
        guard !paneIds.isEmpty else {
            loadingPreviews = false
            return
        }

        previewFetchTask?.cancel()
        loadingPreviews = true
        previewFetchTask = Task {
            let (hc, _) = await app.client(for: host, forceResolve: false)
            guard !Task.isCancelled else { return }
            let fetched = try? await hc.fetchPanePreviews(
                session: session,
                mux: mux,
                paneIds: paneIds,
                maxLines: 9
            )
            await MainActor.run {
                if let fetched {
                    for (k, v) in fetched {
                        panePreviews[k] = v
                    }
                }
                loadingPreviews = false
            }
        }
    }

    private func selectPane(_ pane: FfiPane) {
        inputController.resetShadowBuffer()
        optimisticTabPosition = pane.tabPosition
        optimisticPaneId = pane.id
        optimisticDeadline = Date().addingTimeInterval(1.5)
        // Always dispatch focusPane even if local layout thinks it is active, because
        // layout may be stale or another client may have moved focus.
        handle?.focusPane(paneId: pane.id)
        persistCurrentLocation(tabPosition: pane.tabPosition, paneId: pane.id)
        lastSentGridSize = (0, 0)
        reflowForContainerSize(lastViewportSize)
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
        accent: Color = ZjmTheme.accentAmber
    ) {
        withAnimation(.easeOut(duration: 0.16)) {
            toastState = (text, icon, accent)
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
        guard let handle, fitPhone, cols >= 10, rows >= 4 else { return }
        if (cols, rows) == lastSentGridSize { return }
        lastSentGridSize = (cols, rows)
        handle.resize(cols: cols, rows: rows)
    }

    private func reflowForContainerSize(_ containerSize: CGSize) {
        guard fitPhone, containerSize.width > 20, containerSize.height > 20 else { return }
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
                singlePane: singlePane
            )
            await MainActor.run {
                self.handle = h
                // Re-apply latest container size in case keyboard animated while SSH was connecting.
                if self.lastViewportSize.width > 20, self.lastViewportSize.height > 20 {
                    self.reflowForContainerSize(self.lastViewportSize)
                }
            }
        }
    }
}

// MARK: - Phone-First Selectable Copy Sheet (native iOS selection handles over terminal viewport)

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
        tv.backgroundColor = ZjmTheme.uiBgBase
        tv.textColor = ZjmTheme.uiTextPrimary
        tv.tintColor = ZjmTheme.uiAccentCrimson
        tv.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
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

/// Clean, focused Screen Select & Copy sheet (no redundant Compose tab — typing happens natively
/// right on the terminal via synchronized `UITextInput`).
private struct TerminalScreenCopySheet: View {
    let screenText: String
    let onCopy: (String) -> Void
    let onDismiss: () -> Void

    @State private var selectedText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: ZjmMetrics.sm) {
                    Image(systemName: "hand.tap")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ZjmTheme.accentAmber)
                    Text(
                        selectedText.isEmpty
                            ? "Drag to select exact text, or tap Copy All below"
                            : "Selected \(selectedText.count) chars"
                    )
                    .font(ZjmType.micro)
                    .foregroundStyle(ZjmTheme.textSecondary)
                    .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, ZjmMetrics.lg)
                .padding(.vertical, 8)
                .background(ZjmTheme.surface)

                Rectangle()
                    .fill(ZjmTheme.borderSubtle)
                    .frame(height: 1)

                SelectableTerminalTextView(text: screenText, selectedText: $selectedText)
                    .background(ZjmTheme.bgBase)

                Rectangle()
                    .fill(ZjmTheme.borderSubtle)
                    .frame(height: 1)

                HStack(spacing: ZjmMetrics.sm) {
                    Button {
                        let target = selectedText.isEmpty ? screenText : selectedText
                        guard !target.isEmpty else { return }
                        onCopy(target)
                        onDismiss()
                    } label: {
                        Label(selectedText.isEmpty ? "Copy All" : "Copy Selection", systemImage: "doc.on.doc")
                            .font(ZjmType.pill)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ZjmTheme.textOnAccent)
                    .background(ZjmTheme.accentCrimson)
                    .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                }
                .padding(ZjmMetrics.md)
                .background(ZjmTheme.surface)
            }
            .background(ZjmTheme.bgBase)
            .navigationTitle("Select & Copy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }
                        .foregroundStyle(ZjmTheme.accentCrimson)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Copy All") {
                        onCopy(screenText)
                        onDismiss()
                    }
                    .foregroundStyle(ZjmTheme.textSecondary)
                }
            }
        }
    }
}

// MARK: - $EDITOR-Style Multiline Stdin Scratchpad (Ctrl-X Ctrl-E for iPhone)

private struct TerminalStdinEditorSheet: View {
    @Binding var draft: String
    var onPasteImage: (() async -> String?)? = nil
    let onCommit: (String, Bool) -> Void
    let onDismiss: () -> Void

    @FocusState private var editorFocused: Bool
    @State private var uploadingPasteImage = false

    private var lineCount: Int {
        draft.isEmpty ? 0 : draft.components(separatedBy: .newlines).count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Compact status strip (line/char count + hint)
                HStack(spacing: ZjmMetrics.sm) {
                    Text("$EDITOR → stdin")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.accentCrimson)
                    Spacer()
                    Text("\(lineCount)L · \(draft.count)c")
                        .font(ZjmType.micro)
                        .foregroundStyle(ZjmTheme.textMuted)
                }
                .padding(.horizontal, ZjmMetrics.lg)
                .padding(.vertical, 7)
                .background(ZjmTheme.surface)

                Rectangle()
                    .fill(ZjmTheme.borderSubtle)
                    .frame(height: 1)

                // Full-screen native iOS editor: swipe typing, autocorrect, dictation, cursor loupe, undo/redo
                TextEditor(text: $draft)
                    .font(.system(size: 15, weight: .regular, design: .monospaced))
                    .foregroundStyle(ZjmTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(ZjmTheme.bgTerminal)
                    .textInputAutocapitalization(.never)
                    .focused($editorFocused)

                Rectangle()
                    .fill(ZjmTheme.borderSubtle)
                    .frame(height: 1)

                // Bottom action bar: Paste, Stage (insert without Enter), Send ↵ (insert + Enter)
                HStack(spacing: ZjmMetrics.sm) {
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
                        Group {
                            if uploadingPasteImage {
                                ProgressView()
                                    .tint(ZjmTheme.accentAmber)
                            } else {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(ZjmTheme.textPrimary)
                            }
                        }
                        .frame(width: 44, height: 42)
                        .background(ZjmTheme.surfaceRaised)
                        .overlay(
                            RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                                .stroke(ZjmTheme.borderSubtle, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(uploadingPasteImage)
                    .accessibilityLabel("Paste Clipboard into Editor")

                    Button {
                        onCommit(draft, false)
                    } label: {
                        Text("Insert")
                            .font(ZjmType.pill)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ZjmTheme.textPrimary)
                    .background(ZjmTheme.surfaceRaised)
                    .overlay(
                        RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous)
                            .stroke(ZjmTheme.borderStrong, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                    .disabled(draft.isEmpty)

                    Button {
                        onCommit(draft, true)
                    } label: {
                        Label("Send ↵", systemImage: "return")
                            .font(ZjmType.pill)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ZjmTheme.textOnAccent)
                    .background(draft.isEmpty ? ZjmTheme.accentCrimson.opacity(0.4) : ZjmTheme.accentCrimson)
                    .clipShape(RoundedRectangle(cornerRadius: ZjmMetrics.radiusControl, style: .continuous))
                    .disabled(draft.isEmpty)
                }
                .padding(ZjmMetrics.md)
                .background(ZjmTheme.surface)
            }
            .background(ZjmTheme.bgBase)
            .navigationTitle("Stdin Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { onDismiss() }
                        .foregroundStyle(ZjmTheme.textSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !draft.isEmpty {
                        Button("Clear") {
                            ZjmHaptics.light()
                            draft = ""
                        }
                        .foregroundStyle(ZjmTheme.accentDanger)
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
        let vc = SFSafariViewController(url: url)
        vc.preferredControlTintColor = ZjmTheme.uiAccentCrimson
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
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

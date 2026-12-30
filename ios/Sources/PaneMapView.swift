import SwiftUI

extension FfiPane {
    var rectInput: PaneRectInput {
        PaneRectInput(
            id: id,
            x: x,
            y: y,
            cols: frameCols > 0 ? frameCols : cols,
            rows: frameRows > 0 ? frameRows : rows,
            floating: floating
        )
    }

    func displayTitle(mux: FfiMuxKind) -> String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { return (c as NSString).lastPathComponent }
        return mux == .tmux ? "%\(id)" : "pane \(id)"
    }

    var shortCommand: String? {
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return nil }
        return (c as NSString).lastPathComponent
    }
}

/// Compact proportional wireframe glyph representing a tab's split layout.
struct TabWireframeGlyph: View {
    let panes: [FfiPane]
    let isActiveTab: Bool
    let activePaneId: UInt32?
    var width: CGFloat = 28
    var height: CGFloat = 18

    private var layout: TabPaneLayout {
        PaneLayoutGeometry.layout(for: panes.map(\.rectInput))
    }

    var body: some View {
        let paneById = Dictionary(panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ZStack(alignment: .topLeading) {
            if layout.tiled.isEmpty {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(isActiveTab ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .strokeBorder(
                                isActiveTab ? Color.accentColor : Color.secondary.opacity(0.45),
                                lineWidth: isActiveTab ? 1 : 0.75
                            )
                    )
                    .frame(width: width, height: height)
            } else {
                ForEach(layout.tiled) { rect in
                    let pane = paneById[rect.id]
                    let isFocused = isActiveTab && pane.map { isFocusedPane($0) } == true
                    let gap: CGFloat = layout.tiled.count > 1 ? 1.5 : 0
                    let tileW = max(width * rect.width - gap, 3)
                    let tileH = max(height * rect.height - gap, 3)
                    let cx = width * (rect.x + rect.width / 2.0)
                    let cy = height * (rect.y + rect.height / 2.0)

                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(
                            isFocused
                                ? Color.accentColor.opacity(0.32)
                                : (isActiveTab ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.12))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .strokeBorder(
                                    isFocused
                                        ? Color.accentColor
                                        : (isActiveTab ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.45)),
                                    lineWidth: isFocused ? 1.1 : 0.75
                                )
                        )
                        .frame(width: tileW, height: tileH)
                        .position(x: cx, y: cy)
                }
            }

            if !layout.floatingIds.isEmpty {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color(.systemBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .strokeBorder(Color.orange, lineWidth: 0.9)
                    )
                    .frame(width: 8, height: 6)
                    .position(x: width - 5, y: height - 4)
            }
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }

    private func isFocusedPane(_ pane: FfiPane) -> Bool {
        if let activePaneId {
            return pane.id == activePaneId
        }
        return pane.focused
    }
}

/// Interactive 2D proportional layout map of a tab's tiled and floating panes.
struct TabPaneMapView: View {
    let panes: [FfiPane]
    let mux: FfiMuxKind
    let isActiveTab: Bool
    let activePaneId: UInt32?
    let canClosePane: Bool
    let onSelectPane: (FfiPane) -> Void
    let onRenamePane: (FfiPane) -> Void
    let onSplitRight: (FfiPane) -> Void
    let onSplitDown: (FfiPane) -> Void
    let onClosePane: (FfiPane) -> Void

    private var layout: TabPaneLayout {
        PaneLayoutGeometry.layout(for: panes.map(\.rectInput))
    }

    private var canvasHeight: CGFloat {
        let count = layout.tiled.count
        if count <= 1 { return 84 }
        let distinctRows = distinctRowBands(layout.tiled)
        if distinctRows >= 3 {
            return min(CGFloat(distinctRows) * 62, 236)
        }
        if count <= 3 {
            return distinctRows == 1 ? 108 : 152
        }
        return 184
    }

    var body: some View {
        let paneById = Dictionary(panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let floatingPanes = layout.floatingIds.compactMap { paneById[$0] }

        VStack(alignment: .leading, spacing: 8) {
            if !layout.tiled.isEmpty {
                GeometryReader { geo in
                    let gap: CGFloat = layout.tiled.count > 1 ? 6 : 0
                    ZStack(alignment: .topLeading) {
                        ForEach(layout.tiled) { rect in
                            if let pane = paneById[rect.id] {
                                let tileW = max(geo.size.width * rect.width - gap, 32)
                                let tileH = max(geo.size.height * rect.height - gap, 32)
                                let cx = geo.size.width * (rect.x + rect.width / 2.0)
                                let cy = geo.size.height * (rect.y + rect.height / 2.0)

                                paneTile(pane, width: tileW, height: tileH)
                                    .frame(width: tileW, height: tileH)
                                    .position(x: cx, y: cy)
                            }
                        }
                    }
                }
                .frame(height: canvasHeight)
            }

            if !floatingPanes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Floating")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(floatingPanes, id: \.id) { pane in
                                floatingChip(pane)
                            }
                        }
                    }
                }
            }
        }
    }

    private func paneTile(_ pane: FfiPane, width: CGFloat, height: CGFloat) -> some View {
        let focused = isFocused(pane)
        let title = pane.displayTitle(mux: mux)
        let cmd = pane.shortCommand
        let showCommand = cmd != nil && cmd != title && height >= 52
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return Button {
            ZjmHaptics.light()
            onSelectPane(pane)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let dotColor = statusDotColor(for: pane) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                    }

                    Text(title)
                        .font(.subheadline.weight(focused ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(height >= 92 ? 2 : 1)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 0)

                    if focused {
                        Image(systemName: "checkmark")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                    }
                }

                if showCommand || pane.exited {
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        if let cmd, showCommand {
                            Text(cmd)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if pane.agentStatus == .exitedOk {
                            Text("exited")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if pane.agentStatus == .exitedError {
                            Text("exited")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, width < 120 ? 8 : 10)
            .padding(.vertical, height < 68 ? 6 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                focused ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    focused ? Color.accentColor : Color(.separator),
                    lineWidth: focused ? 1.5 : 0.75
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .contextMenu {
            paneContextMenu(pane)
        }
    }

    private func floatingChip(_ pane: FfiPane) -> some View {
        let focused = isFocused(pane)
        let title = pane.displayTitle(mux: mux)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return Button {
            ZjmHaptics.light()
            onSelectPane(pane)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "macwindow")
                    .font(.caption2)
                    .foregroundStyle(focused ? Color.accentColor : .secondary)
                Text(title)
                    .font(.caption.weight(focused ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                focused ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    focused ? Color.accentColor : Color(.separator),
                    lineWidth: focused ? 1.25 : 0.75
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .contextMenu {
            paneContextMenu(pane)
        }
    }

    @ViewBuilder
    private func paneContextMenu(_ pane: FfiPane) -> some View {
        Button {
            ZjmHaptics.light()
            onRenamePane(pane)
        } label: {
            Label("Rename Pane", systemImage: "pencil")
        }
        Button {
            ZjmHaptics.light()
            onSplitRight(pane)
        } label: {
            Label("Split Right", systemImage: "rectangle.split.2x1")
        }
        Button {
            ZjmHaptics.light()
            onSplitDown(pane)
        } label: {
            Label("Split Down", systemImage: "rectangle.split.1x2")
        }
        if canClosePane {
            Divider()
            Button(role: .destructive) {
                ZjmHaptics.warning()
                onClosePane(pane)
            } label: {
                Label("Close Pane", systemImage: "trash")
            }
        }
    }

    private func isFocused(_ pane: FfiPane) -> Bool {
        guard isActiveTab else { return false }
        if let activePaneId {
            return pane.id == activePaneId
        }
        return pane.focused
    }

    private func statusDotColor(for pane: FfiPane) -> Color? {
        switch pane.agentStatus {
        case .working: return .orange
        case .waiting: return .yellow
        case .done: return .green
        case .exitedError: return .red
        case .exitedOk: return .secondary
        case .unknown: return nil
        }
    }

    private func distinctRowBands(_ rects: [NormalizedPaneRect]) -> Int {
        var ys: [Double] = []
        for rect in rects {
            if !ys.contains(where: { abs($0 - rect.y) < 0.05 }) {
                ys.append(rect.y)
            }
        }
        return max(ys.count, 1)
    }
}

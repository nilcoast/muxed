import Foundation
import Metal
import MetalKit
import SwiftUI
import UIKit

private struct ShaderUniforms {
    var viewportPx: SIMD2<Float>
    var cellPx: SIMD2<Float>
    var scrollOffsetPx: SIMD2<Float>
    var scale: Float
    var invAtlasSize: Float
}

private func clearColorFromRgba(_ rgba: UInt32) -> MTLClearColor {
    MTLClearColor(
        red: Double((rgba >> 24) & 0xFF) / 255.0,
        green: Double((rgba >> 16) & 0xFF) / 255.0,
        blue: Double((rgba >> 8) & 0xFF) / 255.0,
        alpha: 1.0
    )
}

/// MTKView subclass that reports layout-driven drawable size changes immediately (e.g. keyboard show/hide).
final class ResizeNotifyingMTKView: MTKView {
    var onLayoutDrawableSize: (@MainActor (CGSize) -> Void)?
    private var lastNotifiedSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = max(contentScaleFactor, UIScreen.main.scale)
        let target = CGSize(width: floor(bounds.width * scale), height: floor(bounds.height * scale))
        guard target.width > 0, target.height > 0 else { return }
        if drawableSize != target {
            drawableSize = target
        }
        if target != lastNotifiedSize {
            lastNotifiedSize = target
            onLayoutDrawableSize?(target)
        }
    }
}

/// Renders a UniFFI `GridBuffer` directly with Metal instanced quads + CoreText glyph atlas.
/// Caches GPU instance buffers across frames and debounces rapid resize events.
@MainActor
final class MetalTerminalRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let bgPipeline: MTLRenderPipelineState
    private let glyphPipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private var atlas: GlyphAtlas
    private weak var hostView: MTKView?

    var pollGrid: ((UInt64) -> GridBuffer?)?
    var onGridGeometryChanged: ((UInt16, UInt16) -> Void)?

    private var needsRedraw: Bool = true
    private var lastGeneration: UInt64 = 0
    private var currentGrid: GridBuffer?
    private var bgInstances: [BgInstance] = []
    private var glyphInstances: [GlyphInstance] = []
    private let bufferSlotCount: Int = 3
    private var activeBufferSlot: Int = 0
    private var bgBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var bgInstanceCount: Int = 0
    private var glyphBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var glyphInstanceCount: Int = 0
    var isDarkMode: Bool = true
    private var clearColor = MTLClearColor(
        red: Double(TerminalPalette.metalBgRGBA(isDark: true).x),
        green: Double(TerminalPalette.metalBgRGBA(isDark: true).y),
        blue: Double(TerminalPalette.metalBgRGBA(isDark: true).z),
        alpha: 1.0
    )
    private var resizeCoordinator = TerminalResizeCoordinator()
    private var pendingResizeWorkItem: DispatchWorkItem?
    private var lastDrawableSize: CGSize = .zero
    var fitEnabled: Bool = true
    private var lastVisibleCursor: (col: UInt16, row: UInt16, cols: UInt16, rows: UInt16)?
    private var cursorHiddenSince: CFTimeInterval?
    private var cursorHeldInGrace: Bool = false
    private let cursorHideGraceSeconds: CFTimeInterval = 0.085

    func updateAppearance(isDark: Bool) {
        guard isDarkMode != isDark else { return }
        isDarkMode = isDark
        let bg = TerminalPalette.metalBgRGBA(isDark: isDark)
        clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1.0)
        needsRedraw = true
        if let grid = currentGrid {
            rebuildInstances(from: grid)
        }
    }

    init(view: MTKView, pointSize: CGFloat = 13.0) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("Metal is unavailable on this device")
        }
        self.device = device
        self.commandQueue = queue
        self.hostView = view
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 60

        guard let library = device.makeDefaultLibrary() else {
            fatalError("Failed to load default Metal shader library")
        }

        let bgDesc = MTLRenderPipelineDescriptor()
        bgDesc.vertexFunction = library.makeFunction(name: "bgVertex")
        bgDesc.fragmentFunction = library.makeFunction(name: "bgFragment")
        bgDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        bgDesc.colorAttachments[0].isBlendingEnabled = true
        bgDesc.colorAttachments[0].rgbBlendOperation = .add
        bgDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        bgDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        bgDesc.colorAttachments[0].alphaBlendOperation = .add
        bgDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        bgDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        let glyphDesc = MTLRenderPipelineDescriptor()
        glyphDesc.vertexFunction = library.makeFunction(name: "glyphVertex")
        glyphDesc.fragmentFunction = library.makeFunction(name: "glyphFragment")
        glyphDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        glyphDesc.colorAttachments[0].isBlendingEnabled = true
        glyphDesc.colorAttachments[0].rgbBlendOperation = .add
        glyphDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        glyphDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        glyphDesc.colorAttachments[0].alphaBlendOperation = .add
        glyphDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        glyphDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        do {
            self.bgPipeline = try device.makeRenderPipelineState(descriptor: bgDesc)
            self.glyphPipeline = try device.makeRenderPipelineState(descriptor: glyphDesc)
        } catch {
            fatalError("Failed to build Metal render pipelines: \(error)")
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        self.sampler = device.makeSamplerState(descriptor: sampDesc)!

        let scale = max(view.contentScaleFactor, UIScreen.main.scale)
        self.atlas = GlyphAtlas(device: device, pointSize: pointSize, contentScale: scale)
        super.init()
    }

    var currentPointSize: CGFloat {
        atlas.pointSize
    }

    var cellSizePx: SIMD2<Float> {
        SIMD2<Float>(Float(atlas.cellPixelWidth), Float(atlas.cellPixelHeight))
    }

    var currentMouseReporting: Bool {
        currentGrid?.mouseReporting ?? false
    }

    func link(atCol col: UInt16, row: UInt16) -> String? {
        guard let grid = currentGrid else { return nil }
        return grid.links.first { $0.row == row && col >= $0.startCol && col <= $0.endCol }?.uri
    }

    func cellCoordinate(for pointInView: CGPoint, in view: UIView) -> (col: UInt16, row: UInt16)? {
        guard let grid = currentGrid, grid.cols > 0, grid.rows > 0 else { return nil }
        let scale = Float(max(view.contentScaleFactor, UIScreen.main.scale))
        let px = SIMD2<Float>(Float(pointInView.x) * scale, Float(pointInView.y) * scale)
        let denomX = max(1.0, cellSizePx.x)
        let denomY = max(1.0, cellSizePx.y)
        let rawCol = Int(floor(px.x / denomX))
        let rawRow = Int(floor(px.y / denomY))
        let col = UInt16(max(0, min(Int(grid.cols) - 1, rawCol)))
        let row = UInt16(max(0, min(Int(grid.rows) - 1, rawRow)))
        return (col, row)
    }

    func updatePointSize(_ newPointSize: CGFloat, in view: MTKView) {
        let clamped = max(8.0, min(22.0, newPointSize))
        guard abs(clamped - atlas.pointSize) >= 0.25 else { return }
        let scale = max(view.contentScaleFactor, UIScreen.main.scale)
        atlas = GlyphAtlas(device: device, pointSize: clamped, contentScale: scale)
        needsRedraw = true
        if let grid = currentGrid {
            rebuildInstances(from: grid)
        }
        let sz = view.drawableSize
        if sz.width > 0, sz.height > 0 {
            scheduleGeometryUpdate(for: sz, immediate: true)
        }
    }

    func setSuspendResize(_ suspended: Bool) {
        applyResizeAction(resizeCoordinator.setSuspended(suspended, now: CACurrentMediaTime()))
    }

    func handleDrawableSizeChange(_ size: CGSize, immediate: Bool = false) {
        guard size.width > 0, size.height > 0 else { return }
        if size != lastDrawableSize {
            lastDrawableSize = size
            needsRedraw = true
        }
        scheduleGeometryUpdate(for: size, immediate: immediate)
    }

    private func gridSize(for drawableSize: CGSize) -> TerminalGridSize? {
        TerminalGridSize.clamped(
            viewportWidthPx: Double(drawableSize.width),
            viewportHeightPx: Double(drawableSize.height),
            cellWidthPx: atlas.cellPixelWidth,
            cellHeightPx: atlas.cellPixelHeight
        )
    }

    private func scheduleGeometryUpdate(for size: CGSize, immediate: Bool) {
        guard let target = gridSize(for: size) else { return }
        let action = resizeCoordinator.noteViewport(
            target,
            immediate: immediate,
            now: CACurrentMediaTime()
        )
        applyResizeAction(action)
    }

    private func applyResizeAction(_ action: TerminalResizeCoordinator.Action) {
        switch action {
        case .none:
            break
        case .cancelPending:
            pendingResizeWorkItem?.cancel()
            pendingResizeWorkItem = nil
        case .emitNow(let target):
            pendingResizeWorkItem?.cancel()
            pendingResizeWorkItem = nil
            onGridGeometryChanged?(target.cols, target.rows)
        case .schedule(let generation, let delaySeconds):
            pendingResizeWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingResizeWorkItem = nil
                    if let target = self.resizeCoordinator.fireScheduled(
                        generation: generation,
                        now: CACurrentMediaTime()
                    ) {
                        self.onGridGeometryChanged?(target.cols, target.rows)
                    }
                }
            }
            pendingResizeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds, execute: work)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        handleDrawableSizeChange(size, immediate: false)
    }

    func draw(in view: MTKView) {
        let scale = max(view.contentScaleFactor, UIScreen.main.scale)
        let expectedDrawable = CGSize(
            width: floor(view.bounds.width * scale),
            height: floor(view.bounds.height * scale)
        )
        if expectedDrawable.width > 0, expectedDrawable.height > 0, view.drawableSize != expectedDrawable {
            view.drawableSize = expectedDrawable
        }
        let sz = view.drawableSize
        if sz.width > 0, sz.height > 0, sz != lastDrawableSize {
            handleDrawableSizeChange(sz, immediate: false)
        }

        if let next = pollGrid?(lastGeneration) {
            lastGeneration = next.generation
            currentGrid = next
            rebuildInstances(from: next)
            needsRedraw = true
        } else if cursorHeldInGrace,
                  let hiddenAt = cursorHiddenSince,
                  CACurrentMediaTime() - hiddenAt >= cursorHideGraceSeconds,
                  let grid = currentGrid {
            cursorHeldInGrace = false
            rebuildInstances(from: grid)
            needsRedraw = true
        }

        if let grid = currentGrid, let viewport = gridSize(for: sz) {
            let rendered = TerminalGridSize(cols: grid.cols, rows: grid.rows)
            if let target = resizeCoordinator.reconcile(
                grid: rendered,
                viewport: viewport,
                fitEnabled: fitEnabled,
                now: CACurrentMediaTime()
            ) {
                onGridGeometryChanged?(target.cols, target.rows)
            }
        }

        guard needsRedraw else { return }

        guard let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }
        passDesc.colorAttachments[0].clearColor = clearColor
        passDesc.colorAttachments[0].loadAction = .clear

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        let vpW = max(1.0, Float(view.drawableSize.width))
        let vpH = max(1.0, Float(view.drawableSize.height))
        var uniforms = ShaderUniforms(
            viewportPx: SIMD2<Float>(vpW, vpH),
            cellPx: cellSizePx,
            scrollOffsetPx: .zero,
            scale: 1.0,
            invAtlasSize: atlas.invAtlasSize
        )

        if let bgBuffer = bgBuffers[activeBufferSlot], bgInstanceCount > 0 {
            encoder.setRenderPipelineState(bgPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
            encoder.setVertexBuffer(bgBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: bgInstanceCount
            )
        }

        if let glyphBuffer = glyphBuffers[activeBufferSlot], glyphInstanceCount > 0 {
            encoder.setRenderPipelineState(glyphPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
            encoder.setFragmentTexture(atlas.texture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.setVertexBuffer(glyphBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: glyphInstanceCount
            )
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
        needsRedraw = false
    }

    private func rebuildInstances(from grid: GridBuffer) {
        let now = CACurrentMediaTime()
        var effectiveCursor: (col: UInt16, row: UInt16)?
        if grid.cursorVisible {
            let pos = (col: grid.cursorCol, row: grid.cursorRow)
            lastVisibleCursor = (pos.col, pos.row, grid.cols, grid.rows)
            cursorHiddenSince = nil
            cursorHeldInGrace = false
            effectiveCursor = pos
        } else if let prev = lastVisibleCursor, prev.cols == grid.cols, prev.rows == grid.rows {
            let hiddenAt = cursorHiddenSince ?? now
            cursorHiddenSince = hiddenAt
            if now - hiddenAt < cursorHideGraceSeconds {
                cursorHeldInGrace = true
                effectiveCursor = (prev.col, prev.row)
            } else {
                cursorHeldInGrace = false
            }
        } else {
            cursorHiddenSince = nil
            cursorHeldInGrace = false
        }

        let resetBefore = atlas.resetCount
        var resolvedBgRgba = GridInstanceBuilder.build(
            cols: Int(grid.cols),
            rows: Int(grid.rows),
            defaultFgRgba: grid.defaultFgRgba,
            defaultBgRgba: grid.defaultBgRgba,
            cursorVisible: effectiveCursor != nil,
            cursorCol: effectiveCursor?.col ?? 0,
            cursorRow: effectiveCursor?.row ?? 0,
            cellsPacked: grid.cellsPacked,
            textUtf8: grid.textUtf8,
            isDarkMode: isDarkMode,
            atlas: atlas,
            bgInstances: &bgInstances,
            glyphInstances: &glyphInstances
        )
        if atlas.resetCount != resetBefore {
            resolvedBgRgba = GridInstanceBuilder.build(
                cols: Int(grid.cols),
                rows: Int(grid.rows),
                defaultFgRgba: grid.defaultFgRgba,
                defaultBgRgba: grid.defaultBgRgba,
                cursorVisible: effectiveCursor != nil,
                cursorCol: effectiveCursor?.col ?? 0,
                cursorRow: effectiveCursor?.row ?? 0,
                cellsPacked: grid.cellsPacked,
                textUtf8: grid.textUtf8,
                isDarkMode: isDarkMode,
                atlas: atlas,
                bgInstances: &bgInstances,
                glyphInstances: &glyphInstances
            )
        }
        clearColor = clearColorFromRgba(resolvedBgRgba)

        activeBufferSlot = (activeBufferSlot + 1) % bufferSlotCount
        let slot = activeBufferSlot

        bgInstanceCount = bgInstances.count
        if bgInstanceCount > 0 {
            let byteLen = bgInstanceCount * MemoryLayout<BgInstance>.stride
            if let existing = bgBuffers[slot], existing.length >= byteLen {
                bgInstances.withUnsafeBytes { raw in
                    if let ptr = raw.baseAddress {
                        memcpy(existing.contents(), ptr, byteLen)
                    }
                }
            } else {
                let allocLen = max(byteLen, 1024)
                bgBuffers[slot] = device.makeBuffer(length: allocLen, options: .storageModeShared)
                if let buf = bgBuffers[slot] {
                    bgInstances.withUnsafeBytes { raw in
                        if let ptr = raw.baseAddress {
                            memcpy(buf.contents(), ptr, byteLen)
                        }
                    }
                }
            }
        } else {
            bgBuffers[slot] = nil
        }

        glyphInstanceCount = glyphInstances.count
        if glyphInstanceCount > 0 {
            let byteLen = glyphInstanceCount * MemoryLayout<GlyphInstance>.stride
            if let existing = glyphBuffers[slot], existing.length >= byteLen {
                glyphInstances.withUnsafeBytes { raw in
                    if let ptr = raw.baseAddress {
                        memcpy(existing.contents(), ptr, byteLen)
                    }
                }
            } else {
                let allocLen = max(byteLen, 4096)
                glyphBuffers[slot] = device.makeBuffer(length: allocLen, options: .storageModeShared)
                if let buf = glyphBuffers[slot] {
                    glyphInstances.withUnsafeBytes { raw in
                        if let ptr = raw.baseAddress {
                            memcpy(buf.contents(), ptr, byteLen)
                        }
                    }
                }
            }
        } else {
            glyphBuffers[slot] = nil
        }
    }
}

/// SwiftUI bridge hosting the Metal terminal view with dynamic resize, touch scrollback,
/// and pinch-to-resize font scaling.
struct MetalTerminalView: UIViewRepresentable {
    let pointSize: CGFloat
    let isDarkMode: Bool
    var fitEnabled: Bool = true
    var suspendResize: Bool = false
    let pollGrid: (UInt64) -> GridBuffer?
    let onGridGeometryChanged: ((UInt16, UInt16) -> Void)?
    var onFontSizeChanged: ((CGFloat) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onTapLink: ((String) -> Void)? = nil
    var onCopyLink: ((String) -> Void)? = nil
    var onTapCell: ((UInt16, UInt16, Bool) -> Void)? = nil
    var onTwoFingerTapCell: ((UInt16, UInt16, Bool) -> Void)? = nil
    var onTrackpadStep: ((TrackpadDirection) -> Void)? = nil
    var onTrackpadHUD: ((String?) -> Void)? = nil
    var onPaste: (() -> Void)? = nil
    var onPasteImage: (() -> Void)? = nil
    var onOpenCopySheet: (() -> Void)? = nil
    var onCopyScreen: (() -> Void)? = nil
    var onOpenEditor: (() -> Void)? = nil
    var onScrollLines: ((Int32, UInt16?, UInt16?) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> ResizeNotifyingMTKView {
        let view = ResizeNotifyingMTKView()
        let renderer = MetalTerminalRenderer(view: view, pointSize: pointSize)
        renderer.updateAppearance(isDark: isDarkMode)
        renderer.fitEnabled = fitEnabled
        renderer.setSuspendResize(suspendResize)
        renderer.pollGrid = pollGrid
        renderer.onGridGeometryChanged = onGridGeometryChanged
        view.delegate = renderer
        view.onLayoutDrawableSize = { [weak renderer] size in
            renderer?.handleDrawableSizeChange(size, immediate: false)
        }
        context.coordinator.renderer = renderer
        context.coordinator.onFontSizeChanged = onFontSizeChanged
        context.coordinator.onTap = onTap
        context.coordinator.onTapLink = onTapLink
        context.coordinator.onCopyLink = onCopyLink
        context.coordinator.onTapCell = onTapCell
        context.coordinator.onTwoFingerTapCell = onTwoFingerTapCell
        context.coordinator.onTrackpadStep = onTrackpadStep
        context.coordinator.onTrackpadHUD = onTrackpadHUD
        context.coordinator.onPaste = onPaste
        context.coordinator.onPasteImage = onPasteImage
        context.coordinator.onOpenCopySheet = onOpenCopySheet
        context.coordinator.onCopyScreen = onCopyScreen
        context.coordinator.onOpenEditor = onOpenEditor
        context.coordinator.onScrollLines = onScrollLines

        let editMenu = UIEditMenuInteraction(delegate: context.coordinator)
        view.addInteraction(editMenu)
        context.coordinator.editMenuInteraction = editMenu

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        let twoFingerTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.cancelsTouchesInView = false
        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.38
        longPress.allowableMovement = 10
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator
        tap.require(toFail: longPress)

        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(twoFingerTap)
        view.addGestureRecognizer(longPress)
        context.coordinator.panGesture = pan
        context.coordinator.longPressGesture = longPress
        return view
    }

    func updateUIView(_ uiView: ResizeNotifyingMTKView, context: Context) {
        guard let renderer = context.coordinator.renderer else { return }
        renderer.pollGrid = pollGrid
        renderer.onGridGeometryChanged = onGridGeometryChanged
        renderer.fitEnabled = fitEnabled
        renderer.setSuspendResize(suspendResize)
        renderer.updateAppearance(isDark: isDarkMode)
        context.coordinator.onFontSizeChanged = onFontSizeChanged
        context.coordinator.onTap = onTap
        context.coordinator.onTapLink = onTapLink
        context.coordinator.onCopyLink = onCopyLink
        context.coordinator.onTapCell = onTapCell
        context.coordinator.onTwoFingerTapCell = onTwoFingerTapCell
        context.coordinator.onTrackpadStep = onTrackpadStep
        context.coordinator.onTrackpadHUD = onTrackpadHUD
        context.coordinator.onPaste = onPaste
        context.coordinator.onPasteImage = onPasteImage
        context.coordinator.onOpenCopySheet = onOpenCopySheet
        context.coordinator.onCopyScreen = onCopyScreen
        context.coordinator.onOpenEditor = onOpenEditor
        context.coordinator.onScrollLines = onScrollLines
        renderer.updatePointSize(pointSize, in: uiView)
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, @preconcurrency UIEditMenuInteractionDelegate {
        var renderer: MetalTerminalRenderer?
        var panGesture: UIPanGestureRecognizer?
        var longPressGesture: UILongPressGestureRecognizer?
        var editMenuInteraction: UIEditMenuInteraction?
        var onFontSizeChanged: ((CGFloat) -> Void)?
        var onTap: (() -> Void)?
        var onTapLink: ((String) -> Void)?
        var onCopyLink: ((String) -> Void)?
        var onTapCell: ((UInt16, UInt16, Bool) -> Void)?
        var onTwoFingerTapCell: ((UInt16, UInt16, Bool) -> Void)?
        var onTrackpadStep: ((TrackpadDirection) -> Void)?
        var onTrackpadHUD: ((String?) -> Void)?
        var onPaste: (() -> Void)?
        var onPasteImage: (() -> Void)?
        var onOpenCopySheet: (() -> Void)?
        var onCopyScreen: (() -> Void)?
        var onOpenEditor: (() -> Void)?
        var onScrollLines: ((Int32, UInt16?, UInt16?) -> Void)?
        private var scrollAccumulatedY: CGFloat = 0
        private var scrollAnchorCell: (UInt16, UInt16)?
        private var pinchStartFontSize: CGFloat = 13.0
        private var lastEmittedFontSize: CGFloat = 13.0

        private var longPressOrigin: CGPoint = .zero
        private var longPressLinkUri: String?
        private var longPressDidDrag: Bool = false
        private var activeGearState: TrackpadGearState?
        nonisolated(unsafe) private var trackpadTimer: Timer?
        private let impactHaptic = UIImpactFeedbackGenerator(style: .medium)
        private let selectionHaptic = UISelectionFeedbackGenerator()
        private var lastTrackpadHapticTime: CFTimeInterval = 0

        deinit {
            trackpadTimer?.invalidate()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            editMenuInteraction?.dismissMenu()
            if let renderer, let view = gr.view,
               let (col, row) = renderer.cellCoordinate(for: gr.location(in: view), in: view) {
                if let uri = renderer.link(atCol: col, row: row) {
                    onTapLink?(uri)
                    return
                }
                onTap?()
                onTapCell?(col, row, renderer.currentMouseReporting)
            } else {
                onTap?()
            }
        }

        @objc func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let renderer, let view = gr.view else { return }
            if let (col, row) = renderer.cellCoordinate(for: gr.location(in: view), in: view) {
                onTwoFingerTapCell?(col, row, renderer.currentMouseReporting)
            }
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began:
                stopTrackpadTimer()
                editMenuInteraction?.dismissMenu()
                longPressOrigin = gr.location(in: view)
                longPressDidDrag = false
                activeGearState = nil
                if let renderer,
                   let (col, row) = renderer.cellCoordinate(for: longPressOrigin, in: view) {
                    longPressLinkUri = renderer.link(atCol: col, row: row)
                } else {
                    longPressLinkUri = nil
                }
                impactHaptic.impactOccurred()
                selectionHaptic.prepare()

            case .changed:
                let current = gr.location(in: view)
                let dx = Double(current.x - longPressOrigin.x)
                let dy = Double(current.y - longPressOrigin.y)
                if let nextGear = TrackpadGestureModel.evaluate(dx: dx, dy: dy) {
                    let enteredDrag = !longPressDidDrag
                    let changedDirection = activeGearState?.direction != nextGear.direction
                    if enteredDrag {
                        longPressDidDrag = true
                    }
                    if enteredDrag || changedDirection {
                        emitTrackpadStep(nextGear.direction)
                    }
                    if activeGearState != nextGear {
                        activeGearState = nextGear
                        onTrackpadHUD?(nextGear.hudLabel)
                        startTrackpadTimer(for: nextGear)
                    }
                } else {
                    stopTrackpadTimer()
                    activeGearState = nil
                    if longPressDidDrag {
                        onTrackpadHUD?("Trackpad")
                    }
                }

            case .ended:
                let didDrag = longPressDidDrag
                stopTrackpadTimer()
                activeGearState = nil
                longPressDidDrag = false
                onTrackpadHUD?(nil)
                if !didDrag {
                    let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: longPressOrigin)
                    editMenuInteraction?.presentEditMenu(with: config)
                }

            case .cancelled, .failed:
                stopTrackpadTimer()
                activeGearState = nil
                longPressDidDrag = false
                onTrackpadHUD?(nil)

            default:
                break
            }
        }

        private func startTrackpadTimer(for gear: TrackpadGearState) {
            stopTrackpadTimer()
            let direction = gear.direction
            trackpadTimer = Timer.scheduledTimer(withTimeInterval: gear.intervalSeconds, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.emitTrackpadStep(direction)
                }
            }
        }

        private func stopTrackpadTimer() {
            trackpadTimer?.invalidate()
            trackpadTimer = nil
        }

        private func emitTrackpadStep(_ direction: TrackpadDirection) {
            onTrackpadStep?(direction)
            let now = CACurrentMediaTime()
            if now - lastTrackpadHapticTime >= 0.06 {
                lastTrackpadHapticTime = now
                selectionHaptic.selectionChanged()
            }
        }

        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            var actions: [UIAction] = []
            if let uri = longPressLinkUri {
                switch TerminalLinkAction.classify(uri) {
                case .remoteImagePath:
                    actions.append(UIAction(title: "Preview Image", image: UIImage(systemName: "photo")) { [weak self] _ in
                        self?.onTapLink?(uri)
                    })
                    actions.append(UIAction(title: "Copy Path", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                        self?.onCopyLink?(uri)
                    })
                case .remoteImageURL:
                    actions.append(UIAction(title: "Preview Image", image: UIImage(systemName: "photo")) { [weak self] _ in
                        self?.onTapLink?(uri)
                    })
                    actions.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { [weak self] _ in
                        self?.onCopyLink?(uri)
                    })
                default:
                    actions.append(UIAction(title: "Open Link", image: UIImage(systemName: "safari")) { [weak self] _ in
                        self?.onTapLink?(uri)
                    })
                    actions.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { [weak self] _ in
                        self?.onCopyLink?(uri)
                    })
                }
            }
            if UIPasteboard.general.hasStrings {
                actions.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                    self?.onPaste?()
                })
            }
            if UIPasteboard.general.hasImages {
                actions.append(UIAction(title: "Paste Image", image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
                    self?.onPasteImage?()
                })
            }
            actions.append(UIAction(title: "Select & Copy", image: UIImage(systemName: "text.viewfinder")) { [weak self] _ in
                self?.onOpenCopySheet?()
            })
            actions.append(UIAction(title: "Copy Screen", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.onCopyScreen?()
            })
            actions.append(UIAction(title: "$EDITOR", image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
                self?.onOpenEditor?()
            })
            return UIMenu(children: actions)
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let renderer, let view = gr.view else { return }

            let cellPts = max(12.0, CGFloat(renderer.cellSizePx.y) / max(1.0, view.contentScaleFactor))
            let stepPts = cellPts * 1.5

            switch gr.state {
            case .began:
                scrollAccumulatedY = 0
                scrollAnchorCell = renderer.cellCoordinate(for: gr.location(in: view), in: view)
            case .changed:
                let cell = scrollAnchorCell ?? renderer.cellCoordinate(for: gr.location(in: view), in: view)
                if scrollAnchorCell == nil {
                    scrollAnchorCell = cell
                }
                let deltaY = gr.translation(in: view).y
                gr.setTranslation(.zero, in: view)
                scrollAccumulatedY += deltaY
                let steps = Int(scrollAccumulatedY / stepPts)
                if steps != 0 {
                    scrollAccumulatedY -= CGFloat(steps) * stepPts
                    onScrollLines?(Int32(steps * 3), cell?.0, cell?.1)
                }
            case .ended:
                let cell = scrollAnchorCell ?? renderer.cellCoordinate(for: gr.location(in: view), in: view)
                let vy = gr.velocity(in: view).y
                if abs(vy) > 650 {
                    let extraTicks = max(-10, min(10, Int((vy / 350.0).rounded())))
                    if extraTicks != 0 {
                        onScrollLines?(Int32(extraTicks * 3), cell?.0, cell?.1)
                    }
                }
                scrollAccumulatedY = 0
                scrollAnchorCell = nil
            default:
                scrollAccumulatedY = 0
                scrollAnchorCell = nil
            }
        }

        @objc func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let renderer else { return }
            if gr.state == .began {
                pinchStartFontSize = renderer.currentPointSize
                lastEmittedFontSize = pinchStartFontSize
            }
            let raw = max(8.0, min(22.0, pinchStartFontSize * gr.scale))
            let stepped = (raw * 2.0).rounded() / 2.0
            if abs(stepped - lastEmittedFontSize) >= 0.5 || gr.state == .ended {
                lastEmittedFontSize = stepped
                onFontSizeChanged?(stepped)
            }
        }
    }
}

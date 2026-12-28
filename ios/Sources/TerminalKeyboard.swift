import SwiftUI
import UIKit

private enum KeyboardBarPalette {
    static let barBackground = Color(.secondarySystemBackground)
    static let keycapFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .tertiarySystemBackground : .systemBackground
    })
    static let keycapPressed = Color(.systemFill)
    static let separator = Color(.separator)
}

private struct KeyboardKeycapButtonStyle: ButtonStyle {
    var activeFill: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if let activeFill {
            configuration.isPressed ? activeFill.opacity(0.82) : activeFill
        } else {
            configuration.isPressed ? KeyboardBarPalette.keycapPressed : KeyboardBarPalette.keycapFill
        }

        configuration.label
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 0.5, y: 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Stock-styled terminal accessory bar sitting directly above the iOS keyboard:
/// - Pinned left: ESC, TAB, sticky CTRL, sticky ALT
/// - Scrollable center: arrows (with shadow-buffer sync), signals, shell symbols, HOME/END/PGUP/PGDN
/// - Pinned right: Vertical Tabs, $EDITOR scratchpad, Paste, Keyboard toggle
struct TerminalKeyboardBar: View {
    @Binding var ctrlActive: Bool
    @Binding var altActive: Bool
    let keyboardActive: Bool
    var hasTabBell: Bool = false
    let onSpecial: (FfiSpecialKey, UInt8) -> Void
    let onSendChar: (String, UInt8) -> Void
    let onSendText: (String) -> Void
    let onOpenTabs: () -> Void
    let onOpenEditor: () -> Void
    let onPasteClipboard: () -> Void
    let onToggleKeyboard: () -> Void

    private static let shellSymbols: [String] = [
        "/", "-", "|", "~", "$", "_", ";", ":", "=",
        "\"", "'", "`", "{", "}", "[", "]", "\\", "&", ">", "<", "*", "?"
    ]

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 3) {
                HStack(spacing: 3) {
                    keyButton("ESC") {
                        ZjmHaptics.light()
                        onSpecial(.esc, currentModMaskAndReset())
                    }
                    keyButton("TAB") {
                        ZjmHaptics.light()
                        onSpecial(.tab, currentModMaskAndReset())
                    }
                    keyButton("CTRL", activeFill: ctrlActive ? .accentColor : nil) {
                        ZjmHaptics.medium()
                        ctrlActive.toggle()
                    }
                    keyButton("ALT", activeFill: altActive ? .orange : nil) {
                        ZjmHaptics.medium()
                        altActive.toggle()
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 4)

                ZStack {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            repeatingKeyButton("←") {
                                ZjmHaptics.light()
                                onSpecial(.left, currentModMaskAndReset())
                            }
                            repeatingKeyButton("↓") {
                                ZjmHaptics.light()
                                onSpecial(.down, currentModMaskAndReset())
                            }
                            repeatingKeyButton("↑") {
                                ZjmHaptics.light()
                                onSpecial(.up, currentModMaskAndReset())
                            }
                            repeatingKeyButton("→") {
                                ZjmHaptics.light()
                                onSpecial(.right, currentModMaskAndReset())
                            }

                            barDivider

                            keyButton("^C") { ZjmHaptics.light(); onSendChar("c", 1) }
                            keyButton("^D") { ZjmHaptics.light(); onSendChar("d", 1) }
                            keyButton("^Z") { ZjmHaptics.light(); onSendChar("z", 1) }
                            keyButton("^L") { ZjmHaptics.light(); onSendChar("l", 1) }
                            keyButton("^R") { ZjmHaptics.light(); onSendChar("r", 1) }

                            barDivider

                            ForEach(Self.shellSymbols, id: \.self) { sym in
                                keyButton(sym, minWidth: 30) {
                                    ZjmHaptics.light()
                                    let mask = currentModMaskAndReset()
                                    if mask == 0 {
                                        onSendText(sym)
                                    } else {
                                        onSendChar(sym, mask)
                                    }
                                }
                            }

                            barDivider

                            keyButton("HOME") { ZjmHaptics.light(); onSpecial(.home, currentModMaskAndReset()) }
                            keyButton("END") { ZjmHaptics.light(); onSpecial(.end, currentModMaskAndReset()) }
                            repeatingKeyButton("PGUP") { ZjmHaptics.light(); onSpecial(.pageUp, currentModMaskAndReset()) }
                            repeatingKeyButton("PGDN") { ZjmHaptics.light(); onSpecial(.pageDown, currentModMaskAndReset()) }
                        }
                        .padding(.horizontal, 6)
                    }

                    HStack(spacing: 0) {
                        LinearGradient(
                            colors: [KeyboardBarPalette.barBackground, KeyboardBarPalette.barBackground.opacity(0)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 8)
                        Spacer()
                        LinearGradient(
                            colors: [KeyboardBarPalette.barBackground.opacity(0), KeyboardBarPalette.barBackground],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 8)
                    }
                    .allowsHitTesting(false)
                }
                .frame(height: 32)

                HStack(spacing: 3) {
                    Button {
                        ZjmHaptics.light()
                        onOpenTabs()
                    } label: {
                        Image(systemName: "square.on.square")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .overlay(alignment: .topTrailing) {
                                if hasTabBell {
                                    Circle()
                                        .fill(.orange)
                                        .frame(width: 6, height: 6)
                                        .offset(x: 3, y: -3)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(KeyboardKeycapButtonStyle())
                    .accessibilityLabel("Tabs and Panes")

                    Button {
                        ZjmHaptics.light()
                        onOpenEditor()
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(KeyboardKeycapButtonStyle())
                    .accessibilityLabel("Open Stdin Editor")

                    Button {
                        ZjmHaptics.light()
                        onPasteClipboard()
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(KeyboardKeycapButtonStyle())
                    .accessibilityLabel("Paste Clipboard")

                    Button {
                        ZjmHaptics.light()
                        onToggleKeyboard()
                    } label: {
                        Image(systemName: keyboardActive ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(keyboardActive ? Color.primary : Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(KeyboardKeycapButtonStyle())
                    .accessibilityLabel(keyboardActive ? "Hide Keyboard" : "Show Keyboard")
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 4)
            }
            .frame(height: 44)
            .background(KeyboardBarPalette.barBackground)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var barDivider: some View {
        Rectangle()
            .fill(KeyboardBarPalette.separator)
            .frame(width: 0.5, height: 18)
            .padding(.horizontal, 1)
    }

    private func currentModMaskAndReset() -> UInt8 {
        var mask: UInt8 = 0
        if ctrlActive {
            mask |= 1
            ctrlActive = false
        }
        if altActive {
            mask |= 2
            altActive = false
        }
        return mask
    }

    private func keyButton(
        _ title: String,
        activeFill: Color? = nil,
        minWidth: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(activeFill != nil ? Color.white : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: minWidth)
                .padding(.horizontal, minWidth == nil ? 5.5 : 4)
                .padding(.vertical, 6)
        }
        .buttonStyle(KeyboardKeycapButtonStyle(activeFill: activeFill))
    }

    private func repeatingKeyButton(
        _ title: String,
        minWidth: CGFloat? = nil,
        action: @escaping () -> Void
    ) -> some View {
        RepeatingKeycapButton(title: title, minWidth: minWidth, action: action)
    }
}

private struct RepeatingKeycapButton: View {
    let title: String
    var minWidth: CGFloat? = nil
    let action: () -> Void

    @State private var didRepeat = false

    var body: some View {
        Button {
            if didRepeat {
                didRepeat = false
            } else {
                action()
            }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: minWidth)
                .padding(.horizontal, minWidth == nil ? 5.5 : 4)
                .padding(.vertical, 6)
        }
        .buttonStyle(RepeatingKeycapStyle(didRepeat: $didRepeat, onRepeat: action))
    }
}

private struct RepeatingKeycapStyle: ButtonStyle {
    @Binding var didRepeat: Bool
    let onRepeat: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        RepeatingKeycapBody(
            configuration: configuration,
            didRepeat: $didRepeat,
            onRepeat: onRepeat
        )
    }
}

private struct RepeatingKeycapBody: View {
    let configuration: ButtonStyle.Configuration
    @Binding var didRepeat: Bool
    let onRepeat: () -> Void

    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        let fill = configuration.isPressed ? KeyboardBarPalette.keycapPressed : KeyboardBarPalette.keycapFill

        configuration.label
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 0.5, y: 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                repeatTask?.cancel()
                repeatTask = nil
                guard pressed else { return }
                didRepeat = false
                repeatTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    while !Task.isCancelled {
                        didRepeat = true
                        onRepeat()
                        try? await Task.sleep(nanoseconds: 65_000_000)
                    }
                }
            }
            .onDisappear {
                repeatTask?.cancel()
                repeatTask = nil
            }
    }
}

@MainActor
final class TerminalInputController: ObservableObject {
    let buffer = TerminalTextBuffer()
    weak var activeView: NativeTerminalTextInputView?

    func resetShadowBuffer() {
        activeView?.syncInputDelegateChange {
            self.buffer.reset()
        }
    }

    func recordExternalText(_ text: String, emit: ([TerminalInputOp]) -> Void) {
        activeView?.syncInputDelegateChange {
            let ops = self.buffer.insertText(text)
            emit(ops)
        }
    }

    func recordExternalPaste(_ pasted: String, emit: ([TerminalInputOp]) -> Void) {
        activeView?.syncInputDelegateChange {
            let ops = self.buffer.handlePaste(pasted)
            emit(ops)
        }
    }

    func recordArrowLeft(emit: ([TerminalInputOp]) -> Void) {
        activeView?.syncInputDelegateChange {
            let ops = self.buffer.handleArrowLeft()
            emit(ops)
        }
    }

    func recordArrowRight(emit: ([TerminalInputOp]) -> Void) {
        activeView?.syncInputDelegateChange {
            let ops = self.buffer.handleArrowRight()
            emit(ops)
        }
    }
}

struct TerminalKeyInput: UIViewRepresentable {
    @Binding var isFirstResponder: Bool
    @Binding var ctrlActive: Bool
    @Binding var altActive: Bool
    var autocorrectEnabled: Bool = true
    let controller: TerminalInputController
    let onOps: ([TerminalInputOp]) -> Void
    let onSpecial: (FfiSpecialKey, UInt8) -> Void
    var onPasteImage: (() -> Void)? = nil
    var onTrackpadHUD: ((String?) -> Void)? = nil

    func makeUIView(context: Context) -> NativeTerminalTextInputView {
        controller.buffer.doubleSpacePeriodEnabled = false
        let view = NativeTerminalTextInputView(buffer: controller.buffer)
        view.coordinator = context.coordinator
        controller.activeView = view
        applyTraits(to: view)
        return view
    }

    func updateUIView(_ uiView: NativeTerminalTextInputView, context: Context) {
        context.coordinator.parent = self
        controller.activeView = uiView
        controller.buffer.doubleSpacePeriodEnabled = false

        let traitsChanged = applyTraits(to: uiView)
        if traitsChanged && uiView.isFirstResponder {
            uiView.reloadInputViews()
        }

        if isFirstResponder && !uiView.isFirstResponder && uiView.window != nil {
            DispatchQueue.main.async {
                if uiView.window != nil && !uiView.isFirstResponder {
                    _ = uiView.becomeFirstResponder()
                }
            }
        } else if !isFirstResponder && uiView.isFirstResponder {
            DispatchQueue.main.async {
                if uiView.isFirstResponder {
                    _ = uiView.resignFirstResponder()
                }
            }
        }
    }

    @discardableResult
    private func applyTraits(to view: NativeTerminalTextInputView) -> Bool {
        let targetAutocorrect: UITextAutocorrectionType = autocorrectEnabled ? .yes : .no
        let targetSpell: UITextSpellCheckingType = autocorrectEnabled ? .yes : .no
        if view.autocorrectionType != targetAutocorrect || view.spellCheckingType != targetSpell {
            view.autocorrectionType = targetAutocorrect
            view.spellCheckingType = targetSpell
            return true
        }
        return false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator {
        var parent: TerminalKeyInput

        init(parent: TerminalKeyInput) {
            self.parent = parent
        }

        func peekModifiers() -> UInt8 {
            var mask: UInt8 = 0
            if parent.ctrlActive { mask |= 1 }
            if parent.altActive { mask |= 2 }
            return mask
        }

        func consumeModifiers() -> UInt8 {
            var mask: UInt8 = 0
            if parent.ctrlActive {
                mask |= 1
                parent.ctrlActive = false
            }
            if parent.altActive {
                mask |= 2
                parent.altActive = false
            }
            return mask
        }

        func emit(_ ops: [TerminalInputOp]) {
            guard !ops.isEmpty else { return }
            parent.onOps(ops)
        }

        func handlePasteImage() {
            parent.onPasteImage?()
        }

        func handleFloatingCursorState(_ active: Bool) {
            parent.onTrackpadHUD?(active ? "Trackpad" : nil)
        }

        func handleTrackpadStep(_ direction: TrackpadDirection) {
            let buf = parent.controller.buffer
            switch direction {
            case .left:
                emit(buf.handleArrowLeft())
            case .right:
                emit(buf.handleArrowRight())
            case .up:
                buf.reset()
                parent.onSpecial(.up, 0)
            case .down:
                buf.reset()
                parent.onSpecial(.down, 0)
            }
            parent.onTrackpadHUD?(direction.glyph)
        }

        func handleResigned() {
            if parent.isFirstResponder {
                DispatchQueue.main.async {
                    self.parent.isFirstResponder = false
                }
            }
        }

        func handleHardwarePress(_ press: UIPress) -> Bool {
            guard let key = press.key else { return false }
            let flags = key.modifierFlags
            var modMask = peekModifiers()
            if flags.contains(.control) { modMask |= 1 }
            if flags.contains(.alternate) { modMask |= 2 }
            if flags.contains(.shift) { modMask |= 4 }

            if flags.contains(.command) {
                if key.charactersIgnoringModifiers.lowercased() == "v" {
                    _ = consumeModifiers()
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        parent.controller.recordExternalPaste(pasted) { self.emit($0) }
                        return true
                    }
                    if UIPasteboard.general.hasImages {
                        handlePasteImage()
                        return true
                    }
                }
                return false
            }

            switch key.keyCode {
            case .keyboardEscape:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.esc, modMask)
                return true
            case .keyboardTab:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.tab, modMask)
                return true
            case .keyboardUpArrow:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.up, modMask)
                return true
            case .keyboardDownArrow:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.down, modMask)
                return true
            case .keyboardLeftArrow:
                _ = consumeModifiers()
                if modMask == 0 {
                    parent.controller.recordArrowLeft { self.emit($0) }
                } else {
                    parent.controller.resetShadowBuffer()
                    parent.onSpecial(.left, modMask)
                }
                return true
            case .keyboardRightArrow:
                _ = consumeModifiers()
                if modMask == 0 {
                    parent.controller.recordArrowRight { self.emit($0) }
                } else {
                    parent.controller.resetShadowBuffer()
                    parent.onSpecial(.right, modMask)
                }
                return true
            case .keyboardHome:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.home, modMask)
                return true
            case .keyboardEnd:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.end, modMask)
                return true
            case .keyboardPageUp:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.pageUp, modMask)
                return true
            case .keyboardPageDown:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.pageDown, modMask)
                return true
            case .keyboardDeleteForward:
                _ = consumeModifiers()
                parent.controller.resetShadowBuffer()
                parent.onSpecial(.delete, modMask)
                return true
            default:
                if (modMask & 3) != 0, let ch = key.charactersIgnoringModifiers.first {
                    _ = consumeModifiers()
                    parent.controller.resetShadowBuffer()
                    let s = (modMask & 1 != 0) ? String(ch).lowercased() : String(ch)
                    emit([.charWithMod(s, modMask)])
                    return true
                }
                return false
            }
        }
    }
}

private final class BufferTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
}

private final class BufferTextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }

    override var start: UITextPosition { BufferTextPosition(range.location) }
    override var end: UITextPosition { BufferTextPosition(range.location + range.length) }
    override var isEmpty: Bool { range.length == 0 }
}

final class NativeTerminalTextInputView: UIView, UITextInput {
    weak var coordinator: TerminalKeyInput.Coordinator?
    let buffer: TerminalTextBuffer

    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var markedTextStyle: [NSAttributedString.Key: Any]?
    private var floatingStepper = FloatingCursorStepper(stepX: 12.0, stepY: 20.0)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private var lastHapticTime: CFTimeInterval = 0

    var autocorrectionType: UITextAutocorrectionType = .yes
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .yes
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var returnKeyType: UIReturnKeyType = .default

    init(buffer: TerminalTextBuffer) {
        self.buffer = buffer
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var canBecomeFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            coordinator?.handleResigned()
        }
        return ok
    }

    func syncInputDelegateChange(_ mutate: () -> Void) {
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        mutate()
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        let modMask = coordinator?.consumeModifiers() ?? 0
        let ops = buffer.insertText(text, modMask: modMask)
        coordinator?.emit(ops)
    }

    func deleteBackward() {
        let modMask = coordinator?.consumeModifiers() ?? 0
        let ops = buffer.deleteBackward(modMask: modMask)
        coordinator?.emit(ops)
    }

    var beginningOfDocument: UITextPosition { BufferTextPosition(0) }
    var endOfDocument: UITextPosition { BufferTextPosition(buffer.utf16Length) }

    var selectedTextRange: UITextRange? {
        get { BufferTextRange(buffer.selectedRange) }
        set {
            guard !floatingStepper.isActive else { return }
            guard let r = newValue as? BufferTextRange else { return }
            let ops = buffer.setSelectedRange(r.range)
            coordinator?.emit(ops)
        }
    }

    var markedTextRange: UITextRange? {
        buffer.markedRange.map { BufferTextRange($0) }
    }

    func text(in range: UITextRange) -> String? {
        guard let r = range as? BufferTextRange else { return nil }
        return buffer.substring(in: r.range)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let r = range as? BufferTextRange else { return }
        let ops = buffer.replace(range: r.range, with: text)
        coordinator?.emit(ops)
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let ops = buffer.setMarkedText(markedText, selectedRange: selectedRange)
        coordinator?.emit(ops)
    }

    func unmarkText() {
        let ops = buffer.unmarkText()
        coordinator?.emit(ops)
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let a = fromPosition as? BufferTextPosition,
              let b = toPosition as? BufferTextPosition else { return nil }
        let lo = buffer.clampOffset(min(a.offset, b.offset))
        let hi = buffer.clampOffset(max(a.offset, b.offset))
        return BufferTextRange(NSRange(location: lo, length: hi - lo))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let p = position as? BufferTextPosition else { return nil }
        let target = p.offset + offset
        guard target >= 0 && target <= buffer.utf16Length else { return nil }
        return BufferTextPosition(buffer.snapOffset(target, direction: offset))
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up:
            return self.position(from: position, offset: -offset)
        case .right, .down:
            return self.position(from: position, offset: offset)
        @unknown default:
            return self.position(from: position, offset: offset)
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? BufferTextPosition,
              let b = other as? BufferTextPosition else { return .orderedSame }
        if a.offset < b.offset { return .orderedAscending }
        if a.offset > b.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? BufferTextPosition,
              let b = toPosition as? BufferTextPosition else { return 0 }
        return b.offset - a.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let r = range as? BufferTextRange else { return nil }
        switch direction {
        case .left, .up: return BufferTextPosition(r.range.location)
        default: return BufferTextPosition(r.range.location + r.range.length)
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let p = position as? BufferTextPosition else { return nil }
        switch direction {
        case .left, .up:
            return BufferTextRange(NSRange(location: 0, length: buffer.clampOffset(p.offset)))
        default:
            let start = buffer.clampOffset(p.offset)
            return BufferTextRange(NSRange(location: start, length: buffer.utf16Length - start))
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect {
        caretRect(for: BufferTextPosition(buffer.selectionLocation))
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        if bounds.width > 40 && bounds.height > 40 {
            return CGRect(x: bounds.midX, y: bounds.midY, width: 2, height: 18)
        }
        let off = (position as? BufferTextPosition)?.offset ?? 0
        return CGRect(x: CGFloat(off * 8), y: 0, width: 2, height: 18)
    }

    func beginFloatingCursor(at point: CGPoint) {
        floatingStepper.begin(x: Double(point.x), y: Double(point.y))
        selectionHaptic.prepare()
        coordinator?.handleFloatingCursorState(true)
    }

    func updateFloatingCursor(at point: CGPoint) {
        let steps = floatingStepper.update(x: Double(point.x), y: Double(point.y))
        guard !steps.isEmpty else { return }
        for dir in steps {
            coordinator?.handleTrackpadStep(dir)
        }
        let now = CACurrentMediaTime()
        if now - lastHapticTime >= 0.055 {
            lastHapticTime = now
            selectionHaptic.selectionChanged()
        }
    }

    func endFloatingCursor() {
        floatingStepper.end()
        coordinator?.handleFloatingCursorState(false)
        syncInputDelegateChange {}
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        let idx = max(0, min(buffer.utf16Length, Int((point.x / 8.0).rounded())))
        return BufferTextPosition(buffer.snapOffset(idx))
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let r = range as? BufferTextRange else { return closestPosition(to: point) }
        let idx = max(r.range.location, min(r.range.location + r.range.length, Int((point.x / 8.0).rounded())))
        return BufferTextPosition(buffer.snapOffset(idx))
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let pos = closestPosition(to: point) as? BufferTextPosition else { return nil }
        return BufferTextRange(NSRange(location: pos.offset, length: 0))
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if coordinator?.handleHardwarePress(press) == true {
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) {
            return UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let text = UIPasteboard.general.string, !text.isEmpty {
            var ops: [TerminalInputOp] = []
            syncInputDelegateChange {
                ops = buffer.handlePaste(text)
            }
            coordinator?.emit(ops)
        } else if UIPasteboard.general.hasImages {
            coordinator?.handlePasteImage()
        }
    }
}

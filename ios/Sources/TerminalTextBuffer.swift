import Foundation

/// Atomic terminal operations produced by diffing native iOS `UITextInput` edits
/// (typing, QuickPath swipe, autocorrect, dictation/IME marked text, double-space period,
/// spacebar trackpad cursor drag, backspace, and paste) against the synchronized shadow line buffer.
enum TerminalInputOp: Equatable, CustomStringConvertible {
    case text(String)
    case paste(String)
    case charWithMod(String, UInt8)
    case backspace(Int)
    case moveLeft(Int)
    case moveRight(Int)
    case enter
    case special(String, UInt8)

    var description: String {
        switch self {
        case .text(let s): return "text(\(s.debugDescription))"
        case .paste(let s): return "paste(\(s.debugDescription))"
        case .charWithMod(let c, let m): return "charWithMod(\(c.debugDescription), \(m))"
        case .backspace(let n): return "backspace(\(n))"
        case .moveLeft(let n): return "moveLeft(\(n))"
        case .moveRight(let n): return "moveRight(\(n))"
        case .enter: return "enter"
        case .special(let k, let m): return "special(\(k), \(m))"
        }
    }
}

/// Pure-Swift UTF-16 shadow line buffer implementing the synchronization state machine
/// behind `UITextInput`.
///
/// Design invariants:
/// - All ranges/offsets are UTF-16 code-unit offsets (matching `NSString` / `UITextInput`).
/// - Terminal cursor movements and backspaces are emitted in *character* (extended grapheme
///   cluster) counts, never raw UTF-16 code units, so emoji and astral-plane Unicode never
///   corrupt cursor alignment.
/// - Every edit computes the shortest terminal keystroke delta needed to bring the remote
///   terminal's active line into exact sync with iOS's document state.
/// - When the buffer is empty (e.g. editing text typed before attach or after history recall),
///   `deleteBackward()` still emits `.backspace(1)` so users can always delete remote text.
final class TerminalTextBuffer {
    private(set) var text: String = ""
    /// UTF-16 offset of selection start.
    private(set) var selectionLocation: Int = 0
    /// UTF-16 length of selection (0 = collapsed caret).
    private(set) var selectionLength: Int = 0
    /// Optional UTF-16 range of currently marked (IME / dictation) text.
    private(set) var markedRange: NSRange? = nil

    /// Tracks recent space insertion for double-space-to-period fallback.
    private var lastSpaceTimestamp: TimeInterval? = nil
    private var lastInsertedWasWordChar: Bool = false

    /// Tracks continuous Backspace hold so long-press accelerates from char to word delete (matching iOS default).
    private var consecutiveDeleteCount: Int = 0
    private var lastDeleteTimestamp: TimeInterval? = nil
    private var lastWordDeleteTimestamp: TimeInterval? = nil

    /// Whether double-space within 0.45s after a word char converts to `". "`.
    var doubleSpacePeriodEnabled: Bool = true
    /// Whether holding Backspace past ~1.2s accelerates to word-by-word deletion.
    var deleteHoldWordAccelerationEnabled: Bool = true

    /// Max shadow buffer length (UTF-16 units) before oldest prefix is trimmed.
    private let maxLengthUTF16: Int = 512

    var utf16Length: Int {
        (text as NSString).length
    }

    var selectedRange: NSRange {
        NSRange(location: selectionLocation, length: selectionLength)
    }

    /// Clear shadow buffer (called on Enter, Tab completion, Up/Down history, Ctrl/Alt combos,
    /// Escape, Home/End, tab/pane switch, or reconnect).
    func reset() {
        text = ""
        selectionLocation = 0
        selectionLength = 0
        markedRange = nil
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()
    }

    private func resetDeleteStreak() {
        consecutiveDeleteCount = 0
        lastDeleteTimestamp = nil
        lastWordDeleteTimestamp = nil
    }

    // MARK: - Query helpers for UITextInput

    func substring(in range: NSRange) -> String {
        let clamped = clampRange(range)
        guard clamped.length > 0 else { return "" }
        return (text as NSString).substring(with: clamped)
    }

    func clampOffset(_ offset: Int) -> Int {
        max(0, min(utf16Length, offset))
    }

    func clampRange(_ range: NSRange) -> NSRange {
        let len = utf16Length
        let loc = max(0, min(len, range.location))
        let end = max(loc, min(len, range.location + max(0, range.length)))
        return NSRange(location: loc, length: end - loc)
    }

    /// Snap a UTF-16 offset onto a valid grapheme cluster boundary so `UITextInput` never splits
    /// surrogate pairs or combining marks.
    func snapOffset(_ offset: Int, direction: Int = 0) -> Int {
        let clamped = clampOffset(offset)
        let ns = text as NSString
        if clamped == 0 || clamped == ns.length { return clamped }
        let composed = ns.rangeOfComposedCharacterSequence(at: clamped)
        if clamped == composed.location { return clamped }
        if direction < 0 {
            return composed.location
        } else {
            return composed.location + composed.length
        }
    }

    // MARK: - Cursor movement (spacebar trackpad / selection change)

    /// Update selection range from `UITextInput.selectedTextRange` (e.g. spacebar trackpad drag).
    /// Emits `.moveLeft` / `.moveRight` when moving a collapsed caret within the shadow line.
    func setSelectedRange(_ newRange: NSRange) -> [TerminalInputOp] {
        let clamped = clampRange(newRange)
        let oldCursor = selectionLocation + selectionLength
        let newCursor = clamped.location + clamped.length
        selectionLocation = clamped.location
        selectionLength = clamped.length
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()

        guard oldCursor != newCursor else { return [] }
        if newCursor < oldCursor {
            let steps = graphemeCount(in: NSRange(location: newCursor, length: oldCursor - newCursor))
            return steps > 0 ? [.moveLeft(steps)] : []
        } else {
            let steps = graphemeCount(in: NSRange(location: oldCursor, length: newCursor - oldCursor))
            return steps > 0 ? [.moveRight(steps)] : []
        }
    }

    /// Move cursor left/right from the shell accessory bar or hardware keyboard arrow keys.
    func handleArrowLeft() -> [TerminalInputOp] {
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()
        let cursor = selectionLocation + selectionLength
        if cursor > 0 && markedRange == nil {
            let ns = text as NSString
            let prev = ns.rangeOfComposedCharacterSequence(at: cursor - 1)
            selectionLocation = prev.location
            selectionLength = 0
        } else {
            // Cursor moved before our known shadow prefix; reset shadow state.
            reset()
        }
        return [.moveLeft(1)]
    }

    func handleArrowRight() -> [TerminalInputOp] {
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()
        let cursor = selectionLocation + selectionLength
        if cursor < utf16Length && markedRange == nil {
            let ns = text as NSString
            let next = ns.rangeOfComposedCharacterSequence(at: cursor)
            selectionLocation = next.location + next.length
            selectionLength = 0
        } else {
            reset()
        }
        return [.moveRight(1)]
    }

    // MARK: - Insert / Delete / Replace / Marked Text

    /// Handle `UIKeyInput.insertText(_:)`.
    func insertText(_ incoming: String, modMask: UInt8 = 0, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> [TerminalInputOp] {
        resetDeleteStreak()
        if modMask != 0, let ch = incoming.first {
            reset()
            let target = (modMask & 1 != 0) ? String(ch).lowercased() : String(ch)
            return [.charWithMod(target, modMask)]
        }

        if incoming == "\n" || incoming == "\r" {
            reset()
            return [.enter]
        }

        // Multi-line or large paste arriving via insertText (e.g. universal clipboard / drag):
        if incoming.contains("\n") || incoming.contains("\r") {
            reset()
            return [.paste(incoming)]
        }

        // Explicit double-space-to-period fallback when iOS sends raw consecutive spaces
        // (e.g. if autocorrectionType == .no or user types fast without iOS replace()).
        if doubleSpacePeriodEnabled && incoming == " " && markedRange == nil && selectionLength == 0 {
            let cursor = selectionLocation
            if let prevTs = lastSpaceTimestamp,
               (now - prevTs) < 0.45,
               cursor > 0,
               substring(in: NSRange(location: cursor - 1, length: 1)) == " " {
                lastSpaceTimestamp = nil
                lastInsertedWasWordChar = false
                return replace(range: NSRange(location: cursor - 1, length: 1), with: ". ")
            }
            let wasWord = lastInsertedWasWordChar
            let ops = applyEdit(replaceRange: selectedRange, with: " ", keepMarked: false)
            lastSpaceTimestamp = wasWord ? now : nil
            lastInsertedWasWordChar = false
            return ops
        }

        // If marked text was active, insertText commits/replaces the marked range.
        let targetRange = markedRange ?? selectedRange
        markedRange = nil
        let ops = applyEdit(replaceRange: targetRange, with: incoming, keepMarked: false)

        lastSpaceTimestamp = nil
        if let last = incoming.last {
            lastInsertedWasWordChar = isWordChar(last)
        } else {
            lastInsertedWasWordChar = false
        }
        return ops
    }

    /// Handle `UIKeyInput.deleteBackward()`.
    /// Holding Backspace continuously past ~10 repeats (~1.2s, matching native iOS) accelerates
    /// to paced word deletion: exact grapheme backspaces inside the shadow buffer, and `Ctrl+W`
    /// (`werase` / backward-kill-word) once past the shadow prefix onto pre-existing remote text.
    func deleteBackward(modMask: UInt8 = 0, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> [TerminalInputOp] {
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false

        if modMask != 0 {
            reset()
            return [.special("backspace", modMask)]
        }

        if selectionLength > 0 {
            resetDeleteStreak()
            return applyEdit(replaceRange: selectedRange, with: "", keepMarked: false)
        }

        if let prev = lastDeleteTimestamp {
            let gap = now - prev
            let maxGap = (consecutiveDeleteCount == 1) ? 0.55 : 0.25
            if gap >= 0 && gap <= maxGap {
                consecutiveDeleteCount += 1
            } else {
                consecutiveDeleteCount = 1
                lastWordDeleteTimestamp = nil
            }
        } else {
            consecutiveDeleteCount = 1
            lastWordDeleteTimestamp = nil
        }
        lastDeleteTimestamp = now

        if deleteHoldWordAccelerationEnabled && consecutiveDeleteCount > 10 {
            if let lastWord = lastWordDeleteTimestamp, (now - lastWord) < 0.16 {
                return []
            }
            lastWordDeleteTimestamp = now
            if selectionLocation > 0 {
                let start = wordDeleteStartOffset(before: selectionLocation)
                let range = NSRange(location: start, length: selectionLocation - start)
                return applyEdit(replaceRange: range, with: "", keepMarked: false)
            }
            return [.charWithMod("w", 1)]
        }

        guard selectionLocation > 0 else {
            // Buffer is empty at cursor 0 -- still send backspace to delete pre-existing remote text.
            return [.backspace(1)]
        }

        let ns = text as NSString
        let charRange = ns.rangeOfComposedCharacterSequence(at: selectionLocation - 1)
        return applyEdit(replaceRange: charRange, with: "", keepMarked: false)
    }

    private func wordDeleteStartOffset(before offset: Int) -> Int {
        let ns = text as NSString
        var idx = clampOffset(offset)

        while idx > 0 {
            let seq = ns.rangeOfComposedCharacterSequence(at: idx - 1)
            let s = ns.substring(with: seq)
            if s.allSatisfy({ $0.isWhitespace }) {
                idx = seq.location
            } else {
                break
            }
        }
        guard idx > 0 else { return 0 }

        let firstSeq = ns.rangeOfComposedCharacterSequence(at: idx - 1)
        let firstStr = ns.substring(with: firstSeq)
        let deletingWord = firstStr.first.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        idx = firstSeq.location

        while idx > 0 {
            let seq = ns.rangeOfComposedCharacterSequence(at: idx - 1)
            let s = ns.substring(with: seq)
            if s.allSatisfy({ $0.isWhitespace }) {
                break
            }
            let isWord = s.first.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
            if isWord != deletingWord {
                break
            }
            idx = seq.location
        }
        return idx
    }

    /// Handle `UITextInput.replace(_:withText:)` (autocorrect, QuickType suggestion tap,
    /// iOS native double-space-to-period, spellcheck replacement).
    func replace(range: NSRange, with replacement: String) -> [TerminalInputOp] {
        lastSpaceTimestamp = nil
        resetDeleteStreak()
        markedRange = nil
        let clamped = clampRange(range)
        let ops = applyEdit(replaceRange: clamped, with: replacement, keepMarked: false)
        if let last = replacement.last {
            lastInsertedWasWordChar = isWordChar(last)
        } else {
            lastInsertedWasWordChar = false
        }
        return ops
    }

    /// Handle `UITextInput.setMarkedText(_:selectedRange:)` (voice dictation, CJK IME,
    /// QuickPath glide preview).
    func setMarkedText(_ marked: String?, selectedRange localSelection: NSRange) -> [TerminalInputOp] {
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()
        let newMarked = marked ?? ""
        let targetRange = markedRange ?? selectedRange
        let ops = applyEdit(replaceRange: targetRange, with: newMarked, keepMarked: !newMarked.isEmpty)
        if newMarked.isEmpty {
            markedRange = nil
            selectionLocation = targetRange.location
            selectionLength = 0
        } else {
            let newMarkedLen = (newMarked as NSString).length
            markedRange = NSRange(location: targetRange.location, length: newMarkedLen)
            let clampedLocalLoc = max(0, min(newMarkedLen, localSelection.location))
            let clampedLocalLen = max(0, min(newMarkedLen - clampedLocalLoc, localSelection.length))
            let desiredEnd = targetRange.location + clampedLocalLoc + clampedLocalLen
            let currentCursor = targetRange.location + newMarkedLen
            selectionLocation = targetRange.location + clampedLocalLoc
            selectionLength = clampedLocalLen
            if desiredEnd < currentCursor {
                let steps = graphemeCount(in: NSRange(location: desiredEnd, length: currentCursor - desiredEnd))
                if steps > 0 {
                    return ops + [.moveLeft(steps)]
                }
            }
        }
        return ops
    }

    /// Handle `UITextInput.unmarkText()` (commit dictation / IME composition).
    func unmarkText() -> [TerminalInputOp] {
        markedRange = nil
        return []
    }

    /// Handle explicit clipboard paste. Single-line pastes stay in sync with the shadow buffer
    /// (so you can immediately backspace or autocorrect after pasting a word/token), while
    /// multi-line pastes reset the shadow buffer and emit atomic `.paste`.
    func handlePaste(_ pasted: String) -> [TerminalInputOp] {
        guard !pasted.isEmpty else { return [] }
        lastSpaceTimestamp = nil
        lastInsertedWasWordChar = false
        resetDeleteStreak()
        if pasted.contains("\n") || pasted.contains("\r") || (pasted as NSString).length > 128 {
            reset()
            return [.paste(pasted)]
        }
        // Single-line short paste: update shadow buffer AND emit atomic `.paste`
        let targetRange = markedRange ?? selectedRange
        markedRange = nil
        let oldCursor = selectionLocation + selectionLength
        var ops: [TerminalInputOp] = []
        let targetEnd = targetRange.location + targetRange.length
        if oldCursor < targetEnd {
            let steps = graphemeCount(in: NSRange(location: oldCursor, length: targetEnd - oldCursor))
            if steps > 0 { ops.append(.moveRight(steps)) }
        } else if oldCursor > targetEnd {
            let steps = graphemeCount(in: NSRange(location: targetEnd, length: oldCursor - targetEnd))
            if steps > 0 { ops.append(.moveLeft(steps)) }
        }
        if targetRange.length > 0 {
            let bs = graphemeCount(in: targetRange)
            if bs > 0 { ops.append(.backspace(bs)) }
        }
        ops.append(.paste(pasted))

        let ns = text as NSString
        text = ns.replacingCharacters(in: targetRange, with: pasted)
        selectionLocation = targetRange.location + (pasted as NSString).length
        selectionLength = 0
        trimPrefixIfNeeded()
        return ops
    }

    // MARK: - Core Minimal-Delta Diff Engine

    /// Replace `replaceRange` in `text` with `replacement`, computing the minimal sequence of
    /// cursor moves, backspaces, and text insertions to synchronize the remote terminal.
    private func applyEdit(replaceRange: NSRange, with replacement: String, keepMarked: Bool) -> [TerminalInputOp] {
        let range = clampRange(replaceRange)
        let oldCursor = selectionLocation + selectionLength
        let oldSlice = (text as NSString).substring(with: range)

        // Optimization: strip longest common grapheme prefix (and suffix when at cursor end)
        // so dictation/IME updates like "hello" -> "hello world" only transmit " world"!
        let oldChars = Array(oldSlice)
        let newChars = Array(replacement)

        var commonPrefix = 0
        while commonPrefix < oldChars.count && commonPrefix < newChars.count && oldChars[commonPrefix] == newChars[commonPrefix] {
            commonPrefix += 1
        }

        let commonPrefixUTF16 = (String(oldChars[..<commonPrefix]) as NSString).length
        let diffStart = range.location + commonPrefixUTF16
        let diffOldCount = oldChars.count - commonPrefix
        let diffEnd = range.location + range.length
        let insertedTail = String(newChars[commonPrefix...])

        var ops: [TerminalInputOp] = []

        if diffOldCount == 0 && insertedTail.isEmpty {
            // Pure no-op content-wise; still align cursor to end of range if needed.
            let finalCursor = range.location + (replacement as NSString).length
            if oldCursor < finalCursor {
                let steps = graphemeCount(in: NSRange(location: oldCursor, length: finalCursor - oldCursor))
                if steps > 0 { ops.append(.moveRight(steps)) }
            } else if oldCursor > finalCursor {
                let steps = graphemeCount(in: NSRange(location: finalCursor, length: oldCursor - finalCursor))
                if steps > 0 { ops.append(.moveLeft(steps)) }
            }
            selectionLocation = finalCursor
            selectionLength = 0
            return ops
        }

        // 1. Move remote terminal cursor to `diffEnd` (end of characters to delete/insert at).
        if oldCursor < diffEnd {
            let steps = graphemeCount(in: NSRange(location: oldCursor, length: diffEnd - oldCursor))
            if steps > 0 { ops.append(.moveRight(steps)) }
        } else if oldCursor > diffEnd {
            let steps = graphemeCount(in: NSRange(location: diffEnd, length: oldCursor - diffEnd))
            if steps > 0 { ops.append(.moveLeft(steps)) }
        }

        // 2. Backspace the differing old characters back to `diffStart`.
        if diffOldCount > 0 {
            ops.append(.backspace(diffOldCount))
        }

        // 3. Emit the differing new characters.
        if !insertedTail.isEmpty {
            ops.append(.text(insertedTail))
        }

        // 4. Update local shadow buffer.
        let ns = text as NSString
        text = ns.replacingCharacters(in: range, with: replacement)
        selectionLocation = diffStart + (insertedTail as NSString).length
        selectionLength = 0

        if !keepMarked {
            trimPrefixIfNeeded()
        }
        return ops
    }

    private func graphemeCount(in range: NSRange) -> Int {
        let clamped = clampRange(range)
        guard clamped.length > 0 else { return 0 }
        return (text as NSString).substring(with: clamped).count
    }

    private func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == ")" || ch == "]" || ch == "\"" || ch == "'"
    }

    /// Keep shadow buffer bounded without losing the current word/context around the caret.
    private func trimPrefixIfNeeded() {
        let len = utf16Length
        guard len > maxLengthUTF16, markedRange == nil else { return }
        let targetDrop = len - (maxLengthUTF16 / 2)
        // Only trim strictly before selection start, snapped to a grapheme boundary.
        let dropLimit = min(targetDrop, selectionLocation)
        guard dropLimit > 0 else { return }
        let cut = snapOffset(dropLimit, direction: -1)
        guard cut > 0 else { return }
        let ns = text as NSString
        text = ns.substring(from: cut)
        selectionLocation -= cut
    }
}

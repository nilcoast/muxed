import Foundation

/// Simulated remote readline/terminal line editor to verify that applying `TerminalInputOp`
/// deltas from `TerminalTextBuffer` reproduces the exact expected terminal string and cursor
/// position across autocorrect, QuickPath swipe, dictation, double-space period, trackpad drag,
/// Unicode/emoji, backspace, and paste.
final class SimulatedTerminalLine {
    var chars: [Character] = []
    var cursor: Int = 0
    var enters: Int = 0
    var pastes: [String] = []
    var mods: [(String, UInt8)] = []
    var specials: [(String, UInt8)] = []

    var string: String { String(chars) }

    init(initial: String = "") {
        self.chars = Array(initial)
        self.cursor = self.chars.count
    }

    func apply(_ ops: [TerminalInputOp]) {
        for op in ops {
            switch op {
            case .text(let s):
                let inserted = Array(s)
                chars.insert(contentsOf: inserted, at: cursor)
                cursor += inserted.count
            case .paste(let s):
                pastes.append(s)
                let inserted = Array(s)
                chars.insert(contentsOf: inserted, at: cursor)
                cursor += inserted.count
            case .backspace(let n):
                for _ in 0..<n {
                    if cursor > 0 {
                        cursor -= 1
                        chars.remove(at: cursor)
                    }
                }
            case .moveLeft(let n):
                cursor = max(0, cursor - n)
            case .moveRight(let n):
                cursor = min(chars.count, cursor + n)
            case .enter:
                enters += 1
                chars.removeAll()
                cursor = 0
            case .charWithMod(let c, let m):
                mods.append((c, m))
            case .special(let k, let m):
                specials.append((k, m))
            }
        }
    }
}

var passed = 0
var failed = 0

func check(_ name: String, _ cond: @autoclosure () -> Bool, _ detail: @autoclosure () -> String = "") {
    if cond() {
        passed += 1
        print("  [PASS] \(name)")
    } else {
        failed += 1
        print("  [FAIL] \(name) — \(detail())")
    }
}

print("=== TerminalTextBuffer Input Synchronization Test Suite ===")

// 1. Plain typing + autocorrect replacement of mistyped word
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("teh"))
    // iOS autocorrects "teh" -> "the" via replace(0..<3, "the") then inserts space
    let ops = buf.replace(range: NSRange(location: 0, length: 3), with: "the")
    term.apply(ops)
    term.apply(buf.insertText(" "))
    check("autocorrect 'teh' -> 'the ' uses minimal diff (BS 2 + 'he')",
          term.string == "the " && buf.text == "the " && ops == [.backspace(2), .text("he")],
          "ops=\(ops), term=\(term.string.debugDescription), buf=\(buf.text.debugDescription)")
}

// 2. Autocorrect of word inside a longer sentence + cursor alignment
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("git comit -m fix"))
    // Suppose user taps QuickType suggestion replacing "comit" (4..<9) with "commit"
    let ops = buf.replace(range: NSRange(location: 4, length: 5), with: "commit")
    term.apply(ops)
    check("mid-line autocorrect 'git comit -m fix' -> 'git commit -m fix'",
          term.string == "git commit -m fix" && buf.text == "git commit -m fix",
          "ops=\(ops), term=\(term.string.debugDescription), cursor=\(term.cursor)")
    // Continue typing after mid-line correction: should insert at the corrected spot
    term.apply(buf.insertText("s"))
    check("typing after mid-line autocorrect stays synced with remote cursor",
          term.string == buf.text,
          "term=\(term.string.debugDescription), buf=\(buf.text.debugDescription)")
}

// 3. Double-space-for-period (both fallback path AND iOS native replace path)
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("hello"))
    term.apply(buf.insertText(" ", now: 100.0))
    let ops = buf.insertText(" ", now: 100.2)
    term.apply(ops)
    check("double-space-for-period fallback produces 'hello. '",
          term.string == "hello. " && buf.text == "hello. " && ops == [.backspace(1), .text(". ")],
          "ops=\(ops), term=\(term.string.debugDescription)")

    // Slow second space (> 450ms) stays two spaces
    let buf2 = TerminalTextBuffer()
    let term2 = SimulatedTerminalLine()
    term2.apply(buf2.insertText("hello"))
    term2.apply(buf2.insertText(" ", now: 100.0))
    term2.apply(buf2.insertText(" ", now: 101.0))
    check("slow double-space (>450ms) stays literal two spaces",
          term2.string == "hello  " && buf2.text == "hello  ",
          "term2=\(term2.string.debugDescription)")

    // Leading spaces / indentation never become periods
    let buf3 = TerminalTextBuffer()
    let term3 = SimulatedTerminalLine()
    term3.apply(buf3.insertText(" ", now: 100.0))
    term3.apply(buf3.insertText(" ", now: 100.1))
    check("leading spaces (indentation) never convert to period",
          term3.string == "  ",
          "term3=\(term3.string.debugDescription)")
}

// 4. Voice dictation / IME marked text incremental prefix diffing
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    let op1 = buf.setMarkedText("fix", selectedRange: NSRange(location: 3, length: 0))
    term.apply(op1)
    let op2 = buf.setMarkedText("fix the", selectedRange: NSRange(location: 7, length: 0))
    term.apply(op2)
    let op3 = buf.setMarkedText("fix the bug", selectedRange: NSRange(location: 11, length: 0))
    term.apply(op3)
    // Dictation revises last word "bug" -> "build"
    let op4 = buf.setMarkedText("fix the build", selectedRange: NSRange(location: 13, length: 0))
    term.apply(op4)
    term.apply(buf.unmarkText())
    check("dictation markedText appends minimally and revises 'bug' -> 'build' without retyping prefix",
          term.string == "fix the build"
              && op2 == [.text(" the")]
              && op3 == [.text(" bug")]
              && op4 == [.backspace(1), .text("ild")],
          "op2=\(op2), op3=\(op3), op4=\(op4), term=\(term.string.debugDescription)")
}

// 5. Spacebar trackpad cursor drag + insert in middle + arrow keys
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("echo world"))
    // Drag cursor left 5 chars to before "world" (offset 5)
    let moveOps = buf.setSelectedRange(NSRange(location: 5, length: 0))
    term.apply(moveOps)
    term.apply(buf.insertText("hello "))
    check("spacebar trackpad drag left + mid-line insert yields 'echo hello world'",
          term.string == "echo hello world" && buf.text == "echo hello world" && moveOps == [.moveLeft(5)],
          "moveOps=\(moveOps), term=\(term.string.debugDescription)")

    // Accessory bar arrow right 5 + backspace
    for _ in 0..<5 { term.apply(buf.handleArrowRight()) }
    term.apply(buf.deleteBackward())
    check("accessory arrow right + backspace stays synced",
          term.string == "echo hello worl" && buf.text == "echo hello worl",
          "term=\(term.string.debugDescription), buf=\(buf.text.debugDescription)")
}

// 6. Emoji & multi-byte Unicode grapheme safety (UTF-16 surrogate pairs)
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("hi 🚀 ok"))
    // UTF-16 length of "hi 🚀 ok" is 3 + 2 + 3 = 8, grapheme count is 7
    let moveLeft = buf.setSelectedRange(NSRange(location: 3, length: 0))
    term.apply(moveLeft)
    check("UTF-16 surrogate pair emoji counts as 1 grapheme on cursor move",
          moveLeft == [.moveLeft(4)] && term.cursor == 3,
          "moveLeft=\(moveLeft), term.cursor=\(term.cursor)")
    // Move right past emoji and backspace it once
    term.apply(buf.setSelectedRange(NSRange(location: 5, length: 0)))
    let delOps = buf.deleteBackward()
    term.apply(delOps)
    check("backspacing surrogate-pair emoji emits exactly 1 backspace",
          delOps == [.backspace(1)] && term.string == "hi  ok" && buf.text == "hi  ok",
          "delOps=\(delOps), term=\(term.string.debugDescription), buf=\(buf.text.debugDescription)")
}

// 7. Backspace on empty buffer still deletes pre-existing remote text
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine(initial: "preexisting")
    let ops = buf.deleteBackward()
    term.apply(ops)
    check("deleteBackward on empty shadow buffer still deletes remote text",
          ops == [.backspace(1)] && term.string == "preexistin",
          "ops=\(ops), term=\(term.string.debugDescription)")
}

// 8. Sticky Ctrl/Alt modifier and Enter reset shadow buffer cleanly
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("ls -la"))
    let enterOps = buf.insertText("\n")
    term.apply(enterOps)
    check("Enter emits .enter and clears shadow buffer",
          enterOps == [.enter] && buf.text.isEmpty && term.enters == 1,
          "enterOps=\(enterOps), buf=\(buf.text.debugDescription)")

    term.apply(buf.insertText("sleep 10"))
    let ctrlC = buf.insertText("C", modMask: 1)
    term.apply(ctrlC)
    check("Ctrl+C lowercases char, emits charWithMod('c', 1), and clears shadow buffer",
          ctrlC == [.charWithMod("c", 1)] && buf.text.isEmpty,
          "ctrlC=\(ctrlC), buf=\(buf.text.debugDescription)")
}

// 9. Single-line paste stays synced in shadow buffer so immediate backspace works
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("echo "))
    let pasteOps = buf.handlePaste("TOKEN_123")
    term.apply(pasteOps)
    term.apply(buf.deleteBackward())
    check("single-line paste syncs shadow buffer & emits atomic paste",
          pasteOps == [.paste("TOKEN_123")] && term.string == "echo TOKEN_12" && buf.text == "echo TOKEN_12",
          "pasteOps=\(pasteOps), term=\(term.string.debugDescription), buf=\(buf.text.debugDescription)")
}

// 10. Multi-line paste resets shadow buffer and emits atomic paste
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("hi"))
    let pasteOps = buf.handlePaste("line1\nline2")
    term.apply(pasteOps)
    check("multi-line paste emits atomic paste and resets shadow buffer",
          pasteOps == [.paste("line1\nline2")] && buf.text.isEmpty,
          "pasteOps=\(pasteOps), buf=\(buf.text.debugDescription)")
}

// 11. QuickPath swipe typing sequence (word, then auto-spaced word, then backspace whole word via replace)
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("deploy"))
    term.apply(buf.insertText(" "))
    term.apply(buf.insertText("prod"))
    // QuickPath backspace deletes last swiped word via replace(7..<11, "")
    let delWord = buf.replace(range: NSRange(location: 7, length: 4), with: "")
    term.apply(delWord)
    term.apply(buf.insertText("staging"))
    check("QuickPath swipe + word delete + re-swipe stays 100% synced",
          term.string == "deploy staging" && buf.text == "deploy staging" && delWord == [.backspace(4)],
          "delWord=\(delWord), term=\(term.string.debugDescription)")
}

print("\n=== SessionLocationStore Persistence & Fallback Suite ===")

// 12. Persist and reload global + per-host + per-session last location
do {
    let suiteName = "com.nilcoast.muxed.test.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        fatalError("failed to create ephemeral UserDefaults suite")
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let hostA = UUID()
    let hostB = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = Date(timeIntervalSince1970: 1_700_000_100)
    let t2 = Date(timeIntervalSince1970: 1_700_000_200)

    let store = SessionLocationStore(defaults: defaults, storageKey: "test.loc")
    store.record(hostId: hostA, session: "dev", muxRaw: "zellij", tabPosition: 2, paneId: 14, tabName: "code", paneTitle: "nvim", updatedAt: t0)
    store.record(hostId: hostA, session: "ops", muxRaw: "tmux", tabPosition: 1, paneId: 7, tabName: "logs", paneTitle: "tail", updatedAt: t1)
    store.record(hostId: hostB, session: "prod", muxRaw: "zellij", tabPosition: 0, paneId: 3, tabName: "main", paneTitle: "zsh", updatedAt: t2)

    // Reload from same UserDefaults to verify persistence across cold relaunch.
    let reloaded = SessionLocationStore(defaults: defaults, storageKey: "test.loc")
    check("globalLastWorkspace returns most recently active workspace across relaunch",
          reloaded.globalLastWorkspace?.hostId == hostB
              && reloaded.globalLastWorkspace?.session == "prod"
              && reloaded.globalLastWorkspace?.paneId == 3,
          "got=\(String(describing: reloaded.globalLastWorkspace))")

    let perSession = reloaded.location(hostId: hostA, session: "dev", muxRaw: "zellij")
    check("per-session lookup preserves exact tabPosition, paneId, tabName, paneTitle",
          perSession?.tabPosition == 2
              && perSession?.paneId == 14
              && perSession?.tabName == "code"
              && perSession?.paneTitle == "nvim",
          "got=\(String(describing: perSession))")

    let hostALast = reloaded.lastWorkspace(forHost: hostA)
    check("per-host lastWorkspace returns latest session on that host",
          hostALast?.session == "ops" && hostALast?.muxRaw == "tmux" && hostALast?.paneId == 7,
          "got=\(String(describing: hostALast))")

    // Deleting hostB removes its entries and promotes hostA's ops session to globalLastWorkspace.
    reloaded.removeHost(hostB)
    check("removeHost cleans up entries and updates globalLastWorkspace",
          reloaded.globalLastWorkspace?.hostId == hostA && reloaded.globalLastWorkspace?.session == "ops",
          "got=\(String(describing: reloaded.globalLastWorkspace))")
}

// 13. Graceful fallback when remembered paneId or tabPosition no longer exists on server
do {
    let hostId = UUID()
    let remembered = LastActiveWorkspace(
        hostId: hostId,
        session: "dev",
        muxRaw: "zellij",
        tabPosition: 2,
        paneId: 42,
        tabName: "work",
        paneTitle: "claude",
        updatedAt: Date()
    )

    let exact = SessionLocationStore.resolveAttachTarget(
        remembered: remembered,
        availableTabPositions: [0, 1, 2],
        availablePaneIds: [10, 42, 43]
    )
    check("resolveAttachTarget restores exact pane and tab when both exist",
          exact.tabPosition == 2 && exact.paneId == 42,
          "got=\(exact)")

    let deadPane = SessionLocationStore.resolveAttachTarget(
        remembered: remembered,
        availableTabPositions: [0, 1, 2],
        availablePaneIds: [10, 43]
    )
    check("resolveAttachTarget falls back to remembered tab when paneId was killed",
          deadPane.tabPosition == 2 && deadPane.paneId == nil,
          "got=\(deadPane)")

    let deadTab = SessionLocationStore.resolveAttachTarget(
        remembered: remembered,
        availableTabPositions: [0, 1],
        availablePaneIds: [10, 11]
    )
    check("resolveAttachTarget falls back cleanly to (nil, nil) when both pane and tab are gone",
          deadTab.tabPosition == nil && deadTab.paneId == nil,
          "got=\(deadTab)")
}

print("\n=== TerminalTrackpad & Link Classification Suite ===")

// 14. Screen hold-drag trackpad deadzone, dominant axis, and 3-speed gears
do {
    check("inside deadzone returns nil",
          TrackpadGestureModel.evaluate(dx: 8, dy: -6) == nil,
          "got=\(String(describing: TrackpadGestureModel.evaluate(dx: 8, dy: -6)))")

    let g1 = TrackpadGestureModel.evaluate(dx: -24, dy: 5)
    check("gear 1 left emits .left gear 1",
          g1?.direction == .left && g1?.gear == 1 && g1?.hudLabel == "←",
          "got=\(String(describing: g1))")

    let g2 = TrackpadGestureModel.evaluate(dx: 10, dy: -60)
    check("gear 2 up emits .up gear 2",
          g2?.direction == .up && g2?.gear == 2 && g2?.hudLabel == "↑ · 2x",
          "got=\(String(describing: g2))")

    let g3 = TrackpadGestureModel.evaluate(dx: 110, dy: 20)
    check("gear 3 right emits .right gear 3",
          g3?.direction == .right && g3?.gear == 3 && g3?.hudLabel == "→ · 3x",
          "got=\(String(describing: g3))")
}

// 15. Spacebar floating-cursor 2D stepper preserves remainders across slow drags
do {
    var stepper = FloatingCursorStepper(stepX: 12, stepY: 20)
    stepper.begin(x: 100, y: 100)
    let s1 = stepper.update(x: 92, y: 100)  // -8pt -> below threshold, retained
    let s2 = stepper.update(x: 84, y: 100)  // total -16pt -> 1 left, -4pt retained
    let s3 = stepper.update(x: 84, y: 55)   // dy = -45pt -> 2 up
    let s4 = stepper.update(x: 112, y: 55)  // dx = +28pt -> (-4 + 28 = +24) -> 2 right
    stepper.end()
    let afterEnd = stepper.update(x: 200, y: 200)
    check("floating cursor accumulates sub-steps and emits 2D directions cleanly",
          s1.isEmpty && s2 == [.left] && s3 == [.up, .up] && s4 == [.right, .right] && afterEnd.isEmpty,
          "s1=\(s1), s2=\(s2), s3=\(s3), s4=\(s4), afterEnd=\(afterEnd)")
}

// 16. TerminalLinkAction safely classifies HTTP(S), image paths/URLs, external, and non-web schemes
do {
    let web = TerminalLinkAction.classify("https://github.com/nilcoast/zj-mobile")
    let imgUrl = TerminalLinkAction.classify("https://muxed.nilcoast.com/img/hosts-dark.png")
    let absImg = TerminalLinkAction.classify("/home/erik/.cache/zj-mobile/uploads/paste_1798458039.png")
    let tildeImg = TerminalLinkAction.classify("~/shots/demo.webp")
    let fileImg = TerminalLinkAction.classify("file:///tmp/out.jpg")
    let mail = TerminalLinkAction.classify("mailto:dev@nilcoast.com")
    let file = TerminalLinkAction.classify("file:///etc/hosts")
    let bad = TerminalLinkAction.classify("https://")
    check("https classifies as .safari",
          web == .safari(URL(string: "https://github.com/nilcoast/zj-mobile")!),
          "got=\(web)")
    check("https image URL classifies as .remoteImageURL",
          imgUrl == .remoteImageURL(URL(string: "https://muxed.nilcoast.com/img/hosts-dark.png")!),
          "got=\(imgUrl)")
    check("absolute, tilde, and file:// image paths classify as .remoteImagePath",
          absImg == .remoteImagePath("/home/erik/.cache/zj-mobile/uploads/paste_1798458039.png")
              && tildeImg == .remoteImagePath("~/shots/demo.webp")
              && fileImg == .remoteImagePath("/tmp/out.jpg"),
          "abs=\(absImg), tilde=\(tildeImg), fileImg=\(fileImg)")
    check("mailto classifies as .external",
          mail == .external(URL(string: "mailto:dev@nilcoast.com")!),
          "got=\(mail)")
    check("non-image file:// and hostless URL classify as .copyOnly so SFSafariViewController never crashes",
          file == .copyOnly("file:///etc/hosts") && bad == .copyOnly("https://"),
          "file=\(file), bad=\(bad)")
}

// 17. Delete-hold accelerates to word deletion after ~10 repeats (both buffered & empty remote prompt)
do {
    let buf = TerminalTextBuffer()
    let term = SimulatedTerminalLine()
    term.apply(buf.insertText("git commit --amend message_long"))

    // Tick 1 at t=0, tick 2 after iOS 0.40s initial repeat delay, then ticks 3..10 every 0.09s (char-by-char).
    var t: TimeInterval = 100.0
    let ops = buf.deleteBackward(now: t)
    term.apply(ops)
    check("first delete is single char", ops == [.backspace(1)], "ops=\(ops)")

    t += 0.40
    for _ in 2...10 {
        let stepOps = buf.deleteBackward(now: t)
        term.apply(stepOps)
        if stepOps != [.backspace(1)] {
            check("ticks 2..10 stay single-char delete", false, "got=\(stepOps)")
        }
        t += 0.09
    }
    // After 10 chars ("ssage_long" deleted), remaining is "git commit --amend me"
    check("10 single-char deletes leave expected prefix",
          buf.text == "git commit --amend me" && term.string == "git commit --amend me",
          "buf=\(buf.text.debugDescription)")

    // Tick 11 accelerates to whole-word delete ("me" -> 2 chars)
    let w1 = buf.deleteBackward(now: t)
    term.apply(w1)
    check("tick 11 accelerates to word delete ('me')",
          w1 == [.backspace(2)] && buf.text == "git commit --amend ",
          "w1=\(w1), buf=\(buf.text.debugDescription)")

    // Immediate next tick (+0.09s) is paced (skipped)
    t += 0.09
    let paced = buf.deleteBackward(now: t)
    check("intermediate repeat tick within 0.16s is paced", paced.isEmpty, "paced=\(paced)")

    // Next tick (+0.09s -> 0.18s since last word delete) deletes "amend " (6 chars)
    t += 0.09
    let w2 = buf.deleteBackward(now: t)
    term.apply(w2)
    check("next paced tick deletes trailing space + whole word ('amend ')",
          w2 == [.backspace(6)] && buf.text == "git commit --",
          "w2=\(w2), buf=\(buf.text.debugDescription)")

    // Keep holding past buffer start -> emits Ctrl+W for pre-existing remote text
    var sawCtrlW = false
    for _ in 0..<12 {
        t += 0.09
        let step = buf.deleteBackward(now: t)
        if step == [.charWithMod("w", 1)] {
            sawCtrlW = true
            break
        }
        term.apply(step)
    }
    check("holding delete past shadow buffer start emits Ctrl+W (werase) for remote prompt",
          sawCtrlW && buf.text.isEmpty,
          "sawCtrlW=\(sawCtrlW), buf=\(buf.text.debugDescription)")

    // Pausing > 0.6s resets streak back to single-char delete
    t += 0.80
    let afterPause = buf.deleteBackward(now: t)
    check("pausing resets delete-hold streak back to single backspace",
          afterPause == [.backspace(1)],
          "afterPause=\(afterPause)")
}

print("\n=== GridInstanceBuilder Layout & Run-Merging Suite ===")
do {
    final class TestAtlas: GlyphAtlasLookup {
        var asciiCalls = 0
        var graphemeCalls = 0
        func asciiUvPx(byte: UInt8, bold: Bool, italic: Bool) -> SIMD4<UInt16> {
            asciiCalls += 1
            return SIMD4<UInt16>(1, 1, 25, 49)
        }
        func graphemeUvPx(utf8: UnsafeRawBufferPointer, bold: Bool, italic: Bool, wide: Bool) -> SIMD4<UInt16> {
            graphemeCalls += 1
            return SIMD4<UInt16>(30, 1, wide ? 78 : 54, 49)
        }
    }

    check("BgInstance stride is 24 bytes (matches Metal)",
          MemoryLayout<BgInstance>.stride == 24,
          "got=\(MemoryLayout<BgInstance>.stride)")
    check("GlyphInstance stride is 32 bytes (matches Metal)",
          MemoryLayout<GlyphInstance>.stride == 32,
          "got=\(MemoryLayout<GlyphInstance>.stride)")

    // 4x1 row: 3 consecutive cells with same BG + underline, 1 wide CJK cell spanning cols 2..4?
    // Test 5x1 row: [0]='A' (bg1, ul), [1]='B' (bg1, ul), [2]='日' (wideLead, bg1), [3]=wideTail, [4]='C' (bg2)
    var cells = Data()
    var text = Data()
    func pushCell(str: String, flags: UInt16, fg: UInt32, bg: UInt32) {
        let off = UInt32(text.count)
        let utf8 = Data(str.utf8)
        text.append(utf8)
        var o = off.littleEndian
        var l = UInt16(utf8.count).littleEndian
        var f = flags.littleEndian
        var fgc = fg.littleEndian
        var bgc = bg.littleEndian
        withUnsafeBytes(of: &o) { cells.append(contentsOf: $0) }
        withUnsafeBytes(of: &l) { cells.append(contentsOf: $0) }
        withUnsafeBytes(of: &f) { cells.append(contentsOf: $0) }
        withUnsafeBytes(of: &fgc) { cells.append(contentsOf: $0) }
        withUnsafeBytes(of: &bgc) { cells.append(contentsOf: $0) }
    }
    let defFg: UInt32 = 0xFFFF_FFFF
    let defBg: UInt32 = 0x0000_00FF
    let bg1: UInt32 = 0x2233_44FF
    let bg2: UInt32 = 0x5566_77FF
    pushCell(str: "A", flags: GridAttrFlag.underlineSingle, fg: defFg, bg: bg1)
    pushCell(str: "B", flags: GridAttrFlag.underlineSingle, fg: defFg, bg: bg1)
    pushCell(str: "日", flags: GridAttrFlag.wideLead, fg: defFg, bg: bg1)
    pushCell(str: "", flags: GridAttrFlag.wideTail, fg: defFg, bg: bg1)
    pushCell(str: "C", flags: 0, fg: defFg, bg: bg2)

    let atlas = TestAtlas()
    var bgs: [BgInstance] = []
    var glyphs: [GlyphInstance] = []
    _ = GridInstanceBuilder.build(
        cols: 5, rows: 1,
        defaultFgRgba: defFg, defaultBgRgba: defBg,
        cursorVisible: false, cursorCol: 0, cursorRow: 0,
        cellsPacked: cells, textUtf8: text,
        isDarkMode: true, atlas: atlas,
        bgInstances: &bgs, glyphInstances: &glyphs
    )
    // Expect 2 merged BG quads (cols 0..4 span=4 in bg1; col 4..5 span=1 in bg2) + 1 merged underline quad (cols 0..2 span=2).
    let bg1Quad = bgs.first(where: { $0.colorRgba == bg1 && $0.span.y == 1.0 })
    let bg2Quad = bgs.first(where: { $0.colorRgba == bg2 && $0.span.y == 1.0 })
    let ulQuad = bgs.first(where: { $0.span.y < 0.2 })
    check("horizontal BG run merges across ASCII + wide char (span=4)",
          bg1Quad?.cellPos.x == 0 && bg1Quad?.span.x == 4 && bg2Quad?.cellPos.x == 4 && bg2Quad?.span.x == 1,
          "bgs=\(bgs)")
    check("horizontal underline run merges into single quad (span=2)",
          ulQuad?.cellPos.x == 0 && ulQuad?.span.x == 2 && bgs.count == 3,
          "bgs=\(bgs)")
    check("ASCII cells use O(1) asciiUvPx LUT and CJK uses graphemeUvPx",
          atlas.asciiCalls == 3 && atlas.graphemeCalls == 1 && glyphs.count == 4,
          "ascii=\(atlas.asciiCalls), grapheme=\(atlas.graphemeCalls), glyphs=\(glyphs.count)")
}

// TerminalResizeCoordinator regression tests (keyboard bounce, sheet suspend, mismatch self-heal)
do {
    let kbdUp = TerminalGridSize(cols: 48, rows: 24)
    let kbdDown = TerminalGridSize(cols: 48, rows: 43)

    // 1. Transient 48x24 -> 48x43 -> 48x24 within debounce window MUST cancel pending timer
    var rc = TerminalResizeCoordinator(debounceSeconds: 0.06, reconcileCooldownSeconds: 0.35, maxReconcileAttempts: 4)
    let a0 = rc.noteViewport(kbdUp, immediate: false, now: 1.00)
    check("first viewport size emits immediately", a0 == .emitNow(kbdUp), "got \(a0)")

    let a1 = rc.noteViewport(kbdDown, immediate: false, now: 1.01)
    guard case .schedule(let gen1, _) = a1 else {
        check("transient expand schedules debounced resize", false, "got \(a1)")
        exit(1)
    }
    let a2 = rc.noteViewport(kbdUp, immediate: false, now: 1.03)
    check("returning to lastEmitted cancels pending stale resize", a2 == .cancelPending, "got \(a2)")
    let staleFire = rc.fireScheduled(generation: gen1, now: 1.08)
    check("stale timer generation cannot overwrite live keyboard-up size",
          staleFire == nil && rc.lastEmitted == kbdUp,
          "staleFire=\(String(describing: staleFire)), lastEmitted=\(String(describing: rc.lastEmitted))")

    // 2. VerticalTabsSheet suspend suppresses 48x43 thrash while keyboard hides behind sheet
    let s1 = rc.setSuspended(true, now: 2.00)
    check("suspending without pending is no-op", s1 == .none, "got \(s1)")
    let s2 = rc.noteViewport(kbdDown, immediate: false, now: 2.01)
    check("full-height layout while suspended does not emit or schedule", s2 == .none, "got \(s2)")
    let s3 = rc.setSuspended(false, now: 2.50)
    guard case .schedule(let gen2, _) = s3 else {
        check("unsuspending schedules debounced sync", false, "got \(s3)")
        exit(1)
    }
    // Keyboard slides back up before debounce expires -> cancels pending 48x43
    let s4 = rc.noteViewport(kbdUp, immediate: false, now: 2.52)
    check("keyboard returning after sheet dismiss cancels 48x43 sync", s4 == .cancelPending, "got \(s4)")
    check("sheet-dismiss timer no longer fires stale 48x43",
          rc.fireScheduled(generation: gen2, now: 2.60) == nil && rc.lastEmitted == kbdUp,
          "lastEmitted=\(String(describing: rc.lastEmitted))")

    // 3. Self-healing reconciliation re-emits viewport size if server grid disagrees (e.g. 48x43 vs 48x24)
    let rTooSoon = rc.reconcile(grid: kbdDown, viewport: kbdUp, fitEnabled: true, now: 1.10)
    check("reconcile respects cooldown right after emit", rTooSoon == nil, "got \(String(describing: rTooSoon))")
    let rFitOff = rc.reconcile(grid: kbdDown, viewport: kbdUp, fitEnabled: false, now: 2.00)
    check("reconcile stays quiet when fit is disabled", rFitOff == nil, "got \(String(describing: rFitOff))")
    let rHeal = rc.reconcile(grid: kbdDown, viewport: kbdUp, fitEnabled: true, now: 2.00)
    check("reconcile re-emits live 48x24 when grid stays stuck at 48x43",
          rHeal == kbdUp, "got \(String(describing: rHeal))")
    let rMatched = rc.reconcile(grid: kbdUp, viewport: kbdUp, fitEnabled: true, now: 2.50)
    check("reconcile stops once grid matches viewport", rMatched == nil, "got \(String(describing: rMatched))")
}

// PaneLayoutGeometry tests
do {
    // 1. Classic 3-pane desktop split (left vim, right-top agent, right-bottom shell)
    //    with Zellij tab-bar offset at y=1 stripped automatically.
    let zj = PaneLayoutGeometry.layout(for: [
        PaneRectInput(id: 2, x: 100, y: 25, cols: 100, rows: 24, floating: false),
        PaneRectInput(id: 0, x: 0, y: 1, cols: 100, rows: 48, floating: false),
        PaneRectInput(id: 1, x: 100, y: 1, cols: 100, rows: 24, floating: false),
    ])
    check("3-pane reading order sorts top-left, top-right, bottom-right",
          zj.tiled.map(\.id) == [0, 1, 2],
          "got \(zj.tiled.map(\.id))")
    check("left pane occupies full left half",
          abs(zj.tiled[0].x - 0.0) < 0.001 && abs(zj.tiled[0].y - 0.0) < 0.001
          && abs(zj.tiled[0].width - 0.5) < 0.001 && abs(zj.tiled[0].height - 1.0) < 0.001,
          "got \(zj.tiled[0])")
    check("top-right pane occupies upper right quarter",
          abs(zj.tiled[1].x - 0.5) < 0.001 && abs(zj.tiled[1].y - 0.0) < 0.001
          && abs(zj.tiled[1].width - 0.5) < 0.001 && abs(zj.tiled[1].height - 0.5) < 0.001,
          "got \(zj.tiled[1])")
    check("bottom-right pane occupies lower right quarter",
          abs(zj.tiled[2].x - 0.5) < 0.001 && abs(zj.tiled[2].y - 0.5) < 0.001
          && abs(zj.tiled[2].width - 0.5) < 0.001 && abs(zj.tiled[2].height - 0.5) < 0.001,
          "got \(zj.tiled[2])")

    // 2. Floating panes separated out without distorting tiled bounding box
    let withFloat = PaneLayoutGeometry.layout(for: [
        PaneRectInput(id: 10, x: 0, y: 0, cols: 80, rows: 40, floating: false),
        PaneRectInput(id: 11, x: 15, y: 5, cols: 50, rows: 20, floating: true),
    ])
    check("floating pane separated from tiled rects",
          withFloat.tiled.count == 1 && withFloat.tiled[0].id == 10 && withFloat.floatingIds == [11],
          "got tiled=\(withFloat.tiled) floating=\(withFloat.floatingIds)")

    // 3. Tmux 1-cell divider between splits does not trigger overlap fallback
    let tmuxSplit = PaneLayoutGeometry.layout(for: [
        PaneRectInput(id: 0, x: 0, y: 0, cols: 59, rows: 40, floating: false),
        PaneRectInput(id: 1, x: 60, y: 0, cols: 60, rows: 40, floating: false),
    ])
    check("tmux 2-up split preserves real coordinates",
          tmuxSplit.tiled.count == 2 && abs(tmuxSplit.tiled[1].x - 0.5) < 0.001,
          "got \(tmuxSplit.tiled)")

    // 4. Degenerate (0, 0) coordinates fall back to even non-overlapping layout
    let missingCoords = PaneLayoutGeometry.layout(for: [
        PaneRectInput(id: 5, x: 0, y: 0, cols: 48, rows: 20, floating: false),
        PaneRectInput(id: 6, x: 0, y: 0, cols: 48, rows: 20, floating: false),
        PaneRectInput(id: 7, x: 0, y: 0, cols: 48, rows: 20, floating: false),
    ])
    check("missing coords fall back to 3 side-by-side columns",
          missingCoords.tiled.count == 3
          && abs(missingCoords.tiled[0].x - 0.0) < 0.001
          && abs(missingCoords.tiled[1].x - 1.0/3.0) < 0.001
          && abs(missingCoords.tiled[2].x - 2.0/3.0) < 0.001,
          "got \(missingCoords.tiled)")
}

print("\n=== Swift Input Suite: \(passed) passed, \(failed) failed ===")
if failed > 0 { exit(1) }

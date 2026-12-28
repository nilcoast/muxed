# Muxed (`zj-mobile`) — Handoff & Next Work (`todo.md`)

> Handoff for **agy**. Last commit on `main`: `5844e9d`.
> App is live on TestFlight as **Muxed** (`com.nilcoast.muxed`, App ID `6845321894`, Team `W3F78V6W2H`).

---

## Project Context

- **Architecture**: Rust workspace (`core/` = `zjm-core`, `ffi/` = `zjm-ffi` UniFFI facade, `cli/` = `zjm` CLI) + native SwiftUI/Metal iOS app (`ios/`).
  - **Zellij**: direct SSH `direct-streamlocal@openssh.com` (with `socat`/`nc`/`python3` fallback) to Zellij's Unix socket (`contract_version_1/<session>`), protobuf IPC (`proto/*.proto`, `core/src/wire.rs` cancel-safe `FrameReader`), `libghostty-vt` terminal actor (`core/src/term.rs`), graceful fallback for stock Zellij `< 0.45`.
  - **Tmux**: streaming SSH exec `tmux -C attach-session` control mode (`core/src/tmux.rs`), `capture-pane -S/-E` scrollback, `send-keys -H` input.
  - **iOS Rendering & Input**: Metal instanced quads + CoreText glyph atlas with bundled `SymbolsNerdFontMono-Regular.ttf` (`ios/Sources/GlyphAtlas.swift`, `MetalTerminalView.swift`), WCAG AA adaptive Light + Dark theme (`DesignSystem.swift`), native synchronized `UITextInput` shadow buffer (`TerminalTextBuffer.swift`, `TerminalKeyboard.swift`), `$EDITOR → stdin` scratchpad + clean Screen Select/Copy sheet (`TerminalViews.swift`).
- **Build / Test / Release Commands**:
  - `make check` — `cargo check` + `cargo clippy --workspace --all-targets -- -D warnings`
  - `make test` — 32 Rust unit tests + 17 pure-Swift `TerminalTextBuffer` tests (`tools/test-ios-input.sh`)
  - `make qa` (`tools/qa-harness.sh`) — spins up real Docker container (OpenSSH + Zellij + Tmux) and runs 24 live `zjm-ffi` E2E checks via `ffi/src/bin/zjm-qa.rs`
  - `make testflight` (`tools/release-testflight.sh --upload`) — one-command Linux → `erik-mbp` sync, release `ZjmFfi.xcframework` build, headless signing via `~/.config/muxed/muxed-ci.keychain-db`, IPA export, and TestFlight upload (uses `~/.config/muxed/testflight.env` on `erik-mbp`)
  - `tools/testflight-invite.sh <email...>` — invites TestFlight testers via App Store Connect API
  - **Note on `erik-mbp` Rust toolchain**: Homebrew `rustc` is older than `libghostty-vt`'s MSRV; always put `$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin` first on `PATH` (already done in `tools/release-testflight.sh`).

---

## Upcoming Work

### 1. Tab & Pane Selector Bug Hunt + Stress Test (HIGH PRIORITY)

**User report**: *"the tab and pane selectors need a stress test. sometimes i get the wrong one."*

**Already-spotted root causes to investigate & fix first:**

1. **`tab_id` vs `position` collision in `core/src/drive.rs` (`S2C::MobileState` + `focus_tab`)**:
   - `MobileTabMsg` (`proto/server_to_client.proto:129`) only carries `position`, `name`, `active` — **no `tab_id`**.
   - `core/src/drive.rs:530` sets `tab_id: t.position` (and `tiled_panes: 0`!).
   - Meanwhile, `discovery::list_tabs` (`list-tabs --json`) returns the real monotonic `tab_id` (e.g., `position: 6, tab_id: 42` after earlier tabs were closed).
   - Then `DriveSession::focus_tab(tab_position, tab_id)` (`core/src/drive.rs:288`) does:
     ```rust
     if tab_id > 0 { GoToTabById(tab_id) } else { GoToTab(tab_position + 1) }
     ```
     If a `MobileState` snapshot overwrote `layout`, tapping tab at `position: 6` calls `GoToTabById(6)` instead of `GoToTabById(42)` — **jumping to the wrong tab or failing!** (And tapping tab 0 sends `GoToTab(1)`, while tapping tab 1 sends `GoToTabById(1)` which may be a closed or different tab!)
   - **Fix direction**:
     - Track whether `tab_id` is authoritative (or `Option<u32>`), OR merge `MobileState` into the existing `list_session_layout` tab/pane metadata instead of clobbering `tab_id` and `tiled_panes` with `position` / `0`.
     - Even simpler and safer for Zellij: when `tab_id` came from `MobileState` (absent), pass `None` / `0` so `focus_tab` uses `GoToTab(tab_position + 1)` (1-based display index), and ONLY use `GoToTabById` when backed by real `list-tabs --json` `tab_id` — AND make sure `close_tab` / `rename_tab` also resolve the real `tab_id`!
     - Also check `tiled_panes`: when `MobileState` emits `tiled_panes: 0`, `handleTabTap` in `TerminalViews.swift:1208` thinks a multi-pane tab is single-pane and skips Exposé! Compute `tiled_panes` from `state.panes` matching `p.tab_position == t.position && !p.is_floating && !p.is_plugin`.

2. **Stale `layout` / race between `optimisticTabPosition`/`optimisticPaneId` and `statusTimer` (`ios/Sources/TerminalViews.swift:1049-1059`)**:
   - Any earlier in-flight `refresh_layout()` (e.g. from `openExpose` or a previous tap) increments `layoutGeneration`, causing `statusTimer` to clear `optimisticTabPosition` / `optimisticPaneId` with a *pre-switch* snapshot.
   - `selectPane` (`TerminalViews.swift`) checks `if layout?.activePaneId == pane.id && layout?.activeTabPosition == pane.tabPosition { return }` — if `layout` is stale or `activePaneId` drifted across clients, tapping a pane can silently no-op! Never early-return when the user explicitly taps a pane card in Exposé or Overview.
   - In `core/src/resilience.rs:972-1000`, `refresh_layout()` prefers `self.drive_opts.pane_to_focus` over the server's state; verify this doesn't fight `focus_tab` (which sets `pane_to_focus = None`) or external desktop tab switches, and verify `focus_pane` when `single_pane == true` properly un-fullscreens the old pane and fullscreens the newly focused pane (especially across tabs).

3. **Tmux tab/pane ID edge cases (`core/src/tmux.rs`)**:
   - Verify `base-index 1` / non-contiguous window IDs (`@0`, `@2`, `@7` after closing `@1`) and non-contiguous pane IDs (`%0`, `%5`, `%12`) across `select-window`, `select-pane`, `capture-pane`, and `zoom` (`resize-pane -Z`) when switching panes in `single_pane == true` mode.
   - Check whether switching from a zoomed pane in window A to a specific pane in window B leaves the wrong pane zoomed or fails to unzoom before `select-pane`.

4. **Stress test to add to `ffi/src/bin/zjm-qa.rs` (`make qa`)**:
   - Both **Zellij** and **Tmux**:
     - Create 5+ tabs, close tabs from the *middle* (forcing `tab_id != position` divergence!).
     - Create multi-pane splits (2–3 panes per tab) on multiple tabs, write a **unique marker token** inside every single pane (`MARKER_T{t}_P{p}`).
     - Rapidly cycle through tabs and panes in non-sequential order (single-pane tab → multi-pane tab pane A → same tab pane B → another tab pane C → back to pane A → close a middle tab → re-select remaining tabs/panes).
     - After **every single switch**, assert BOTH `layout.active_tab_position` / `layout.active_pane_id` AND that `viewport_plain_text()` actually displays that exact pane's unique marker (not a sibling pane or stale tab!).
     - Test with both `single_pane = true` and `single_pane = false`.

---

### 2. Mouse Input in Terminal (`MetalTerminalView` → `DriveHandle` → Zellij / Tmux)

**Goal**: Support real terminal mouse interaction on iPhone/iPad (tapping to position cursor in vim/nvim/helix/omp/claude, clicking TUI buttons/tabs/list rows, dragging selections or split dividers inside mouse-aware TUIs, and keeping keyboard focus/scrollback ergonomic).

**Design & implementation tasks**:

1. **Core protocol (`core/src/drive.rs`, `core/src/tmux.rs`, `core/src/resilience.rs`, `ffi/src/lib.rs`)**:
   - **Zellij**: already supports `ActionType::MouseEvent(MouseEventAction { event: Some(MouseEvent { ... }) })` (we already use it for `scroll_lines` in `core/src/drive.rs:304`!).
     - Add `send_mouse_event(kind: MouseKind, button: MouseButton, col: u16, row: u16, mod_mask: u8)` (`Press`, `Release`, `Motion`; `Left`, `Right`, `Middle`) emitting `MouseEvent` with `Position { line: i32::from(row), column: u64::from(col) }`.
     - Check `~/dev/zellij/zellij-server/src/tab/mouse_handler.rs:1462-1535` to verify how Zellij routes `Press` + `Release` when `terminal_wants_mouse` is true vs false (in Zellij, plain left press on an active pane when `terminal_wants_mouse == true` forwards straight to the terminal; when `false`, it starts a Zellij selection unless handled carefully — check if we should only forward mouse clicks when the pane has mouse tracking enabled, or check `libghostty-vt`'s mouse tracking mode flag!).
   - **Mouse tracking detection (`core/src/term.rs`)**:
     - Check if `libghostty-vt` exposes active DECSET mouse modes (`1000`/`1002`/`1003` + SGR `1006`). Knowing whether the active pane currently wants mouse events lets iOS decide cleanly:
       - **Pane wants mouse** → single tap sends mouse `Press` + `Release` at `(col, row)` (in addition to or without stealing keyboard focus).
       - **Pane does NOT want mouse** → single tap just focuses keyboard (no accidental Zellij selection highlight!).
   - **Tmux (`core/src/tmux.rs`)**:
     - Encode SGR mouse sequences (`\x1b[<btn;col+1;row+1M` for press/motion, `m` for release) via `send-keys -H` when mouse mode is active (or check `#{mouse_any_flag}` on the active pane).
   - **UniFFI (`ffi/src/lib.rs`)**:
     - Expose `DriveHandle::send_mouse(event_type, button, col, row, mod_mask)` and `GridBuffer.mouse_reporting: bool` (if available from `libghostty-vt`).

2. **iOS Gestures (`ios/Sources/MetalTerminalView.swift`, `ios/Sources/TerminalViews.swift`)**:
   - Add pixel-to-cell coordinate conversion in `MetalTerminalRenderer` accounting for `contentScaleFactor`, `cellSizePx`, `zoomScale`, and `scrollOffsetPx` (clamped to `0..<cols`, `0..<rows`).
   - Single tap at `(col, row)`:
     - Keep keyboard focus working naturally (`keyboardActive = true`).
     - When mouse reporting is active (or via an optional mouse toggle), emit left-click `Press` + `Release` at `(col, row)`.
   - Consider right-click / drag support (e.g. 2-finger tap = right-click or middle-click; or a quick mouse-drag mode toggle if needed for TUI sliders/text selection without conflicting with vertical touch-swipe scrollback).
   - **Conflict check**: make sure tap, long-press (Select & Copy screen), vertical pan (scrollback), and pinch (font zoom / desktop zoom) don't fight each other.

3. **Verification**:
   - Add a QA step in `ffi/src/bin/zjm-qa.rs` running a tiny python/bash SGR-mouse listener inside both Zellij and Tmux that prints received `(col, row)` clicks and asserts `send_mouse` delivers exact coordinates.

---

### 3. Remember Last Host, Session, Tab & Pane When Going Back / Relaunching

**User report**: *"make sure the last session and pane is remembered when going back"*

**Current behavior (gaps)**:
- `SessionWorkspaceView.onDisappear` stops the `DriveHandle` and discards active session/tab/pane state.
- Going back from `SessionWorkspaceView` → `HostDetailView` (or `HostListView`) and tapping the host/session again always attaches with `initialTabPosition: nil, initialPaneId: nil` (`SessionTreeView.swift:120-126`).
- On app relaunch / cold start, it always lands on `HostListView` with no quick resume or remembered last pane per session.

**Implementation tasks**:

1. **Persist last location in `AppModel` / `UserDefaults` (`ios/Sources/AppModel.swift`)**:
   - Store a lightweight `LastLocation` record:
     - **Global last active workspace**: `(hostId: UUID, session: String, mux: FfiMuxKind, tabPosition: UInt32?, paneId: UInt32?, updatedAt: Date)`
     - **Per-(hostId, session, mux) map**: remembers the last `(tabPosition, paneId)` for *every* session you visit, so switching between sessions or backing out to `HostDetailView` and re-entering any session restores the exact tab & pane you left off on!
   - Update the stored `(tabPosition, paneId)` continuously in `SessionWorkspaceView` whenever `layout` settles or the user switches tab/pane, AND on `onDisappear` / `scenePhase == .background`.

2. **Restore cleanly on navigation & back-and-forth (`ios/Sources/SessionTreeView.swift`, `ios/Sources/ZjMobileApp.swift`, `ios/Sources/TerminalViews.swift`)**:
   - When opening a session from `HostDetailView`, pass the remembered `(initialTabPosition, initialPaneId)` into `SessionWorkspaceView` (unless overridden by an explicit deep link).
   - Handle deleted/closed panes gracefully: if the remembered `paneId` no longer exists on the remote server, fall back to the remembered `tabPosition`, and if that tab is gone, fall back cleanly to the server's active tab/pane (verify `core/src/drive.rs` & `core/src/tmux.rs` don't error or disconnect when `pane_to_focus` was closed while away!).
   - On `HostListView` / `HostDetailView`, highlight the most recently used session (e.g. "Resume" quick card or subtle "last active" indicator on the host/session card) so returning after going back is 1 tap — and verify cold-launch auto-resume vs 1-tap resume feels right (1-tap Resume card or auto-pushing last session while still letting Back pop cleanly to `HostDetailView` → `HostListView`).

3. **Verification**:
   - Add unit tests for `LastLocation` persistence + fallback when a remembered `paneId` no longer exists.
   - Add a Docker QA step in `zjm-qa.rs` that attaches to tab 2 / pane B, disconnects (`handle.stop()`), re-attaches with that remembered `(tab, pane)`, and verifies it lands on the exact same pane — plus a second test where the remembered `pane_id` was killed before re-attach, verifying graceful fallback without crash or reconnect loop.

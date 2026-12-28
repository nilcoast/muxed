# plan

## Goals & Principles

- **Agnostic to agent, shell, LLM, or terminal UI**: Muxed is a fast, reliable mobile terminal multiplexer client (Zellij / Tmux over SSH), not an opinionated agent launcher or wrapper. No `presets.kdl` launchers, no LLM-specific UI chrome.
- **Distribution**: $4.99 one-time App Store binary (covers $99/yr Apple Developer Program fee) + public TestFlight link + MIT source to build/sideload. iPhone-only (`TARGETED_DEVICE_FAMILY=1`) for v1.0; iPad and Android next.
- **Spend innovation tokens only on the engine and mobile input**: `libghostty-vt` + Metal rendering, native Zellij/Tmux control over SSH without a host daemon, synchronized `UITextInput` (swipe/autocorrect/dictation), `$EDITOR` stdin scratchpad, and effortless image upload.
- **Stock iOS everywhere else**: Follow iOS HIG -- `List(.insetGrouped)`, `Form`, `ContentUnavailableView`, SF Pro with Dynamic Type, system colors/materials, and native navigation/sheet chrome. Reserve `.monospaced()` for technical literals (addresses, commands, keys, dimensions, terminal grid).
- **Vertical tabs over horizontal pill strips**: Reclaim portrait height by removing the 34pt horizontal tab bar; manage the 2-level Tab/Pane tree in a native vertical `.sheet` plus bar-swipe for quick tab stepping.

## Active Plan: Stock iOS Redesign & Feature Cut

### 1. Cut dead/off-platform features (iOS first; FFI/Rust pruning in follow-up)
- Delete `PaneExposeOverlay` and `SessionOverviewSheet` (replaced by one `VerticalTabsSheet`).
- Delete the permanent 34pt horizontal `tabBar` in `SessionWorkspaceView`.
- Delete `fitPhone` / Desktop Size pan-zoom (`allowPanZoom`, `zoomScale`, `scrollOffsetPx`, `sharedTabRowCapNotice`, `panResetKey`) -- always fit phone; pan = scrollback, pinch = font size.
- Delete `singlePane` / All Splits toggle -- always single-pane focus on phone.
- Delete `LaunchAgentSheet` (`presets.kdl` / hardcoded chips) and LLM-specific `AgentStatusBadge` chrome (keep neutral multiplexer signals: focused, bell, exited).
- Delete `mouseDragMode`, nested Zellij controls (`zjm.experimental.nested_sessions`), menu font-size items, `Jump to Bottom`, root/session toolbar theme pickers, and `doubleSpacePeriod` toggle (off in raw terminal; native in `$EDITOR`).

### 2. Strip `DesignSystem.swift` to terminal palette + haptics
- File: `ios/Sources/DesignSystem.swift`
- Delete `ZjmTheme.configureAppearance()`, custom UI hex palette, `ZjmType`, `ZjmCardModifier`, `ZjmCardButtonStyle`, `ZjmBadge`, `ZjmBanner`, `ZjmSectionHeader`, `ZjmPrimaryButtonStyle`.
- Keep `TerminalPalette` (Metal bg/fg/cursor for dark/light), `ZjmAppearanceMode`, `ZjmHaptics`, and a lightweight native-material `ZjmToast` capsule.

### 3. Stock iOS navigation, lists, forms, and Settings
- File: `ios/Sources/ZjMobileApp.swift`
  - Remove `ZjmTheme.configureAppearance()` and global `.tint(ZjmTheme.accentCrimson)` override.
  - `HostListView`: `List(.insetGrouped)` (`Resume` + `Hosts`), standard `NavigationLink` rows, `ContentUnavailableView` empty state, 2-button toolbar (`gearshape` Settings, `plus` Add Host). Drop `quickDeviceKeyCard`.
  - `HostEditorSheet`: stock `Form` with toolbar `Cancel`/`Save` only.
  - Consolidate `DeviceKeySheet`, `AboutAppSheet`, and global prefs (Appearance, Font Size stepper, Autocorrect) into one `SettingsSheet` (`Form` with `Device SSH Key` subpage).
- File: `ios/Sources/SessionTreeView.swift`
  - `HostDetailView`: `List(.insetGrouped)` + `.refreshable`. Drop `telemetryStrip` (show resolved route in section footer). Native TOFU mismatch section, standard `NavigationLink` session rows, `ContentUnavailableView` empty state.
  - `CreateSessionSheet`: stock `Form` (`TextField` + segmented `Picker`), toolbar `Cancel`/`Create`.
  - Add `VerticalTabsSheet`: `NavigationStack` + `List(.insetGrouped)`, `.presentationDetents([.medium, .large])`. One `Section` per Tab (header with tab name, bell indicator, split/rename/close menu); rows for each pane (title, `.caption.monospaced()` command + `colsxrows`, checkmark on active pane, swipe-to-close, rename/split context menu); bottom toolbar with `+ New Tab`, summary, `Done`.

### 4. Slim `SessionWorkspaceView`, `TerminalKeyboardBar`, and `MetalTerminalView`
- File: `ios/Sources/TerminalViews.swift`
  - Nav bar: standard `< Host`, principal `session` + `tab · pane` subtitle (tap opens `VerticalTabsSheet`, horizontal swipe steps prev/next tab), warning pill only when `linkState != .live`, trimmed `ellipsis.circle` menu (`Tabs & Panes`, `Select & Copy Screen`, `Attach Image` [Camera / Photo Library / Clipboard], `Reconnect`).
  - Restyle `TerminalScreenCopySheet` and `TerminalStdinEditorSheet` with system colors/materials and standard toolbar actions.
- File: `ios/Sources/TerminalKeyboard.swift`
  - Restyle `TerminalKeyboardBar` to match the stock iOS keyboard (`secondarySystemBackground` bar, `systemBackground`/`tertiarySystemBackground` rounded keycaps, system tint sticky `CTRL`, `.orange` sticky `ALT`).
  - Drop scrollable-bar camera menu; swap pinned-right `Select & Copy` button for thumb-reachable **Vertical Tabs** button (`[Tabs, $EDITOR, Paste, Keyboard]`).
- File: `ios/Sources/MetalTerminalView.swift`
  - Remove pan/zoom and `mouseDragMode` branches.

### 5. Follow-up (Phase 2, optional after iOS lands)
- Prune unused `presets.kdl`, `fetchPanePreviews`, and nested-session FFI/CLI code if not needed in `zjm` CLI.

### Verification
- `make check test` (Rust workspace + `tools/test-ios-input.sh`)
- `xcodegen generate` + iOS build (`make ios` / CI Xcode build)
- Visual & daily-driver check on iPhone (portrait + landscape, light + dark, keyboard up + down, vertical tabs sheet, bar-swipe tab switch, `$EDITOR`, image upload)

---

## Earlier Context & Milestones (Completed)

Prior attempts:
- stock `zellij web` (xterm.js) behind traefik
- `~/dev/zellij-touch` spike
- `~/dev/zellij-native` (touchd sidecar + wasm PWA)

Limits:
- web on iOS: background socket kills, `dvh`, IME quirks
- touchd: hosted daemon, ingress, token cookie
- no session/agent management

Target: Rex-like (superlogical.com, libghostty-based), but a client for
existing zellij; tmux next. Native iOS then Android, shared Rust core, SSH
over tailnet.

## Decisions

- host: no daemon, SSH only (streamlocal + exec)
- render: watch (per-pane subscribe) + drive (attach at phone size)
- resilience: fast reattach + resubscribe snapshot; no mosh
- platform: iOS first, native renderers; Android second
- agents: presets + status
- auth: Tailscale SSH `none` first, device key fallback
- repo: standalone; port from zellij-native, no shared crate yet

## Milestones

M0 spikes (linux):
- russh `direct-streamlocal` to a zellij socket: via sshd, via Tailscale SSH;
  if refused, exec `socat` fallback
- prost round trip: `SubscribeToPaneRenders` against live 0.46
- libghostty-vt builds: `aarch64-apple-ios` (erik-mbp),
  `aarch64-linux-android` (NDK r26c)
- minimal `AttachClient` `cli_assets`; mirror `remote_attach` + web client

M1 core + `zjm` cli:
- `zjm sessions HOST`
- `zjm panes HOST SESS`
- `zjm watch HOST SESS PANE`
- `zjm drive HOST SESS`
- `zjm run HOST SESS -- cmd`
- e2e against sandboxed zellij + sshd

M2 resilience: reconnect state machine, keepalive, timing logs; e2e kills TCP
mid-stream, asserts resubscribe snapshot

M3 ffi + iOS:
- host list, session/tab/pane tree, watch view
- drive view + keyboard accessory row (esc ctrl tab arrows)
- Metal grid from snapshot

M4 agents: presets, launch sheet, status badges, Claude hook script in
dotfiles, ntfy deep links

M5 drive local echo, selection/copy (OSC 52)

M6 Android: Compose + Canvas grid, cargo-ndk, Keystore keys

Later: tmux control mode (`tmux -CC` over exec; `%output` per pane fits watch)

## Risks

- IPC contract not public; pin zellij commit, regenerate on bump
- cursor in `PaneRenderUpdate` is a local patch (erik/touch); upstream PR or
  carry it
- full-viewport updates, not diffs; measure on cellular
- `SetMobileRenderPreferences` coerced back right after attach; send after
  first `Render`
- russh 0.6x churn + advisories; pin >= 0.65.2
- UniFFI on Android loads via JNA (no `JNI_OnLoad`); check russh/crypto init
- zig: local 0.15.2, libghostty-rs wants 0.17
- Tailscale SSH streamlocal support unverified

## Verification

- `make check test`: core unit tests on ported fixtures
- `make e2e`: `tools/e2e-server.sh` (sandboxed zellij + localhost sshd); `zjm`
  exercises sessions/panes/watch/drive/run, kills the connection, asserts
  reconnect snapshot
- tailnet: `zjm watch framework-desktop personal terminal_1` from erik-mbp, then
  iOS simulator, then device
- latency targets: key->Render < 50 ms, foreground->first frame < 300 ms

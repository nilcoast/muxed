# arch

```
phone                                  host (tailnet, sshd or tailscale ssh)
┌──────────── Swift / Kotlin UI ──┐
│ host list, session tree, grid    │
└──────────── UniFFI ──────────────┘
┌──────────── zjm-core (Rust) ─────┐   ssh conn (russh), N channels
│ ssh   : russh client, reconnect  │──exec──────> zellij list/run/attach -b
│ wire  : prost from vendored .proto──streamlocal─> $XDG_RUNTIME_DIR/zellij/
│ watch : SubscribeToPaneRenders   │                contract_version_1/<sess>
│ drive : AttachClient + Key msgs  │
│ term  : libghostty-vt per view   │
└──────────────────────────────────┘
```

## Transport

- one SSH connection per host, channels multiplexed:
  - exec: control (list sessions, `zellij run`, `attach -b`, presets file)
  - streamlocal (`direct-streamlocal@openssh.com`): one per IPC client
- fallback if streamlocal refused (Tailscale SSH?): exec
  `socat - UNIX-CONNECT:<sock>`
- socket dir: resolve `$XDG_RUNTIME_DIR` over exec once per connection

## Wire

- zellij IPC: u32-LE length prefix + prost protobuf
  (`~/dev/zellij/zellij-utils/src/ipc.rs:496`)
- `.proto` vendored in `proto/` from `~/dev/zellij` erik/touch
  (`zellij-utils/src/client_server_contract/`); prost-build, no zellij-utils dep
- contract: `CLIENT_SERVER_CONTRACT_VERSION = 1`, no handshake; pin a zellij
  commit, fail loudly on undecodable messages

## Discovery

- sessions: exec `ls` socket dir + `session-metadata.kdl`
  (`list-sessions` has no json)
- tabs/panes: exec `zellij -s S action list-panes -j` / `list-tabs -j`,
  polled while the view is open

## Watch mode

- `SubscribeToPaneRenders{pane_ids, ansi:true}`
- no attach, no resize, no client slot
- each update: full viewport ANSI rows + cursor (erik/touch patch); not diffs
- rows written into a libghostty-vt `Terminal` sized from `list-panes`
  geometry (home + rows + CUP)
- pinch zoom, horizontal pan at desktop geometry
- plugin panes: not watchable (render only with an attached client)

## Drive mode

- streamlocal `AttachClient` + `TerminalResize` at phone cols/rows
- `SetMobileRenderPreferences{single_pane:true}`, sent after first `Render`
  (coerced back if sent at attach, per `~/dev/zellij/plan.md`)
- `Render` ANSI -> libghostty-vt
- input: structured `Key{KeyWithModifier}` from native key events
- shrink avoidance: drive targets phone-owned tabs/sessions; confirm before
  driving a tab shared with the desktop

## Render

- one path: both modes -> libghostty-vt `RenderState`
- snapshot (cells, styles, cursor) crosses FFI as a flat buffer
- UI pulls on frame tick when dirty
- iOS: Metal, CoreText glyph atlas
- Android: Compose Canvas

## Threading

- tokio for ssh + wire
- one owner thread per terminal (libghostty-vt types are `!Send`)

## Resilience

- `connecting -> live -> stale -> reconnecting -> live`
- triggers: `NWPathMonitor` change, scenePhase active, keepalive miss (~5s)
- reconnect: reopen channels, resubscribe; `is_initial` = full snapshot, no
  client-side sync
- drive re-attach restores phone size
- local echo: prediction ported from zellij-native, drive mode only
- background: no socket held; agent pings via ntfy

## Auth

- try `none` (Tailscale SSH accepts when tailscaled owns :22)
- fallback: ed25519 in Keychain or Secure Enclave p256
  (`ecdsa-sha2-nistp256`); app shows pubkey for `authorized_keys`
- host key: TOFU, pinned per host in Keychain

## Agents

- presets: host `~/.config/zj-mobile/presets.kdl` (name, cwd, cmd, target)
- launch: `zellij -s S run -n NAME --cwd D -- cmd` or
  `zellij attach -b NAME -- cmd`
- status: `list-panes -j` `exited`/`exit_status`; pane title prefix
  (`working`/`waiting`/`done`) set by Claude Code hooks
- notify: ntfy; deep link `zjm://host/session/pane`

## Layout

```
README.md
Makefile            all check fix test e2e proto ios android
proto/              vendored zellij .proto
core/               zjm-core: ssh, wire, watch, drive, term, agents
ffi/                uniffi facade: types, async fns, snapshot buffer
cli/                zjm: headless driver of core for linux dev + e2e
ios/                xcodegen project.yml, SwiftUI, Metal grid
android/            later
tools/e2e-server.sh sandboxed zellij + localhost sshd
```

## Ported from zellij-native

- `touchd/src/zellij/{subscribe,list_panes,actions,control}.rs` -> onto prost
  types
- `touchd/src/zellij/fixtures` -> core tests
- local echo prediction from `core/`
- `tools/e2e-server.sh`

## Deps

- russh >= 0.65.2
- prost / prost-build
- libghostty-vt (Uzaaft/libghostty-rs, MIT); zig 0.17, `GHOSTTY_SOURCE_DIR`
  pinned to a vt tag
- uniffi

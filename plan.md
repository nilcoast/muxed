# plan

## Context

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

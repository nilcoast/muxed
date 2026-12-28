# Muxed

iOS SSH client for existing zellij and tmux sessions. No host server or daemon— it connects over SSH to the session socket (`direct-streamlocal` for zellij, `tmux -C` for tmux) and renders with `libghostty-vt` over Metal.

[Demo & docs](https://muxed.nilcoast.com/) / [Join TestFlight beta](https://testflight.apple.com/join/GX2PcHfu) / [Writeup](https://nilcoast.com/blog/muxed/)

Works with whatever runs inside the pane (shell, editor, TUI, coding agent).

- **Zellij**: SSH `direct-streamlocal` (or `socat`/`nc` fallback) straight into the session Unix socket via protobuf IPC
- **Tmux**: streaming `tmux -C` control mode over SSH exec
- **Rendering**: `libghostty-vt` terminal state in Rust (`zjm-core`) over UniFFI (`zjm-ffi`) into a Metal instanced grid + CoreText glyph atlas on iOS (`ios/`)
- **Input**: synchronized `UITextInput` shadow buffer (swipe typing, autocorrect, dictation), stock-styled accessory bar, `$EDITOR` stdin scratchpad, cursor trackpad, OSC 52 clipboard, photo upload over SSH
- **Navigation**: stock iOS host/session lists, vertical tab/pane sheet with title-bar swipe, `muxed://` / `zjm://` deep links, last-pane restore, automatic reconnect across network changes and foreground resume

## Repo layout

- `core/` (`zjm-core`): SSH transport, Zellij wire + drive/watch, Tmux control mode, `libghostty-vt` actor, local echo prediction, reconnect state machine
- `ffi/` (`zjm-ffi`): UniFFI facade for Swift/Kotlin + live Docker QA binary (`zjm-qa`)
- `cli/` (`zjm`): headless Linux/macOS CLI driver
- `ios/`: SwiftUI + Metal iOS app (`XcodeGen` via `ios/project.yml`)
- `bench/`: terminal + draw microbenchmarks
- `proto/`: vendored upstream Zellij protobuf definitions
- `tools/`: iOS XCFramework build, Swift input tests, Docker E2E QA harness, TestFlight scripts

More notes: [arch.md](arch.md).

## Building & testing

Requirements: Rust stable, `protoc`, Zig `0.17.1` (for `libghostty-vt`), Docker (for `make qa`). iOS builds also need Xcode 16+, `xcodegen`, and Rust `aarch64-apple-ios` / `aarch64-apple-ios-sim` targets.

```sh
make check   # cargo check + clippy (-D warnings)
make test    # Rust workspace unit tests + Swift input suite
make qa      # Docker container (sshd + Zellij + Tmux) live E2E suite
make ios     # build ZjmFfi.xcframework + generate ios/Muxed.xcodeproj (macOS)
```

## License

MIT — see [LICENSE](LICENSE).

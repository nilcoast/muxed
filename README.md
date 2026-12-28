# Muxed

Native iOS client and Rust core for driving existing Zellij and Tmux sessions over SSH. No host daemon.

- **Zellij**: direct SSH `direct-streamlocal` (with `socat`/`nc` fallback) to the session Unix socket, protobuf IPC, upstream Zellij 0.45+ (with graceful fallback on older releases)
- **Tmux**: streaming `tmux -C` control mode over SSH exec
- **Rendering**: shared `libghostty-vt` terminal state in Rust (`zjm-core`) crossing UniFFI (`zjm-ffi`) into a Metal instanced grid + CoreText glyph atlas on iOS (`ios/`)
- **Mobile input**: synchronized `UITextInput` shadow buffer (autocorrect, swipe typing, dictation), hardware-style accessory bar, `$EDITOR` stdin scratchpad, trackpad cursor gears, mouse clicks/scrollback, OSC 52 clipboard, photo upload to host
- **Sessions & agents**: host/session/tab/pane tree, Exposé pane previews, agent presets + status badges, `muxed://` / `zjm://` deep links, last-pane restore, automatic reconnect on network roaming and foreground resume

## Repo layout

- `core/` (`zjm-core`): SSH transport, Zellij wire + drive/watch, Tmux control mode, `libghostty-vt` actor, local echo prediction, reconnect state machine
- `ffi/` (`zjm-ffi`): UniFFI facade for Swift/Kotlin + live Docker QA binary (`zjm-qa`)
- `cli/` (`zjm`): headless Linux/macOS CLI driver
- `ios/`: SwiftUI + Metal iOS app (`XcodeGen` via `ios/project.yml`)
- `bench/`: terminal + draw microbenchmarks
- `proto/`: vendored upstream Zellij protobuf definitions
- `tools/`: iOS XCFramework build, Swift input tests, Docker E2E QA harness, TestFlight scripts

More notes: [arch.md](arch.md), [plan.md](plan.md).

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

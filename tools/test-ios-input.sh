#!/usr/bin/env bash
# Run pure-Swift unit tests for TerminalTextBuffer (UITextInput synchronization engine).
set -euo pipefail
REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
TMP_SWIFT="$(mktemp /tmp/zjm-input-tests.XXXXXX.swift)"
trap 'rm -f "$TMP_SWIFT"' EXIT

cat "${REPO_ROOT}/ios/Sources/TerminalTextBuffer.swift" \
    "${REPO_ROOT}/ios/Sources/SessionLocationStore.swift" \
    "${REPO_ROOT}/ios/Sources/TerminalTrackpad.swift" \
    "${REPO_ROOT}/ios/Sources/GridInstanceBuilder.swift" \
    "${REPO_ROOT}/ios/Sources/TerminalResizeCoordinator.swift" \
    "${REPO_ROOT}/ios/Sources/PaneLayoutGeometry.swift" \
    "${REPO_ROOT}/tools/test-ios-input.swift" > "$TMP_SWIFT"
# Remove duplicate `import Foundation` from concatenated script (portable across GNU & BSD)
awk 'NR == 1 || $0 != "import Foundation"' "$TMP_SWIFT" > "${TMP_SWIFT}.clean"
mv "${TMP_SWIFT}.clean" "$TMP_SWIFT"
swift "$TMP_SWIFT"

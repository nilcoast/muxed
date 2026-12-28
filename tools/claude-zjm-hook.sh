#!/usr/bin/env bash
# Claude Code hook helper for zj-mobile:
#   - Renames the current Zellij pane with a `working:` / `waiting:` / `done:` prefix
#   - Optionally publishes an ntfy notification with a `zjm://<host>/<session>/<pane>` deep link
#
# Usage in Claude Code settings.json hooks:
#   UserPromptSubmit / PreToolUse  -> tools/claude-zjm-hook.sh working
#   Notification / PermissionReq   -> tools/claude-zjm-hook.sh waiting
#   Stop                           -> tools/claude-zjm-hook.sh done
#
# Env:
#   ZJM_NTFY_URL    e.g. https://ntfy.sh/my-topic (if set, notifies on waiting/done)
#   ZJM_HOST_NAME   tailnet hostname override (defaults to `hostname -s`)
set -euo pipefail

state="${1:-working}"
shift || true
label="${*:-$(basename "$PWD")}"

if [ -n "${ZELLIJ_SESSION_NAME:-}" ] && [ -n "${ZELLIJ_PANE_ID:-}" ]; then
  zellij action rename-pane "${state}: ${label}" >/dev/null 2>&1 || true
fi

if [ -n "${ZJM_NTFY_URL:-}" ] && { [ "$state" = "waiting" ] || [ "$state" = "done" ]; }; then
  host="${ZJM_HOST_NAME:-$(hostname -s)}"
  session="${ZELLIJ_SESSION_NAME:-default}"
  pane="${ZELLIJ_PANE_ID:-}"
  deep_link="zjm://${host}/${session}"
  if [ -n "$pane" ]; then
    deep_link="${deep_link}/${pane}"
  fi
  curl -fsS -m 5 \
    -H "Title: ${state}: ${label}" \
    -H "Click: ${deep_link}" \
    -H "Tags: robot" \
    -d "${host} / ${session} (${pane:-session})" \
    "$ZJM_NTFY_URL" >/dev/null 2>&1 || true
fi

#!/usr/bin/env bash
# Sandboxed zellij session + localhost sshd for M0/M1/M2 verification and e2e tests.
# Nothing here sees live user sessions: socket dir, config, sshd keys, and cache live under ROOT,
# and outer ZELLIJ* variables are stripped.
#
#   tools/e2e-server.sh start ROOT [PORT]   start sandboxed zellij + sshd; prints env exports
#   tools/e2e-server.sh stop ROOT           tear down sshd + zellij and remove ROOT
#   tools/e2e-server.sh run                 start, run M0/M1 smoke checks with target/debug/zjm, stop
set -euo pipefail

sandbox_env() {
  export ZELLIJ_SOCKET_DIR="$1/sock"
  export ZELLIJ_CONFIG_FILE="$1/config.kdl"
  export ZELLIJ_CONFIG_DIR="$1"
  export XDG_CACHE_HOME="$1/cache"
  unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
}

stop_sandbox() {
  local root="$1"
  [ -d "$root" ] || return 0
  if [ -f "$root/sshd.pid" ]; then
    kill "$(cat "$root/sshd.pid")" 2>/dev/null || true
  fi
  if [ -f "$root/client.pid" ]; then
    kill "$(cat "$root/client.pid")" 2>/dev/null || true
  fi
  sandbox_env "$root"
  zellij kill-all-sessions -y >/dev/null 2>&1 || true
  zellij delete-all-sessions -y -f >/dev/null 2>&1 || true
  rm -rf "$root"
}

pick_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

start_sandbox() {
  local root="$1"
  local port="${2:-$(pick_port)}"
  local name="zjm-e2e-$$"
  local zellij_bin
  zellij_bin=$(command -v zellij)

  mkdir -p "$root/sock" "$root/cache" "$root/ssh"
  chmod 700 "$root/ssh"

  # Sandboxed zellij config + single-pane bare layout
  cat > "$root/config.kdl" <<EOF
default_shell "/bin/sh"
session_serialization false
show_startup_tips false
show_release_notes false
layout_dir "$root"
default_layout "bare"
EOF
  printf 'layout {\n    pane\n}\n' > "$root/bare.kdl"

  # Ephemeral SSH host + client ed25519 keys
  ssh-keygen -q -t ed25519 -N "" -f "$root/ssh/host_ed25519"
  ssh-keygen -q -t ed25519 -N "" -f "$root/ssh/client_ed25519"
  cp "$root/ssh/client_ed25519.pub" "$root/ssh/authorized_keys"
  chmod 600 "$root/ssh/authorized_keys"

  cat > "$root/ssh/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $root/ssh/host_ed25519
PidFile $root/sshd.pid
AuthorizedKeysFile $root/ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowStreamLocalForwarding yes
AllowTcpForwarding yes
PermitUserEnvironment yes
Subsystem sftp internal-sftp
LogLevel INFO
EOF

  /usr/sbin/sshd -f "$root/ssh/sshd_config" -E "$root/sshd.log"

  sandbox_env "$root"
  "$zellij_bin" attach --create-background "$name"
  # Keep one desktop-sized PTY client attached so panes spawn at 120x40.
  script -qfec "stty rows 40 cols 120; exec '$zellij_bin' attach '$name'" /dev/null \
    </dev/null >/dev/null 2>&1 &
  echo $! > "$root/client.pid"

  local pane_id=""
  for _ in $(seq 1 150); do
    local json
    if json=$("$zellij_bin" -s "$name" action list-panes --all --json 2>/dev/null); then
      pane_id=$(python3 -c '
import json, sys
for p in json.loads(sys.argv[1]):
    if not p.get("is_plugin"):
        print(p["id"])
        break
' "$json" 2>/dev/null || true)
      if [ -n "$pane_id" ]; then
        break
      fi
    fi
    sleep 0.1
  done
  [ -n "$pane_id" ] || { echo "timed out waiting for terminal pane" >&2; exit 1; }

  local sock_dir
  sock_dir=$(find "$root/sock" -mindepth 1 -maxdepth 1 -type d | head -1)
  [ -n "$sock_dir" ] || { echo "no zellij socket dir under $root/sock" >&2; exit 1; }

  # Wait until sshd accepts TCP
  for _ in $(seq 1 50); do
    if python3 -c "import socket; s=socket.create_connection(('127.0.0.1', $port), 0.2); s.close()" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done

  cat <<EOF
E2E_ROOT=$root
E2E_PORT=$port
E2E_KEY=$root/ssh/client_ed25519
E2E_SOCK_DIR=$sock_dir
E2E_SESSION=$name
E2E_PANE_ID=$pane_id
EOF
}

cmd="${1:-run}"
case "$cmd" in
  start)
    start_sandbox "$2" "${3:-}"
    ;;
  stop)
    stop_sandbox "$2"
    ;;
  run)
    here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
    zjm="$here/target/debug/zjm"
    root=$(mktemp -d "${TMPDIR:-/tmp}/zjm-e2e.XXXXXX")
    trap 'stop_sandbox "$root"' EXIT

    eval "$(start_sandbox "$root")"
    echo "==> sandbox ready: port=$E2E_PORT session=$E2E_SESSION pane=$E2E_PANE_ID sock_dir=$E2E_SOCK_DIR"
    echo "==> 1. zjm sessions"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" sessions 127.0.0.1 | grep -qx "$E2E_SESSION"

    echo "==> 2. zjm panes + tabs"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" panes 127.0.0.1 "$E2E_SESSION"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" tabs 127.0.0.1 "$E2E_SESSION"

    echo "==> 3. zjm watch (direct-streamlocal -> libghostty-vt RenderState)"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" --no-socat-fallback \
      watch 127.0.0.1 "$E2E_SESSION" "terminal_$E2E_PANE_ID" --frames 1

    echo "==> 4. zjm drive (AttachClient + SetMobileRenderPreferences + Key -> libghostty-vt RenderState)"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" --no-socat-fallback \
      drive 127.0.0.1 "$E2E_SESSION" --cols 60 --rows 24 \
      --send "echo ZJM_M1_DRIVE_OK" --expect "ZJM_M1_DRIVE_OK"

    echo "==> 5. zjm run (launch pane in session)"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" \
      run 127.0.0.1 "$E2E_SESSION" -n "e2e-runner" -- /bin/sh -c "echo ZJM_RUN_OK; sleep 30"

    sleep 0.5
    RUN_PANE=$("$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" --json panes 127.0.0.1 "$E2E_SESSION" \
      | python3 -c 'import json,sys; ps=json.load(sys.stdin); print(next(p["id"] for p in ps if p["title"]=="e2e-runner"))')
    echo "==> 6. zjm watch newly launched pane terminal_$RUN_PANE"
    "$zjm" --port "$E2E_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" --no-socat-fallback \
      watch 127.0.0.1 "$E2E_SESSION" "terminal_$RUN_PANE" --frames 1 | grep -q "ZJM_RUN_OK"
    echo "==> 7. M2 resilience: kill TCP mid-stream and assert resubscribe snapshot"
    PROXY_PORT=$(pick_port)
    python3 - "$PROXY_PORT" "$E2E_PORT" "$root/proxy.ready" "$root/proxy.log" <<'PY' &
import asyncio, sys
listen_port = int(sys.argv[1])
target_port = int(sys.argv[2])
ready_path = sys.argv[3]
log_path = sys.argv[4]
conn_count = 0

async def pipe(r, w):
    try:
        while True:
            data = await r.read(16384)
            if not data:
                break
            w.write(data)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass

async def handle(cr, cw):
    global conn_count
    conn_count += 1
    idx = conn_count
    ur, uw = await asyncio.open_connection("127.0.0.1", target_port)
    t1 = asyncio.create_task(pipe(cr, uw))
    t2 = asyncio.create_task(pipe(ur, cw))
    if idx == 1:
        # Allow initial SSH handshake + SubscribeToPaneRenders + first snapshot, then drop TCP.
        await asyncio.sleep(0.6)
        with open(log_path, "a") as f:
            f.write("killed conn 1\n")
        cw.close()
        uw.close()
        t1.cancel()
        t2.cancel()
        return
    await asyncio.gather(t1, t2, return_exceptions=True)

async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", listen_port)
    with open(ready_path, "w") as f:
        f.write("ready\n")
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
PY
    PROXY_PID=$!
    trap 'kill "$PROXY_PID" 2>/dev/null || true; stop_sandbox "$root"' EXIT
    for _ in $(seq 1 50); do
      [ -f "$root/proxy.ready" ] && break
      sleep 0.05
    done
    RECON_OUT=$("$zjm" --port "$PROXY_PORT" -i "$E2E_KEY" --sock-dir "$E2E_SOCK_DIR" --no-socat-fallback \
      watch 127.0.0.1 "$E2E_SESSION" "terminal_$RUN_PANE" \
      --reconnect --keepalive-secs 1 --expect-reconnects 1 --timeout-secs 15)
    printf '%s\n' "$RECON_OUT"
    printf '%s\n' "$RECON_OUT" | grep -q "state Connecting -> Live"
    printf '%s\n' "$RECON_OUT" | grep -q "state Live -> Stale"
    printf '%s\n' "$RECON_OUT" | grep -q "state Stale -> Reconnecting"
    printf '%s\n' "$RECON_OUT" | grep -q "state Reconnecting -> Live"
    printf '%s\n' "$RECON_OUT" | grep -q "reconnect#1 resubscribe snapshot received"
    printf '%s\n' "$RECON_OUT" | grep -q "ZJM_RUN_OK"
    kill "$PROXY_PID" 2>/dev/null || true
    echo "==> ALL M1+M2 E2E CHECKS PASSED"
    ;;
  *)
    echo "usage: $0 {start ROOT [PORT]|stop ROOT|run}" >&2
    exit 2
    ;;
esac

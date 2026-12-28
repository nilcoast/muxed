#!/usr/bin/env bash
# Build and run the zj-mobile QA container (real OpenSSH + Zellij + Tmux) and execute
# the `zjm-qa` harness exercising `zjm-ffi` against it.
#
# Usage:
#   tools/qa-harness.sh              # build image + zjm-qa, start container, run QA, tear down
#   tools/qa-harness.sh --keep       # keep container running after QA for manual inspection / iOS Simulator attach
#   tools/qa-harness.sh --only-up    # start container and print connection details without running zjm-qa
set -euo pipefail
REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
QA_DIR="${REPO_ROOT}/tools/qa"
IMAGE_NAME="zjm-qa:latest"
CONTAINER_NAME="zjm-qa-$$"
KEEP=0
ONLY_UP=0
EXTRA_ARGS=()

for arg in "$@"; do
    case "$arg" in
        --keep) KEEP=1 ;;
        --only-up) ONLY_UP=1; KEEP=1 ;;
        *) EXTRA_ARGS+=("$arg") ;;
    esac
done

ZELLIJ_BIN="${ZELLIJ_BIN:-$(readlink -f "$(command -v zellij)")}"
if [ ! -x "$ZELLIJ_BIN" ]; then
    echo "ERROR: zellij binary not found at $ZELLIJ_BIN" >&2
    exit 1
fi

TMP_CTX="$(mktemp -d /tmp/zjm-qa-ctx.XXXXXX)"
KEY_DIR="$(mktemp -d /tmp/zjm-qa-keys.XXXXXX)"

cleanup() {
    rm -rf "$TMP_CTX"
    if [ "$KEEP" -eq 0 ]; then
        docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
        rm -rf "$KEY_DIR"
    fi
}
trap cleanup EXIT

# Generate ephemeral Ed25519 keypair for this QA run
ssh-keygen -q -t ed25519 -N "" -f "${KEY_DIR}/client_ed25519"
PUB_KEY="$(cat "${KEY_DIR}/client_ed25519.pub")"

# Assemble Docker build context (Dockerfile + entrypoint + host zellij binary)
cp "${QA_DIR}/Dockerfile" "${TMP_CTX}/Dockerfile"
cp "${QA_DIR}/entrypoint.sh" "${TMP_CTX}/entrypoint.sh"
cp "${ZELLIJ_BIN}" "${TMP_CTX}/zellij"

echo "[qa] Building QA container image (${IMAGE_NAME})..."
docker build -q -t "${IMAGE_NAME}" "${TMP_CTX}" >/dev/null

# Pick an ephemeral host port
SSH_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

echo "[qa] Starting container ${CONTAINER_NAME} on 127.0.0.1:${SSH_PORT}..."
docker run -d --rm \
    --name "${CONTAINER_NAME}" \
    -p "127.0.0.1:${SSH_PORT}:2222" \
    -e "QA_SSH_PORT=2222" \
    -e "QA_AUTHORIZED_KEY=${PUB_KEY}" \
    "${IMAGE_NAME}" >/dev/null

# Wait until sshd accepts connections AND both zellij + tmux are seeded
# Wait until sshd actually serves its SSH-2.0 banner (docker-proxy accepts TCP early)
echo "[qa] Waiting for sshd banner + zellij + tmux inside container..."
SSH_READY=0
for _ in $(seq 1 150); do
    if python3 -c "
import socket, sys
s = socket.create_connection(('127.0.0.1', ${SSH_PORT}), 0.5)
s.settimeout(0.5)
b = s.recv(16)
s.close()
sys.exit(0 if b.startswith(b'SSH-2.0-') else 1)
" 2>/dev/null; then
        SSH_READY=1
        break
    fi
    sleep 0.1
done
if [ "$SSH_READY" -ne 1 ]; then
    echo "ERROR: timed out waiting for sshd banner:" >&2
    docker logs "${CONTAINER_NAME}" >&2 || true
    exit 1
fi
# Confirm container did not crash
if ! docker ps --format '{{.Names}}' | grep -qx "${CONTAINER_NAME}"; then
    echo "ERROR: container ${CONTAINER_NAME} exited prematurely:" >&2
    docker logs "${CONTAINER_NAME}" >&2 || true
    exit 1
fi

if [ "$ONLY_UP" -eq 1 ]; then
    cat <<EOF
QA container ready:
  CONTAINER=${CONTAINER_NAME}
  HOST=127.0.0.1
  PORT=${SSH_PORT}
  USER=qa
  KEY=${KEY_DIR}/client_ed25519
  SOCK_DIR=/tmp/zellij-qa
Stop with: docker rm -f ${CONTAINER_NAME} && rm -rf ${KEY_DIR}
EOF
    exit 0
fi

echo "[qa] Building zjm-qa binary..."
cargo build --manifest-path "${REPO_ROOT}/Cargo.toml" -p zjm-ffi --features qa --bin zjm-qa

echo "[qa] Running E2E QA suite against container..."
set +e
"${REPO_ROOT}/target/debug/zjm-qa" \
    --host 127.0.0.1 \
    --port "${SSH_PORT}" \
    --user qa \
    --key-path "${KEY_DIR}/client_ed25519" \
    --password "zjm-qa-pass" \
    --sock-dir /tmp/zellij-qa \
    "${EXTRA_ARGS[@]}"
RC=$?
set -e

if [ "$RC" -ne 0 ]; then
    echo "[qa] Container logs (last 40 lines):" >&2
    docker logs --tail 40 "${CONTAINER_NAME}" >&2 || true
fi

if [ "$KEEP" -eq 1 ]; then
    echo "[qa] Keeping container ${CONTAINER_NAME} running on 127.0.0.1:${SSH_PORT} (key: ${KEY_DIR}/client_ed25519)"
fi

exit "$RC"

#!/usr/bin/env bash
set -euo pipefail

DEMO_USER="demo"
DEMO_HOME="/home/${DEMO_USER}"
DEMO_PASS="${DEMO_PASSWORD:?Set DEMO_PASSWORD env var}"
SOCK_DIR="/tmp/zellij-demo"

echo "${DEMO_USER}:${DEMO_PASS}" | chpasswd
mkdir -p /run/sshd /etc/ssh "${SOCK_DIR}" "${DEMO_HOME}/.config/zellij" "${DEMO_HOME}/walkthrough"

if [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/ssh_host_ed25519_key
fi

cat > "${DEMO_HOME}/.config/zellij/config.kdl" <<'EOF'
default_shell "/bin/bash"
session_serialization false
show_startup_tips false
show_release_notes false
layout_dir "/home/demo/.config/zellij"
default_layout "bare"
EOF

cat > "${DEMO_HOME}/.config/zellij/bare.kdl" <<'EOF'
layout {
    pane
}
EOF

cat > "${DEMO_HOME}/walkthrough/README.txt" <<'EOF'
MUXED DEMO WALKTHROUGH
======================

You are attached to a live Zellij session over SSH.

Try these in Muxed:
1. Type any command (e.g. ls, cat README.txt, date) and press Return.
2. Tap the Tabs button on the keyboard bar (or the session title) to open
   the vertical tab/pane switcher and jump between tabs (welcome, code, logs).
3. Swipe left or right on the top title bar to step between tabs.
4. Tap the pencil button on the keyboard bar to test the multiline $EDITOR.
5. Tap ~/walkthrough/sample.png to preview a remote image over SSH.
6. Long-press the terminal to Select & Copy or drag the cursor trackpad.
7. Back out to the host screen to also test the `ops` Tmux session.
EOF

python3 - "${DEMO_HOME}/walkthrough/sample.png" <<'PY'
import struct, sys, zlib
w, h = 160, 160
rows = bytearray()
for y in range(h):
    rows.append(0)
    for x in range(w):
        if 24 <= x < 136 and 24 <= y < 136 and ((x // 16) + (y // 16)) % 2 == 0:
            rows.extend((10, 132, 255))
        elif 20 <= x < 140 and 20 <= y < 140:
            rows.extend((28, 28, 30))
        else:
            rows.extend((0, 0, 0))
def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
PY

cat > "${DEMO_HOME}/walkthrough/hello.rs" <<'EOF'
fn main() {
    println!("muxed: zellij + tmux over ssh, no host daemon");
}
EOF

cat >> "${DEMO_HOME}/.bashrc" <<EOF
export TERM=xterm-256color
export ZELLIJ_SOCKET_DIR=${SOCK_DIR}
export ZELLIJ_CONFIG_FILE=${DEMO_HOME}/.config/zellij/config.kdl
export ZELLIJ_CONFIG_DIR=${DEMO_HOME}/.config/zellij
export PS1='demo:\w\$ '
EOF

cat > "${DEMO_HOME}/.ssh_env" <<EOF
TERM=xterm-256color
ZELLIJ_SOCKET_DIR=${SOCK_DIR}
ZELLIJ_CONFIG_FILE=${DEMO_HOME}/.config/zellij/config.kdl
ZELLIJ_CONFIG_DIR=${DEMO_HOME}/.config/zellij
EOF

mkdir -p "${DEMO_HOME}/.ssh"
cp "${DEMO_HOME}/.ssh_env" "${DEMO_HOME}/.ssh/environment"
chmod 700 "${DEMO_HOME}/.ssh"
chmod 600 "${DEMO_HOME}/.ssh/environment"
chown -R "${DEMO_USER}:${DEMO_USER}" "${DEMO_HOME}" "${SOCK_DIR}"

cat > /etc/ssh/sshd_config.demo <<'EOF'
Port 2222
ListenAddress 0.0.0.0
HostKey /etc/ssh/ssh_host_ed25519_key
PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication no
PermitRootLogin no
AllowUsers demo
AllowTcpForwarding yes
AllowStreamLocalForwarding yes
PermitUserEnvironment yes
MaxSessions 32
MaxStartups 10:30:60
UsePAM no
StrictModes no
EOF

su - "${DEMO_USER}" -c "
export TERM=xterm-256color
export ZELLIJ_SOCKET_DIR='${SOCK_DIR}'
export ZELLIJ_CONFIG_FILE='${DEMO_HOME}/.config/zellij/config.kdl'
export ZELLIJ_CONFIG_DIR='${DEMO_HOME}/.config/zellij'
cd '${DEMO_HOME}/walkthrough'

zellij attach --create-background demo
script -qfec 'stty rows 34 cols 54; exec zellij attach demo' /dev/null </dev/null >/dev/null 2>&1 &
for _ in \$(seq 1 80); do
    if zellij -s demo action list-panes --all --json 2>/dev/null | grep -Eq '\"is_plugin\":[[:space:]]*false'; then
        break
    fi
    sleep 0.1
done

zellij -s demo action rename-tab welcome
zellij -s demo action rename-pane walkthrough
zellij -s demo action write-chars 'clear && cat ~/walkthrough/README.txt'
zellij -s demo action write 13
sleep 0.3

zellij -s demo action new-tab --name code
sleep 0.3
zellij -s demo action rename-pane shell
zellij -s demo action write-chars 'clear && ls -la ~/walkthrough && cat ~/walkthrough/hello.rs'
zellij -s demo action write 13
sleep 0.3

zellij -s demo action new-tab --name logs
sleep 0.3
zellij -s demo action rename-pane status
zellij -s demo action write-chars 'clear && uptime && uname -a'
zellij -s demo action write 13
sleep 0.3

zellij -s demo action go-to-tab 1

tmux new-session -d -s ops -n main -x 54 -y 34 -c '${DEMO_HOME}/walkthrough'
tmux send-keys -t ops:0 'clear && cat README.txt' C-m
tmux new-window -t ops -n shell -c '${DEMO_HOME}/walkthrough'
tmux select-window -t ops:0
"

exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config.demo

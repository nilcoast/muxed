#!/usr/bin/env bash
set -euo pipefail

SSH_PORT="${QA_SSH_PORT:-2222}"
QA_USER="qa"
QA_HOME="/home/${QA_USER}"
SOCK_DIR="/tmp/zellij-qa"

mkdir -p /run/sshd /etc/ssh "${QA_HOME}/.ssh" "${SOCK_DIR}" "${QA_HOME}/.config/zellij" "${QA_HOME}/work"

# Generate host key if absent
if [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
    ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/ssh_host_ed25519_key
fi

# Authorize the harness-provided public key
if [ -n "${QA_AUTHORIZED_KEY:-}" ]; then
    printf '%s\n' "${QA_AUTHORIZED_KEY}" > "${QA_HOME}/.ssh/authorized_keys"
elif [ -f /run/qa/client_ed25519.pub ]; then
    cp /run/qa/client_ed25519.pub "${QA_HOME}/.ssh/authorized_keys"
else
    echo "ERROR: no QA_AUTHORIZED_KEY or /run/qa/client_ed25519.pub provided" >&2
    exit 1
fi
chmod 700 "${QA_HOME}/.ssh"
chmod 600 "${QA_HOME}/.ssh/authorized_keys"

# Minimal zellij config for clean bare layouts & predictable startup
cat > "${QA_HOME}/.config/zellij/config.kdl" <<'EOF'
default_shell "/bin/bash"
session_serialization false
show_startup_tips false
show_release_notes false
layout_dir "/home/qa/.config/zellij"
default_layout "bare"
EOF
cat > "${QA_HOME}/.config/zellij/bare.kdl" <<'EOF'
layout {
    pane
}
EOF

# Seed editable sample file for copy/edit QA tests
cat > "${QA_HOME}/work/sample.txt" <<'EOF'
alpha line one
beta line two
gamma line three
EOF

# Put Zellij socket dir into login/non-login shells & PermitUserEnvironment
cat > "${QA_HOME}/.ssh/environment" <<EOF
ZELLIJ_SOCKET_DIR=${SOCK_DIR}
ZELLIJ_CONFIG_FILE=${QA_HOME}/.config/zellij/config.kdl
ZELLIJ_CONFIG_DIR=${QA_HOME}/.config/zellij
PATH=/usr/local/bin:/usr/bin:/bin
EOF
chmod 600 "${QA_HOME}/.ssh/environment"

# Also export in /etc/profile and .bashrc so interactive shells pick it up
cat >> "${QA_HOME}/.bashrc" <<EOF
export ZELLIJ_SOCKET_DIR=${SOCK_DIR}
export ZELLIJ_CONFIG_FILE=${QA_HOME}/.config/zellij/config.kdl
export ZELLIJ_CONFIG_DIR=${QA_HOME}/.config/zellij
export PS1='qa:\w$ '
EOF

chown -R "${QA_USER}:${QA_USER}" "${QA_HOME}" "${SOCK_DIR}"

# Configure sshd
cat > /etc/ssh/sshd_config.qa <<EOF
Port ${SSH_PORT}
ListenAddress 0.0.0.0
HostKey /etc/ssh/ssh_host_ed25519_key
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication yes
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
AllowStreamLocalForwarding yes
AllowTcpForwarding yes
PermitUserEnvironment yes
LogLevel INFO
EOF

# Seed live Zellij session (with 2 tabs + desktop-sized client) and live Tmux session (2 windows)
su - "${QA_USER}" -c "
export ZELLIJ_SOCKET_DIR='${SOCK_DIR}'
export ZELLIJ_CONFIG_FILE='${QA_HOME}/.config/zellij/config.kdl'
export ZELLIJ_CONFIG_DIR='${QA_HOME}/.config/zellij'
export PATH=/usr/local/bin:/usr/bin:/bin

# 1. Start Zellij session 'qa-zj'
zellij attach --create-background qa-zj
# Keep one desktop-sized PTY attached so desktop-vs-phone size & dual-client tests work
script -qfec 'stty rows 40 cols 120; exec zellij attach qa-zj' /dev/null </dev/null >/dev/null 2>&1 &

# Wait for initial pane
for _ in \$(seq 1 100); do
    if zellij -s qa-zj action list-panes --all --json 2>/dev/null | grep -q '\"is_plugin\":false'; then
        break
    fi
    sleep 0.1
done

# Create a second tab in qa-zj named 'logs'
zellij -s qa-zj action new-tab --name logs >/dev/null 2>&1 || true
sleep 0.2
zellij -s qa-zj action go-to-tab 1 >/dev/null 2>&1 || true

# 2. Start Tmux session 'qa-tm' with two windows ('main' and 'editor')
tmux new-session -d -s qa-tm -n main -x 120 -y 40 -c '${QA_HOME}/work'
tmux new-window -t qa-tm -n editor -c '${QA_HOME}/work'
tmux select-window -t qa-tm:0
"

exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config.qa

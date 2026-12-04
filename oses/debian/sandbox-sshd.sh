#!/bin/bash
# Runs one sshd on the panel's main port and routes logins by username.
#
# The panel starts its own altare-sshd on SERVER_PORT, which only reaches the
# rootfs. This sshd binds that port first, so altare-sshd finds it taken and
# gives up, and every login then goes through the router in
# sandbox-ssh-shell.sh instead.
#
# Binding first is the whole trick: the panel's sshd is started by the sandbox
# startup script, which runs after this. Nothing has to be killed or edited.

set -u

CONTAINER_DIR="/home/container"
SANDBOX_DIR="${SANDBOX_DIR:-${CONTAINER_DIR}/.supervisor}"
PORT="${SERVER_PORT:-22}"
SSHD_CONF="${SANDBOX_DIR}/sshd_config"
HOSTKEY_DIR="${SANDBOX_DIR}/ssh_hostkeys"

log()  { echo -e "[sandbox-sshd] $*"; }
warn() { echo -e "[sandbox-sshd] $*" >&2; }

# ---------- host keys ----------
mkdir -p "${HOSTKEY_DIR}" 2>/dev/null
if ! touch "${HOSTKEY_DIR}/.wtest" 2>/dev/null; then
    # The volume can change owner when the server moves hosts.
    HOSTKEY_DIR="${SANDBOX_DIR}/hostkeys-$(id -u)"
    mkdir -p "${HOSTKEY_DIR}" 2>/dev/null
fi
rm -f "${HOSTKEY_DIR}/.wtest" 2>/dev/null

for key in ssh_host_ed25519_key ssh_host_rsa_key; do
    if [ ! -s "${HOSTKEY_DIR}/${key}" ] && [ -s "/etc/sandbox/hostkeys/${key}" ]; then
        cp "/etc/sandbox/hostkeys/${key}" "${HOSTKEY_DIR}/${key}" 2>/dev/null \
            && chmod 600 "${HOSTKEY_DIR}/${key}" 2>/dev/null
    fi
done
# ssh-keygen needs a passwd entry for the current uid, which a sandbox does not
# always have; the image ships the keys above, so this is only a last resort.
if [ ! -s "${HOSTKEY_DIR}/ssh_host_ed25519_key" ]; then
    ssh-keygen -q -t ed25519 -N '' -f "${HOSTKEY_DIR}/ssh_host_ed25519_key" </dev/null 2>/dev/null
fi
if [ ! -s "${HOSTKEY_DIR}/ssh_host_rsa_key" ]; then
    ssh-keygen -q -t rsa -b 2048 -N '' -f "${HOSTKEY_DIR}/ssh_host_rsa_key" </dev/null 2>/dev/null
fi
chmod 600 "${HOSTKEY_DIR}"/ssh_host_*_key 2>/dev/null

if [ ! -s "${HOSTKEY_DIR}/ssh_host_ed25519_key" ] || [ ! -s "${HOSTKEY_DIR}/ssh_host_rsa_key" ]; then
    warn "no host keys in ${HOSTKEY_DIR}, sshd cannot start"
    exit 0
fi

# ---------- authorized keys ----------
# The panel writes the keys added in its console to .sandbox/ssh/authorized_keys
# on the volume - that is the file the panel's own sshd reads, and the one to
# follow. The image's template key seeds a fresh volume, and
# /home/container/.ssh/authorized_keys is kept for keys added by hand.
PANEL_AUTH_KEYS="${CONTAINER_DIR}/.sandbox/ssh/authorized_keys"
AUTH_KEYS="${CONTAINER_DIR}/.ssh/authorized_keys"

mkdir -p "${CONTAINER_DIR}/.ssh" 2>/dev/null
if [ ! -s "${PANEL_AUTH_KEYS}" ] && [ ! -s "${AUTH_KEYS}" ] && [ -s /etc/sandbox/authorized_keys ]; then
    cp /etc/sandbox/authorized_keys "${AUTH_KEYS}" 2>/dev/null
fi
chmod 700 "${CONTAINER_DIR}/.ssh" 2>/dev/null
chmod 600 "${AUTH_KEYS}" "${PANEL_AUTH_KEYS}" 2>/dev/null

# ---------- sshd config ----------
# A non-root sshd keeps its privilege separation directory and pid file on the
# writable volume; /run is part of the read-only root.
mkdir -p "${SANDBOX_DIR}/sshd" 2>/dev/null
mkdir -p /run/sshd 2>/dev/null || true

# The panel keeps its password hash on the volume; the environment variable is
# empty on the panels seen so far. Either source enables password logins.
PASSWORD_FILE="${CONTAINER_DIR}/.sandbox/ssh/password_hash"
HAVE_PASSWORD="no"
if [ -s "${PASSWORD_FILE}" ] || [ -n "${SSH_PASSWORD_HASH:-}" ]; then
    HAVE_PASSWORD="yes"
fi

cat > "${SSHD_CONF}" <<EOF
Port ${PORT}
ListenAddress 0.0.0.0
HostKey ${HOSTKEY_DIR}/ssh_host_rsa_key
HostKey ${HOSTKEY_DIR}/ssh_host_ed25519_key
UsePAM no
PasswordAuthentication ${HAVE_PASSWORD}
KbdInteractiveAuthentication ${HAVE_PASSWORD}
PubkeyAuthentication yes
# Two files: the panel's list and any keys added by hand. sshd checks each.
AuthorizedKeysFile ${PANEL_AUTH_KEYS} ${AUTH_KEYS}
PermitRootLogin yes
StrictModes no
PrintMotd no
SyslogFacility AUTH
LogLevel VERBOSE
PidFile ${SANDBOX_DIR}/sshd.pid
Subsystem sftp internal-sftp
# Every login runs the router, which picks the layer from the username.
ForceCommand ${CONTAINER_DIR}/.supervisor/sandbox-ssh-shell
EOF

# ---------- start ----------
# The shim lets this unprivileged sshd accept any username and use the panel's
# password hash, and covers platforms that drop chroot/setuid capabilities.
SHIM=/usr/local/lib/sandbox-authshim.so
if [ ! -f "${SHIM}" ]; then
    warn "no shim at ${SHIM}, password logins will not work"
    SHIM=""
fi

# A pidfile from a previous run is stale: this container has just started, so
# nothing of ours is listening yet. Checking it would match a reused pid and
# make sshd skip starting, so it is removed rather than trusted.
rm -f "${SANDBOX_DIR}/sshd.pid" 2>/dev/null

KEY_COUNT=$(cat "${PANEL_AUTH_KEYS}" "${AUTH_KEYS}" 2>/dev/null | grep -c '^ssh-\|^ecdsa-')
log "listening on ${PORT} (password: ${HAVE_PASSWORD}, keys: ${KEY_COUNT})"
log "root -> rootfs, other usernames -> container"
if [ -n "${SHIM}" ]; then
    export LD_PRELOAD="${SHIM}"
fi
exec /usr/sbin/sshd -D -e -f "${SSHD_CONF}"

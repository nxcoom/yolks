#!/bin/bash
# Installs and starts supervisord inside a sandbox rootfs.
#
# The console and SSH land in the sandbox's rootfs, so a supervisord running
# there is the one `supervisorctl` reaches without extra arguments. The rootfs
# is a minimal Debian 12 with no python3, so supervisor is installed from the
# packages baked into this image at /opt/rootfs-supervisor/debs - no network.
#
# Called from entrypoint.sh when the sandbox rootfs should be supervised.

set -u

ROOTFS="${ROOTFS:-/home/container/rootfs}"
DEB_DIR=/opt/rootfs-supervisor/debs
SANDBOX_DIR="${SANDBOX_DIR:-/home/container/.supervisor}"
PROGRAMS_DIR="${SANDBOX_DIR}/rootfs-conf.d"

log()  { echo -e "[rootfs-supervisord] $*"; }
warn() { echo -e "[rootfs-supervisord] $*" >&2; }

if [ ! -d "${ROOTFS}" ]; then
    warn "no rootfs at ${ROOTFS}, skipping"
    exit 0
fi

# The sandbox ships its own proot under .sandbox rather than on PATH, so prefer
# that one and fall back to a system proot for local testing.
PROOT_BIN=""
for candidate in /home/container/.sandbox/proot "${PROOT_BIN_OVERRIDE:-}" "$(command -v proot 2>/dev/null)"; do
    if [ -n "${candidate}" ] && [ -x "${candidate}" ]; then
        PROOT_BIN="${candidate}"
        break
    fi
done
if [ -z "${PROOT_BIN}" ]; then
    warn "no proot found, skipping"
    exit 0
fi

# Run a command inside the rootfs the way the sandbox itself does, so the
# install and supervisord see the same environment the console does.
#
# /etc is bound explicitly: the container has bind mounts inside it (resolv.conf,
# hostname, hosts), and proot keeps the container's whole /etc when it sees them,
# which would hide the rootfs's own /etc/supervisor/supervisord.conf and leave
# supervisorctl reading this image's config instead.
in_rootfs() {
    "${PROOT_BIN}" -0 -r "${ROOTFS}" -b /dev -b /proc -b /sys \
        -b "${ROOTFS}/etc:/etc" -w /root "$@"
}

SUPERVISORD_IN_ROOTFS="${ROOTFS}/usr/bin/supervisord"
# The pid in the rootfs pidfile is the one supervisord sees inside the rootfs,
# which is not usable out here. The proot process wrapping it is, so it is
# tracked separately - that is the process to take down with it.
WRAPPER_PIDFILE="${SANDBOX_DIR}/rootfs-supervisord.pid"

# ---------- install, once ----------
if [ ! -x "${SUPERVISORD_IN_ROOTFS}" ]; then
    if [ ! -d "${DEB_DIR}" ]; then
        warn "no packages at ${DEB_DIR}, skipping"
        exit 0
    fi

    log "installing supervisor into ${ROOTFS}"
    mkdir -p "${ROOTFS}/tmp/rootfs-supervisor-debs"
    cp "${DEB_DIR}"/*.deb "${ROOTFS}/tmp/rootfs-supervisor-debs/" 2>/dev/null

    # --force-depends unpacks everything in one pass regardless of the order the
    # glob expands in; configure then resolves the dependencies properly. A
    # plain `dpkg -i` fails because python3 pre-depends on python3-minimal and
    # the glob puts them in an order that trips that check.
    in_rootfs /bin/bash -c '
        export DEBIAN_FRONTEND=noninteractive
        dpkg --unpack --force-depends /tmp/rootfs-supervisor-debs/*.deb >/tmp/rootfs-supervisor-install.log 2>&1
        dpkg --configure -a >>/tmp/rootfs-supervisor-install.log 2>&1
    '
    rm -rf "${ROOTFS}/tmp/rootfs-supervisor-debs"

    if [ ! -x "${SUPERVISORD_IN_ROOTFS}" ]; then
        warn "install failed, see ${ROOTFS}/tmp/rootfs-supervisor-install.log"
        exit 0
    fi
    log "supervisor $(in_rootfs supervisord --version 2>/dev/null) installed"
fi

# ---------- config ----------
mkdir -p "${ROOTFS}/etc/supervisor/conf.d" "${ROOTFS}/var/log/supervisor" "${ROOTFS}/var/run"
cp /opt/rootfs-supervisor/supervisord.conf "${ROOTFS}/etc/supervisor/supervisord.conf"

# Programs live on the volume so they survive a rootfs reinstall, and are
# copied in rather than symlinked: a link would point at /home/container, which
# is this container's path and does not exist inside the rootfs.
mkdir -p "${PROGRAMS_DIR}"
rm -f "${ROOTFS}/etc/supervisor/conf.d"/*.conf
for conf in "${PROGRAMS_DIR}"/*.conf; do
    [ -e "${conf}" ] || continue
    cp "${conf}" "${ROOTFS}/etc/supervisor/conf.d/$(basename "${conf}")"
done

# ---------- sync helper ----------
# Copies the programs from the volume into the rootfs and reloads supervisord,
# so a program added while the server runs is picked up without a restart.
# Run as: /opt/rootfs-supervisor/start.sh sync
if [ "${1:-}" = "sync" ]; then
    if [ ! -x "${SUPERVISORD_IN_ROOTFS}" ]; then
        warn "supervisor is not installed in ${ROOTFS} yet"
        exit 0
    fi
    mkdir -p "${ROOTFS}/etc/supervisor/conf.d"
    rm -f "${ROOTFS}/etc/supervisor/conf.d"/*.conf
    for conf in "${PROGRAMS_DIR}"/*.conf; do
        [ -e "${conf}" ] || continue
        cp "${conf}" "${ROOTFS}/etc/supervisor/conf.d/$(basename "${conf}")"
    done
    in_rootfs /usr/bin/supervisorctl -c /etc/supervisor/supervisord.conf reread 2>&1
    in_rootfs /usr/bin/supervisorctl -c /etc/supervisor/supervisord.conf update 2>&1
    in_rootfs /usr/bin/supervisorctl -c /etc/supervisor/supervisord.conf status 2>&1
    exit 0
fi

# ---------- stop helper ----------
# Used by entrypoint.sh on shutdown. Signalling the proot wrapper does not reach
# supervisord inside it, so ask supervisord itself to stop through its socket.
# That lets it shut its programs down before exiting.
if [ "${1:-}" = "stop" ]; then
    if [ ! -x "${SUPERVISORD_IN_ROOTFS}" ]; then
        exit 0
    fi
    in_rootfs /usr/bin/supervisorctl -c /etc/supervisor/supervisord.conf shutdown 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if [ ! -s "${WRAPPER_PIDFILE}" ] || ! kill -0 "$(cat "${WRAPPER_PIDFILE}")" 2>/dev/null; then
            rm -f "${WRAPPER_PIDFILE}"
            exit 0
        fi
        sleep 1
    done
    # supervisord did not stop in time; take the wrapper down with it.
    kill -KILL "$(cat "${WRAPPER_PIDFILE}")" 2>/dev/null
    rm -f "${WRAPPER_PIDFILE}"
    exit 0
fi

# ---------- start ----------
PIDFILE="${ROOTFS}/run/supervisord.pid"

# A pidfile and socket from a previous run survive on the volume, so neither is
# proof that supervisord is up: the container has just started. Ask it directly
# instead, and clear the leftovers if it does not answer.
if [ -x "${SUPERVISORD_IN_ROOTFS}" ] \
   && in_rootfs /usr/bin/supervisorctl -c /etc/supervisor/supervisord.conf pid >/dev/null 2>&1; then
    log "already running"
    exit 0
fi
rm -f "${PIDFILE}" "${ROOTFS}/run/supervisor.sock" 2>/dev/null

# setsid detaches supervisord from the console's proot, which otherwise waits for
# every child it has and would never let the console session end.
log "starting supervisord in ${ROOTFS}"
setsid "${PROOT_BIN}" -0 -r "${ROOTFS}" -b /dev -b /proc -b /sys \
    -b "${ROOTFS}/etc:/etc" -w /root \
    /usr/bin/supervisord -c /etc/supervisor/supervisord.conf \
    >>"${ROOTFS}/var/log/supervisor/start.log" 2>&1 </dev/null &
WRAPPER_PID=$!
echo "${WRAPPER_PID}" > "${WRAPPER_PIDFILE}"

for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    if [ -s "${PIDFILE}" ] && kill -0 "${WRAPPER_PID}" 2>/dev/null; then
        log "supervisord running (pid $(cat "${PIDFILE}") in the rootfs)"
        exit 0
    fi
done

warn "supervisord did not come up, see ${ROOTFS}/var/log/supervisor/start.log"
rm -f "${WRAPPER_PIDFILE}"
exit 0

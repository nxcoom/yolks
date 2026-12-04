#!/bin/bash
# Chooses which layer a login lands in, based on the SSH username.
#
# sshd runs this as every user's login shell, because the image's passwd entry
# has this as its shell. The username is read back from sshd, so one sshd on one
# port serves both layers:
#
#   root, or no username   -> the sandbox rootfs, as before
#   anything else          -> this container, so its own tools are reachable
#
# The layer can be forced with SANDBOX_SSH_DEFAULT=container|rootfs, and an
# explicit mapping can be given in SANDBOX_SSH_USERS as name=container pairs.
#
# Interactive logins get a shell; a command is passed through when one is given,
# so `ssh root@host -- ls` works like it did with the old sshd.

set -u

USER_NAME="${USER:-${LOGNAME:-root}}"
CONTAINER_DIR="/home/container"
ROOTFS="${ROOTFS:-${CONTAINER_DIR}/rootfs}"
SANDBOX_DIR="${SANDBOX_DIR:-${CONTAINER_DIR}/.supervisor}"

log() { echo "[sandbox-ssh] $*" >&2; }

# ---------- which layer ----------
LAYER=""
# Explicit mapping wins: SANDBOX_SSH_USERS="deploy=container bot=rootfs"
if [ -n "${SANDBOX_SSH_USERS:-}" ]; then
    for pair in ${SANDBOX_SSH_USERS}; do
        case "${pair}" in
            "${USER_NAME}="*) LAYER="${pair#*=}" ;;
        esac
    done
fi

if [ -z "${LAYER}" ]; then
    case "${SANDBOX_SSH_DEFAULT:-auto}" in
        container) LAYER="container" ;;
        rootfs)    LAYER="rootfs" ;;
        *)
            # auto: root goes to the rootfs, anything else to the container.
            # That keeps the old behaviour for root and gives every other name
            # a way in to the container's own tools. `container` is not special
            # here - it lands in the container, as its name suggests.
            case "${USER_NAME}" in
                root|sandbox) LAYER="rootfs" ;;
                *) LAYER="container" ;;
            esac
            ;;
    esac
fi

# A rootfs has to exist to be entered.
if [ "${LAYER}" = "rootfs" ] && [ ! -d "${ROOTFS}" ]; then
    log "no rootfs at ${ROOTFS}, using the container"
    LAYER="container"
fi

# ---------- run ----------
PROOT_BIN=""
for candidate in "${CONTAINER_DIR}/.sandbox/proot" "$(command -v proot 2>/dev/null)"; do
    if [ -n "${candidate}" ] && [ -x "${candidate}" ]; then
        PROOT_BIN="${candidate}"
        break
    fi
done

# The command sshd asked for, if any. ForceCommand puts it in
# SSH_ORIGINAL_COMMAND; a plain login shell gets it as -c.
COMMAND=""
if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then
    COMMAND="${SSH_ORIGINAL_COMMAND}"
elif [ "${1:-}" = "-c" ] && [ -n "${2:-}" ]; then
    COMMAND="$2"
fi

if [ "${LAYER}" = "rootfs" ]; then
    if [ -z "${PROOT_BIN}" ]; then
        log "no proot, falling back to the container"
        LAYER="container"
    fi
fi

if [ "${LAYER}" = "rootfs" ]; then
    # A proot that is dynamically linked needs its libraries findable. The
    # sandbox ships a static one, so this only helps where it is not.
    if [ -d "${CONTAINER_DIR}/.sandbox" ]; then
        export LD_LIBRARY_PATH="${CONTAINER_DIR}/.sandbox${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    fi

    # Same environment the sandbox console uses, so tools behave identically.
    SHELL_IN=""
    [ -x "${ROOTFS}/bin/bash" ] && SHELL_IN="/bin/bash"
    [ -z "${SHELL_IN}" ] && SHELL_IN="/bin/sh"

    # The rootfs sshd's own hostname/resolv files, not this container's.
    cp -f /etc/resolv.conf "${ROOTFS}/etc/resolv.conf" 2>/dev/null || true

    # --kill-on-exit is this sandbox's own proot flag, not one stock proot has.
    PROOT_FLAGS="-0 -r ${ROOTFS} -b /dev -b /proc -b /sys -w /root"
    if "${PROOT_BIN}" --help 2>&1 | grep -q -- '--kill-on-exit'; then
        PROOT_FLAGS="--kill-on-exit ${PROOT_FLAGS}"
    fi

    if [ -n "${COMMAND}" ]; then
        exec "${PROOT_BIN}" ${PROOT_FLAGS} \
            /usr/bin/env -i HOME=/root USER=root LOGNAME=root \
            TERM="${TERM:-xterm-256color}" LANG=C.UTF-8 \
            PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
            SERVER_PORT="${SERVER_PORT:-}" SERVER_IP="${SERVER_IP:-}" \
            "${SHELL_IN}" -c "${COMMAND}"
    fi
    exec "${PROOT_BIN}" ${PROOT_FLAGS} \
        /usr/bin/env -i HOME=/root USER=root LOGNAME=root \
        TERM="${TERM:-xterm-256color}" LANG=C.UTF-8 \
        PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        SERVER_PORT="${SERVER_PORT:-}" SERVER_IP="${SERVER_IP:-}" \
        "${SHELL_IN}" -l
fi

# Container layer: the image's own tools, with the volume as home.
cd "${CONTAINER_DIR}" 2>/dev/null || true
export HOME="${CONTAINER_DIR}"
export PS1='\[\e[36m\][container]\[\e[0m\] \w \$ '

# The panel runs the container as a uid the image cannot know at build time, and
# the root filesystem is read-only, so there is no passwd entry for it. Bash
# then prints "I have no name!" and warns on every startup. A passwd file on the
# volume is added to the lookup path instead, which needs no write to /etc.
NSS_DIR="${CONTAINER_DIR}/.supervisor/nss"
if ! getent passwd "$(id -u)" >/dev/null 2>&1; then
    mkdir -p "${NSS_DIR}" 2>/dev/null
    if [ -d "${NSS_DIR}" ]; then
        # Start from the image's passwd so the other entries keep working, then
        # add one for the uid this container happens to run as.
        cp -f /etc/passwd "${NSS_DIR}/passwd" 2>/dev/null
        cp -f /etc/group "${NSS_DIR}/group" 2>/dev/null
        if ! grep -qs "^sandbox:x:$(id -u):" "${NSS_DIR}/passwd" 2>/dev/null; then
            echo "sandbox:x:$(id -u):$(id -g):sandbox:${CONTAINER_DIR}:/bin/bash" >> "${NSS_DIR}/passwd"
            grep -qs "^sandbox:x:$(id -g):" "${NSS_DIR}/group" 2>/dev/null \
                || echo "sandbox:x:$(id -g):" >> "${NSS_DIR}/group"
        fi
        export LD_PRELOAD="${LD_PRELOAD:+${LD_PRELOAD}:}/usr/lib/x86_64-linux-gnu/libnss_wrapper.so"
        export NSS_WRAPPER_PASSWD="${NSS_DIR}/passwd"
        export NSS_WRAPPER_GROUP="${NSS_DIR}/group"
    fi
fi

if [ -n "${COMMAND}" ]; then
    exec /bin/bash -c "${COMMAND}"
fi
exec /bin/bash -l

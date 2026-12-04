#!/bin/bash
cd /home/container

# Make internal Docker IP address available to processes.
INTERNAL_IP=$(ip route get 1 | awk '{print $(NF-2);exit}')
export INTERNAL_IP

SUPERVISOR_DIR="${SUPERVISOR_DIR:-/home/container/.supervisor}"
ROOTFS="${ROOTFS:-/home/container/rootfs}"

# Copy the SSH router where the generated sshd config points at, so the paths in
# that config do not depend on how the image lays the files out.
mkdir -p "${SUPERVISOR_DIR}" 2>/dev/null
cp /opt/sandbox-ssh/sandbox-ssh-shell.sh "${SUPERVISOR_DIR}/sandbox-ssh-shell" 2>/dev/null
chmod 0755 "${SUPERVISOR_DIR}/sandbox-ssh-shell" 2>/dev/null

# Start sshd on the panel's main port before the sandbox startup script does, so
# it wins the port and the panel's own sshd gives up. Every login then goes
# through the username router, which reaches either the rootfs or this container.
#
# It runs in the background: sshd -D stays in the foreground otherwise and the
# startup command below would never run. Only when a rootfs exists, because that
# is what makes routing by username meaningful.
SANDBOX_SSHD_PID=""
if [ -d "${ROOTFS}" ] && [ "${SANDBOX_SSHD:-1}" = "1" ] && [ -n "${SERVER_PORT:-}" ]; then
    /opt/sandbox-ssh/sandbox-sshd.sh &
    SANDBOX_SSHD_PID=$!
    for _ in 1 2 3 4 5; do
        sleep 1
        kill -0 "${SANDBOX_SSHD_PID}" 2>/dev/null || break
        if (exec 3<>/dev/tcp/127.0.0.1/"${SERVER_PORT}") 2>/dev/null; then
            echo -e "SSH on ${SERVER_PORT}: root -> rootfs, other usernames -> container"
            break
        fi
    done
    if ! kill -0 "${SANDBOX_SSHD_PID}" 2>/dev/null; then
        echo -e "sandbox sshd did not start, the panel's sshd keeps the port"
        SANDBOX_SSHD_PID=""
    fi
fi

# Start supervisord when asked for. It is off by default so that eggs which
# never set SUPERVISORD keep the plain "eval the startup command" behaviour.
#
# SUPERVISORD=auto starts it only when the conf.d directory already holds a
# program. Panels that only let a template's own variables be set cannot add
# SUPERVISORD, so this lets the files in the volume turn it on instead.
case "${SUPERVISORD:-0}" in
    1) SUPERVISOR_ENABLED=1 ;;
    auto)
        SUPERVISOR_ENABLED=0
        for conf in "${SUPERVISOR_DIR}"/conf.d/*.conf; do
            [ -e "${conf}" ] && SUPERVISOR_ENABLED=1 && break
        done
        ;;
    *) SUPERVISOR_ENABLED=0 ;;
esac

if [ "${SUPERVISOR_ENABLED}" = "1" ]; then
    mkdir -p "${SUPERVISOR_DIR}/conf.d" "${SUPERVISOR_DIR}/logs"

    # The shipped config points at the default directory. When SUPERVISOR_DIR
    # asks for another one, render a copy with the paths rewritten rather than
    # editing the shipped file, so plain `supervisorctl` keeps working.
    SUPERVISOR_CONF=/etc/supervisor/supervisord.conf
    if [ "${SUPERVISOR_DIR}" != "/home/container/.supervisor" ]; then
        SUPERVISOR_CONF="${SUPERVISOR_DIR}/supervisord.conf"
        sed "s#/home/container/.supervisor#${SUPERVISOR_DIR}#g" \
            /etc/supervisor/supervisord.conf > "${SUPERVISOR_CONF}"
    fi

    echo -e "Starting supervisord\n  config: ${SUPERVISOR_CONF}\n  programs: ${SUPERVISOR_DIR}/conf.d"
    # Backgrounded because the startup command has to keep the foreground, but
    # it stays in this process group (nodaemon=true) so the stop signal that
    # tini forwards reaches supervisord and it can shut its programs down.
    supervisord -c "${SUPERVISOR_CONF}" &
    SUPERVISORD_PID=$!
    sleep 1
    if ! kill -0 "${SUPERVISORD_PID}" 2>/dev/null; then
        echo -e "supervisord failed to start, continuing without it"
        SUPERVISORD_PID=""
    fi
fi

# Start supervisord inside a sandbox rootfs. The console and SSH land in that
# rootfs, so this is the supervisord `supervisorctl` reaches there. It only
# applies when a rootfs exists, which plain eggs do not have.
#
# SUPERVISORD_ROOTFS=auto is the default: start it when the rootfs exists and
# either a program is configured or supervisor is already installed. Panels that
# cannot set SUPERVISORD_ROOTFS still get it, and a rootfs nobody has set up is
# left untouched.
ROOTFS_SUPERVISOR_PID=""
ROOTFS_WRAPPER_PIDFILE="${SUPERVISOR_DIR}/rootfs-supervisord.pid"
case "${SUPERVISORD_ROOTFS:-auto}" in
    0|off|no) ;;
    *)
        if [ -d "${ROOTFS}" ]; then
            if [ "${SUPERVISORD_ROOTFS:-auto}" != "auto" ] \
               || [ -n "$(ls -A "${SUPERVISOR_DIR}/rootfs-conf.d" 2>/dev/null)" ] \
               || [ -x "${ROOTFS}/usr/bin/supervisord" ]; then
                /opt/rootfs-supervisor/start.sh
                # The starter detaches supervisord, so take the pid of the proot
                # wrapping it - the pid supervisord records inside the rootfs is
                # not usable out here.
                if [ -s "${ROOTFS_WRAPPER_PIDFILE}" ]; then
                    ROOTFS_SUPERVISOR_PID=$(cat "${ROOTFS_WRAPPER_PIDFILE}")
                fi
            fi
        fi
        ;;
esac

# Replace Startup Variables
MODIFIED_STARTUP=$(echo -e ${STARTUP} | sed -e 's/{{/${/g' -e 's/}}/}/g')
echo -e ":/home/container$ ${MODIFIED_STARTUP}"

# Stops everything this entrypoint started. Called on a stop signal and after
# the startup command exits, so both paths shut supervisord down properly.
stop_supervisors() {
    if [ -n "${SANDBOX_SSHD_PID:-}" ] && kill -0 "${SANDBOX_SSHD_PID}" 2>/dev/null; then
        kill -TERM "${SANDBOX_SSHD_PID}" 2>/dev/null
        wait "${SANDBOX_SSHD_PID}" 2>/dev/null
    fi

    if [ -n "${ROOTFS_SUPERVISOR_PID:-}" ]; then
        echo -e "Stopping supervisord in the rootfs"
        /opt/rootfs-supervisor/start.sh stop
    fi

    if [ -n "${SUPERVISORD_PID:-}" ] && kill -0 "${SUPERVISORD_PID}" 2>/dev/null; then
        echo -e "Stopping supervisord"
        kill -TERM "${SUPERVISORD_PID}" 2>/dev/null
        wait "${SUPERVISORD_PID}" 2>/dev/null
    fi
}

if [ -n "${SUPERVISORD_PID:-}" ] || [ -n "${ROOTFS_SUPERVISOR_PID:-}" ] || [ -n "${SANDBOX_SSHD_PID:-}" ]; then
    # Run the startup command in the foreground, not backgrounded: bash gives a
    # background job /dev/null as stdin, and a sandbox's startup command execs an
    # interactive shell that reads the console from stdin, so it would see EOF
    # and exit at once. Foreground keeps the console attached.
    #
    # The trap stops the supervisors on a stop signal. bash runs it once the
    # foreground command returns, and tini -g signals the whole group, so the
    # command dies first and this shell is still around to clean up. The rootfs
    # supervisord runs detached and never sees that signal, which is why the
    # cleanup cannot be left to tini alone.
    trap 'stop_supervisors; exit 130' INT TERM
    bash -c "${MODIFIED_STARTUP}"
    STARTUP_EXIT=$?
    trap - INT TERM

    stop_supervisors
    exit "${STARTUP_EXIT}"
fi

# Run the Server
eval ${MODIFIED_STARTUP}

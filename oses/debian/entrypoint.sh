#!/bin/bash
cd /home/container

# Make internal Docker IP address available to processes.
INTERNAL_IP=$(ip route get 1 | awk '{print $(NF-2);exit}')
export INTERNAL_IP

# Start supervisord when asked for. It is off by default so that eggs which
# never set SUPERVISORD keep the plain "eval the startup command" behaviour.
#
# SUPERVISORD=auto starts it only when the conf.d directory already holds a
# program. Panels that only let a template's own variables be set cannot add
# SUPERVISORD, so this lets the files in the volume turn it on instead.
SUPERVISOR_DIR="${SUPERVISOR_DIR:-/home/container/.supervisor}"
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

# Replace Startup Variables
MODIFIED_STARTUP=$(echo -e ${STARTUP} | sed -e 's/{{/${/g' -e 's/}}/}/g')
echo -e ":/home/container$ ${MODIFIED_STARTUP}"

if [ -n "${SUPERVISORD_PID:-}" ]; then
    # Run the startup command as a child instead of eval'ing it here, so this
    # shell outlives it and can shut supervisord's programs down. A startup
    # command that uses `exec` then replaces the child, not this shell, and its
    # exit is still seen below. Without supervisor the original plain eval runs.
    bash -c "${MODIFIED_STARTUP}"
    STARTUP_EXIT=$?

    if kill -0 "${SUPERVISORD_PID}" 2>/dev/null; then
        echo -e "Startup command finished, stopping supervisord"
        kill -TERM "${SUPERVISORD_PID}" 2>/dev/null
        wait "${SUPERVISORD_PID}" 2>/dev/null
    fi

    exit "${STARTUP_EXIT}"
fi

# Run the Server
eval ${MODIFIED_STARTUP}

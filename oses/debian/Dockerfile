# Packages for the supervisord copy that goes inside a sandbox rootfs. A sandbox
# rootfs is Debian 12 while this image is Debian 13, and it has no python3, so
# supervisor and its dependencies are fetched from bookworm here and installed
# into the rootfs at startup. Fetching at build time keeps the install offline.
FROM        --platform=$TARGETOS/$TARGETARCH debian:12-slim AS rootfs-supervisor
RUN         apt-get update \
            && apt-get install -y --no-install-recommends --download-only supervisor \
            && mkdir /debs && cp /var/cache/apt/archives/*.deb /debs/

FROM        --platform=$TARGETOS/$TARGETARCH debian:13-slim

LABEL       author="Michael Parker" maintainer="parker@pelican.dev"

LABEL       org.opencontainers.image.source="https://github.com/pelican-eggs/yolks"
LABEL       org.opencontainers.image.licenses=MIT

ENV         DEBIAN_FRONTEND=noninteractive

RUN         useradd -m -d /home/container -s /bin/bash container

RUN         ln -s /home/container/ /nonexistent

ENV         USER=container HOME=/home/container

## Install dependencies
RUN         apt update && apt install -y --no-install-recommends \
                # packages for startup
                tini \
                # process supervision (opt-in, see SUPERVISORD in entrypoint.sh)
                supervisor \
                # sshd that routes logins by username (see sandbox-sshd.sh)
                openssh-server libnss-wrapper \
                # certificate and signature
                ca-certificates gnupg2 libssl-dev \
                # glib and gcc related packages
                gcc g++ libgcc-12-dev libc++-dev libc6 libstdc++6 \
                # downloading
                git wget curl \
                # extraction and compression
                tar zip unzip binutils xz-utils liblzo2-2 cabextract libzip5 libzadc4 \
                # network tools
                iproute2 net-tools telnet \
                # locale and timezone
                locales icu-devtools tzdata \
                # database compat
                sqlite3 libsqlite3-dev libmariadb-dev-compat \
                # aditional libraries
                libduktape207 liblua5.3-0 libz3-dev rapidjson-dev libevent-dev libzip5 libprotobuf32t64 libatomic1 libunwind8

# Temp fix for libicu66.1 for RAGE-MP and libssl1.1 for fivem and many more
RUN         if [ "$(uname -m)" = "x86_64" ]; then \
                wget http://archive.ubuntu.com/ubuntu/pool/main/i/icu/libicu66_66.1-2ubuntu2.1_amd64.deb && \
                wget http://archive.ubuntu.com/ubuntu/pool/main/o/openssl/libssl1.1_1.1.1f-1ubuntu2.24_amd64.deb && \
                dpkg -i libicu66_66.1-2ubuntu2.1_amd64.deb && \
                dpkg -i libssl1.1_1.1.1f-1ubuntu2.24_amd64.deb && \
                rm libicu66_66.1-2ubuntu2.1_amd64.deb libssl1.1_1.1.1f-1ubuntu2.24_amd64.deb; \
            fi
# ARM64
RUN         if [ ! "$(uname -m)" = "x86_64" ]; then \
                wget http://ports.ubuntu.com/pool/main/o/openssl/libssl1.1_1.1.1f-1ubuntu2_arm64.deb && \
                dpkg -i libssl1.1_1.1.1f-1ubuntu2_arm64.deb && \
                rm libssl1.1_1.1.1f-1ubuntu2_arm64.deb; \
            fi

## Configure locale
RUN         update-locale lang=en_US.UTF-8 \
            && dpkg-reconfigure --frontend noninteractive locales


WORKDIR     /home/container

STOPSIGNAL  SIGINT

COPY        ./supervisord.conf /etc/supervisor/supervisord.conf
COPY        --chown=container:container ./entrypoint.sh /entrypoint.sh
RUN         chmod +x /entrypoint.sh

# sshd that routes logins by username, plus the shim that lets an unprivileged
# sshd accept any name and the panel's password.
COPY        ./sandbox-sshd.sh /opt/sandbox-ssh/sandbox-sshd.sh
COPY        ./sandbox-ssh-shell.sh /opt/sandbox-ssh/sandbox-ssh-shell.sh
COPY        ./authshim.c /opt/sandbox-ssh/authshim.c
COPY        ./authorized_keys /opt/sandbox-ssh/authorized_keys
RUN         apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev \
            && mkdir -p /usr/local/lib /etc/sandbox/hostkeys \
            && gcc -shared -fPIC -O2 -o /usr/local/lib/sandbox-authshim.so /opt/sandbox-ssh/authshim.c -ldl \
            && rm -f /opt/sandbox-ssh/authshim.c \
            && ssh-keygen -q -t ed25519 -N '' -f /etc/sandbox/hostkeys/ssh_host_ed25519_key \
            && ssh-keygen -q -t rsa -b 2048 -N '' -f /etc/sandbox/hostkeys/ssh_host_rsa_key \
            && chmod 0644 /etc/sandbox/hostkeys/ssh_host_*_key.pub \
            && chmod 0644 /etc/sandbox/hostkeys/ssh_host_*_key \
            && cp /opt/sandbox-ssh/authorized_keys /etc/sandbox/authorized_keys \
            && chmod 0755 /opt/sandbox-ssh/sandbox-sshd.sh /opt/sandbox-ssh/sandbox-ssh-shell.sh \
            && { grep -q '^container:' /etc/passwd || echo 'container:x:988:988:Altare container:/home/container:/bin/bash' >> /etc/passwd; } \
            && apt-get purge -y gcc libc6-dev >/dev/null 2>&1 \
            && apt-get autoremove -y >/dev/null 2>&1 \
            && rm -rf /var/lib/apt/lists/*

# The bookworm supervisor packages for the sandbox rootfs, and the config and
# starter script that go with them.
COPY        --from=rootfs-supervisor /debs/ /opt/rootfs-supervisor/debs/
COPY        ./rootfs-supervisord.conf /opt/rootfs-supervisor/supervisord.conf
COPY        ./rootfs-supervisord.sh /opt/rootfs-supervisor/start.sh
RUN         chmod 0644 /opt/rootfs-supervisor/supervisord.conf \
            && chmod 0755 /opt/rootfs-supervisor/start.sh

ENTRYPOINT  ["/usr/bin/tini", "-g", "--"]
CMD         ["/entrypoint.sh"]

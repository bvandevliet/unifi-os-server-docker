#!/bin/bash
set -euo pipefail

# Container initialisation script — runs as PID 1's predecessor, then execs
# /sbin/init (systemd). All UniFi OS components are managed as internal systemd
# services; this script only sets up the environment they expect.

# ── Volume Symlinks ───────────────────────────────────────────────────────────
# Redirect internal paths to /unifi/<subdir> so all persistent state lives in
# a single named volume. Each fresh container (not just the very first one)
# starts with these paths as real directories baked into that image, since a
# recreated container gets its own writable layer; the loop below merges any
# new files from the image into the volume without touching what's already
# persisted there.
declare -A SYMLINK_MAP=(
    ["/data"]="/unifi/data"
    ["/var/lib/mongodb"]="/unifi/db"
    ["/var/lib/unifi"]="/unifi/config"
    ["/var/log"]="/unifi/logs"
    ["/srv"]="/unifi/srv"
    ["/persistent"]="/unifi/persistent"
    ["/etc/rabbitmq/ssl"]="/unifi/rabbitmq-ssl"
)
# NOTE: /usr/lib/unifi (the Network app's bin/lib/webapps) is deliberately NOT
# persisted here. It's versioned application code bundled in the image, not
# user state; its own data/run subdirs already point into /var/lib/unifi and
# /data (both persisted above). Unlike the paths below, its files keep the
# same names release over release (ace.jar stays ace.jar) while their content
# changes, so the --no-clobber merge that protects real user data elsewhere
# would instead freeze it at whichever version first landed in the volume.

for ORIG in "${!SYMLINK_MAP[@]}"; do
    TARGET="${SYMLINK_MAP[$ORIG]}"
    mkdir -p "$TARGET"

    # If the original path is still a real directory (this container's image
    # layer, not yet redirected), merge it into the volume. --no-clobber is
    # load-bearing: without it, every image upgrade would silently overwrite
    # already-persisted user data (MongoDB files, system.properties, certs)
    # with that image's fresh defaults.
    if [ -d "$ORIG" ] && [ ! -L "$ORIG" ]; then
        cp -a --no-clobber "$ORIG/." "$TARGET/" 2>/dev/null || true
        rm -rf "$ORIG"
    fi

    mkdir -p "$(dirname "$ORIG")"
    ln -sfn "$TARGET" "$ORIG"
    chmod 755 "$TARGET"
done

# ── UUID Management ───────────────────────────────────────────────────────────
# Written once; subsequent restarts reuse the persisted value.
if [ ! -f /unifi/data/uos_uuid ]; then
    if [ -n "${UOS_UUID:-}" ]; then
        echo "Setting UOS_UUID=$UOS_UUID"
        echo "$UOS_UUID" > /unifi/data/uos_uuid
    else
        RAW=$(cat /proc/sys/kernel/random/uuid)
        # Spoof a v5 UUID (bit 15 of the high time word = 0101).
        UOS_UUID=$(echo "$RAW" | sed 's/./5/15')
        echo "Generated UOS_UUID=$UOS_UUID"
        echo "$UOS_UUID" > /unifi/data/uos_uuid
    fi
fi

# ── Architecture Detection ────────────────────────────────────────────────────
ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
case "$ARCH" in
    amd64|x86_64)   FIRMWARE_PLATFORM=linux-x64 ;;
    arm64|aarch64)  FIRMWARE_PLATFORM=arm64 ;;
    *)
        echo "ERROR: Unsupported architecture: $ARCH" >&2
        exit 1
        ;;
esac
echo "FIRMWARE_PLATFORM=$FIRMWARE_PLATFORM"
echo "$FIRMWARE_PLATFORM" > /usr/lib/platform

# ── Version Stamp ─────────────────────────────────────────────────────────────
# /sbin/ubnt-tools (used by unifi-core and ulp-go to resolve the board/console
# identity via `ubnt-tools id`) reads the model from /usr/lib/app_model since
# UOS Server 5.1.37. Without it, ubnt-tools returns an empty board identity and
# unifi-core crash-loops with "Unsupported console model: ''" while ulp-go
# panics with "no device info found".
echo "UOSSERVER" > /usr/lib/app_model
echo "UniFi OS Server" > /usr/lib/product_name
echo "UOS_SERVER_VERSION=$UOS_SERVER_VERSION"
echo "UOSSERVER.0000000.$UOS_SERVER_VERSION.0000000.000000.0000" > /usr/lib/version

# ── Network Setup ─────────────────────────────────────────────────────────────
# Create an eth0 macvlan alias from tap0 when eth0 is absent (requires NET_ADMIN
# capability and the macvlan kernel module loaded on the host).
if [ ! -d /sys/devices/virtual/net/eth0 ] && [ -d /sys/devices/virtual/net/tap0 ]; then
    ip link add name eth0 link tap0 type macvlan
    ip link set eth0 up
fi

# ── Service Directories ───────────────────────────────────────────────────────
# Create log directories with correct ownership before systemd starts services.
for SPEC in \
    "nginx:nginx:/var/log/nginx" \
    "mongodb:mongodb:/var/log/mongodb" \
    "rabbitmq:rabbitmq:/var/log/rabbitmq"; do
    IFS=':' read -r OWNER GROUP DIR <<< "$SPEC"
    if [ ! -d "$DIR" ]; then
        mkdir -p "$DIR"
        chown "$OWNER:$GROUP" "$DIR"
        chmod 755 "$DIR"
    fi
done

# MongoDB requires ownership of its data directory.
chown -R mongodb:mongodb /var/lib/mongodb

# ── System IP ─────────────────────────────────────────────────────────────────
# Writes/updates the system_ip entry in system.properties so UniFi devices can
# reach the controller at the correct address.
SYSTEM_PROPERTIES=/var/lib/unifi/system.properties
if [ -n "${UOS_SYSTEM_IP:-}" ]; then
    echo "UOS_SYSTEM_IP=$UOS_SYSTEM_IP"
    mkdir -p "$(dirname "$SYSTEM_PROPERTIES")"
    if [ ! -f "$SYSTEM_PROPERTIES" ]; then
        echo "system_ip=$UOS_SYSTEM_IP" > "$SYSTEM_PROPERTIES"
    elif grep -q "^system_ip=" "$SYSTEM_PROPERTIES"; then
        TMP=$(mktemp)
        sed "s/^system_ip=.*/system_ip=$UOS_SYSTEM_IP/" "$SYSTEM_PROPERTIES" > "$TMP"
        cat "$TMP" > "$SYSTEM_PROPERTIES"
        rm -f "$TMP"
    else
        echo "system_ip=$UOS_SYSTEM_IP" >> "$SYSTEM_PROPERTIES"
    fi
fi

# ── Service Log Forwarding ────────────────────────────────────────────────────
# systemd routes service stdout/stderr to journald, which does not run in this
# container, so `docker logs` normally shows nothing after this point. This
# background tail inherits the container's stdout (fd 1); once `exec /sbin/init`
# replaces this shell, the tail process keeps writing to that same fd. `tail -F`
# retries missing/rotated files, so it is safe to start before boot.
# Disable by setting FORWARD_SERVICE_LOGS=0.
if [ "${FORWARD_SERVICE_LOGS:-1}" != "0" ]; then
    tail -F -n0 \
        /var/log/postgresql/postgresql-14-main.log \
        /var/log/mongodb/mongodb.log \
        /usr/lib/unifi/logs/server.log \
        /usr/lib/unifi/logs/unifi-core.log \
        2>/dev/null &
fi

# ── Hand off to systemd ───────────────────────────────────────────────────────
exec /sbin/init

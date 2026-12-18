#!/bin/bash
# Panelica marketplace image — first-boot secret regeneration.
#
# WHY: the snapshot is baked with secrets (jwt_secret, encryption_key, the
# MySQL root password and the Redis password) generated once at build time.
# Without rotation, every Droplet launched from the snapshot would share them —
# a cross-instance security hole (token forgery, decryptable data at rest) and
# a Marketplace rejection ("hardcoded/shared secrets in the image").
#
# WHEN: the systemd oneshot panelica-firstboot.service runs this once, on the
# first boot, after panelica-mysql/redis are up and BEFORE panelica-backend
# starts — so the backend reads the fresh secrets on its very first start.
#
# SAFETY: the snapshot ships in Setup Wizard state — no domains, databases, FTP
# accounts or stored customer secrets exist yet — so nothing is encrypted with
# the old encryption_key and rotating it here cannot orphan any data.
#
# Note: no `set -e`. The jwt/encryption rotation is independent of the MySQL
# and Redis rotation; one step failing must not abort the others. Each step
# verifies itself and, on failure, leaves that secret unchanged (still working,
# just not rotated) rather than bricking the panel.
set -u

INSTALL_DIR=/opt/panelica
CONF="${INSTALL_DIR}/panelica.conf"
MARKER="${INSTALL_DIR}/var/.firstboot-completed"
REDIS_CONF="${INSTALL_DIR}/etc/redis/redis.conf"
MYSQL_SOCK="${INSTALL_DIR}/var/run/mysqld/mysqld.sock"
MYSQL="${INSTALL_DIR}/services/mysql/bin/mysql"
LOG=/var/log/panelica-firstboot.log

exec >>"$LOG" 2>&1
echo "=================================================="
echo "panelica-firstboot  $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# Idempotency — run exactly once per instance.
if [ -f "$MARKER" ]; then
    echo "marker exists — secrets already rotated, nothing to do"
    exit 0
fi

# Same generation recipe as the installer (alphanumeric only — safe to drop
# verbatim into the ini file and into SQL/Redis config).
gen() { openssl rand -base64 "$1" | tr -d '/+=\n' | head -c "$2"; }

# Section-aware read of panelica.conf (a plain ini file). The key `password`
# exists under three sections, so naive grep/sed is wrong — match the section.
conf_get() {  # conf_get <section> <key>
    awk -v sec="[$1]" -v k="$2" '
        /^\[.*\]/ { cur=$0; next }
        cur==sec && $0 ~ "^"k"[ \t]*=" { sub(/^[^=]*=[ \t]*/,""); print; exit }
    ' "$CONF"
}

conf_set() {  # conf_set <section> <key> <value>
    local sec="[$1]" k="$2" v="$3" tmp
    tmp=$(mktemp)
    awk -v sec="$sec" -v k="$k" -v v="$v" '
        /^\[.*\]/ { cur=$0 }
        { if (cur==sec && $0 ~ "^"k"[ \t]*=") { print k " = " v; next } print }
    ' "$CONF" > "$tmp" && cat "$tmp" > "$CONF"
    rm -f "$tmp"
}

# --- 0. Per-Droplet TLS private keys --------------------------------------
# WHY THIS IS FIRST: the build DELETES every self-signed key pair before the
# snapshot is taken, so this is the only thing that creates them. nginx-panel
# refuses to start without its certificate and Postfix/Dovecot would come up
# without TLS, so this runs before the MySQL wait below — a failure further
# down must never leave the machine without certificates.
#
# WHY THE BUILD DELETES THEM: install.sh mints these five pairs at install
# time, so an image built from an install carries them and EVERY machine
# cloned from that image holds the SAME private keys. DigitalOcean rejected
# image 258486527 for exactly this (16 Dec 2026): "the same private keys are
# present in every Droplet", and the 8443 certificate still named the build
# server's IP. Passwords were already rotated below; keys were not.
#
# The names come from THIS Droplet: the hostname it booted with and its public
# IPv4 from the metadata service, so the certificate finally matches the
# address the operator types. Same 10-year validity and same subject as
# install.sh, plus subjectAltName (install.sh mints none, so browsers that
# ignore CN saw no name at all).
#
# Idempotent: a pair that already exists is left alone, so re-running this
# script never invalidates a certificate an operator has since replaced.
mint_pair() {  # mint_pair <cert> <key> <CN> [extra SAN entries...]
    local cert="$1" key="$2" cn="$3"; shift 3
    if [ -s "$cert" ] && [ -s "$key" ]; then
        echo "SKIP  $(basename "$cert") already present"
        return 0
    fi
    mkdir -p "$(dirname "$cert")" "$(dirname "$key")"
    local san="DNS:${cn}"
    local extra
    for extra in "$@"; do
        [ -n "$extra" ] && san="${san},${extra}"
    done
    if openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
         -keyout "$key" -out "$cert" \
         -subj "/C=TR/ST=Istanbul/L=Istanbul/O=Panelica/CN=${cn}" \
         -addext "subjectAltName=${san}" 2>/dev/null; then
        chmod 600 "$key"; chmod 644 "$cert"
        echo "OK    minted $(basename "$cert") CN=${cn}"
    else
        echo "ERROR could not mint $(basename "$cert") — service may not start"
    fi
}

TLS_HOST=$(hostname -f 2>/dev/null || hostname)
[ -z "$TLS_HOST" ] && TLS_HOST="localhost"
TLS_IP=$(curl -s --max-time 10 http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address 2>/dev/null)
echo "$TLS_IP" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || TLS_IP=""
TLS_IP_SAN=""
[ -n "$TLS_IP" ] && TLS_IP_SAN="IP:${TLS_IP}"

mint_pair "${INSTALL_DIR}/etc/ssl/panel/panel.crt"       "${INSTALL_DIR}/etc/ssl/panel/panel.key"       "$TLS_HOST"       "DNS:localhost" "IP:127.0.0.1" "$TLS_IP_SAN"
mint_pair "${INSTALL_DIR}/var/ssl/backend.crt"           "${INSTALL_DIR}/var/ssl/backend.key"           "localhost"       "IP:127.0.0.1"
mint_pair "${INSTALL_DIR}/etc/ssl/mail.crt"              "${INSTALL_DIR}/etc/ssl/mail.key"              "mail.${TLS_HOST}" "DNS:${TLS_HOST}"
mint_pair "${INSTALL_DIR}/etc/ssl/default/default.crt"   "${INSTALL_DIR}/etc/ssl/default/default.key"   "panelica-default-server"

# --- 0.5 Setup Wizard claim token -----------------------------------------
# The snapshot ships with the wizard still pending (setup_completed false) and
# the wizard endpoints carry no auth — there is no account yet to authenticate
# against. On a Marketplace Droplet that means a public 8443 where the FIRST
# VISITOR can set the root password and take the server. DigitalOcean's review
# of image 258486527 asked for a one-time token shown in the login message.
#
# A random token per Droplet is written here; the backend's SetupClaimGuard
# refuses every mutating /setup call from a non-loopback client that does not
# present it, and the login banner (99-one-click) prints the claim URL. The
# wizard deletes the file when setup completes, so it cannot be replayed.
# A machine without this file is unaffected, which is why an ordinary
# install.sh server keeps its current behaviour.
CLAIM_FILE="${INSTALL_DIR}/var/.setup-claim-token"
if [ ! -s "$CLAIM_FILE" ]; then
    CLAIM=$(gen 32 24)
    if [ -n "$CLAIM" ]; then
        mkdir -p "$(dirname "$CLAIM_FILE")"
        printf '%s' "$CLAIM" > "$CLAIM_FILE"
        chmod 600 "$CLAIM_FILE"
        echo "OK    setup claim token generated (printed by the login banner)"
    else
        echo "ERROR could not generate a setup claim token — wizard left unprotected"
    fi
    CLAIM=""
else
    echo "SKIP  setup claim token already present"
fi

# etc/ssl/panelica.{crt,key} is deliberately NOT minted: nothing in the tree
# loads it (grepped — no postfix, dovecot, nginx or Go reference), so it was
# dead key material. install.sh stopped creating it on 17 Dec 2026.

# --- 0.6 BIND control-channel secret --------------------------------------
# The build deletes etc/bind/rndc.{key,conf} for the same reason it deletes the
# TLS pairs: install.sh generates them per install, so an image built from an
# install would hand every Droplet the same secret for authenticating against
# its own named.
#
# Both files are rewritten here, from one rndc-confgen run, because the secret
# has to MATCH in both: named reads rndc.key, the rndc client reads rndc.conf.
# Out of sync, every `rndc reload <zone>` answers "connection closed" and
# pn-service falls back to restarting BIND for each new domain — one to two
# seconds of DNS downtime per domain added, silently, forever.
#
# This runs before panelica-bind.service (see the unit's Before= line) so named
# finds its key on the Droplet's first boot rather than after a restart.
# Idempotent: an existing key is left alone.
RNDC_KEY="${INSTALL_DIR}/etc/bind/rndc.key"
RNDC_CONF="${INSTALL_DIR}/etc/bind/rndc.conf"
RNDC_CONFGEN="${INSTALL_DIR}/services/bind/sbin/rndc-confgen"
if [ -s "$RNDC_KEY" ] && grep -q '^key' "$RNDC_KEY" 2>/dev/null; then
    echo "SKIP  rndc.key already present"
elif [ -x "$RNDC_CONFGEN" ]; then
    mkdir -p "$(dirname "$RNDC_KEY")"
    "$RNDC_CONFGEN" -a -A hmac-sha256 -k rndc-key -c "$RNDC_KEY" >/dev/null 2>&1
    if [ -s "$RNDC_KEY" ]; then
        chown bind:bind "$RNDC_KEY" 2>/dev/null
        chmod 640 "$RNDC_KEY"
        RNDC_SECRET=$(grep -oP 'secret\s+"\K[^"]+' "$RNDC_KEY" | head -1)
        if [ -n "$RNDC_SECRET" ]; then
            # rndc.conf was deleted with the key, so write it whole rather than
            # sed-ing a file that is not there.
            # Same structure as the file install.sh ships, block for block:
            # options{} + server localhost{} + key{}. named.conf's controls{}
            # block names the key "rndc-key" on 127.0.0.1:953, so the name, the
            # algorithm and the port all have to match it exactly.
            cat > "$RNDC_CONF" <<RNDCCONF
# rndc configuration for BIND
# This file is used by rndc to connect to named

options {
	default-key "rndc-key";
	default-server 127.0.0.1;
	default-port 953;
};

server localhost {
	key "rndc-key";
};

key "rndc-key" {
	algorithm hmac-sha256;
	secret "${RNDC_SECRET}";
};
RNDCCONF
            # 0640, not the 0755 install.sh leaves behind: this file holds the
            # secret in plain text, and a world-readable copy hands every local
            # account the ability to drive named over 127.0.0.1:953. rndc is
            # only ever run by root here, which reads it regardless of mode.
            chmod 640 "$RNDC_CONF"
            chown bind:bind "$RNDC_CONF" 2>/dev/null
            echo "OK    rndc.key generated and rndc.conf written with the matching secret"
        else
            echo "ERROR rndc.key has no secret — rndc reload will restart BIND instead"
        fi
        RNDC_SECRET=""
    else
        echo "ERROR rndc-confgen produced no key — rndc reload will restart BIND instead"
    fi
else
    echo "SKIP  rndc-confgen not present (no BIND in this image)"
fi

# Wait until the MySQL socket actually exists (After= only orders unit start,
# not readiness).
for i in $(seq 1 30); do
    [ -S "$MYSQL_SOCK" ] && break
    echo "waiting for MySQL socket ($i/30)..."
    sleep 2
done

# --- 1. JWT secret + encryption key ----------------------------------------
# Config-only: panelica-backend has not started yet (systemd ordering), so it
# will read these fresh on its first start. No restart needed.
NEW_JWT=$(gen 64 64)
NEW_ENC=$(openssl rand -hex 32 | head -c 64)
if [ -n "$NEW_JWT" ] && [ -n "$NEW_ENC" ]; then
    conf_set security jwt_secret "$NEW_JWT"
    conf_set security encryption_key "$NEW_ENC"
    echo "OK    security.jwt_secret + security.encryption_key rotated"
else
    echo "ERROR could not generate jwt/encryption key — left unchanged"
fi

# --- 2. Redis password ------------------------------------------------------
NEW_REDIS=$(gen 32 32)
if [ -n "$NEW_REDIS" ] && [ -f "$REDIS_CONF" ]; then
    if grep -q '^requirepass' "$REDIS_CONF"; then
        sed -i "s|^requirepass .*|requirepass ${NEW_REDIS}|" "$REDIS_CONF"
    else
        echo "requirepass ${NEW_REDIS}" >> "$REDIS_CONF"
    fi
    conf_set cache.redis password "$NEW_REDIS"
    systemctl restart panelica-redis.service
    sleep 2
    if systemctl is-active --quiet panelica-redis.service; then
        echo "OK    cache.redis password rotated + service restarted"
    else
        echo "ERROR panelica-redis not active after restart"
    fi
else
    echo "ERROR redis config missing or keygen failed — left unchanged"
fi

# --- 3. MySQL root password -------------------------------------------------
OLD_MYSQL=$(conf_get database.mysql password)
NEW_MYSQL=$(gen 32 32)
if [ -n "$OLD_MYSQL" ] && [ -n "$NEW_MYSQL" ] && [ -x "$MYSQL" ]; then
    if "$MYSQL" -u root -p"$OLD_MYSQL" -S "$MYSQL_SOCK" \
         -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${NEW_MYSQL}'; FLUSH PRIVILEGES;"; then
        conf_set database.mysql password "$NEW_MYSQL"
        if "$MYSQL" -u root -p"$NEW_MYSQL" -S "$MYSQL_SOCK" -e "SELECT 1;" >/dev/null 2>&1; then
            echo "OK    database.mysql root password rotated + verified"
        else
            echo "ERROR MySQL verify with new password failed"
        fi
    else
        echo "ERROR MySQL ALTER USER failed — password left unchanged"
    fi
else
    echo "ERROR MySQL client or old password missing — left unchanged"
fi

# NOTE: this script must NOT `systemctl restart` other panelica services.
# panelica-bandwidth-limiter is ordered After=panelica-backend, and backend is
# ordered After=panelica-firstboot — so a restart call here blocks on a job
# that cannot run until this script finishes: a circular deadlock. Every
# secret-consuming daemon (backend, external-api, bandwidth, ...) is instead
# ordered After this unit via Before= in panelica-firstboot.service, so they
# start fresh once this script exits. Restarting Redis above is safe — Redis
# is upstream of this unit (After=panelica-redis), not downstream.

# --- 3.5 pgAdmin4 admin password -------------------------------------------
# The build deleted the baked pgadmin4.db (see scripts/03-firstboot-prep.sh),
# so pgAdmin (re)creates its DB on its first start from PGADMIN_SETUP_PASSWORD,
# which start_pgadmin.sh exports from this key. Rotating it here — before
# panelica-pgadmin4 starts (Before= ordering) — gives every Droplet a unique
# pgAdmin login instead of the default shipped in the image. Config-only, no
# service touch: pgAdmin is ordered After this unit, and the DB is absent until
# then, so the rotated password is the one baked into the new DB.
# (If the baked DB had shipped, db_upgrade would keep the old admin user and
# this rotation would never take effect — hence the build-time DB deletion.)
NEW_PGADMIN=$(gen 24 24)
if [ -n "$NEW_PGADMIN" ]; then
    conf_set pgadmin admin_password "$NEW_PGADMIN"
    echo "OK    pgadmin.admin_password rotated"
else
    echo "ERROR could not generate pgadmin password — left unchanged"
fi

# --- 3.6 Per-Droplet IP reset ----------------------------------------------
# The snapshot baked the BUILD Droplet's public IP into panelica.conf
# (primary_ip / hostname / smtp_from / root_email / cors_allowed_origins) and
# into the panel_settings table (primary_ip / server_hostname). Every Droplet
# cloned from the snapshot gets a fresh IP, so those values are stale and break
# email/DNS/SSL/hostname display until corrected. CORS self-heals at runtime
# (the backend re-injects the live interface IP) but the persisted settings do
# not. Fix them here, once, before the backend starts. Snapshot-scoped (the
# one-shot marker guards re-runs) so a normal multi-IP install is never touched.
OLD_IP=$(conf_get server primary_ip)
# DigitalOcean metadata service — the authoritative public IPv4 of this Droplet.
NEW_IP=$(curl -s --max-time 10 http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address 2>/dev/null)
if echo "$NEW_IP" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' \
   && echo "$OLD_IP" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' \
   && [ "$OLD_IP" != "$NEW_IP" ]; then
    # Replace every occurrence of the baked IP in panelica.conf.
    OLD_ESC=$(echo "$OLD_IP" | sed 's/\./\\./g')
    sed -i "s/${OLD_ESC}/${NEW_IP}/g" "$CONF"
    echo "OK    panelica.conf IP ${OLD_IP} -> ${NEW_IP}"

    # Correct the persisted panel_settings rows. Guarded by the old value so a
    # hostname the user already customised is never overwritten. PostgreSQL uses
    # socket trust auth, so root connects as 'postgres' with no password.
    PSQL="${INSTALL_DIR}/services/postgresql/bin/psql"
    PG_SOCK="${INSTALL_DIR}/var/run/postgresql"
    DBNAME=$(conf_get database.postgresql database)
    [ -z "$DBNAME" ] && DBNAME="panelica_dev"
    if [ -x "$PSQL" ]; then
        for i in $(seq 1 30); do
            [ -S "${PG_SOCK}/.s.PGSQL.5433" ] && break
            echo "waiting for PostgreSQL socket ($i/30)..."
            sleep 2
        done
        if "$PSQL" -h "$PG_SOCK" -p 5433 -U postgres -d "$DBNAME" \
             -c "UPDATE panel_settings SET setting_value='${NEW_IP}' WHERE setting_key IN ('primary_ip','server_hostname') AND setting_value='${OLD_IP}';"; then
            echo "OK    panel_settings primary_ip/server_hostname -> ${NEW_IP}"
        else
            echo "WARN  panel_settings IP update failed (CORS auto-inject still keeps the panel reachable)"
        fi
    else
        echo "WARN  psql not found at $PSQL — panel_settings IP left unchanged"
    fi
else
    echo "INFO  IP reset skipped (old=${OLD_IP} new=${NEW_IP} — no DO metadata IP or already current)"
fi

# --- 4. cosmetic: stop sudo complaining about the per-instance hostname ----
HN=$(hostname)
if ! grep -qE "[[:space:]]${HN}([[:space:]]|\$)" /etc/hosts 2>/dev/null; then
    echo "127.0.1.1 ${HN}" >> /etc/hosts
    echo "OK    added ${HN} to /etc/hosts"
fi

# --- done -------------------------------------------------------------------
mkdir -p "$(dirname "$MARKER")"
date -u '+%Y-%m-%d %H:%M:%S UTC' > "$MARKER"
echo "panelica-firstboot complete — marker written to $MARKER"
exit 0

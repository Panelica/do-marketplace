#!/bin/bash
# Panelica pre-snapshot cleanup — everything that must NOT be baked into the
# Marketplace image. Runs on the build Droplet after installer.sh and before
# DigitalOcean's own 900-cleanup.sh (which upgrades packages and zero-fills the
# free space, so it has to stay last).
#
# Every item below is a finding from DigitalOcean's review of image 258486527
# (Scott Miller, 16 Dec 2026). The image itself worked; these are the reasons
# the submission was not approved.
set -u

INSTALL_DIR=/opt/panelica
echo "[panelica-cleanup] start $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# --- 1. TLS private keys (REJECTION BLOCKER) -------------------------------
# "The same private keys are present in every Droplet." install.sh mints five
# self-signed pairs at install time; baking them means every machine cloned from
# this image shares them, so anyone who downloads the public image can
# impersonate or decrypt the panel (8443), the API (3001), mail (25/465/587/993)
# and the nginx catch-all on every Droplet ever created from it.
#
# They are DELETED here, not rotated: a key that is not in the image cannot be
# shared. panelica-firstboot.service mints a fresh pair per Droplet before
# nginx/Postfix/Dovecot start (see regenerate-secrets.sh section 0), and backend
# SH-225 is the safety net for anything that slips through.
for f in \
    "${INSTALL_DIR}/etc/ssl/panel/panel.key"      "${INSTALL_DIR}/etc/ssl/panel/panel.crt" \
    "${INSTALL_DIR}/var/ssl/backend.key"          "${INSTALL_DIR}/var/ssl/backend.crt" \
    "${INSTALL_DIR}/etc/ssl/mail.key"             "${INSTALL_DIR}/etc/ssl/mail.crt" \
    "${INSTALL_DIR}/etc/ssl/default/default.key"  "${INSTALL_DIR}/etc/ssl/default/default.crt" \
    "${INSTALL_DIR}/etc/ssl/panelica.key"         "${INSTALL_DIR}/etc/ssl/panelica.crt" \
    "${INSTALL_DIR}/etc/panel-nginx/ssl/panel.key" "${INSTALL_DIR}/etc/panel-nginx/ssl/panel.crt" \
    ; do
    # The panel-nginx/ssl pair is the pre-2026 path: build-release.sh excludes
    # it from the tarball and install.sh does not create it, so it is normally
    # absent. It is named anyway because if it ever reappeared, the find at the
    # end of this script would fail the build with no obvious cause.
    [ -e "$f" ] && rm -f "$f" && echo "  removed $f"
done

# MySQL's own auto-generated TLS and sha256_password RSA material. mysqld
# recreates all of it at its next start (auto_generate_certs and
# sha256_password_auto_generate_rsa_keys are both ON and my.cnf overrides
# neither), and nothing in the tree references these paths — checked: no
# ssl_ca, no ssl_cert, no client configuration points at them.
for f in ca-key.pem ca.pem server-key.pem server-cert.pem \
         client-key.pem client-cert.pem private_key.pem public_key.pem; do
    p="${INSTALL_DIR}/var/db/mysql/${f}"
    [ -e "$p" ] && rm -f "$p" && echo "  removed $p"
done

# Diffie-Hellman parameters are NOT a secret (they are public by definition and
# the same values ship in many distributions), so dh.pem stays — regenerating
# 2048-bit parameters costs a minute of first-boot time for no security gain.

# Any SSH host key the install may have produced. DigitalOcean's own cleanup
# removes /etc/ssh/*key*, but a Droplet that shares host keys is the classic
# image mistake, so this is asserted here too rather than assumed.
rm -f /etc/ssh/ssh_host_* 2>/dev/null && echo "  removed /etc/ssh/ssh_host_*"

# A setup claim token must be per-Droplet, so a build copy would defeat its
# purpose exactly like a baked key. panelica-firstboot.service writes a fresh
# one before the wizard can be reached.
rm -f "${INSTALL_DIR}/var/.setup-claim-token" 2>/dev/null

# BIND's control-channel secret. install.sh generates it per install
# (rndc-confgen, "per-install unique secret"), so an image built from an
# install carries one shared by every Droplet cloned from it — the same defect
# as a baked TLS key, and it authenticates `rndc` against the local named.
#
# rndc.conf MUST go with it: rndc-confgen writes the SAME secret into both
# files, and rndc.conf is where it sits in plain text. Deleting only rndc.key
# would leave the secret in the image and, worse, leave the two out of sync so
# every `rndc reload` fails and each new domain costs a full BIND restart.
# Regenerated together by regenerate-secrets.sh section 0.6.
for f in "${INSTALL_DIR}/etc/bind/rndc.key" "${INSTALL_DIR}/etc/bind/rndc.conf"; do
    [ -e "$f" ] && rm -f "$f" && echo "  removed $f"
done

# The ACME account key, if the build ever registered one. Sharing it would mean
# every Droplet issuing certificates as the same Let's Encrypt account: one
# shared rate limit, and whoever holds the key can revoke the certificates of
# every other Droplet. The panel registers a fresh account on first use
# (acme_service.go: the account is created "registering it once" when absent),
# so deleting it costs nothing. Usually absent -- a build Droplet has no
# domains -- which is why this is an assertion rather than a step.
for f in "${INSTALL_DIR}/var/acme/account.key" "${INSTALL_DIR}/var/acme/account.json"; do
    [ -e "$f" ] && rm -f "$f" && echo "  removed $f"
done

# --- 2. Build-time leftovers ------------------------------------------------
# "/root/.wget-hsts, ~300MB of apt cache and build logs are in the image."
rm -f /root/.wget-hsts /root/.lesshst /root/.viminfo 2>/dev/null

# The apt cache is NOT cleaned here, and that is deliberate. Two scripts run
# after this one and both refill it: 900-cleanup.sh does `apt-get update` +
# `upgrade` (its `autoclean` only drops archives that can no longer be
# downloaded, so everything it just fetched stays), and 999-img-check.sh runs
# its own `apt-get update` to count pending security updates. Cleaning here
# simply forced both to re-download, and the ~300 MB the reviewer saw was back
# before the snapshot was taken. It is done in zz-final-cleanup.sh instead,
# which is the last provisioner.

# Our own install and runtime logs: the operator's Droplet should start with an
# empty history, not the build machine's.
rm -f /var/tmp/panelica-install-*.log /var/log/panelica-install-*.log 2>/dev/null || true
if [ -d "${INSTALL_DIR}/var/logs" ]; then
    find "${INSTALL_DIR}/var/logs" -type f \( -name '*.log' -o -name '*.log.*' -o -name '*.gz' \) \
        -exec truncate -s 0 {} \; 2>/dev/null || true
    echo "  truncated ${INSTALL_DIR}/var/logs"
fi
# The first-boot log is written fresh on each Droplet; a build copy only
# confuses whoever reads it.
rm -f /var/log/panelica-firstboot.log 2>/dev/null || true

# --- 3. The droplet-agent apt source ---------------------------------------
# 900-cleanup.sh purges droplet-agent but leaves its repository behind, so
# `apt update` prints a NO_PUBKEY error on the customer's Droplet for a package
# that is not installed. Noted as "to be cleaned later" in STATUS.md after the
# 1.0.628 build; this is that cleanup.
rm -f /etc/apt/sources.list.d/droplet-agent.list \
      /etc/apt/trusted.gpg.d/droplet-agent.gpg 2>/dev/null || true

# --- 4. Automatic security updates must be ARMED in the image ---------------
# "Automatic security updates are off — unattended-upgrades and the apt daily
# timers are masked." install.sh masks them so a periodic apt run cannot steal
# the dpkg lock during the install, and until 17 Dec 2026 never undid it —
# `systemctl mask` is permanent, not "until next boot". install.sh now restores
# them itself and backend SH-224 repairs already-installed servers; this asserts
# the state in the image so the reviewer's check passes on a fresh snapshot too.
for u in apt-daily.timer apt-daily-upgrade.timer apt-daily.service \
         apt-daily-upgrade.service unattended-upgrades.service; do
    systemctl list-unit-files "$u" >/dev/null 2>&1 || continue
    [ "$(systemctl is-enabled "$u" 2>/dev/null)" = "masked" ] && systemctl unmask "$u" >/dev/null 2>&1
done
systemctl enable unattended-upgrades.service >/dev/null 2>&1 || true
systemctl enable apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
# Ubuntu ships unattended-upgrades enabled through this file; a missing or
# zeroed one silently disables it even with the timers armed.
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
echo "  automatic security updates armed:"
for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
    echo "    $u = $(systemctl is-enabled "$u" 2>/dev/null || echo absent)"
done

# --- 5. Prove the image carries no private key ------------------------------
# A grep is cheap and this is the finding that cost us the submission, so the
# build fails loudly rather than shipping another image with keys in it.
# privkey.pem is in the list because it is what an ACME client writes and it
# matches neither *.key nor *-key.pem. A tenant's own chroot is excluded: a key
# a customer put in their own home is their business, and on a build Droplet
# there are no accounts at all, so it can only be a false positive here.
LEFT=$(find /opt/panelica /etc/ssl/private /root /home -type f \
        \( -name '*.key' -o -name '*-key.pem' -o -name 'private_key.pem' \
           -o -name 'privkey.pem' \) 2>/dev/null \
        | grep -v '/opt/panelica/var/chroot/' || true)
if [ -n "$LEFT" ]; then
    echo "[panelica-cleanup] FAIL — private key material still in the image:"
    echo "$LEFT" | sed 's/^/    /'
    exit 1
fi
echo "[panelica-cleanup] no private key material left in the image"
echo "[panelica-cleanup] done $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

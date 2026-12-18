#!/bin/bash
# Panelica Hosting Panel — DigitalOcean Marketplace 1-Click installer.
# Runs once on the build Droplet (Ubuntu 24.04). Installs Panelica from the same
# public installer every customer uses (latest.panelica.com — no fork, no drift),
# then wires the per-Droplet first-boot secret + IP rotation so every Droplet
# cloned from the snapshot is cryptographically unique.
set -euo pipefail

echo "[panelica-build] waiting for cloud-init to settle..."
cloud-init status --wait || true

# PANELICA_INSTALLER_URL lets a build install a release before it is published
# on latest (empty = the public installer, the normal case).
INSTALLER_URL="${PANELICA_INSTALLER_URL:-https://latest.panelica.com/install.sh}"
echo "[panelica-build] installing Panelica (${INSTALLER_URL})..."
curl -sSL "${INSTALLER_URL}" | bash

# install.sh returns after the bootstrap; the backend warms caches/rotates logs
# for ~60s on first start. Brief cooldown so cleanup doesn't catch it mid-write.
echo "[panelica-build] cooldown after install..."
sleep 30

# --- Per-Droplet first-boot secret + IP rotation -----------------------------
# Without this every Droplet cloned from the snapshot would share the build-time
# jwt_secret / encryption_key / MySQL / Redis / pgAdmin passwords AND the build
# Droplet's IP — a security hole and a Marketplace rejection reason. The systemd
# oneshot runs once, before panelica-backend, regenerating them per Droplet.
echo "[panelica-build] installing first-boot secret + IP rotation..."
install -d -m 755 /opt/panelica/scripts/firstboot
install -m 755 /var/lib/digitalocean/regenerate-secrets.sh /opt/panelica/scripts/firstboot/regenerate-secrets.sh
install -m 644 /var/lib/digitalocean/panelica-firstboot.service /etc/systemd/system/panelica-firstboot.service
# Ensure the "already done" marker is absent so the unit runs on every Droplet's
# first boot.
rm -f /opt/panelica/var/.firstboot-completed
systemctl daemon-reload
systemctl enable panelica-firstboot.service

# Remove the baked pgAdmin DB so each Droplet recreates it on first pgAdmin start
# with the per-instance password rotated by regenerate-secrets.sh. If the baked
# DB shipped, db_upgrade would keep the existing admin user and the rotated
# password would never take effect. Stop pgAdmin first in case it is running.
systemctl stop panelica-pgadmin4.service 2>/dev/null || true
rm -f /opt/panelica/services/pgadmin4/data/pgadmin4.db
rm -rf /opt/panelica/services/pgadmin4/sessions/* 2>/dev/null || true

# --- Panel root password: leave NOTHING usable in the snapshot -------------
# install.sh (22 Nov 2026 on) sets a random panel password for root so it can
# apply the released updates during the install, and prints it for the human who
# ran it. In a MARKETPLACE SNAPSHOT that password would be baked in and SHARED
# by every Droplet created from it — and before that change the snapshot carried
# something worse: the fixed seed password from seed 000002, which is written
# down in our own docs. Either way an image must not ship a usable panel login.
#
# The password is therefore replaced with a value nobody keeps: generated,
# posted, discarded. Nothing can log in, which is correct — the snapshot ships
# with the Setup Wizard still pending (setup_completed false), the wizard needs
# no login, and it is where the operator sets their own password. The endpoint
# is the wizard's own (api/setup_handler.go UpdateRootPassword), open until setup
# completes; the backend is up here because the install above finished.
echo "[panelica-build] retiring the install-time panel password..."
( set +e
  PW="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-28)"
  CODE=$(curl -sk -m 60 -o /tmp/_rootpw_out -w '%{http_code}' \
      -X POST https://127.0.0.1:3001/api/v1/setup/root-password \
      -H 'Content-Type: application/json' \
      -d "{\"password\":\"${PW}\",\"confirm_password\":\"${PW}\",\"email\":\"root@panelica.sms\"}")
  PW=""
  if [ "$CODE" = "200" ]; then
      echo "  panel root password replaced with a discarded random value (HTTP 200)"
  else
      echo "  WARNING: could not replace the panel password (HTTP ${CODE}): $(head -c 200 /tmp/_rootpw_out 2>/dev/null)"
      echo "  WARNING: the snapshot may carry a usable panel login — check before submitting"
  fi
  rm -f /tmp/_rootpw_out
)

# --- Assert the two things that would make the snapshot a brick -------------
# Everything above depends on two facts that nothing here can see going wrong,
# and either one failing produces an image that looks fine and cannot be used.
#
#   1. The Setup Wizard must still be PENDING. Retiring the panel password is
#      only safe because the wizard is where the operator makes their own
#      account; if install.sh ever completed setup, the snapshot would ship with
#      no usable login AND no wizard. install.sh calls /setup/status and
#      /setup/root-password and nothing that completes setup, so this is an
#      assertion rather than a step -- but it is the assertion that separates a
#      working image from an unusable one.
#
#   2. panelica-firstboot.service must be ENABLED. It is what mints the TLS
#      keys that pre-snapshot-cleanup.sh deletes, the claim token, the BIND
#      control secret and the rotated passwords. Disabled, the Droplet boots
#      with no certificates: nginx does not start and the panel is unreachable.
#
# The response shape is {"data":{"setup_completed":false,...}} (measured
# 18 Dec 2026 against a live panel).
echo "[panelica-build] verifying the snapshot is usable..."
SETUP_JSON=$(curl -sk -m 30 https://127.0.0.1:3001/api/v1/setup/status 2>/dev/null || true)
case "$SETUP_JSON" in
    *'"setup_completed":false'*)
        echo "  OK   Setup Wizard still pending — the operator creates their own account" ;;
    *'"setup_completed":true'*)
        echo "  FAIL the Setup Wizard is already COMPLETE. The panel password was just"
        echo "       retired, so this snapshot would have no way in at all. Do not submit."
        exit 1 ;;
    *)
        echo "  FAIL could not read the setup state (backend down?): $(printf '%.200s' "${SETUP_JSON:-<empty>}")"
        exit 1 ;;
esac

if systemctl is-enabled panelica-firstboot.service >/dev/null 2>&1; then
    echo "  OK   panelica-firstboot.service enabled — per-Droplet secrets will be minted"
else
    echo "  FAIL panelica-firstboot.service is NOT enabled. The build deletes every"
    echo "       TLS key, so a Droplet from this snapshot would boot without"
    echo "       certificates and nginx would not start. Do not submit."
    exit 1
fi

# The staged /var/lib/digitalocean copies are no longer needed in the snapshot.
rm -f /var/lib/digitalocean/regenerate-secrets.sh /var/lib/digitalocean/panelica-firstboot.service

echo "[panelica-build] install complete"

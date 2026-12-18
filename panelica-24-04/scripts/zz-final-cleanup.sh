#!/bin/bash
# The LAST provisioner. Everything here has to run after DigitalOcean's own
# scripts, not before them.
#
# WHY THIS EXISTS. pre-snapshot-cleanup.sh cleaned the apt cache, and the
# reviewer still found it: 900-cleanup.sh runs `apt-get update` and `upgrade`
# straight afterwards (its `autoclean` only drops archives that can no longer be
# downloaded, so everything it just fetched stays), and then 999-img-check.sh
# runs its own `apt-get update` to count pending security updates. Both refill
# /var/cache/apt/archives and /var/lib/apt/lists, so cleaning early achieved
# nothing except making them download it all again. Measured on this build
# machine, 18 Dec 2026: 151 MB of archives, 121 .deb files.
#
# Ordering is safe: 900-cleanup.sh itself purges droplet-agent AFTER its
# zero-fill, so package work past that point is the script's own practice.
# What is freed here is not zero-filled, which costs a little snapshot size and
# leaks nothing -- the blocks held public Debian packages and apt indexes.
#
# img_check's verdict is unaffected: the reviewer's own check runs
# `apt-get update` on the published image, exactly as 999-img-check.sh did.
set -u

INSTALL_DIR=/opt/panelica
echo "[panelica-final] start $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

before_archives=$(du -sm /var/cache/apt/archives 2>/dev/null | cut -f1)
before_lists=$(du -sm /var/lib/apt/lists 2>/dev/null | cut -f1)

# --- 1. apt cache ----------------------------------------------------------
# `clean` drops every archive, not just the undownloadable ones.
apt-get -y clean 2>/dev/null || true
# The lists are rebuilt by the first `apt update` on the operator's Droplet.
# The directory itself and its `partial` child stay: apt expects them and
# recreates them awkwardly if they are missing.
find /var/lib/apt/lists -maxdepth 1 -type f -delete 2>/dev/null || true
rm -rf /var/lib/apt/lists/partial/* 2>/dev/null || true
mkdir -p /var/lib/apt/lists/partial

echo "  apt archives: ${before_archives:-0} MB -> $(du -sm /var/cache/apt/archives 2>/dev/null | cut -f1) MB"
echo "  apt lists   : ${before_lists:-0} MB -> $(du -sm /var/lib/apt/lists 2>/dev/null | cut -f1) MB"

# --- 2. logs written after the earlier cleanup -----------------------------
# 900-cleanup.sh truncates /var/log, but then upgrades packages and img_check
# runs apt again, so dpkg.log, apt/*.log and our own logs all grow afterwards.
# 900-cleanup's `find -mtime -1` would have caught these had it run last; it
# does not, so they are truncated here.
for f in /var/log/dpkg.log /var/log/alternatives.log /var/log/apt/history.log \
         /var/log/apt/term.log /var/log/apt/eipp.log.xz /var/log/unattended-upgrades/*.log; do
    [ -f "$f" ] && truncate -s 0 "$f" 2>/dev/null
done
if [ -d "${INSTALL_DIR}/var/logs" ]; then
    find "${INSTALL_DIR}/var/logs" -type f \( -name '*.log' -o -name '*.log.*' -o -name '*.gz' \) \
        -exec truncate -s 0 {} \; 2>/dev/null || true
fi
rm -f /root/.wget-hsts /root/.lesshst /root/.viminfo /root/.bash_history 2>/dev/null

# --- 3. the private-key assertion, once more -------------------------------
# Nothing between pre-snapshot-cleanup.sh and here should mint a key, so this
# is an assertion rather than a step -- but it is the finding that cost the
# submission, and asserting it on the tree that is actually being snapshotted
# is worth one find.
#
# Patterns: the obvious *.key, plus the PEM spellings that the earlier gate
# missed -- privkey.pem is what an ACME client writes, and it matches neither
# *.key nor *-key.pem.
LEFT=$(find /opt/panelica /etc/ssl/private /root /home -type f \
        \( -name '*.key' -o -name '*-key.pem' -o -name 'private_key.pem' \
           -o -name 'privkey.pem' \) 2>/dev/null \
        | grep -v '/opt/panelica/var/chroot/' || true)
if [ -n "$LEFT" ]; then
    echo "[panelica-final] FAIL — private key material in the image:"
    echo "$LEFT" | sed 's/^/    /'
    exit 1
fi

# A key can also hide in a file named anything at all, so check the content of
# the configuration trees that hold certificates. Cheap: these are small.
GREPPED=$(grep -rlE 'BEGIN (RSA |EC |OPENSSH |PGP )?PRIVATE KEY' \
            /opt/panelica/etc /opt/panelica/var/ssl /etc/ssl 2>/dev/null || true)
if [ -n "$GREPPED" ]; then
    echo "[panelica-final] FAIL — a file contains a PRIVATE KEY block:"
    echo "$GREPPED" | sed 's/^/    /'
    exit 1
fi
echo "  no private key material in the image"

# --- 4. per-Droplet identity ------------------------------------------------
# A baked machine-id makes every Droplet report the same identity to systemd,
# journald and anything that keys off it. Ubuntu's cloud images ship it empty
# and systemd writes a fresh one on first boot; an image built from a running
# machine does not, unless this is done.
: > /etc/machine-id
rm -f /var/lib/dbus/machine-id 2>/dev/null
ln -sf /etc/machine-id /var/lib/dbus/machine-id 2>/dev/null
echo "  machine-id emptied (systemd writes a per-Droplet one on first boot)"

# 900-cleanup.sh already removes /var/lib/cloud/instances/*, which is what makes
# cloud-init treat the Droplet as a new instance and re-run the per-instance
# script (001_onboot). Only the dangling symlink it leaves behind is removed
# here; /var/lib/cloud/data is left alone, because DigitalOcean's own script
# does not touch it and nothing here has measured what depends on it.
[ -L /var/lib/cloud/instance ] && rm -f /var/lib/cloud/instance 2>/dev/null
echo "  cloud-init: dangling instance symlink removed (instances/ cleared by 900-cleanup)"

sync
echo "[panelica-final] done $(date -u '+%Y-%m-%d %H:%M:%S UTC')"

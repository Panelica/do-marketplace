#!/bin/bash
# Produce the vendor portal's "Software Included" table from a real artifact.
#
# WHY THIS EXISTS. DigitalOcean's review of image 258486527 (Dec 2026) rejected
# the listing because the Getting Started text described a file the image did
# not contain. That text had lived only inside the portal, so nothing ever
# compared it against the thing being shipped. The version table has the same
# failure mode and a worse one: the numbers go stale on their own, with no edit
# and no warning.
#
# So the table is not written by hand. It is read out of the tree that is
# actually going into the image, by running each program's own version flag.
#
# Usage:
#   software-included.sh [services-root]
#
# services-root defaults to /opt/panelica/services. For a release tarball:
#   tar xzf panelica-vX.Y.Z.tar.gz -C /var/tmp/x
#   software-included.sh /var/tmp/x/panelica/services
#
# DO NOT run it against this build machine and call the result the image's
# contents: a development machine routinely lags the published packages, and the
# tarball is assembled from Central's released versions, not from this disk
# (build-release.sh, "Servis dosyalari Central paketleriyle esitleniyor").
# Measure the tarball.
set -u

ROOT="${1:-/opt/panelica/services}"
[ -d "$ROOT" ] || { echo "services root not found: $ROOT" >&2; exit 2; }

# first-line-of-output helpers -------------------------------------------------
# Every program is asked for its own version; nothing is inferred from a
# directory name or a package list.
ver_cmd() { # <relative binary> <args...> -> first line, or empty
    local rel="$1"; shift
    [ -x "$ROOT/$rel" ] || return 1
    "$ROOT/$rel" "$@" 2>&1 | head -1
}
extract() { grep -oE "$1" | head -1; }

row() { printf '| %s | %s | %s |\n' "$1" "${2:-NOT PRESENT}" "$3"; }

# Apache's ModSecurity module is read from the module httpd.conf actually loads.
# services/modsecurity-v2/lib/mod_security2.so is a dead copy that nothing
# loads and that reports an older version; reading it has produced a wrong
# vulnerability assessment twice (8 Nov and 20 Nov 2026).
modsec_ver() {
    local so="$ROOT/apache/modules/mod_security2.so"
    [ -f "$so" ] || return 1
    strings -a "$so" 2>/dev/null | extract 'ModSecurity for Apache/[0-9.]+' | sed 's#.*/##'
}

# PHP: one row listing every interpreter the image carries NATIVELY.
#
# A legacy line (5.6-7.4, and 8.1 from Dec 2026) is a container runtime, and its
# bin/php is a shell script that shells out to Docker. On a machine that has
# Docker and the images, that script answers `php -v` perfectly well -- which is
# how this build machine reported "PHP 5.6.40 ... 7.4.33" as part of the image's
# contents, software the image does not contain. The test is therefore the same
# one the panel itself uses (legacy_php_service.go nativePHPBinaryPresent): ELF
# magic, not whether the file runs.
php_versions() {
    local out="" d v magic
    for d in "$ROOT"/php/*/; do
        [ -x "$d/bin/php" ] || continue
        magic=$(head -c 4 "$d/bin/php" 2>/dev/null | od -An -tx1 | tr -d ' \n')
        [ "$magic" = "7f454c46" ] || continue   # container shim, not an interpreter
        v=$("$d/bin/php" -v 2>/dev/null | head -1 | extract '[0-9]+\.[0-9]+\.[0-9]+')
        [ -n "$v" ] && out="$out, $v"
    done
    echo "${out#, }"
}

# Composer runs under whichever interpreter the image has; any native one will
# do. Two things bit here and both are silent:
#   - a relative invocation resolved against the wrong directory and reported
#     the phar as missing;
#   - the first candidate in glob order is php/5.6, a container shim, and
#     handing it a host path produces no output at all -- so returning after
#     the first candidate reported "NOT PRESENT" for a Composer that was there.
# Hence: native interpreters only, and keep trying until one answers.
composer_version() {
    local p v magic
    [ -f "$ROOT/php/composer.phar" ] || return 1
    for p in "$ROOT"/php/*/bin/php; do
        [ -x "$p" ] || continue
        magic=$(head -c 4 "$p" 2>/dev/null | od -An -tx1 | tr -d ' \n')
        [ "$magic" = "7f454c46" ] || continue
        v=$("$p" "$ROOT/php/composer.phar" --version 2>/dev/null \
            | head -1 | extract '[0-9]+\.[0-9]+\.[0-9]+')
        [ -n "$v" ] && { echo "$v"; return 0; }
    done
    return 1
}

# Node and Python ship as several parallel series; each is asked separately.
series_versions() { # <subdir> <binary> <flag>
    local out="" d v
    for d in "$ROOT"/"$1"/*/; do
        [ -x "$d/bin/$2" ] || continue
        v=$("$d/bin/$2" "$3" 2>/dev/null | head -1 | extract '[0-9]+\.[0-9]+\.[0-9]+')
        [ -n "$v" ] && out="$out, $v"
    done
    echo "${out#, }"
}

echo "| Software | Version | License |"
echo "|---|---|---|"
row "nginx"                  "$(ver_cmd nginx-customer/sbin/nginx -v      | extract '[0-9]+\.[0-9]+\.[0-9]+')" "BSD-2-Clause"
row "Apache HTTP Server"     "$(ver_cmd apache/bin/httpd -v               | extract '[0-9]+\.[0-9]+\.[0-9]+')" "Apache-2.0"
row "PHP"                    "$(php_versions)"                                                                 "PHP-3.01"
row "PostgreSQL"             "$(ver_cmd postgresql/bin/postgres --version | extract '[0-9]+\.[0-9]+')"          "PostgreSQL"
row "MySQL Community Server" "$(ver_cmd mysql/bin/mysqld --version        | extract 'Ver [0-9.]+' | cut -d' ' -f2)" "GPL-2.0"
row "Redis"                  "$(ver_cmd redis/bin/redis-server --version  | extract 'v=[0-9.]+' | cut -d= -f2)" "AGPL-3.0 / RSALv2 / SSPLv1"
row "BIND 9"                 "$(ver_cmd bind/sbin/named -v                | extract '[0-9]+\.[0-9]+\.[0-9]+')" "MPL-2.0"
row "Postfix"                "$(ver_cmd postfix/sbin/postconf -d mail_version | extract '[0-9]+\.[0-9]+\.[0-9]+')" "IPL-1.0 / EPL-2.0"
row "Dovecot"                "$(ver_cmd dovecot/sbin/dovecot --version    | extract '[0-9]+\.[0-9]+\.[0-9.]+')" "MIT / LGPL-2.1"
row "ProFTPD"                "$(ver_cmd proftpd/sbin/proftpd --version    | extract '[0-9]+\.[0-9]+\.[0-9a-z]+')" "GPL-2.0"
row "ClamAV"                 "$(ver_cmd clamav/bin/clamscan --version     | extract '[0-9]+\.[0-9]+\.[0-9]+')" "GPL-2.0"
row "ModSecurity (Apache)"   "$(modsec_ver)"                                                                   "Apache-2.0"
row "Node.js"                "$(series_versions nodejs node --version)"                                        "MIT"
row "Python"                 "$(series_versions python python3 --version)"                                     "PSF-2.0"
row "Composer"               "$(composer_version)"                                                             "MIT"
row "Roundcube Webmail"      "$(grep -ohE "RCMAIL_VERSION', '[^']+'" "$ROOT"/roundcube/program/include/iniset.php 2>/dev/null | extract "'[0-9][0-9.a-z-]*'" | tr -d \')" "GPL-3.0"
row "phpMyAdmin"             "$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('version',''))" "$ROOT/phpmyadmin/composer.json" 2>/dev/null)" "GPL-2.0"
row "pgAdmin 4"              "$(ls -d "$ROOT"/pgadmin4/lib/python*/site-packages/pgadmin4-*.dist-info 2>/dev/null | sed 's/.*pgadmin4-//; s/\.dist-info//' | sort -V | tail -1)" "PostgreSQL"
row "lxcfs"                  "$(ver_cmd lxcfs/bin/lxcfs --version         | extract '[0-9]+\.[0-9]+\.[0-9]+')" "Apache-2.0 / LGPL-2.1"

# OWASP CRS tags every rule with its own version. The core set is whichever tag
# the overwhelming majority of rules carry; the per-application exclusion files
# legitimately carry older tags, so a bare sort|uniq would pick the wrong one.
CRS_DIR="$(dirname "$ROOT")/etc/modsecurity/rules"
row "OWASP Core Rule Set" \
    "$(grep -rhoE "ver:'OWASP_CRS/[0-9.]+" "$CRS_DIR" 2>/dev/null | sed "s#.*OWASP_CRS/##" | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')" \
    "Apache-2.0"

# Panelica itself. --version is the only thing that knows which build this is;
# a directory name or installed_versions.json can both be stale.
PANEL_BIN="$(dirname "$ROOT")/bin/panelica-server"
row "Panelica Hosting Panel" \
    "$([ -x "$PANEL_BIN" ] && "$PANEL_BIN" --version 2>/dev/null | extract '[0-9]+\.[0-9]+\.[0-9]+')" \
    "Proprietary (free Starter tier; paid tiers at panelica.com/pricing)"

echo
echo "Fail2ban is installed from the distribution's own package (GPL-2.0) and"
echo "patched by the distribution, so it carries no version of ours."
echo "Docker is NOT pre-installed: the panel installs Docker CE on request"
echo "(POST /api/v1/docker/install), because an image that ships an unused"
echo "container engine is an attack surface nobody asked for."

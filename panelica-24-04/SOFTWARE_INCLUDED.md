# Software Included — DigitalOcean vendor-portal text

Canonical source for the listing's **Software Included** table
(`customData.softwareIncluded` in the vendor-portal payload).

Like `GETTING_STARTED.md`, this exists because the portal is not a source of
truth. DigitalOcean's review of image 258486527 (December 2026) rejected the
listing for describing a file the image did not contain — text that had only
ever lived in the portal, where nothing compared it against the artifact. A
version table has the same failure mode and a worse one: the numbers go stale on
their own, with no edit and no warning.

So the table is **generated, never typed**:

```
tar xzf /opt/panelica/scripts/dist/panelica-v<ver>.tar.gz -C /var/tmp/x
/opt/panelica/projeler/do-marketplace/panelica-24-04/scripts/software-included.sh \
    /var/tmp/x/panelica/services
```

Paste the output into the portal. Re-run it for every submission.

## Measure the tarball, never the build machine

Running the script with no argument measures `/opt/panelica/services` on
whatever machine you are on. That is **not** what the image contains:

- A development machine routinely lags the published packages. Measured
  20 November 2026: nginx 1.31.6 on disk against 1.31.9 released, BIND 9.18.50
  against 9.20.30, Roundcube 1.6.19 against 1.6.21, every PHP line one patch
  behind.
- The tarball is assembled from Central's **released** packages, not from the
  build machine's disk (`build-release.sh`, step "Servis dosyalari Central
  paketleriyle esitleniyor"). The two disagree by design.
- Series filters only run on the staging copy. Node 23 and 25 sit on the build
  machine and never reach the tarball; PHP 8.1 likewise, from December 2026.

Two rows in particular are wrong when read off a development machine, and wrong
in the direction that puts software in the listing that is not in the image:

| Row | Trap |
|---|---|
| PHP | The legacy lines (5.6–7.4, and 8.1 from Dec 2026) are **container runtimes**. Their `bin/php` is a shell script that shells out to Docker, and on a machine that has Docker and the images it answers `php -v` quite happily. The script therefore tests for ELF magic, the same test the panel uses (`legacy_php_service.go` `nativePHPBinaryPresent`), rather than whether the file runs. |
| Node.js | Five series exist on the build machine, three ship. Only the extracted tarball shows which. |

## What the image does not contain

- **Docker is not pre-installed.** Neither `install.sh` nor this image's
  provisioners install it; the panel installs Docker CE on request
  (`POST /api/v1/docker/install`, `docker_service.go` `Install`). The listing
  must not present it as part of a pre-installed stack. The legacy PHP
  runtimes need it, which is why the panel asks before using them.
- **Fail2ban** comes from the distribution's own package and is patched by the
  distribution, so it has no version of ours to quote.
- **Imunify360 and KernelCare** are integrations, not bundled software: they
  need the vendor's own licence key before they do anything.

## Version sources, and the one trap that has cost us twice

Each row is produced by asking the program itself (`nginx -v`,
`postconf -d mail_version`, `php -v`, …). Nothing is inferred from a directory
name or a package manifest, both of which can be stale.

The exception worth naming: **ModSecurity is read from the module Apache
actually loads** (`services/apache/modules/mod_security2.so`, which is what
`httpd.conf`'s `LoadModule` line points at). `services/modsecurity-v2/lib/
mod_security2.so` is a dead copy from October 2025 that nothing loads and that
reports 2.9.7 instead of 2.9.15. Reading it produced a wrong vulnerability
assessment twice, on 8 November and 20 November 2026.

OWASP CRS tags every rule with its own version, and the per-application
exclusion files legitimately carry older tags, so the core version is the tag
the overwhelming majority of rules carry — 636 rules at 4.31.0 against 155 at
3.3.x when measured 18 December 2026 — not whatever `sort -u` happens to return.

## Licences

Read from the shipped licence file where one exists (MySQL, phpMyAdmin,
Roundcube, Node.js, Apache's manual). For the rest the column states the
upstream project's published licence, which is a stable public fact about the
project rather than something this tree records; the build ships no licence
file for them.

Redis is tri-licensed from 8.0 (AGPL-3.0, RSALv2 or SSPLv1) and the column says
so rather than picking one.

## Reference output

Produced 18 December 2026 against this build machine, **as a shape check only** —
these are not the versions of any image. Note the two deliberate differences
from what a tarball would show: PHP still lists 8.1 (native here, excluded from
new tarballs) and has no 8.6 (Central package, never on this disk), and Node
lists all five series.

| Software | Version | License |
|---|---|---|
| nginx | 1.31.9 | BSD-2-Clause |
| Apache HTTP Server | 2.4.69 | Apache-2.0 |
| PHP | 8.1.34, 8.2.36, 8.3.37, 8.4.28, 8.5.13 | PHP-3.01 |
| PostgreSQL | 18.7 | PostgreSQL |
| MySQL Community Server | 8.4.13 | GPL-2.0 |
| Redis | 8.6.7 | AGPL-3.0 / RSALv2 / SSPLv1 |
| BIND 9 | 9.20.30 | MPL-2.0 |
| Postfix | 3.11.7 | IPL-1.0 / EPL-2.0 |
| Dovecot | 2.3.21.1 | MIT / LGPL-2.1 |
| ProFTPD | 1.3.9d | GPL-2.0 |
| ClamAV | 1.5.5 | GPL-2.0 |
| ModSecurity (Apache) | 2.9.15 | Apache-2.0 |
| Node.js | 22.24.0, 23.11.1, 24.24.0, 25.9.0, 26.15.1 | MIT |
| Python | 3.10.21, 3.11.18, 3.12.16, 3.13.18, 3.14.11 | PSF-2.0 |
| Composer | 2.11.3 | MIT |
| Roundcube Webmail | 1.6.22 | GPL-3.0 |
| phpMyAdmin | 5.2.3 | GPL-2.0 |
| pgAdmin 4 | 9.18 | PostgreSQL |
| lxcfs | 6.0.6 | Apache-2.0 / LGPL-2.1 |
| OWASP Core Rule Set | 4.31.0 | Apache-2.0 |
| Panelica Hosting Panel | 1.0.640 | Proprietary |

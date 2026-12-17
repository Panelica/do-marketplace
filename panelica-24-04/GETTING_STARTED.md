# Getting Started — DigitalOcean vendor-portal text

This is the canonical source for the listing's **Getting Started** field
(`customData.gettingStarted` in the vendor-portal PATCH payload). It lived only
inside the portal until 17 Dec 2026, which is how it came to describe a file
that does not exist — DigitalOcean's review of image 258486527 flagged it:

> The Getting Started instructions reference `/root/.panelica_credentials`,
> but that file is not present in the image.

It is not present because the image deliberately ships **no usable login**: the
build retires the install-time panel password and the server comes up with the
Setup Wizard pending, which is where the operator creates their own
administrator account. The text below says that instead.

Keep this file and the portal in step: edit here, then submit.

---

## Text to paste into the portal

Your Panelica Droplet is ready. Nothing is pre-configured with a shared
password — you create the administrator account yourself in the Setup Wizard,
and the wizard is locked to a one-time claim token that only you can read.

**1. Get your setup link**

SSH into the Droplet as root. The login banner prints a one-time setup link
that looks like this:

    https://YOUR_DROPLET_IP:8443/setup?claim=XXXXXXXXXXXXXXXXXXXXXXXX

The claim token in that link is generated on this Droplet's first boot and
exists nowhere else. The Setup Wizard refuses every step that does not present
it, so nobody who finds your IP can claim the server before you do.

If you prefer not to use SSH, the token is in
`/opt/panelica/var/.setup-claim-token` and can be read with the DigitalOcean
Droplet Console.

**2. Open the setup link**

Your browser will warn about the certificate. That is expected: the Droplet
mints its own certificate on first boot, for its own hostname and IP, so no two
Droplets share a key. A real Let's Encrypt certificate is issued automatically
when you add your first domain.

**3. Complete the Setup Wizard**

Choose your language, set the administrator (`root`) password and e-mail,
accept the terms, and either enter a license key or start the free trial. The
Starter tier is free forever for three domains. When setup completes, the claim
token is used up and the link stops working.

**4. Sign in**

    https://YOUR_DROPLET_IP:8443

Use `root` and the password you just set.

**Ports this image opens, and why**

| Port | What it is |
|------|------------|
| 8443 | Panel UI |
| 8444 | Recovery console — sign in with the server's root password for diagnostics, repair and a root shell when the panel itself is unreachable |
| 3002 | External API — HMAC-signed, used for server-to-server migrations from cPanel/Plesk/DirectAdmin/Panelica |
| 80, 443 | Websites |
| 25, 465, 587 | Outgoing and submitted mail |
| 110, 143, 993, 995 | Mailbox access |
| 21 | FTP |
| 53 | DNS |

8444 and 3002 are features, not accidents, but they are only useful if you need
them: close them in your cloud firewall if you do not. Panelica also runs its
own nftables firewall and Fail2ban inside the Droplet.

**Automatic updates**

The distribution's unattended security upgrades are enabled. Panelica's own
updates are applied from the panel (System → Updates), never silently.

**Where to get help**

- Documentation: https://panelica.com/docs
- Forum: https://forum.panelica.com
- Listing: https://marketplace.digitalocean.com/apps/panelica

# Vaultwarden on a VPS behind Cloudflare orange

This repo runs Vaultwarden 1.37.5 on a single VPS behind Cloudflare's proxied DNS (orange cloud). nginx terminates TLS on the origin with a Cloudflare Origin CA certificate, and Vaultwarden listens on `127.0.0.1:8222`. Users are invite-only. The admin invites every account, including the first one, from the admin page. SMTP is required for those invites.

## How to use this runbook

Run terminal commands on the VPS as the `kertia` user, which is UID 1000. If your sudo user has a different name or UID, replace both. Commands prefixed with `sudo` run on the VPS. Cloudflare dashboard steps run in your browser. Replace `VPS_IP` with the server address and `vault.example.com` with your hostname. The examples use port 8222 because 8080 is often taken. If you change it, change `VAULTWARDEN_PORT` and `proxy_pass` in `vaultwarden.conf` together.

## Topology choices

| Path | Inbound | Origin certificate | Upload cap | Notes |
| --- | --- | --- | --- | --- |
| Orange cloud + Origin CA | 443 | Origin CA | 100 MB on Free and Pro | This repo. nginx proxies to loopback. |
| Cloudflare Tunnel | none, outbound 7844 | none | 100 MB | Alternative when 443 cannot be opened. |
| DNS-only + Let's Encrypt | 80 and 443 public | Let's Encrypt | 525 MB | Large uploads. The origin IP is public. |

The 100 MB Cloudflare request limit applies to proxied traffic, including Tunnel. Vaultwarden itself accepts 525 MB, but orange cannot carry a request that large. The nginx vhost in this repo sets `client_max_body_size 100M`.

## User model

- `SIGNUPS_ALLOWED=false` always. Do not open signups, not even for the first account.
- The admin logs into `/admin` with the plaintext admin passphrase. The passphrase is hashed into `ADMIN_TOKEN` in `.env`.
- The admin invites every user from **Users > Invite User**. The invited user sets their own master password. The server never sees it.
- `INVITATIONS_ALLOWED=true` enables organization invitations. The admin's global user invite works regardless, but shared organizations need it.
- SMTP is required. Without it, the admin invite is saved but no email is sent.

## Repository layout

- `docker-compose.yml` runs Vaultwarden on loopback as UID 1000.
- `.env.example` is the configuration contract.
- `vaultwarden.conf` is the orange-cloud nginx vhost, including the per-server Cloudflare IP allowlist.
- `backup.sh` snapshots SQLite and pushes restic.
- `.gitignore` keeps `.env` and `data/` out of Git.

## Prerequisites

- A domain on Cloudflare with an orange A record pointing to the VPS.
- Ubuntu 24.04 LTS or 26.04 LTS on the VPS.
- A sudo user. The examples use `kertia`, UID 1000.
- SSH key access.
- Docker Engine and the Compose plugin.
- An SMTP account for invites and email 2FA.
- A restic backup host or storage.

## 1. Prepare the VPS

Open an SSH session to the VPS as root or as a sudo-capable user.

```bash
ssh root@VPS_IP
```

1. Create the sudo user if it does not exist, and copy your SSH key. If you already use `kertia`, skip the user creation.

```bash
sudo adduser kertia
sudo usermod -aG sudo kertia
sudo install -d -m 700 -o kertia -g kertia /home/kertia/.ssh
sudo cp /root/.ssh/authorized_keys /home/kertia/.ssh/authorized_keys
sudo chown kertia:kertia /home/kertia/.ssh/authorized_keys
sudo chmod 600 /home/kertia/.ssh/authorized_keys
```

2. Disable password authentication with a drop-in. Keep the current session open until key login works.

```bash
echo 'PasswordAuthentication no' | sudo tee /etc/ssh/sshd_config.d/90-no-password.conf
sudo sshd -t
sudo systemctl reload ssh
```

3. Update the system and install the firewall and unattended upgrades.

```bash
sudo apt update
sudo apt full-upgrade -y
sudo apt install -y ufw unattended-upgrades
```

4. Set the firewall to deny incoming by default, allow outgoing, and allow SSH, HTTP, and HTTPS. Do not open 8222. The app binds to loopback.

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
```

Remove any old rule for the app port. Run `sudo ufw status numbered` and delete the 8080 or 8222 rules if they exist.

The vhost allows only Cloudflare IPs for the vault host. On a shared nginx, keep UFW 443 open for the other sites. On a dedicated VPS, you can also restrict 443 to Cloudflare IPs at UFW.

## 2. Install Docker

1. Add the Docker repository with the current deb822 format. Do not use `apt-key`.

```bash
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
```

2. Install Docker Engine and the Compose plugin.

```bash
sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
```

3. Confirm it works.

```bash
sudo docker run hello-world
```

Add the sudo user to the `docker` group, then start a new login session so the group applies.

```bash
sudo usermod -aG docker kertia
```

The `docker` group is root-equivalent. Only add users you trust.

## 3. Fetch and configure Vaultwarden

1. Fetch the repo. For a fresh install, clone it into `/opt/vaultwarden`.

```bash
sudo install -d -o kertia -g kertia /opt/vaultwarden
git clone https://github.com/taufikalgi/vault.git /opt/vaultwarden
```

For an existing install, fetch the current commit and update the tracked files. This leaves `.env` and `data/` untouched.

```bash
cd /opt/vaultwarden
git fetch origin main
git checkout origin/main -- docker-compose.yml .env.example vaultwarden.conf backup.sh README.md
```

2. Create the data directory owned by UID 1000 before the first start. If you are migrating data, fix ownership instead.

```bash
sudo install -d -o 1000 -g 1000 /opt/vaultwarden/data
```

3. Create the config file. For a fresh install, copy the example. For an existing install, keep the current `.env` and add the keys below. Do not overwrite `ADMIN_TOKEN`, `DOMAIN`, or the SMTP password.

Fresh install:

```bash
cd /opt/vaultwarden
cp .env.example .env
chmod 600 .env
```

4. Generate the admin token for a fresh install. Enter a strong passphrase when prompted. For an existing install, keep the current hash. The admin page login uses the passphrase, not the hash.

```bash
docker run --rm -it vaultwarden/server:1.37.5 /vaultwarden hash
```

5. Edit `.env` and set these values. The comments in `.env.example` explain each one.

```env
DOMAIN=https://vault.example.com
VAULTWARDEN_PORT=8222
ADMIN_TOKEN='<paste the argon2 PHC string>'
SIGNUPS_ALLOWED=false
INVITATIONS_ALLOWED=true
SHOW_PASSWORD_HINT=false

SMTP_HOST=mail.kiwten.com
SMTP_PORT=587
SMTP_SECURITY=starttls
SMTP_FROM=no-reply@your-domain
SMTP_FROM_NAME=Vaultwarden
SMTP_USERNAME=<mailbox login>
SMTP_PASSWORD='<mailbox password>'
```

Keep `SIGNUPS_ALLOWED=false`. The first account is an invite, not a signup. Leave `IP_HEADER` commented for nginx. Port 587 uses `starttls`. Port 465 uses `force_tls`. Single-quote the SMTP password if it contains `$`, `#`, or spaces.

```bash
chmod 600 .env
```

## 4. Start and verify on loopback

```bash
cd /opt/vaultwarden
docker compose up -d
docker compose ps
docker inspect vaultwarden --format 'user={{.Config.User}} image={{.Config.Image}} status={{.State.Status}}'
curl -fsS http://127.0.0.1:8222/alive
```

The container runs as `1000:1000`. A 200 from `/alive` confirms it is up. If it fails, run `docker logs vaultwarden`.

## 5. Create the Cloudflare Origin CA certificate

1. Open **SSL/TLS > Origin Server > Create Certificate**.
2. Use the exact hostname or a wildcard that covers it. Choose RSA 2048 and 15 years.
3. Copy the certificate and private key. Install them on the VPS. Do not paste them into chat.

```bash
sudo install -d -m 700 /etc/ssl/cloudflare
sudo nano /etc/ssl/cloudflare/vaultwarden.pem
sudo nano /etc/ssl/cloudflare/vaultwarden.key
sudo chmod 644 /etc/ssl/cloudflare/vaultwarden.pem
sudo chmod 600 /etc/ssl/cloudflare/vaultwarden.key
```

The Origin CA certificate is trusted by Cloudflare, not browsers. Direct browser access to the origin shows an untrusted certificate. The vhost allowlist blocks direct access anyway.

## 6. Configure nginx

1. Generate the Cloudflare IP allowlist. The vault vhost includes this file at server level.

```bash
{
  curl -fsS https://www.cloudflare.com/ips-v4 | sed 's/^/allow /; s/$/;/'
  curl -fsS https://www.cloudflare.com/ips-v6 | sed 's/^/allow /; s/$/;/'
  echo 'deny all;'
} | sudo tee /etc/nginx/cloudflare-ips.conf >/dev/null
sudo chmod 644 /etc/nginx/cloudflare-ips.conf
```

2. Install the vhost from the repo. Replace `vault.example.com` with your hostname. Check that `proxy_pass` uses the same port as `.env`.

```bash
sudo cp /opt/vaultwarden/vaultwarden.conf /etc/nginx/sites-available/vaultwarden.conf
sudo sed -i 's/vault.example.com/vault.your-domain/g' /etc/nginx/sites-available/vaultwarden.conf
sudo ln -sfn /etc/nginx/sites-available/vaultwarden.conf /etc/nginx/sites-enabled/vaultwarden.conf
sudo nginx -t
sudo systemctl reload nginx
```

Do not reload if `nginx -t` fails. The vhost allows only Cloudflare IPs for the vault host, so other sites on the same nginx stay reachable. Direct access to the vault hostname from a non-Cloudflare IP returns 403.

If nginx rejects `http2 on;`, use `listen 443 ssl http2;` instead. Ubuntu 26.04 supports `http2 on;`.

## 7. Configure Cloudflare

1. **SSL/TLS > Overview**: Full (strict).
2. **SSL/TLS > Edge Certificates**: Always Use HTTPS on, Minimum TLS Version 1.2. HSTS is optional.
3. **Network**: WebSockets on.
4. **Speed > Settings > Content Optimization**: Rocket Loader off.
5. **Security > Settings**, filter Bot traffic: Bot Fight Mode off.
6. **Security > Settings**, filter DDoS attacks: Browser Integrity Check off.
7. **Caching > Cache Rules**: create a rule for the vault hostname with **Bypass cache**.
8. **Zero Trust > Access controls > Applications**: do not protect the whole hostname. Optionally protect `/admin*` only.
9. **DNS**: keep the orange A record pointed at the VPS.

Cloudflare Access requires an interactive identity-provider login. Mobile and desktop clients cannot complete it. Never put Access on the whole hostname.

The upload cap is 100 MB on Free and Pro. The origin nginx limit is 100M to match.

## 8. Configure SMTP and invite the first user

1. Fill the `SMTP_*` values in `.env`. Keep 587 and `starttls` unless the provider requires 465 and `force_tls`.
2. Recreate the container so it reads the new values.

```bash
cd /opt/vaultwarden
docker compose up -d
```

3. Open `https://vault.example.com/admin` and enter the plaintext admin passphrase, not the `$argon2...` hash.
4. Use the SMTP test on the admin page.
5. Open **Users > Invite User** and invite the first user. The user receives an email, sets their master password, and registers.
6. If a user was created through the public signup page, delete it from **Users** and invite it again.
7. For a shared vault, create an organization and invite members. `INVITATIONS_ALLOWED=true` covers those invitations.

Do not set `SIGNUPS_ALLOWED=true` at any point. The admin invite works with signups disabled.

## 9. Back up and test a restore

1. Install the backup tools on the VPS.

```bash
sudo apt install -y restic sqlite3 openssh-client
```

2. Create a root SSH key and an SSH config alias for the backup host. The Oracle VPS is one option. Replace `backup.example.com` and the user with your values.

```bash
sudo install -d -m 700 /root/.ssh
sudo ssh-keygen -t ed25519 -f /root/.ssh/vaultbackup -N ''
sudo tee -a /root/.ssh/config >/dev/null <<EOF
Host vaultbackup-remote
  HostName backup.example.com
  User vaultbackup
  IdentityFile /root/.ssh/vaultbackup
EOF
sudo chmod 600 /root/.ssh/config
```

Copy `/root/.ssh/vaultbackup.pub` to the backup host's `authorized_keys`. Connect once as root so SSH records the host key. Without this, the first cron run fails on host key verification.

```bash
sudo ssh vaultbackup-remote true
```

3. Create the restic password file. Store a copy off the VPS. Without it the backups are unrecoverable.

```bash
openssl rand -base64 32 | sudo tee /root/.restic-vaultwarden.pass
sudo chmod 600 /root/.restic-vaultwarden.pass
```

4. Initialize the repository once.

```bash
sudo RESTIC_REPOSITORY=sftp:vaultbackup-remote:/home/vaultbackup/restic \
  RESTIC_PASSWORD_FILE=/root/.restic-vaultwarden.pass \
  restic init
```

5. Run the backup and inspect the result.

```bash
sudo /opt/vaultwarden/backup.sh
sudo RESTIC_REPOSITORY=sftp:vaultbackup-remote:/home/vaultbackup/restic \
  RESTIC_PASSWORD_FILE=/root/.restic-vaultwarden.pass restic snapshots
sudo RESTIC_REPOSITORY=sftp:vaultbackup-remote:/home/vaultbackup/restic \
  RESTIC_PASSWORD_FILE=/root/.restic-vaultwarden.pass restic check
```

6. Add a root cron entry.

```
15 3 * * * /opt/vaultwarden/backup.sh >> /var/log/vaultwarden-backup.log 2>&1
```

7. Test a restore. Stop Vaultwarden, restore a snapshot, copy the data back, use the staged database as `data/db.sqlite3`, remove stale SQLite sidecars, then start Vaultwarden.

```bash
cd /opt/vaultwarden
docker compose stop vaultwarden
sudo mv /opt/vaultwarden/data /opt/vaultwarden/data.bak
sudo install -d -o 1000 -g 1000 /opt/vaultwarden/data
sudo RESTIC_REPOSITORY=sftp:vaultbackup-remote:/home/vaultbackup/restic \
  RESTIC_PASSWORD_FILE=/root/.restic-vaultwarden.pass \
  restic restore latest --target /tmp/vw-restore
sudo cp -a /tmp/vw-restore/opt/vaultwarden/data/. /opt/vaultwarden/data/
sudo cp /tmp/vw-restore/var/backups/vaultwarden/vaultwarden-db.sqlite3 /opt/vaultwarden/data/db.sqlite3
sudo rm -f /opt/vaultwarden/data/db.sqlite3-wal /opt/vaultwarden/data/db.sqlite3-shm
sudo chown -R 1000:1000 /opt/vaultwarden/data
docker compose start vaultwarden
```

The official guide warns that stale `db.sqlite3-wal` or `db.sqlite3-shm` files can corrupt the database.

Run a monthly `restic check --read-data-subset=5%` to verify the data itself.

## 10. Update Vaultwarden

1. Back up first and read the release notes.
2. Edit `docker-compose.yml` and change the pinned tag from `vaultwarden/server:1.37.5` to the new version.
3. Pull the new image and recreate the container.

```bash
docker compose pull
docker compose up -d
```

Do not use `latest` in production. Do not add Watchtower. A pinned tag does not update itself.

## 11. Verify

1. `sudo ss -tlnp` shows 22, 80, 443, and `127.0.0.1:8222`. It does not show 8222 on a public interface.
2. `systemctl is-active nginx` reports active.
3. `curl -sS -D - -o /dev/null https://vault.example.com` shows 200 and a `cf-ray` header.
4. `curl -fsS https://vault.example.com/alive` returns 200.
5. Browser devtools shows a 101 WebSocket on `/notifications/hub`.
6. The admin login works with the plaintext passphrase.
7. The SMTP test from the admin page arrives.
8. The first invited user registers from the email link and can log in.
9. The web vault does not show a create-account link.
10. Attachment upload and download work within the 100 MB cap.
11. `restic snapshots` shows a recent snapshot.
12. Direct HTTPS access to the origin IP with the vault Host header returns 403.

## Alternative: Cloudflare Tunnel

Use this when inbound 443 cannot be opened. Install `cloudflared`, create a tunnel, and route the public hostname to `http://127.0.0.1:8222`. Set `IP_HEADER=CF-Connecting-IP` in `.env`, remove the nginx vhost, and reload nginx. The 100 MB Cloudflare cap still applies.

## Alternative: DNS-only with Let's Encrypt

Use this only when you need uploads up to 525 MB. Set the DNS record to grey cloud, install nginx and certbot, and issue a Let's Encrypt certificate for the hostname. Set `client_max_body_size 525M` and `X-Real-IP $remote_addr` in the vhost. Remove the Cloudflare IP allowlist, because clients no longer arrive through Cloudflare. The origin IP is public.

## Troubleshooting

- **521 or 522**. Cloudflare cannot reach the origin. Check `curl http://127.0.0.1:8222/alive`, `sudo ss -tlnp | grep ':443'`, `sudo ufw status`, and `sudo nginx -T`.
- **526**. The Origin CA certificate is invalid for the hostname or Full (strict) cannot trust it. Check the certificate paths and `server_name`.
- **403 on the vault hostname**. The Cloudflare IP allowlist blocked the request. Refresh `/etc/nginx/cloudflare-ips.conf` and reload nginx.
- **413**. The 100 MB Cloudflare cap. Use smaller files or switch to DNS-only.
- **Blank web vault**. Rocket Loader, cache, or CSP. Turn Rocket Loader off, bypass cache, and hard refresh.
- **Mobile login fails**. Bot Fight Mode, Browser Integrity Check, Access, or Under Attack Mode. Turn them off.
- **WebSocket not 101**. Network > WebSockets is off, or nginx is missing the Upgrade and Connection headers.
- **"Too many requests"**. Wrong client IP. Leave `IP_HEADER` commented for nginx and set `X-Real-IP` from `CF-Connecting-IP`.
- **Admin token warning**. Plaintext token, or a quoted PHC string done wrong. Regenerate and single-quote it.
- **Admin invite not sent**. SMTP is missing or wrong. Check the port and security pair, the password quoting, and the provider block.
- **Signup link still visible**. `SIGNUPS_ALLOWED` is true. Set it false and run `docker compose up -d`.
- **Container cannot write data**. The data directory is not owned by 1000. Run `sudo chown -R 1000:1000 /opt/vaultwarden/data`.
- **Backup fails**. Missing `sqlite3`, `restic`, the SSH alias, or the password file.

## Security notes

- Keep the loopback port binding. Do not change it to `0.0.0.0`.
- Docker published ports can bypass UFW. The loopback binding is what prevents exposure.
- Keep the per-server Cloudflare IP allowlist. It blocks direct origin access.
- Do not expose the admin page without the token.
- Keep signups disabled and invite users from the admin page.
- Use 2FA, a strong master password, and a tested backup.
- Keep `.env` mode 600 and out of Git.
- Keep the Origin CA private key mode 600.

## Sources

- Vaultwarden 1.37.5 release: https://github.com/dani-garcia/vaultwarden/releases/tag/1.37.5
- Vaultwarden `.env.template`: https://github.com/dani-garcia/vaultwarden/blob/main/.env.template
- Vaultwarden limits: https://github.com/dani-garcia/vaultwarden/blob/1.37.5/src/main.rs#L575-L578
- Admin page: https://github.com/dani-garcia/vaultwarden/wiki/Enabling-admin-page
- Proxy examples: https://github.com/dani-garcia/vaultwarden/wiki/Proxy-examples
- Hardening guide: https://github.com/dani-garcia/vaultwarden/wiki/Hardening-Guide
- Backup: https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault
- WebSockets: https://github.com/dani-garcia/vaultwarden/wiki/Enabling-WebSocket-notifications
- Cloudflare Tunnel get started: https://developers.cloudflare.com/tunnel/get-started/
- Cloudflare HTTP headers: https://developers.cloudflare.com/fundamentals/reference/http-headers/
- Cloudflare 413: https://developers.cloudflare.com/support/troubleshooting/http-status-codes/4xx-client-error/error-413/
- Cloudflare SSL/TLS modes: https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/
- Cloudflare Origin CA: https://developers.cloudflare.com/ssl/origin-configuration/origin-ca/
- Cloudflare Cache Rules: https://developers.cloudflare.com/cache/how-to/cache-rules/create-dashboard/
- Cloudflare Bot Fight Mode: https://developers.cloudflare.com/bots/get-started/bot-fight-mode/
- Cloudflare Rocket Loader: https://developers.cloudflare.com/speed/optimization/content/rocket-loader/
- Cloudflare WebSockets: https://developers.cloudflare.com/network/websockets/
- Cloudflare Access: https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/
- Docker Ubuntu install: https://docs.docker.com/engine/install/ubuntu/
- Cloudflare packages: https://pkg.cloudflare.com/index.html

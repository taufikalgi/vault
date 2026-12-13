# Vaultwarden on a VPS behind Cloudflare

This repo runs Vaultwarden 1.37.5 on a single VPS behind Cloudflare. The recommended path is Cloudflare Tunnel with `cloudflared` on the host and Vaultwarden bound to `127.0.0.1:8080`. The repo also documents the proxied-DNS and DNS-only alternatives.

## How to use this runbook

Unless a step says otherwise, run terminal commands on the VPS as the `deploy` user. Commands prefixed with `sudo` run on the VPS. Cloudflare dashboard steps run in a browser on your laptop. "Laptop" means your local machine. Replace `VPS_IP` with the server address and `vault.example.com` with your domain.

## Topology choices

| Path | Inbound ports | Origin certificate | Upload cap | Notes |
| --- | --- | --- | --- | --- |
| Cloudflare Tunnel | none, outbound 7844 | none | 100 MB on Free and Pro | recommended |
| Proxied DNS + Origin CA | 443 restricted to Cloudflare IPs | Origin CA | 100 MB on Free and Pro | alternative |
| DNS-only + Let's Encrypt | 80 and 443 public | Let's Encrypt | Vaultwarden 525 MB | large uploads |

The 100 MB Cloudflare request limit applies to Tunnel too. A tunnel is proxied traffic, so it does not lift the cap.

Cloudflare Access must not cover the whole hostname. Mobile and desktop clients cannot complete an interactive identity-provider login. You can cover `/admin*` only.

`IP_HEADER=CF-Connecting-IP` is for the direct Tunnel path. If nginx sits in front, remove it from `.env` and let nginx set `X-Real-IP` from `CF-Connecting-IP`.

## Repository layout

- `docker-compose.yml` runs Vaultwarden and binds it to loopback.
- `.env.example` is the configuration contract.
- `backup.sh` snapshots SQLite and pushes restic.
- `.gitignore` keeps `.env` and `data/` out of Git.

`vaultwarden.conf` is removed. The nginx alternative lives in this README.

## Prerequisites

- A domain on Cloudflare with active nameservers.
- Ubuntu 24.04 LTS or 26.04 LTS on the VPS.
- SSH key access and sudo.
- A restic backup host or storage. The script defaults to SFTP.

## 1. Prepare the VPS

Open an SSH session to the VPS as root or as a sudo-capable user.

```bash
ssh root@VPS_IP
```

1. Create a non-root user and copy your SSH key.

```bash
sudo adduser deploy
sudo usermod -aG sudo deploy
sudo install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
sudo cp /root/.ssh/authorized_keys /home/deploy/.ssh/authorized_keys
sudo chown deploy:deploy /home/deploy/.ssh/authorized_keys
sudo chmod 600 /home/deploy/.ssh/authorized_keys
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

4. Set the firewall to deny incoming by default, allow outgoing, and allow OpenSSH.

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw enable
```

Do not allow 80 or 443 for the Tunnel path. Cloudflare Tunnel uses outbound 7844, which the default outgoing policy already permits.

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

Add the deploy user to the `docker` group, then start a new login session so the group applies.

```bash
sudo usermod -aG docker deploy
```

The `docker` group is root-equivalent. Only add users you trust.

## 3. Deploy Vaultwarden

1. Create the app directory and give it to the deploy user.

```bash
sudo mkdir -p /opt/vaultwarden
sudo chown deploy:deploy /opt/vaultwarden
```

2. Copy the repo files to `/opt/vaultwarden`.

```bash
rsync -a --exclude .env --exclude data/ --exclude .git ./ deploy@VPS_IP:/opt/vaultwarden/
```

Run this from the repo on your laptop. Do not copy a local `.env`, `data/` directory, or Git history to the server.

3. Create the config file.

```bash
cd /opt/vaultwarden
cp .env.example .env
```

4. Create the data directory owned by UID 1000 before the first start.

```bash
sudo install -d -o 1000 -g 1000 /opt/vaultwarden/data
```

If you are migrating an existing install, fix ownership instead.

```bash
sudo chown -R 1000:1000 /opt/vaultwarden/data
```

5. Generate the admin token.

```bash
docker run --rm -it vaultwarden/server:1.37.5 /vaultwarden hash
```

6. Edit `.env`. Set `DOMAIN`, `SIGNUPS_ALLOWED=true`, the single-quoted PHC `ADMIN_TOKEN`, `VAULTWARDEN_PORT=8080`, `IP_HEADER=CF-Connecting-IP`, and the SMTP values.

```bash
chmod 600 .env
```

7. Start the container.

```bash
docker compose up -d
```

8. Check the health endpoint. A 200 confirms the container is up.

```bash
curl -fsS http://127.0.0.1:8080/alive
```

The container runs as UID 1000. If the data directory is owned by root, the container cannot write and startup fails.

Vaultwarden 1.37.5 allows 20 MB JSON and 525 MB file and data-form uploads. The old 10 MB figure is out of date.

## 4. Install cloudflared

Cloudflare rolled its package signing key in 2025, so old instructions with the previous key fail. Use the current repo.

```bash
sudo install -m 0755 -d /usr/share/keyrings
sudo curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
sudo chmod a+r /usr/share/keyrings/cloudflare-main.gpg

echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" | sudo tee /etc/apt/sources.list.d/cloudflared.list
sudo apt update
sudo apt install -y cloudflared
```

Create the tunnel in the dashboard first, then install the service with its token.

```bash
sudo cloudflared service install <TUNNEL_TOKEN>
sudo systemctl status cloudflared
sudo journalctl -u cloudflared -f
```

## 5. Publish the tunnel route

1. Open **Networking > Tunnels**. This replaced the older Zero Trust > Networks > Tunnels path.
2. Click **Create Tunnel**.
3. Name the tunnel, pick the environment, copy the install command, wait for **Healthy**, then click Continue.
4. Go to **Routes > Add route > Published application**.
5. Fill in subdomain `vault`, your domain, leave the path empty, set the service URL to `http://127.0.0.1:8080`, then click Add route.
6. Delete an existing `vault` A or AAAA record first if present. Cloudflare creates a proxied CNAME automatically.

`dig +short vault.example.com` returns Cloudflare IPs, not the VPS IP. That is expected.

```bash
curl -I https://vault.example.com
curl -fsS https://vault.example.com/alive
```

## 6. Configure the Cloudflare zone

1. **SSL/TLS > Overview**. Leave **Automatic SSL/TLS (recommended)**. If the zone is on Custom, choose **Full (strict)**. Do not choose Flexible for a non-tunnel origin. The tunnel encrypts the Cloudflare-to-origin hop, and the zone mode does not change the local HTTP service.
2. **SSL/TLS > Edge Certificates**. Turn on Always Use HTTPS and set Minimum TLS Version to 1.2. HSTS is optional. Start with a one-month max-age and no preload.
3. **Network**. Turn on WebSockets.
4. **Speed > Settings > Content Optimization**. Turn off Rocket Loader.
5. **Security > Settings**, filter **Bot traffic**. Turn off Bot Fight Mode. Cloudflare says it may challenge API or mobile app traffic and cannot be bypassed with WAF rules.
6. **Security > Settings**, filter **DDoS attacks**. Turn off Browser Integrity Check. It challenges non-standard user agents.
7. **Caching > Cache Rules**. Create a rule for hostname `vault.example.com` with **Bypass cache**.
8. **Zero Trust > Access controls > Applications**. Do not protect the whole hostname. Optionally protect `vault.example.com/admin*` only.

Cloudflare Access requires an interactive identity-provider login. Mobile and desktop clients cannot complete it.

## 7. Create the first account

1. Open `https://vault.example.com`, register, save the recovery code, and enable TOTP or a passkey.
2. Set `SIGNUPS_ALLOWED=false`, then run `docker compose up -d`. `restart` does not apply a changed `.env`.
3. Open `https://vault.example.com/admin` with the passphrase used to generate the PHC token.
4. Add the server to the mobile app and test login and sync.

## 8. Configure SMTP

1. Fill the `SMTP_*` values in `.env`. Keep 587 and `starttls` unless the provider requires 465 and `force_tls`. Quote `SMTP_PASSWORD` if it contains `$`, `#`, or spaces.
2. Recreate the container and send a test from the admin page.

```bash
docker compose up -d
```

Cloudflare does not proxy SMTP. Provider blocks on 587 are possible.

## 9. Back up and test a restore

1. Install the backup tools on the host.

```bash
sudo apt install -y restic sqlite3 openssh-client
```

2. Create a root SSH key and an SSH config alias for the backup host.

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

Copy `/root/.ssh/vaultbackup.pub` to the backup host's `authorized_keys`.

Connect once as root so SSH records the host key. Without this, the first cron run fails on host key verification.

```bash
sudo ssh vaultbackup-remote true
```

3. Create the restic password file.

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

7. Test a restore. Stop Vaultwarden, restore a snapshot, copy the data back, use the staged database as `data/db.sqlite3`, remove any stale `db.sqlite3-wal`, then start Vaultwarden.

```bash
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

The restic password must be stored off the VPS. Without it the backups are unrecoverable. Run a monthly `restic check --read-data-subset=5%` to verify the data itself.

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

1. `sudo ss -tlnp` shows 22 and `127.0.0.1:8080`, not 80 or 443.
2. `systemctl is-active cloudflared` reports active.
3. `curl -sS -D - -o /dev/null https://vault.example.com` shows 200 and a `cf-ray` header.
4. `curl -fsS https://vault.example.com/alive` returns 200.
5. Browser devtools shows a 101 WebSocket on `/notifications/hub`.
6. Two browsers sync live.
7. Mobile login and sync work.
8. Admin login works.
9. The SMTP test from the admin page arrives.
10. Attachment upload and download work.
11. `restic snapshots` shows a recent snapshot.
12. The tunnel shows **Healthy**.

## Alternative: nginx with Cloudflare Origin CA

Use this path when you terminate TLS on the VPS with an Origin CA certificate. Keep the origin behind Cloudflare.

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      "";
}

server {
    listen 80;
    listen [::]:80;
    server_name vault.example.com;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name vault.example.com;

    ssl_certificate     /etc/ssl/cloudflare/vault.example.com.pem;
    ssl_certificate_key /etc/ssl/cloudflare/vault.example.com.key;

    client_max_body_size 525M;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $http_cf_connecting_ip;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_read_timeout 300s;
    }
}
```

1. Create an Origin CA certificate in **SSL/TLS > Origin Server**. Choose the hostname and validity, then save the PEM cert and key.
2. Set **Custom SSL/TLS > Full (strict)**.
3. Restrict 443 to Cloudflare IPs from https://www.cloudflare.com/ips/.
4. Remove `IP_HEADER=CF-Connecting-IP` from `.env` for this path so Vaultwarden uses the default `X-Real-IP` set by nginx.

Origin CA certificates are trusted by Cloudflare, not browsers.

## Alternative: DNS-only with Let's Encrypt

Use this path for large Sends or attachments, because there is no 100 MB Cloudflare proxy cap. The origin IP is public.

1. Grey-cloud the DNS record.
2. Use certbot with the nginx plugin for `vault.example.com`.
3. Serve 443 with the Let's Encrypt cert, set `client_max_body_size 525M`, and set `X-Real-IP $remote_addr`.
4. Remove `IP_HEADER=CF-Connecting-IP` from `.env` so Vaultwarden uses the `X-Real-IP` set by nginx.
5. Keep 80 open for HTTP-01 renewal.

## Troubleshooting

- **502 or 1033**. cloudflared cannot reach the origin. Check `curl http://127.0.0.1:8080/alive`, `sudo systemctl status cloudflared`, and `sudo journalctl -u cloudflared`.
- **413**. Cloudflare upload cap. Use smaller files or switch to DNS-only.
- **Blank web vault**. Rocket Loader, cache, or CSP. Turn Rocket Loader off, bypass cache, and hard refresh.
- **Mobile login fails**. Bot Fight Mode, Browser Integrity Check, Access, or Under Attack Mode. Turn them off.
- **WebSocket not 101**. Network > WebSockets is off, or nginx is missing the Upgrade and Connection headers.
- **"Too many requests"**. Wrong client IP. Set `IP_HEADER=CF-Connecting-IP` for Tunnel, or set nginx `X-Real-IP` from `CF-Connecting-IP`.
- **Admin token warning**. Plaintext token, or a quoted PHC string done wrong. Regenerate and single-quote it.
- **Container cannot write data**. The data directory is not owned by 1000. Run `sudo chown -R 1000:1000 data`.
- **HSTS lockout**. Lower max-age to 0 before removing HTTPS.
- **Backup fails**. Missing `sqlite3`, `restic`, the SSH alias, or the password file.

## Security notes

- Keep the loopback port binding. Do not change it to `0.0.0.0`.
- Docker published ports can bypass UFW. The loopback binding is what prevents exposure.
- Use Cloudflare Tunnel and keep the origin port closed.
- Do not expose the admin page without the token.
- Use 2FA, a strong master password, and a tested backup.
- Keep `.env` mode 600 and out of Git.

## Sources

- Vaultwarden 1.37.5 release: https://github.com/dani-garcia/vaultwarden/releases/tag/1.37.5
- Vaultwarden `.env.template`: https://github.com/dani-garcia/vaultwarden/blob/main/.env.template
- Vaultwarden limits: https://github.com/dani-garcia/vaultwarden/blob/1.37.5/src/main.rs#L575-L578
- Proxy examples: https://github.com/dani-garcia/vaultwarden/wiki/Proxy-examples
- Hardening guide: https://github.com/dani-garcia/vaultwarden/wiki/Hardening-Guide
- Admin page: https://github.com/dani-garcia/vaultwarden/wiki/Enabling-admin-page
- Backup: https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault
- WebSockets: https://github.com/dani-garcia/vaultwarden/wiki/Enabling-WebSocket-notifications
- Cloudflare Tunnel get started: https://developers.cloudflare.com/tunnel/get-started/
- Tunnel HTTPS origins: https://developers.cloudflare.com/tunnel/troubleshooting/https-origins/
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

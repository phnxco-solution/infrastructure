# Infrastructure

Shared Docker infrastructure for all apps. Traefik reverse proxy + MySQL + Redis running on a single VPS.

## Architecture

```
Internet → Cloudflare (DNS + SSL) → VPS:443 → Traefik
                                                  |
                                      ┌───────────┼───────────┐
                                      |           |           |
                                   nginx        nginx       nginx
                                  (app A)      (app B)     (app C)
                                      |           |           |
                                   php-fpm     php-fpm      node
                                      |           |           |
                                      └───────────┼───────────┘
                                                  |
                                            backend network
                                                  |
                                          MySQL + Redis
```

**Two Docker networks:**
- `traefik-public` — Traefik routes traffic to app nginx containers
- `backend` — apps connect to MySQL and Redis

**SSL:** Cloudflare handles public SSL. Traefik uses a Cloudflare Origin Certificate for the Cloudflare→VPS connection. No Let's Encrypt needed.

**Network security:** Only Cloudflare may reach ports 80/443. This is enforced in **two** places because **Docker's iptables rules bypass UFW**: UFW restricts the host, and `scripts/firewall-docker.sh` adds a `DOCKER-USER` rule (Cloudflare ranges in an ipset) so container-published ports are Cloudflare-only too. A systemd unit re-applies it on every boot. See [Critical Gotchas](#critical-gotchas).

## Repository Structure

```
infrastructure/
├── docker-compose.yml       # Traefik + MySQL + Redis + Uptime Kuma + Autoheal
├── .env.example             # Template for secrets
├── apps/                    # Per-app production compose + .env (gitignored)
│   ├── mega-catering/
│   └── phnx-solution/
├── traefik/
│   ├── traefik.yml          # Entrypoints, Cloudflare IPs, Docker provider
│   └── dynamic/
│       └── tls.yml          # Origin Certificate reference
├── mysql/
│   └── my.cnf              # Tuned for 4GB VPS
├── host/                    # The server's own settings, each at the path it is installed to
│   └── etc/                 # SSH, sudo, fail2ban, kernel, apt, Docker, cron, firewall unit
├── scripts/
│   ├── setup.sh             # Provision a new VPS, or bring a running one in line with host/
│   ├── verify-setup.sh      # Compare the server with this repo
│   ├── update-host.sh       # Update the server's packages, Docker included, and reboot
│   ├── common.sh            # Shared by these scripts: port, user, Cloudflare IPs
│   ├── firewall-docker.sh   # Restrict Docker-published 80/443 to Cloudflare IPs (Docker bypasses UFW)
│   ├── migrate-pack.sh      # Pack data for VPS migration
│   ├── migrate-unpack.sh    # Restore data on new VPS
│   └── verify-migration.sh  # Verify migrated data and services
├── backups/
│   ├── backup.sh            # App backup/download/unpack/restore CLI
│   ├── manager.py           # Encrypted per-app archives + Google Drive uploads
│   ├── install.sh           # Activate 03:00 Europe/Belgrade timers after a restore test
│   └── systemd/             # Daily backup, hourly upload retry and health timers
└── templates/
    ├── laravel/             # Docker files for new Laravel apps
    ├── nuxt/                # Docker files for new Nuxt apps
    └── spa/                 # Docker files for new Vite SPAs (Vue/React/Svelte)
```

---

## Critical Gotchas

Hard-won notes from real provisioning + migration. Read these first — each one cost real debugging time.

1. **Ubuntu 22.10+ uses SSH socket activation.** `ssh.socket` owns the listen port and *ignores* the `Port` directive in `sshd_config`. `setup.sh` disables `ssh.socket`, enables `ssh.service`, and `restart`s (not `reload`) so port **41922** actually binds. If you hand-edit SSH, remember this or sshd stays on 22.

2. **Your SSH key must be in _root's_ `authorized_keys` before running `setup.sh`.** The script copies root's keys to `usanzadunje` and `deploy` when they have none, and aborts if root has none either. Most providers add it for you when you select an SSH key at VPS creation — verify with `cat /root/.ssh/authorized_keys`.

3. **Reboot after `setup.sh`.** It pulls a new kernel, and the old socket-activated `sshd` can linger on port 22 until reboot. **Before** rebooting or closing the root session, confirm `ssh -p 41922 deploy@<ip>` then `sudo whoami` works in a *second* terminal.

4. **The provider-level firewall is separate from UFW.** If your host panel (e.g. Hostinger) has its own firewall, allow **41922, 80, 443** there too — or you lock yourself out / block all web traffic.

5. **Docker bypasses UFW.** Docker writes its own iptables rules, so UFW's "Cloudflare-only" rule does **not** protect container-published ports — without the fix, the origin answers anyone on 80/443. `firewall-docker.sh` (run by `docker-cloudflare-firewall.service` on boot) closes this via the `DOCKER-USER` chain + a Cloudflare ipset. Verify from off-Cloudflare: `curl -I http://<vps-ip>/` should **time out**.

6. **Only `deploy` and `usanzadunje` can SSH** (`AllowUsers`): other users are rejected even with a valid key. To allow another, edit `AllowUsers` in `host/etc/ssh/sshd_config.d/00-hardening.conf` (not on the box, or a re-run of `setup.sh` overwrites it).

7. **Own the repo as `deploy`; never the volumes.** If you clone/pull/edit `/opt/infrastructure` as root, fix it: `sudo chown -R deploy:deploy /opt/infrastructure`. **Never** `chown -R /opt/volumes` — MySQL/Redis data is owned by container UIDs (`999`) and they refuse data dirs they don't own.

8. **Log into GHCR on the VPS as `deploy`** before pulling app images by hand (see [GHCR login](#log-into-ghcr-on-the-vps)). Without it, `docker compose pull` fails with `unauthorized`. Deploys bring their own token.

9. **Don't repoint DNS until the apps are actually running on the target box.** With the Cloudflare-only firewall + Traefik, an unknown host just returns 404 — if DNS points at a VPS where the app container isn't up yet, that site is down.

> `cron.allow` is `644` (not `600`) so the setgid `crontab` binary can read it; otherwise `deploy` gets "not allowed to use this program." `setup.sh` already handles this.

10. **DB GUI tunnels need `AllowTcpForwarding local`.** To reach the dockerized MySQL from TablePlus/DBeaver, the tool opens an SSH tunnel (`ssh -L` to `127.0.0.1:3306`). The SSH hardening allows this via `AllowTcpForwarding local` — if it were `no`, the tool logs in but the tunnel is refused with **"Failed to create tunnel."** Tunnel user is **`deploy`**; use a **MySQL** connection type (8.4 uses `caching_sha2_password`, which the MariaDB driver can't auth), SSL **DISABLED** (the tunnel already encrypts). MySQL is published only on `127.0.0.1:3306`, so it's reachable solely through the SSH tunnel.

---

## Deploy to VPS

### Prerequisites

- A VPS with Ubuntu 22.04+ (tested on **Ubuntu 24.04**, Hostinger 4GB/2CPU)
- Root SSH access to the VPS, **with your public key already in `/root/.ssh/authorized_keys`** (see [Gotcha #2](#critical-gotchas))
- A Cloudflare account managing your domain(s), set to **Full (strict)** SSL
- A provider-level firewall (if any) allowing **41922, 80, 443** (see [Gotcha #4](#critical-gotchas))
- This repo pushed to GitHub

### Step 1: Clone the repo and provision the VPS

SSH in as root:

```bash
ssh root@your-vps-ip

# Install git if not present
apt update && apt install -y git

# Clone the repo
mkdir -p /opt
git clone git@github.com:phnxco-solution/infrastructure.git /opt/infrastructure

# Run the setup script
bash /opt/infrastructure/scripts/setup.sh
```

This script:
- Installs every file under `host/` at its path on the server
- Installs Docker, htop, ufw, fail2ban, unattended-upgrades, ipset, and the backup tools `age` and `rclone`
- Lets containers keep running while Docker restarts (`live-restore`) and holds Docker's packages back from `apt upgrade`, so only `update-host.sh` updates them
- Creates `usanzadunje` (your own login) and `deploy` (runs the apps) with root's SSH keys (a user who already has keys keeps just those) + sudo with password
- Disables `ssh.socket` activation (Ubuntu 22.10+) and moves SSH to port **41922**, key-only auth, for `deploy` and `usanzadunje` only
- Configures UFW: SSH on 41922, HTTP/HTTPS restricted to Cloudflare IPs only
- Restricts Docker-published 80/443 to Cloudflare IPs (`DOCKER-USER` chain) — Docker bypasses UFW — and installs a systemd unit to persist it across reboots
- Configures fail2ban: SSH jail + recidive jail for repeat offenders
- Applies kernel hardening (SYN flood, IP spoofing, ICMP protection)
- Enables automatic security updates (no auto-reboot)
- Creates the `/opt/` directory structure with correct permissions
- Creates `traefik-public` and `backend` Docker networks
- Sets up 2GB swap
- Disables snapd, restricts cron access (`cron.allow` 644), secures shared memory
- Configures cron for Docker cleanup and log maintenance

It is safe to run again on a live server: see [Change a server setting](#change-a-server-setting).

Configure daily app backups separately using [backups/README.md](backups/README.md).

**After it finishes — confirm access, then reboot:**

```bash
# In a SECOND terminal (keep the root session open), confirm the new path works:
ssh -p 41922 usanzadunje@your-vps-ip     # then the same as deploy
sudo whoami        # prompts for that user's password → prints "root"

# Compare the server with this repo
sudo bash /opt/infrastructure/scripts/verify-setup.sh

# If you ran any setup steps as root (git clone/pull, editing files), give the
# repo back to deploy — but NEVER chown /opt/volumes (see Gotcha #7):
sudo chown -R deploy:deploy /opt/infrastructure

# Reboot to load the pending kernel and clear any stale sshd still on port 22
sudo reboot
```

After it comes back, re-run `verify-setup.sh`. The app backup checks pass after completing
[backup setup](backups/README.md); finish that setup before going live.

> **Warning:** SSH moves to port 41922 and root login is disabled. **Confirm the
> `deploy` login on 41922 in a separate terminal before disconnecting or rebooting.**
> If the provider has its own firewall, it must allow 41922 (see [Gotcha #4](#critical-gotchas)).

### Step 2: Create the .env file

```bash
cp .env.example .env
```

Edit `.env` and fill in real values:

```bash
nano .env
```

**Generate the dashboard password hash:**

```bash
# Install htpasswd if not present
sudo apt install -y apache2-utils

# Generate hash (replace 'your-password' with a real password)
echo $(htpasswd -nB admin) | sed -e 's/\$/\$\$/g'
```

Copy the output into `TRAEFIK_DASHBOARD_AUTH` in `.env`.

**Generate secure passwords for MySQL and Redis:**

```bash
openssl rand -base64 32  # Use for MYSQL_ROOT_PASSWORD
openssl rand -base64 32  # Use for REDIS_PASSWORD
```

> **Important:** Save these passwords somewhere safe. The Redis password is needed in every app's `.env`.

### Step 3: Set up Cloudflare Origin Certificate

1. Go to **Cloudflare Dashboard → your domain → SSL/TLS → Origin Server**
2. Click **Create Certificate**
3. Select the hostnames to cover (use `*.phnx-solution.com` and `phnx-solution.com` to cover all subdomains)
4. Choose validity (15 years is fine for Origin Certs)
5. Copy the **Origin Certificate** → save as `/opt/infrastructure/traefik/certs/origin.pem`
6. Copy the **Private Key** → save as `/opt/infrastructure/traefik/certs/origin-key.pem`

```bash
nano traefik/certs/origin.pem    # Paste certificate
nano traefik/certs/origin-key.pem # Paste private key
chmod 600 traefik/certs/origin-key.pem
```

> **Cloudflare SSL/TLS mode** must be set to **Full (strict)** for Origin Certificates to work.

#### Adding a second domain (separate Cloudflare zone)

The default cert above only covers `phnx-solution.com`. A different apex domain (its own Cloudflare zone) needs its **own** Origin Certificate, served by Traefik via SNI — otherwise you get **`526`** (origin cert fails strict validation).

1. On the new zone: DNS A records → VPS IP (**Proxied**), SSL/TLS → **Full (strict)**.
2. Create an Origin Certificate covering **both** `newdomain.com` **and** `*.newdomain.com` (a wildcard alone does **not** cover the apex).
3. Save to `traefik/certs/newdomain.pem` + `newdomain-key.pem` (`chmod 600` the key).
4. Add it to `traefik/dynamic/tls.yml` under `certificates:` — a **sibling of `stores:`**, both under `tls:`:
   ```yaml
   tls:
     stores:
       default:
         defaultCertificate:
           certFile: /etc/traefik/certs/origin.pem
           keyFile: /etc/traefik/certs/origin-key.pem
     certificates:
       - certFile: /etc/traefik/certs/newdomain.pem
         keyFile: /etc/traefik/certs/newdomain-key.pem
   ```
   Wrong indentation → `field not found, node: [0]` in the logs and Traefik drops the **whole** file (default cert included) → 526 for everything. `docker logs traefik | grep -i error` should be clean after `docker restart traefik`.

> A valid cert with no app yet returns **404** (not 526) — that's expected until an app's compose adds a `Host(\`newdomain.com\`)` router.

### Step 4: Start the infrastructure

```bash
cd /opt/infrastructure
docker compose up -d
```

Verify everything is running:

```bash
docker ps
```

You should see 5 containers: `traefik`, `mysql`, `redis`, `uptime-kuma`, `autoheal` — all with status `healthy`.

**Test the Traefik dashboard:**

Make sure `traefik.phnx-solution.com` points to your VPS IP in Cloudflare DNS (A record, proxied), then visit:

```
https://traefik.phnx-solution.com
```

Log in with the credentials you set in `.env`.

### Step 5: Create app databases

For each Laravel app that needs a database:

```bash
docker exec -it mysql mysql -u root -p

# Inside MySQL shell:
CREATE DATABASE mega_catering;
CREATE USER 'mega_catering'@'%' IDENTIFIED BY 'generate-a-secure-password';
GRANT ALL PRIVILEGES ON mega_catering.* TO 'mega_catering'@'%';
FLUSH PRIVILEGES;
```

Repeat for each app with its own database and user.

---

## Adding a New App

Use the **`add-app` skill**: run `/add-app` in Claude Code, or ask it to add a new app. It
works out what the app needs, writes the Docker files, the pipeline and the production
compose from [`templates/`](templates/), verifies the stack locally, commits both repos and
prints the steps only you can do.

By hand, follow the same files in order:

1. [`detect.md`](.claude/skills/add-app/references/detect.md): what the app needs. Copying a
   template as it is gives you images that don't build or services the app doesn't have.
2. [`laravel.md`](.claude/skills/add-app/references/laravel.md),
   [`nuxt.md`](.claude/skills/add-app/references/nuxt.md) or
   [`spa.md`](.claude/skills/add-app/references/spa.md), with
   [`ci.md`](.claude/skills/add-app/references/ci.md) for the pipeline.
3. [`verify.md`](.claude/skills/add-app/references/verify.md): prove it runs before it ships.
4. [`handoff.md`](.claude/skills/add-app/references/handoff.md): VPS directories and ownership,
   database, `.env`, backups, GitHub secrets, first deploy and DNS, plus what each deploy
   failure means.

### Log into GHCR on the VPS

App images are private (`ghcr.io/phnxco-solution/*`). Deploys pull them with their
workflow's own token, but pulling by hand and `migrate-unpack.sh` need a login. Do it once
per VPS, **as `deploy`**, the user that runs `docker compose`:

```bash
# Create a classic PAT with read:packages scope (authorize SSO for the org if enabled), then:
echo 'ghp_yourtoken' | docker login ghcr.io -u YOUR_GITHUB_USERNAME --password-stdin
docker pull ghcr.io/phnxco-solution/<app-name>:latest   # confirm it works
```

Without it, those pulls fail with `unauthorized`.

---

## Migrating an Existing App

If you're moving an app from bare-metal to Docker on the same VPS:

1. **Export the database** from the existing MySQL:
   ```bash
   mysqldump -u root -p <database> > /tmp/dump.sql
   ```

2. **Import into Docker MySQL:**
   ```bash
   docker exec -i mysql mysql -u root -p<password> <database> < /tmp/dump.sql
   ```

3. **Copy storage files:**
   ```bash
   cp -r /path/to/existing/storage/* /opt/volumes/apps/<app-name>/storage/
   chown -R 82:82 /opt/volumes/apps/<app-name>/storage/
   ```
   > UID 82 is `www-data` in Alpine-based PHP images.

4. **Deploy the Docker version** (follow "Adding a New App" above).

5. **Update DNS** in Cloudflare to route through Traefik.

6. **Decommission** the old bare-metal setup once verified.

---

## VPS-to-VPS Migration

Migrate all data, secrets, and volumes from one VPS to another. The new VPS must have `setup.sh` already run and this repo cloned.

### What gets migrated

- `.env` files (infrastructure + all apps)
- TLS certificates (every zone's Cloudflare Origin Certificate)
- App backup settings (`/etc/infrastructure-backup`: app list, Google Drive login, alert webhook)
- MySQL databases (per-database dumps)
- Redis data (AOF + RDB)
- Uptime Kuma data (monitors, alerts, history)
- App volumes (uploads, storage, logs)
- App config files (nginx.conf, etc.)

### Step 1: Pack on the old VPS

```bash
# Preview what will be packed
bash /opt/infrastructure/scripts/migrate-pack.sh --dry-run

# Create the migration tarball (apps stop briefly for consistent snapshot)
bash /opt/infrastructure/scripts/migrate-pack.sh
```

Output: `/opt/migration-pack-YYYY-MM-DD.tar.gz`

### Step 2: Transfer to the new VPS

```bash
scp -P 41922 /opt/migration-pack-*.tar.gz deploy@new-vps-ip:/opt/
```

### Step 3: Provision the new VPS

```bash
# On the new VPS as root (your key must already be in /root/.ssh/authorized_keys):
git clone git@github.com:phnxco-solution/infrastructure.git /opt/infrastructure
bash /opt/infrastructure/scripts/setup.sh

# Confirm 41922 login in a second terminal (see Gotcha #2/#3), then:
sudo chown -R deploy:deploy /opt/infrastructure   # repo was cloned as root
sudo reboot                                        # load kernel, clear stale sshd on 22
```

Then **as `deploy`**, log into GHCR so the apps can pull their images during unpack (see [GHCR login](#log-into-ghcr-on-the-vps)):

```bash
echo 'ghp_yourtoken' | docker login ghcr.io -u YOUR_GITHUB_USERNAME --password-stdin
```

> The new VPS also needs the infrastructure `.env`, the TLS cert, and `docker compose up -d` for the base stack **only if** you're not relying on the tarball to provide them — `migrate-unpack.sh` restores the infra `.env`, certs, and starts everything, so on a clean migration you can go straight to unpack after the GHCR login.

### Step 4: Unpack on the new VPS

```bash
# Preview and validate the tarball
bash /opt/infrastructure/scripts/migrate-unpack.sh /opt/migration-pack-*.tar.gz --verify-only

# Restore everything
bash /opt/infrastructure/scripts/migrate-unpack.sh /opt/migration-pack-*.tar.gz
```

This restores all data, starts infrastructure and apps, and creates MySQL users.

### Step 5: Verify

```bash
# The server against this repo (the backup units and timers fail until the cut over)
sudo bash /opt/infrastructure/scripts/verify-setup.sh

# Data and service checks
bash /opt/infrastructure/scripts/verify-migration.sh
```

### Step 6: Cut over

> **Only cut over once Step 5 confirms the apps are up and healthy on the new VPS.** Until DNS points at the new box, the apps there are unreachable from the internet (Cloudflare-only firewall), so verify locally first — e.g. `curl -H 'Host: app.megacatering.rs' -k https://127.0.0.1/health` on the new VPS. If you repoint DNS while an app container is down, that site returns 404 (see [Gotcha #9](#critical-gotchas)).

1. Update **Cloudflare DNS** A records to the new VPS IP
2. Update **GitHub Actions secrets** in each app repo:
   - `VPS_HOST` → new IP
   - `VPS_PORT` → `41922`
   - `VPS_SSH_KEY` → new deploy user's key
   - `VPS_KNOWN_HOSTS` → the new VPS's host keys (`ssh-keyscan -p 41922 <new IP>`)
3. Move the app backups. Both servers write to the same Drive folder, so turn the old one's off first:
   ```bash
   # Old VPS
   sudo systemctl disable --now infrastructure-app-backup.timer infrastructure-app-backup-upload.timer infrastructure-app-backup-health.timer

   # New VPS: make one set, then turn the timers on
   cd /opt/infrastructure && sudo ./backups/backup.sh run && sudo ./backups/install.sh --restore-tested
   ```
4. Delete the tarball from both VPS instances (contains secrets)
5. Monitor logs for 24 hours before decommissioning the old VPS

---

## Operations

### Change a server setting

The files under `host/` are the source of truth. Change them here, never on the server, then:

```bash
cd /opt/infrastructure && git pull
sudo bash scripts/setup.sh          # reloads only what changed; no container stops
sudo bash scripts/verify-setup.sh   # lists every difference between the server and this repo
```

### Update the server

Ubuntu's security patches install themselves. Everything else, Docker included, waits for this, and
so does a new kernel:

```bash
sudo bash /opt/infrastructure/scripts/update-host.sh
```

It shows what is waiting and asks before it does anything, so run it now and then to look. Say yes
in a quiet hour, away from the backup at 03:00, and don't deploy until it is done. It then:

1. Backs up the apps, and stops there if that fails.
2. Stops the workers that need more than a minute to finish a job. That can take up to an hour, and
   the sites stay up. Ctrl-C here cancels the update and starts them again.
3. Updates the packages and reboots. The sites are down only for the reboot.
4. Starts the workers once the server is back, and compares the server with this repo.

It goes on if your connection drops. Run it again to watch it, or to see the result after the reboot;
the whole log is in `/var/log/infrastructure-update.log`.

Don't update Docker's packages any other way: Traefik would keep Docker's old socket and miss every
new deploy until it is restarted.

### View logs

```bash
# Infrastructure
cd /opt/infrastructure && docker compose logs -f traefik
cd /opt/infrastructure && docker compose logs -f mysql
cd /opt/infrastructure && docker compose logs -f redis

# App
cd /opt/infrastructure/apps/<name> && docker compose logs -f app
cd /opt/infrastructure/apps/<name> && docker compose logs -f worker
```

### Run artisan commands

```bash
cd /opt/infrastructure/apps/<name>
docker compose exec app php artisan <command>
```

### Database access

```bash
docker exec -it mysql mysql -u root -p
```

### Manual backup

The app-only Google Drive workflow is documented in [backups/README.md](backups/README.md).
It captures apps online, uploads every encrypted set immediately, keeps the latest two
sets locally and never cleans Drive. It includes listing, downloading, unpacking and
app-scoped restoration with stopped writers. Redis and shared infrastructure are excluded.
Activation requires configured Google authorization, a public encryption key and a
successful isolated restoration test. The backup timer runs daily at 03:00 Europe/Belgrade.

```bash
# Create and upload a complete app backup set
sudo /opt/infrastructure/backups/backup.sh run

# Browse backups in Google Drive
sudo /opt/infrastructure/backups/backup.sh list --source drive
```

### Restart services

```bash
# Restart infrastructure
cd /opt/infrastructure && docker compose restart

# Restart an app
cd /opt/infrastructure/apps/<name> && docker compose restart

# Restart just the worker
cd /opt/infrastructure/apps/<name> && docker compose restart worker
```

### Resource monitoring

```bash
# Container resource usage
docker stats

# Disk usage
df -h
docker system df
```

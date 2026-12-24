# Infrastructure

Shared Docker infrastructure for all apps on one Hostinger VPS (4GB RAM, 1 CPU). The root
`docker-compose.yml` runs Traefik, MySQL, Redis, Uptime Kuma and Autoheal. Each app has its
production compose in `apps/<name>/`; its code and Dockerfile live in its own repo.

Keep all agent instructions in this file. `AGENTS.md` holds only the line `@CLAUDE.md`.

## Request path

Cloudflare (DNS, SSL) → Traefik → the app's `nginx` or `web` container → php-fpm or Node →
MySQL and Redis.

- `traefik-public` joins Traefik and the containers it routes to. `backend` joins the apps
  that use MySQL or Redis, reachable there as `mysql` and `redis`.
- Service names repeat across projects on these networks. Address another project's
  container as `<project>-<service>-1`.
- Uptime Kuma runs on this same VPS, so it can't report the VPS itself being down.

## On the VPS

| Path | Holds |
|------|-------|
| `/opt/infrastructure` | This repo, owned by `deploy` |
| `/opt/infrastructure/apps/<name>/.env` | Production secrets, never in git |
| `/opt/volumes/{mysql,redis,uptime-kuma}` | Service data |
| `/opt/volumes/apps/<name>/storage` | App files; Laravel logs in `storage/logs/` |
| `/opt/volumes/apps/<name>/logs` | Daily logs of the Node apps |
| `/opt/backups/apps` | Local backup sets and restore safety archives |

SSH is on port 41922, key only. The user logs in as `usanzadunje`, GitHub as `deploy`, and
nobody else may. Provisioning a server, updating it and moving to a new one are covered in
`README.md` (Critical Gotchas, Operations, VPS-to-VPS Migration).

- **The server's own settings live in `host/`, never only on the server.** Change them there.
  The user then pulls and runs `scripts/setup.sh`, which stops no container, and
  `scripts/verify-setup.sh`, which lists every difference between the server and this repo.
  A new package or setup step goes into `setup.sh`, with a check in `verify-setup.sh`.
- **Only `scripts/update-host.sh` updates Docker.** Its packages are held back from `apt
  upgrade`, because an update needs the slow workers stopped first and a reboot after. The script
  does all of it, and `infrastructure-after-update.service` starts the workers after the reboot.
- **Volume ownership goes by number, per stack**: `82:82` for Laravel, `1000:1000` for Node.
  `deploy` is uid 1001, so it is the wrong owner for both. With the wrong uid the site still
  renders and the health check passes, while uploads and daily logs silently fail.
- Never chown `/opt/volumes` as a whole: MySQL and Redis refuse data dirs they don't own.
  After working as root, `sudo chown -R deploy:deploy /opt/infrastructure` is safe.
- **Docker bypasses UFW.** What keeps 80/443 Cloudflare-only is the `DOCKER-USER` rule from
  `scripts/firewall-docker.sh`, applied on boot by `docker-cloudflare-firewall.service`.
  From outside Cloudflare, `curl -I http://<ip>/` must time out.
- Pulling a private image by hand needs a GHCR login, which is per user: `deploy` has it,
  root doesn't. Deploys pull with their workflow's own token instead.
- Point DNS at the VPS only once the app's container is up, or Traefik answers 404.

## Current Apps

| App | Domain | Type |
|-----|--------|------|
| mega-catering | app.megacatering.rs (separate CF zone) | Laravel 13 + Vue 3 |
| phnx-solution | phnx-solution.com; phnx.rs and www (separate CF zone) redirect to it | Nuxt 4 prerendered landing + Gmail contact form (no DB) |
| unimaginable | unimaginable.rs + api.unimaginable.rs (separate CF zone) | Laravel 13 (API + landing) |
| voucher-tracker | voucher-tracker.phnx-solution.com | Nuxt 4 SSR + MySQL (Drizzle) |
| gift-site-landing | poklonisajt.rs (separate CF zone); www and pokloni-sajt.phnx-solution.com redirect to it | Node 22 static site + Gmail inquiry form (no DB) |
| sajt-za-dvoje-landing | sajtzadvoje.rs (separate CF zone); www and sajt-za-dvoje.phnx-solution.com redirect to it | Nuxt 4 prerendered landing + Gmail inquiry form (no DB) |
| pero | pero.phnx-solution.com | Laravel 13 + Inertia v3 (Vue 3, SSR) + MCP server |
| sajt-za-dvoje | studio.sajtzadvoje.rs and every other subdomain of sajtzadvoje.rs, except www | Laravel 13 + Inertia v3 (Vue 3), photos and videos (ImageMagick, FFmpeg) |
| busola-landing | busola.phnx-solution.com | Nuxt 4 prerendered landing + Gmail contact form (no DB) |
| uptime-kuma | status.phnx-solution.com | Uptime monitoring |

Traefik dashboard: traefik.phnx-solution.com

## Adding a New App

Use the `add-app` skill. Codex reaches it through `.agents/skills/add-app`, a link to
`.claude/skills/add-app`, so edit it there. `templates/` holds the sources that the skill
customises per app; copied as they are, they don't build or run every app.

Laravel's `.env` defaults are wrong for production and fail silently: read
`.claude/skills/add-app/references/env-contract.md` before writing or debugging one.

## Backups

`backups/README.md` is the operational guide.

- Every new app goes into the `apps` mapping of both `backups/config.example.json` and the
  VPS's `/etc/infrastructure-backup/config.json`, which a `git pull` doesn't update. Leave
  that file's other settings alone. If an app might not need backups, ask the user, and
  record an exclusion in the app's README.
- `phnx-solution` and `busola-landing` are excluded at the user's request. Don't add them
  back unless the user changes that decision.
- Every non-system MySQL database must map to one listed app, or preflight fails.
- To roll back one app, use `backups/backup.sh`, never `scripts/migrate-unpack.sh`, which
  restores the whole VPS.
- Test with synthetic data in `/tmp`, and never read the workspace's `.env` files.

## Debugging

Containers are named `<app>-<service>-1`. Laravel apps have `app`, `nginx`, `worker` and
`scheduler` (`unimaginable` has `horizon` for its worker, `pero` also
has `ssr`, `sajt-za-dvoje` also `photos` and `videos`). Node apps
have one `web`.

Docker keeps 3 x 10MB of logs per container and drops them when it is recreated. These
survive:

- Laravel, 14 days: `/opt/volumes/apps/<name>/storage/logs/laravel-YYYY-MM-DD.log`, shared by
  the app, worker and scheduler
- Node, 14 days: `/opt/volumes/apps/<name>/logs/app-YYYY-MM-DD.log` (`gift-site-landing` has
  none)
- MySQL slow queries, emptied weekly: `docker exec mysql cat /var/lib/mysql/slow.log`

| Symptom | Look at |
|---------|---------|
| A container keeps restarting | Autoheal restarts anything unhealthy: `docker events --filter event=restart --since 1h` |
| Traefik answers 404 | `docker compose ps` in `apps/<name>`: the container isn't up, or its image couldn't be pulled |
| The origin answers outside Cloudflare | `sudo systemctl status docker-cloudflare-firewall`, `sudo iptables -S DOCKER-USER` |

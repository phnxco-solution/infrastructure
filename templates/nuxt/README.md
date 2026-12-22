# Nuxt SSR Docker Template

Docker template for Nuxt 3/4 SSR apps. Single Node.js container behind Traefik — no nginx sidecar needed.

## Quick Start

Use the **`add-app` skill** (`/add-app`). It copies these files, substitutes
`{{APP_NAME}}`/`{{APP_DOMAIN}}`, customises them against what the app actually needs,
verifies the stack locally, and creates `apps/<name>/docker-compose.yml`.

These are sources, not a finished setup. One assumption baked in here will bite: the
Dockerfile assumes **Drizzle**, and `COPY --from` of a missing path is a hard build
failure, so a Nuxt app without it cannot build past the production stage. Both blocks are
marked `DRIZZLE ONLY` — delete them for such an app (`phnx-solution-landing` is the
worked example).

Not a bug, in case it reads like one: the entrypoint only migrates when
`NODE_ENV != production`, and production migrations run from the deploy workflow instead,
before the new container takes traffic. That mirrors the Laravel template deliberately.

See `.claude/skills/add-app/references/nuxt.md`.

## Files

| File | Purpose |
|------|---------|
| `docker/Dockerfile` | Multi-stage: development, build, production |
| `docker/entrypoint.sh` | Migrates on startup outside production, writes the daily log files in production |
| `docker/docker-compose.prod.yml` | Production compose with Traefik labels |
| `docker-compose.yml` | Local development (app + MySQL) |
| `.dockerignore` | Excludes node_modules, .output, .nuxt, etc. |
| `.github/workflows/ci.yml` | The checks (dependency audit, the app's own lint/typecheck/tests, build). Pull requests run it; `deploy.yml` runs it before every release |
| `.github/workflows/deploy.yml` | Checks, build, smoke test, push `:<sha>`, run `docker/deploy.sh` on the VPS over SSH with the host key pinned, then tag `latest` |
| `.github/dependabot.yml` | Keeps the commit-pinned actions current, one grouped pull request a month |
| `docker/smoke-test.sh`, `docker/smoke-test.yml` | Boots the fresh image(s) like the VPS before anything is pushed |
| `docker/deploy.sh` | The release on the VPS: pulls with the job's own token, migrates, recreates the container, checks it through Traefik, rolls back on failure |

See `.claude/skills/add-app/references/ci.md` for the pipeline and why each piece is there.

## Placeholders

| Placeholder | Where | Example |
|-------------|-------|---------|
| `{{APP_NAME}}` | prod compose, deploy workflow, `docker/deploy.sh`, `docker/smoke-test.yml` | `voucher-tracker` |
| `{{APP_DOMAIN}}` | prod compose, `docker/deploy.sh` | `voucher-tracker.phnx-solution.com` |

## Local Development

```bash
docker compose up
```

- App runs at `http://localhost:3000` (or `$APP_PORT`)
- MySQL at `localhost:3307` (or `$EXTERNAL_DB_PORT`)
- Source is volume-mounted with hot reload
- `node_modules` in a named volume to avoid host conflicts

### .env for local dev

```
DB_HOST=mysql
DB_PORT=3306
DB_USER=root
DB_PASSWORD=secret
DB_NAME=nuxt
```

### Database Access

```bash
# MySQL shell
docker compose exec mysql mysql -uroot -p<DB_PASSWORD> <DB_NAME>

# Run a seed file
docker compose exec -T mysql mysql -uroot -p<DB_PASSWORD> <DB_NAME> < seed.sql

# Run a Drizzle seed script
docker compose exec app npx tsx db/seed.ts

# Reset MySQL data (recreates database from scratch)
docker compose down -v
docker compose up
```

## Production

### VPS Setup

```bash
# Create storage directory
mkdir -p /opt/volumes/apps/<app-name>/storage
chown 1000:1000 /opt/volumes/apps/<app-name>/storage

# Pull infrastructure repo (compose file is already in apps/<name>/)
cd /opt/infrastructure && git pull

# Add .env with production values
nano /opt/infrastructure/apps/<app-name>/.env
```

### Environment Variables

```
NODE_ENV=production
DB_HOST=mysql
DB_PORT=3306
DB_USER=<database-user>
DB_PASSWORD=<from infrastructure .env>
DB_NAME=<database-name>
NUXT_SESSION_PASSWORD=<32+ char random string>
```

`DB_HOST=mysql` works because the container joins the `backend` network where MySQL is accessible — same as Laravel apps.

### Architecture

```
Internet → Cloudflare → Traefik (traefik-public) → Nuxt app (port 3000)
                                                         |
                                                    backend network
                                                         |
                                                       MySQL
```

Single container on both networks:
- `traefik-public` — Traefik routes HTTPS traffic to port 3000
- `backend` — app connects to MySQL

### Deploy

Pushes to `main` trigger the GitHub Actions workflow:
1. Runs the checks in `ci.yml`
2. Builds the production image and boots it in `docker/smoke-test.sh`
3. Pushes `:<sha>` to GHCR
4. Runs `docker/deploy.sh` on the VPS over SSH (host key pinned by `VPS_KNOWN_HOSTS`): it pulls the image with the job's own token, migrates, recreates the container from `/opt/infrastructure/apps/<name>/docker-compose.yml`, checks it through Traefik and puts the previous image back if anything fails
5. Tags the released image `latest`

## Customization

- **Memory limit**: Default 256M in prod compose. Adjust in the infrastructure repo's `apps/<name>/docker-compose.yml`
- **Migration path**: Default `server/database/migrations/`. Change in Dockerfile if your project uses a different path
- **Build tools**: `python3 make g++` installed in dev/build stages for native addons (sharp, bcrypt). Remove if not needed
- **Storage volume**: Mounted at `/app/storage`. Remove from compose if not needed

## Troubleshooting

### HMR not working in Docker

Add to `nuxt.config.ts`:

```ts
vite: {
  server: {
    watch: {
      usePolling: true,
    },
  },
},
```

# Laravel Docker Template

Production-ready Docker setup for Laravel + Vue apps on the shared infrastructure.

## What's Included

| File | Purpose |
|------|---------|
| `docker/Dockerfile` | Multi-target PHP image (dev + production), OPcache with JIT, Redis, GD |
| `docker/Dockerfile.nginx` | Nginx image with baked-in frontend assets (no shared volumes) |
| `docker/entrypoint.sh` | CONTAINER_ROLE-based startup: migrations, storage link, optimize |
| `docker/nginx.conf` | Gzip, fastcgi buffering, static asset caching, health endpoint; reaches php-fpm through the shared socket |
| `docker/docker-compose.prod.yml` | Production template: app, nginx, worker, scheduler (uses `{{APP_NAME}}`, `{{APP_DOMAIN}}`). **Goes to `apps/<name>/docker-compose.yml` in the infra repo**, not into the app repo. |
| `docker-compose.yml` | Local dev: app, vite, nginx, worker, scheduler, mysql, redis |
| `.dockerignore` | Excludes node_modules, vendor, tests, etc. from Docker context |
| `.github/workflows/ci.yml` | The checks (dependency audit, the app's own Pint, Larastan, ESLint, tests on MySQL 8.4, build). Pull requests run it; `deploy.yml` runs it before every release |
| `.github/workflows/deploy.yml` | Checks, build, smoke test, push `:<sha>`, run `docker/deploy.sh` on the VPS over SSH with the host key pinned, then tag `latest` |
| `.github/dependabot.yml` | Keeps the commit-pinned actions current, one grouped pull request a month |
| `docker/smoke-test.sh`, `docker/smoke-test.yml` | Boots the fresh image(s) like the VPS before anything is pushed |
| `docker/deploy.sh` | The release on the VPS: pulls with the job's own token, migrates, recreates the services, checks `/up` through Traefik, rolls back on failure |

See `.claude/skills/add-app/references/ci.md` for the pipeline and why each piece is there.

## Quick Start

Use the **`add-app` skill** (`/add-app`). It copies these files, substitutes the
placeholders, customises them against what the app actually needs, verifies the stack
locally, and creates `apps/<name>/docker-compose.yml`.

These are sources, not a finished setup. Read the section below before assuming this
Dockerfile can build your app — the `frontend` stage is Node-only and a good number of
Laravel apps can't be built that way.

## Placeholders

Five files contain placeholders:

| Placeholder | Files | Example |
|-------------|-------|---------|
| `{{APP_NAME}}` | `docker/docker-compose.prod.yml`, `.github/workflows/deploy.yml`, `docker/deploy.sh`, `docker/smoke-test.yml` | `mega-catering` |
| `{{APP_DOMAIN}}` | `docker/docker-compose.prod.yml`, `docker/deploy.sh`, `docker/smoke-test.yml`, `docker/smoke-test.sh` | `mega-catering.phnx-solution.com` |

After substituting, check nothing survived:

```bash
grep -rn "{{APP_NAME}}\|{{APP_DOMAIN}}" docker/ .github/ /path/to/infrastructure/apps/<name>/
```

**The deploy trigger differs per template** — this one fires on `master`; the nuxt and
spa templates fire on `main`. Match it to the app's default branch or the deploy never
runs, silently.

## What to Customize

The template includes all services by default (vite, worker, scheduler). Remove what your project doesn't need — e.g. drop `scheduler` if there are no scheduled commands, `worker` if there are no queued jobs, or `vite` if there's no frontend.

- **Dockerfile** — remove PHP extensions you don't need (gd, intl, bcmath, etc.) or add new ones
- **Dockerfile** — adjust `pm.max_children` in the FPM pool config based on available memory
- **nginx.conf** — adjust `client_max_body_size` if your app handles larger uploads
- **docker-compose.prod.yml** — adjust memory limits per service

## When the Vite build needs PHP

The `frontend` stage in `Dockerfile` and `Dockerfile.nginx` is Node-only. That
breaks for apps whose Vite build reaches back into PHP:

- **`@laravel/vite-plugin-wayfinder`** shells out to `php artisan wayfinder:generate`
  on `buildStart`. No PHP, no `vendor/`, and the build fails outright.
- **`laravel-vue-i18n`** reads the framework's own translations out of
  `vendor/laravel/framework/src/Illuminate/Translation/lang/`. Without `vendor/`
  it doesn't fail — it just bundles without them, and validation messages go
  missing at runtime.

These need the frontend stage to run on the PHP base with `vendor/` copied in and
Node added, rather than `node:22-alpine`. Quick tell: if the app's CI runs
`composer install` before `npm run build`, the Docker build has to as well.

`apps/buduci-klasici` is the worked example. It also folds `Dockerfile.nginx` into
`Dockerfile` as a target, so the (now much more expensive) frontend stage is built
once rather than once per image.

## Staging vs production deploys

The Dockerfile defaults to `composer install --no-dev` (production-correct).
For a staging/dev server where you want faker, ide-helper, pest, etc.
available (e.g. for `db:seed --force`), uncomment the `build-args` block
in `.github/workflows/deploy.yml`:

```yaml
build-args: |
  COMPOSER_NO_DEV=
```

For a real production deploy, leave it commented or remove it and the
`--no-dev` default takes effect.

## Architecture

**Two images are built per app:**
- `ghcr.io/phnxco-solution/<app>:latest` — PHP-FPM with app code and compiled assets
- `ghcr.io/phnxco-solution/<app>-nginx:latest` — Nginx with baked-in static assets

**Entrypoint handles startup tasks** (only for `CONTAINER_ROLE=app`):
- Creates storage symlink
- Runs `php artisan optimize` outside local (caches config, routes, views); locally it migrates instead

**The deploy workflow runs the migrations**, in a one-off `docker compose run` of the new image
while the old containers still serve. It is labelled `autoheal=False`, because it carries the
app's FPM health check without running php-fpm, and runs without `--isolated`, which exits 0 and
skips the migrations when a stale lock is left behind. The workflow's concurrency group keeps
deploys apart instead.

## php-fpm has no network port

php-fpm listens on `/run/php/php-fpm.sock`, in the `fpm-socket` volume that only `app` and
`nginx` mount (the local `docker-compose.yml` shares it the same way). So `app` joins only
`backend`, `nginx` only `traefik-public`, and no service needs the project's default network.
Every app on the VPS shares `backend`, and php-fpm on port 9000 would take FastCGI requests from
any of their containers, which can set `PHP_VALUE` and run code with this app's `APP_KEY` and
database credentials. The volume is tmpfs, which the backup preflight recognises as holding
nothing to back up.

## Production Notes

**Worker** uses `--memory=128` as a soft limit so it exits gracefully before hitting Docker's 192M hard ceiling. The `--timeout=90` per-job limit pairs with `stop_grace_period: 120s` to allow the current job to finish on shutdown.

**Scheduler** uses `schedule:work` (foreground daemon, no cron needed). For tasks that must not run twice if you ever scale to multiple containers, add `->onOneServer()` in your schedule definitions — works out of the box with Redis as cache driver.

**Both worker and scheduler** wait for the app container to be healthy before starting (`depends_on`), ensuring migrations have run. Both have healthchecks so Autoheal can restart stuck processes. The checks match `pgrep -f '[a]rtisan …'`: without the brackets pgrep finds the check's own shell and always passes.

**Redis queue config** — set these in your app's `config/queue.php` Redis connection:
- `retry_after: 120` — must be greater than the worker's `--timeout=90`, otherwise jobs can execute twice
- `block_for: 5` — Redis blocks efficiently instead of polling in a tight loop, and SIGTERM is still handled every 5s

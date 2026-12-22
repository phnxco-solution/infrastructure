# Nuxt SSR apps

Source files: `templates/nuxt/`. Live examples: `apps/voucher-tracker` and `apps/blogmana`
(SSR with MySQL), `apps/phnx-solution` and `apps/busola-landing` (prerendered pages plus a
contact form, no database).

## Shape

The template is one service, `web` — Nitro serves the app and its static assets, so no
nginx sidecar and no second image.

```
web  ->  node .output/server/index.mjs  ->  :3000  ->  traefik-public
```

Named `web`, not `app`, deliberately: its DNS alias on the shared `traefik-public`
network would otherwise collide with every other project's `app`. Traefik's
`loadbalancer.server.port` must be `3000`.

**That's the template's shape, not a rule.** If an app serves user uploads, that's the
reason to add an nginx sidecar, which mounts the storage volume read-only and serves them
directly instead of pushing them through Nitro. Then `nginx` is the Traefik-facing service
and `/health` is its endpoint.

Networks: `traefik-public` + `backend` (drop `backend` if it touches neither MySQL nor
Redis, as in `apps/phnx-solution`). Volumes: `/app/storage` and `/app/logs`.

## What goes where

`templates/nuxt/README.md` has the file list and what to customise. Two things it's worth
knowing before you open it:

- **`docker/docker-compose.prod.yml` → `<infra>/apps/<name>/docker-compose.yml`.** It's a
  template file that lands in the *infra* repo under a different name, and is not copied
  into the app repo. Same for all three stacks; Phase 3 depends on it.
- The pipeline files (`ci.yml`, `deploy.yml`, `dependabot.yml`, `docker/smoke-test.*`)
  come along; `references/ci.md` says what to customise. A non-Drizzle app drops the
  `DRIZZLE ONLY` blocks from `docker/deploy.sh` and the smoke test as well as the Dockerfile.
- Substitute `{{APP_NAME}}` and `{{APP_DOMAIN}}`, then prove none survive with
  `grep -rn "{{[A-Z_]*}}" docker/ .github/ <infra>/apps/<name>/` — match the pattern, not
  a memorised list.

There is no `Dockerfile.nginx` and no `nginx.conf` in this template.

## Template assumptions to check

| Assumption | Reality | Check |
|---|---|---|
| The app uses Drizzle | The Dockerfile installs `drizzle-kit drizzle-orm mysql2` into `/migrate`, then COPYs `server/database/migrations`, `drizzle.config.ts` and `/migrate/node_modules`. `COPY --from` of a missing path is a hard failure: a non-Drizzle app dies with `ERROR: "/app/server/database/migrations": not found` after `npm run build` has already succeeded. Delete **all four** — Nitro's `.output` is self-contained, so a non-Drizzle app needs no production `node_modules`. Both blocks are marked `DRIZZLE ONLY` in the template. Worked example: `phnx-solution-landing`. | `grep -n "drizzle" package.json` |
| It needs a Node server | A prerendered Nuxt with no server routes is nginx + a volume. One with a form or API route keeps the Node service. | `nuxt.config` `ssr:` / `nitro.preset`, `server/api/` |
| Native addons | The build stage installs `python3 make g++` for sharp/bcrypt. Drop it if nothing needs compiling. | `grep -n "sharp\|bcrypt" package.json` |
| Health at `/` | Traefik and the container healthcheck both hit `/`. Fine unless `/` is expensive or redirects. | — |

## Migrations do not run at boot — by design

The entrypoint's migrate branch reads oddly at first glance:

```sh
if [ "$NODE_ENV" != "production" ]; then
    ./node_modules/.bin/drizzle-kit migrate
```

The production compose sets `NODE_ENV: production`, so this never fires there. **That is
correct, not a bug** — it mirrors Laravel's entrypoint exactly. Production migrations
belong in the deploy, whose `docker/deploy.sh` runs

```
docker compose run --rm -T --label autoheal=False web ./node_modules/.bin/drizzle-kit migrate
```

*before* `compose up -d --wait`, so the new image migrates while the old container still
serves traffic. `autoheal=False` because the one-off container carries the web health check
without a server.

Differences between the live apps that are deliberate, not drift:

- `blogmana` rewrote its entrypoint to migrate on **every** start, and keeps the deploy
  step too. Idempotent — drizzle-kit tracks applied migrations in `__drizzle_migrations`.
- The landing apps have no migrate step: no database, no `backend` network.

## Logging

The entrypoint tees stdout through a FIFO into `/app/logs/app-YYYY-MM-DD.log`, but only
when `NODE_ENV=production`, `/app/logs` exists, **and** the command's basename is
`dumb-init`. Change `CMD` away from `dumb-init` and daily logging silently stops. The
`/opt/volumes/apps/<name>/logs` mount must exist or logs go nowhere; a cron in
`setup.sh` prunes them at 14 days.

An unwritable `logs/` silences `docker logs` too: `awk` dies, and everything the app prints
goes into a dead FIFO while the healthcheck stays green. The only trace is
`awk: can't open '/app/logs/app-…log': Permission denied` at the top of `docker logs`.

## Env

- **`NUXT_PUBLIC_*` are runtime** — they belong in the VPS `.env` via `env_file`, and
  changing them needs a container recreate, not a rebuild.
- **`VITE_*` / anything read via `import.meta.env` at build time bakes in** — those need
  build args, exactly as in `references/laravel.md`. Grep for both in Phase 0; they fail
  differently and the build-time ones fail silently.

## Verification

`references/verify.md` applies, minus the php-fpm and proxy probes. Still mandatory:
build the image, run it, `curl` a real page, and confirm the HTML is server-rendered
rather than an empty root. Check `<title>` and any build-time env actually landed.

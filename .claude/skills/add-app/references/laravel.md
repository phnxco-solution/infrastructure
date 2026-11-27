# Laravel apps

Source files: `<infra>/templates/laravel/`.

## What goes where

Copy into the **app repo**, then substitute:

| Template source | Destination | Placeholders |
|---|---|---|
| `docker/Dockerfile` | `docker/Dockerfile` | — |
| `docker/Dockerfile.nginx` | `docker/Dockerfile.nginx` | — |
| `docker/entrypoint.sh` | `docker/entrypoint.sh` | — |
| `docker/nginx.conf` | `docker/nginx.conf` | none |
| `.dockerignore` | `.dockerignore` | — |
| `.github/workflows/ci.yml` | `.github/workflows/ci.yml` | none |
| `.github/workflows/deploy.yml` | `.github/workflows/deploy.yml` | `{{APP_NAME}}` |
| `.github/dependabot.yml` | `.github/dependabot.yml` | none |
| `docker/deploy.sh` | `docker/deploy.sh` | `{{APP_NAME}}` (the images and the app directory), `{{APP_DOMAIN}}` (the Traefik check) |
| `docker/smoke-test.sh` | `docker/smoke-test.sh` | `{{APP_DOMAIN}}` |
| `docker/smoke-test.yml` | `docker/smoke-test.yml` | `{{APP_NAME}}`, `{{APP_DOMAIN}}` |
| `docker/docker-compose.prod.yml` | **`<infra>/apps/<name>/docker-compose.yml`** | `{{APP_NAME}}`, `{{APP_DOMAIN}}` |

The last row is the one to notice: the production compose is a template file that lands
in the *infra* repo under a different name, and is **not** copied into the app repo.

The template also ships `docker-compose.yml` (local dev, with MySQL and Redis). Skip it
unless the app actually wants that — most apps here have their own local workflow
(`php artisan dev` + sqlite) that a MySQL compose would contradict. Skipping it also
makes the Dockerfile's `development` target dead weight; drop that too.

After substituting, prove none survive — every stack, every placeholder, not just this
table's:

```bash
grep -rn "{{[A-Z_]*}}" docker/ .github/ <infra>/apps/<name>/
```

Match the pattern, not a memorised list: SPA adds `{{BACKEND_HOST}}` and greping for
Laravel's two returns clean while it ships.

How a survivor fails is not consistent, so don't rely on noticing it:

- `{{APP_NAME}}` in `deploy.yml` → pushes to a nonsense image name; in `docker/deploy.sh` →
  the deploy pulls a nonsense image or `cd`s into a directory that doesn't exist.
- `{{BACKEND_HOST}}` in the SPA's `nginx.conf` is **quoted** → parses fine, container
  starts, site serves, and every `/api` and `/storage` request fails at runtime on a DNS
  lookup for a host called `{{BACKEND_HOST}}`. Silent.

## Contents

- [Image layout](#image-layout)
- [When the Vite build needs PHP](#when-the-vite-build-needs-php)
- [Build-time env](#build-time-env)
- [Trusted proxies — applies to every Laravel app here](#trusted-proxies--applies-to-every-laravel-app-here)
- [Services](#services)
- [Queue settings that must agree](#queue-settings-that-must-agree)
- [Inertia SSR contract](#inertia-ssr-contract)
- [.dockerignore](#dockerignore)

## Image layout

Two images normally: `<app>` (php-fpm) and `<app>-nginx`. Three with SSR.

The template ships `Dockerfile` + `Dockerfile.nginx`, each with its own Node-only
`frontend` stage — the frontend is built **twice**. That's tolerable when the stage is
`node:22-alpine` + `npm ci`. It is not tolerable once the stage needs PHP, composer
install and vendor.

**When the build needs PHP, collapse into one Dockerfile with targets**
(`base`, `composer-deps`, `frontend`, `production`, `nginx`, `ssr`) and build each image
with `--target`. The frontend stage then builds once and every image reuses it. Give all
targets **one shared gha cache scope** so the expensive stages are cached across runs.

Drop the `development` target unless a local dev compose is actually shipped. Most apps
here have their own local workflow (`php artisan dev` + sqlite) and a compose with MySQL
would contradict it.

## The base stage

Trim extensions against Phase 0 evidence, not the template's defaults (it ships gd, zip,
bcmath and DomPDF fonts; most apps need none). Keep `pdo_mysql, mbstring, xml, dom,
pcntl, opcache` + `redis`. `pcntl` is not optional with a worker — it handles SIGTERM.

**`intl` needs `icu-data-full` on Alpine.** `icu-dev` alone pulls `icu-data-en`, and ICU
then falls back to English for any other locale — *silently*. `Number::format($n, locale:
'sr')` prints `198,450` instead of `198.450`. Nothing fails; the number is just wrong.
Local machines and CI runners have full ICU, so every gate passes and only the container
is broken:

```dockerfile
RUN apk add --no-cache \
    icu-dev \
    icu-data-full \    # not optional — icu-dev alone is English-only
    ...
```

This is the shape of bug the verify phase exists for: a passing build, a healthy
container, and wrong output. If the app is not English-only, render a page with a
formatted number or date in Phase 4 and read it.

`@laravel/vite-plugin-wayfinder` runs `php artisan wayfinder:generate` on `buildStart`.
`laravel-vue-i18n` reads `vendor/laravel/framework/src/Illuminate/Translation/lang/`.

Failure modes differ, and the quiet one is worse:

- **wayfinder**: no PHP → build fails loudly. Fine.
- **laravel-vue-i18n**: no `vendor/` → **build succeeds**, silently omitting the
  framework's translations. Validation messages go missing at runtime.

Fix — base the frontend stage on the PHP base and bring Node in, pinned:

```dockerfile
FROM base AS frontend
# Node from the official image, not apk: apk tracks Alpine's release and drifts
# off the version CI and the ssr stage use.
RUN apk add --no-cache libstdc++
COPY --from=node:22-alpine /usr/local/bin/node /usr/local/bin/node
COPY --from=node:22-alpine /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm
COPY package.json package-lock.json .npmrc ./
RUN npm ci
COPY --from=composer-deps /app/vendor ./vendor
COPY . .
RUN npm run build          # or build:ssr
```

Order matters: `npm ci` before `COPY . .` keeps the dependency layer cached. `vendor`
survives the later `COPY . .` because `.dockerignore` excludes it from the context.

Artisan boots fine here without `.env` or `APP_KEY` — nothing in a stock provider needs
encryption at boot. Copy `.npmrc` so the container build honours the repo's install
behaviour (e.g. `ignore-scripts=true`); Alpine/musl handles it fine despite `-gnu`
pins in `optionalDependencies`, which are inert under Vite 8's rolldown.

## Build-time env

Vite inlines `VITE_*` at build time and `.env` is not in the build context, so anything
read via `import.meta.env` bakes in **empty**. `VITE_APP_NAME` is the usual casualty:
every page title renders `"Laravel"`.

```dockerfile
ARG VITE_APP_NAME="App Name"
ENV VITE_APP_NAME=${VITE_APP_NAME}
RUN npm run build
```

Place `ARG`/`ENV` after `npm ci` so changing the name doesn't bust the dependency layer.
Vite's `loadEnv` merges prefix-matching `process.env` keys, so `ENV` is enough. Grep for
every `import.meta.env.VITE_*` in Phase 0 and give each one a build arg.

## Trusted proxies: applies to every Laravel app here

A request reaches php-fpm as visitor, Cloudflare, Traefik, nginx, over plain http. Traefik
trusts Cloudflare (`forwardedHeaders.trustedIPs` in `traefik/traefik.yml`), keeps the
`X-Forwarded-For` Cloudflare sent and appends Cloudflare's edge address. So PHP sees
`REMOTE_ADDR` = Traefik and `X-Forwarded-For: <anything the visitor typed>, <visitor>,
<Cloudflare edge>`. Laravel has to trust both hops by address, and only the two headers it
needs. `bootstrap/app.php` **must** contain:

```php
$middleware->trustProxies(
    at: [
        // Traefik reaches the app over a Docker network.
        '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16',
        // Cloudflare's edge, which Traefik appends to X-Forwarded-For (www.cloudflare.com/ips).
        // Copy every range from traefik/traefik.yml and keep them in step with it.
        '173.245.48.0/20', '103.21.244.0/22', /* ... */ '2c0f:f248::/32',
    ],
    headers: Request::HEADER_X_FORWARDED_FOR | Request::HEADER_X_FORWARDED_PROTO,
);
```

Never `at: '*'`. Laravel 13 then trusts every address, so `$request->ip()` becomes the
leftmost `X-Forwarded-For` entry, which the visitor types, and a forwarded host the visitor
sends is believed too: rate limits, audit IPs and absolute URLs are theirs to choose.
`at: '*'` with only `HEADER_X_FORWARDED_PROTO` is safe but gives every visitor Traefik's
address, unless nginx resolves the visitor first: unimaginable's nginx does, with
`set_real_ip_from` Docker's ranges and `real_ip_header CF-Connecting-IP`, which is also correct.
probe-proxy.php can't see nginx, so it reports that setup as a FAIL. Never trust the forwarded
host or port: a visitor can send both through Cloudflare.

Missing or wrong, verified by this skill's `scripts/probe-proxy.php`, run per
`references/verify.md`:

- `$request->ip()` is Traefik's container IP or a Cloudflare edge, so every IP-keyed rate
  limiter shares one bucket and a throttle meant as spam defence locks out real users; with
  `'*'` it is whatever the visitor sends, so the throttles don't hold at all
- `$request->isSecure()` is false, so `$request->url()` is `http://`
- **signed URLs 403**: `URL::signedRoute()` signs `https://` (from `APP_URL`, in a
  queued Mailable), `hasValidSignature()` rebuilds `http://`, a mismatch. Every emailed
  signed link is dead.

Trusting all of Docker's private ranges is deliberate: Traefik's address moves with its
network, and php-fpm has no network port anyone else could use (see Services).

## Services

Include only what Phase 0 proved:

| Service | Include when | Memory |
|---|---|---|
| `app` | always | 256M |
| `nginx` | always | 64M |
| `worker` | `implements ShouldQueue` found | 192M |
| `scheduler` | `Schedule::` found | 128M |
| `ssr` | Inertia SSR chosen | 192M (measures ~83M) |

php-fpm listens on `/run/php/php-fpm.sock`, never on a port: every app on the VPS shares
`backend`, and FastCGI on port 9000 would let any of their containers set `PHP_VALUE` and run
code with this app's `APP_KEY` and database credentials. The socket lives in the `fpm-socket`
volume (tmpfs, which the backup preflight accepts as holding nothing) that only `app` and
`nginx` mount. So `app` needs `backend` and `worker` needs `backend`; `nginx` needs only
`traefik-public`. With SSR, `app` and `ssr` also share `default`, where the app calls the
ssr service over HTTP. A one-off `docker compose run` of `app` carries the FPM health check
without php-fpm, so run it with `--label autoheal=False`.

**`ssr` gets no `env_file`** — it renders from the request payload and has no business
holding DB/Redis credentials.

The storage volume shadows the image's `storage/`, so it must exist and be seeded before
first boot — see `references/handoff.md`. Keep it even with no uploads: logs live there.

### The deploy script is the other half of the service list

`templates/laravel/docker/deploy.sh`, which the workflow runs on the VPS, hardcodes the
services twice, in the up line and in the rollback:

```
docker compose up -d --no-deps --wait --wait-timeout 240 --remove-orphans worker scheduler
(cd "$app_dir" && docker compose up -d --no-deps app nginx worker scheduler) || true
```

Drop the scheduler per Phase 0 and leave the up line alone → `no such service: scheduler`,
**exit 1 under `set -e`**, after app and nginx are already up. The rollback then restarts
the previous release, so the deploy goes red for a release that was fine. The smoke test
(`docker/smoke-test.yml` and the `up` line in `docker/smoke-test.sh`) lists them too. The template also never builds or starts `ssr`; with
SSR on, add the `--target ssr` build step to the workflow (with `load: true`, and to its
push and `tag-latest` lines), add the ssr image to the script's `images` list, put `ssr` in
the up line (app → ssr → nginx → worker) and the rollback, and boot it in the smoke test.

Every service added or dropped in `apps/<name>/docker-compose.yml` has matching edits in
`docker/deploy.sh` and the smoke test. One decision, three files. The same trap exists on Nuxt: its script runs
`drizzle-kit migrate` unconditionally, so a non-Drizzle app needs that step removed too.

## Queue settings that must agree

The worker runs `--timeout=90`. `config/queue.php` redis defaults to
`env('REDIS_QUEUE_RETRY_AFTER', 90)`. **Equal is a bug** — `retry_after` must exceed the
timeout or a job can run twice. Set `REDIS_QUEUE_RETRY_AFTER=120` in the VPS `.env`
(no code change needed; it's already env-driven).

## Inertia SSR contract

Four things must all hold. Miss any one and SSR silently degrades to client-side
rendering — the site still works, so it's easy to ship broken.

1. **The bundle must be in the app image.** `HttpGateway` short-circuits when
   `BundleDetector::detect()` finds nothing on disk, *before* any HTTP call. So
   `COPY --from=frontend .../bootstrap/ssr ./bootstrap/ssr` into `production` too, not
   just into the ssr image. (`BundleDetector` checks `config('inertia.ssr.bundle')` first,
   then `bootstrap/ssr/{ssr,app}.{js,mjs}`, then `public/js/{ssr,app}.js` — first hit wins,
   so the commented-out `bundle` line in the stock config is fine to leave alone.)
2. **The URL must be env-driven.** `config/inertia.php` hardcodes
   `'url' => 'http://127.0.0.1:13714'`, unreachable from a sibling container:
   ```php
   'url' => env('INERTIA_SSR_URL', 'http://127.0.0.1:13714'),
   ```
   then `INERTIA_SSR_URL=http://<app>-ssr:13714` in the VPS `.env`, with a matching
   network alias on the ssr service.
3. **The SSR image needs production `node_modules`.** The bundle externalises `vue`,
   `@inertiajs/vue3`, `reka-ui` etc. — it is not self-contained:
   ```dockerfile
   FROM node:22-alpine AS ssr
   WORKDIR /var/www/html
   COPY package.json package-lock.json .npmrc ./
   RUN npm ci --omit=dev && npm cache clean --force
   COPY --from=frontend /var/www/html/bootstrap/ssr ./bootstrap/ssr
   USER node
   CMD ["node", "bootstrap/ssr/app.js"]
   ```
   The bundle self-hosts via `createServer()` on 13714 and serves `/health` and
   `/render`. Healthcheck with busybox wget: `wget -q -O /dev/null http://127.0.0.1:13714/health`.
4. **i18n locale must come from the page, not `<html lang>`.** `laravel-vue-i18n` sets
   `lang: !isServer && document.documentElement.lang ? ... : null` and falls back to
   `fallbackLang`. There is no `document` on the server, so **SSR renders English** while
   the client hydrates to the real locale — a visible flash and a hydration mismatch:
   ```ts
   withApp(app, { page }) {
       app.use(i18nVue, { lang: page.props.locale, fallbackLang: 'en', resolve: ... });
   }
   ```
   Same value on the client, so CSR behaviour is unchanged. Add `locale: string` to the
   `sharedPageProps` declaration in `resources/js/types/global.d.ts`.

Inertia v3 needs no `resources/js/ssr.ts` — `@inertiajs/vite` uses `app.ts` as the SSR
entry, and `laravel-vite-plugin` writes to `bootstrap/ssr/`.

**Deploy order**: app → ssr → nginx → worker. SSR down is a clean CSR fallback (verified:
still HTTP 200), so it never takes the site with it — but bring it up before traffic.

## .dockerignore

Start from `templates/laravel/.dockerignore`, then add every gitignored-but-locally-present
artifact found in Phase 0. Non-negotiable: `public/hot`, `public/build`, `bootstrap/ssr`,
`database/*.sqlite`.

That last one is easy to miss and it corrupts the verify phase. Laravel hides it in a
nested `database/.gitignore` (`*.sqlite*`), so it never shows in the repo root's
`.gitignore` — but `COPY database ./database` in the production stage pulls it in, and a
developer's local sqlite is typically hundreds of KB of real data. Consequences:

- Phase 4's `touch database/database.sqlite && php artisan migrate --force` finds an
  already-migrated file, prints **"Nothing to migrate"**, and the stack you verify serves
  the developer's local data while looking green.
- The image ships that data to GHCR.

CI is unaffected (fresh checkout, file gitignored) — which is exactly why only the local
verify build sees it, and exactly where the skill's "verify by running it" claim lives.
Look for nested `.gitignore` files, not just the root one:

```bash
find . -name .gitignore -not -path "./node_modules/*" -not -path "./vendor/*"
```

Drop template lines that don't apply (`storage/clockwork`, `!.env.production`,
`docker-compose.yml`) rather than carrying dead entries.

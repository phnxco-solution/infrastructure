# pero

pero.phnx-solution.com: Pero, a hosted MCP server over the Serbian eFaktura (SEF) API, with its
web app for accounts, companies and history. Laravel 13 on PHP 8.4, Inertia v3 with Vue 3 and
server-side rendering, Passport OAuth for the AI apps that connect. Repo: phnxco-solution/sef-mcp
(the images are named `pero`).

## Services

| Service | Why it exists |
|---|---|
| app | php-fpm; the release also runs the migrations with its image |
| ssr | the Inertia renderer (`node bootstrap/ssr/app.js`, port 13714); `config/inertia.php` has SSR on. It has no `.env`, and when it is down pages fall back to rendering in the browser |
| nginx | Traefik-facing, static files baked in; reaches php-fpm only through the `fpm-socket` volume |
| worker | `RefreshRegisteredCompanies implements ShouldQueue`: loads SEF's register of about 225,000 companies (45 MB of JSON, streamed) for the company search |
| scheduler | `schedule:work`; daily `passport:purge` and `model:prune`, which deletes history older than each person's chosen retention |

The app and the renderer share the project's own `default` network, where the app reaches the
renderer at `pero-ssr:13714`.

## Required .env

```dotenv
APP_NAME=Pero
APP_ENV=production
APP_KEY=                       # php artisan key:generate --show
APP_DEBUG=false
APP_URL=https://pero.phnx-solution.com
APP_LOCALE=sr
APP_FALLBACK_LOCALE=en

DB_CONNECTION=mysql
DB_HOST=mysql
DB_PORT=3306
DB_DATABASE=pero
DB_USERNAME=pero
DB_PASSWORD=

REDIS_HOST=redis
REDIS_PORT=6379
REDIS_PASSWORD=                # from /opt/infrastructure/.env
CACHE_STORE=redis
SESSION_DRIVER=redis
SESSION_SECURE_COOKIE=true
QUEUE_CONNECTION=redis
REDIS_QUEUE_RETRY_AFTER=120    # must exceed the worker's --timeout=90

INERTIA_SSR_URL=http://pero-ssr:13714

LOG_CHANNEL=daily
LOG_LEVEL=warning

MAIL_MAILER=smtp
MAIL_SCHEME=smtps
MAIL_HOST=smtp.gmail.com
MAIL_PORT=465
MAIL_USERNAME=                 # the Gmail address that sends
MAIL_PASSWORD=                 # its 16-character app password
MAIL_FROM_ADDRESS=             # the same Gmail address; Gmail rewrites any other sender
MAIL_FROM_NAME=Pero
```

- `APP_NAME` prefixes the Redis keys, the cache and the session cookie (`pero-session`), which keeps
  them apart from the other apps on the shared Redis. The privacy policy names that cookie.
- `APP_URL` must be the https address: trusted hosts answer every other host with a 400, and the
  OAuth discovery documents, the signed download links and the emailed links are built from it.
- `APP_KEY` encrypts the stored SEF API keys and the two-factor secrets. Losing it makes every
  stored key unreadable, so it is backed up with the app configuration; never rotate it without
  re-encrypting.
- `LOG_CHANNEL=daily` keeps 14 days of logs, which is what the privacy policy promises.
- With `MAIL_MAILER=log` nobody can verify an email address, and every account route requires a
  verified one.

## First boot

```bash
cd /opt/infrastructure && git pull

sudo mkdir -p /opt/volumes/apps/pero/storage/{app/public,framework/{cache/data,sessions,views},logs}
sudo chown -R 82:82 /opt/volumes/apps/pero/storage
```

Database, as MySQL root:

```sql
CREATE DATABASE pero CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'pero'@'%' IDENTIFIED BY '<password>';
GRANT ALL PRIVILEGES ON pero.* TO 'pero'@'%';
FLUSH PRIVILEGES;
```

Then write `.env` next to this file, register the backup (below), and set the sef-mcp repo's
GitHub secrets: `VPS_HOST`, `VPS_PORT`, `VPS_USER` and `VPS_SSH_KEY` as for every app, plus
`VPS_KNOWN_HOSTS`, the VPS's SSH host keys, which the release pins. Scan them against the exact
`VPS_HOST` value (`ssh-keyscan -p 41922 <VPS_HOST>`), since a hostname and an IP don't match.
There is no `GHCR_PAT`: the release pulls with the workflow's own token. Push the app's `master`
to release.

After the first release, create the Passport keys once. They live in the storage volume, so they
survive releases and are backed up with it:

```bash
cd /opt/infrastructure/apps/pero
docker compose exec -T app php artisan passport:keys
```

Then point a proxied Cloudflare A record for `pero` at the VPS. Make the first admin after
signing up and turning on two-factor sign-in or a passkey:

```bash
docker compose exec -T app php artisan app:make-admin <email>
```

Check it:

```bash
docker compose ps
docker compose exec -T app php artisan about
```

`about` must show production, mysql and redis.

## Backups

Included: `"pero": {"database": "auto", "owner": [82, 82]}` in `backups/config.example.json`.
82:82 is `www-data` in `php:8.4-fpm-alpine`, read off the image. The storage volume holds the
Passport keys, the logs and the compiled views; Pero stores no uploads. Merge the same entry into
`/etc/infrastructure-backup/config.json` on the VPS, then run
`sudo /opt/infrastructure/backups/backup.sh check` once the database and storage exist.
VPS registration, preflight and the first uploaded set are pending.

## Quirks

- **The release gates on checks and a smoke test.** The CI checks run first, the
  images are smoke-tested against MySQL 8.4 before they are pushed (server rendering, the OAuth
  discovery address, a refused MCP call, and pages without the renderer), a failed release retags
  the previous images as `latest` and brings them back up, and only a successful one moves
  `latest` in GHCR.
- **One Dockerfile, three targets.** `production`, `nginx` and `ssr` share one frontend build.
  The frontend stage runs on the PHP base with the vendor directory, because Wayfinder runs
  `php artisan wayfinder:generate` during the Vite build. The PHP image adds `bcmath` (invoice
  amounts), `pdo_mysql`, `pcntl` and `redis`.
- **The SSR bundle is in the app image too.** Inertia renders on the server only when it finds
  `bootstrap/ssr/app.js` on disk, before it ever calls the renderer.
- **Trusted proxies are listed, not `'*'`.** Pero rate-limits OAuth client registration, document
  downloads, token requests and sign-ins per IP, so the client address must be the one Cloudflare
  saw. It trusts Docker's private ranges and Cloudflare's ranges, and only `X-Forwarded-For` and
  `X-Forwarded-Proto`. Keep its list in step with `traefik/traefik.yml`.
- **The health check sends the Host header.** Traefik checks Laravel's `/up` with
  `healthcheck.hostname`, because trusted hosts answer a bare container address with a 400.
- **nginx accepts 64 MB bodies.** An invoice sent as UBL through MCP can carry its attachments
  inside the XML.
- **The one-off migrate container is labelled `autoheal=False`.** It inherits the app's FPM health
  check but never starts php-fpm, so it turns unhealthy and autoheal would kill a slow migration.
  It also runs without `--isolated`: a stale lock makes that exit 0 and skip the migrations, and
  the workflow already keeps releases from overlapping.

# sajt-za-dvoje

`studio.sajtzadvoje.rs` (where we make the sites) and `<couple>.sajtzadvoje.rs`: every couple's
private site with their photos and videos, behind a password. Laravel 13 on PHP 8.4, Inertia v3 with
Vue 3, no server-side rendering. Repo: `phnxco-solution/sajt-za-dvoje` (local:
`~/Projects/www/personal/sajt-za-dvoje`, branch `main`).

`sajtzadvoje.rs` and `www` belong to `sajt-za-dvoje-landing`.

## Services

| Service | Why it exists |
|---|---|
| app | php-fpm; the release also runs the migrations with its image |
| nginx | Traefik-facing, static files baked in; reaches php-fpm through the `fpm-socket` volume, and sends photos and videos from the storage once the app has allowed it |
| worker | `--queue=default`: sign-in codes and other mail, so they never wait behind a photo |
| photos | `--queue=media`: renders photos and packs a site's archive |
| videos | `--queue=video,media`: the only one that takes videos, so one is transcoded at a time; helps with photos when there is none |
| scheduler | `schedule:work`: empties the trash and asks again for lost renders at 03:30 UTC, sends the studio's digest on Mondays |

Measured locally: about 220 MB for all six when idle. A 48-megapixel photo takes another 370 MB while
it renders as HEIC and 100 MB as JPEG, a 4K video 400 MB. The rest up to the limits is file cache,
which the kernel takes back.

## Required .env

```dotenv
APP_NAME="Sajt za dvoje"
APP_ENV=production
APP_KEY=                       # php artisan key:generate --show; keep a copy in the password manager
APP_DEBUG=false
APP_URL=https://sajtzadvoje.rs
APP_LOCALE=sr
APP_FALLBACK_LOCALE=sr
TENANCY_ROOT_DOMAIN=sajtzadvoje.rs
TENANCY_STUDIO_HOST=studio.sajtzadvoje.rs

DB_CONNECTION=mysql
DB_HOST=mysql
DB_PORT=3306
DB_DATABASE=sajt_za_dvoje
DB_USERNAME=sajt_za_dvoje
DB_PASSWORD=

REDIS_HOST=redis
REDIS_PORT=6379
REDIS_PASSWORD=                # from /opt/infrastructure/.env
CACHE_STORE=redis
SESSION_DRIVER=redis
SESSION_SECURE_COOKIE=true
QUEUE_CONNECTION=redis

MEDIA_DELIVERY=nginx

LOG_CHANNEL=stack
LOG_STACK=daily,stderr
LOG_LEVEL=warning

MAIL_MAILER=smtp
MAIL_SCHEME=smtps
MAIL_HOST=smtp.gmail.com
MAIL_PORT=465
MAIL_USERNAME=                 # the Gmail address that sends
MAIL_PASSWORD=                 # its 16-character app password
MAIL_FROM_ADDRESS=             # the same Gmail address; Gmail rewrites any other sender
MAIL_FROM_NAME="Sajt za dvoje"
MAIL_SUPPORT_ADDRESS=          # where couples' letters are announced, and the address they see
```

- Never set `SESSION_DOMAIN`: one couple's cookies would go to every other couple's site.
- Leave `REDIS_QUEUE_RETRY_AFTER` out. The app's own 3700 seconds outlasts its longest job; the 120
  other apps use would start an archive or a slow video again while it is still being made.
- `APP_NAME` prefixes the Redis keys, the cache and the session cookie, which keeps them apart from
  the other apps on the shared Redis.
- `MEDIA_STORAGE_LIMIT_GB` (10 by default) is the space a site gets unless the studio gives it
  another number.
- With `MAIL_MAILER=log` no couple can sign in to edit, because the code comes by email. For the same
  reason Gmail is only for the first few couples: it sends at most 500 messages a day, then stops for
  up to a day. After that, use a mail service with a sender on `sajtzadvoje.rs` (SPF, DKIM, DMARC).
- If `APP_KEY` has to change, the old one goes into `APP_PREVIOUS_KEYS` and
  `PASSKEYS_USER_HANDLE_SECRET`, or every device is locked out and the studio's codes and passkeys
  stop working. If it changed because it leaked, whoever has the old one can still open every site:
  sign in to the studio, turn the codes off and on, add the passkeys again, remove the old key from
  both and empty `site_editors.remember_token`.

## First boot

```bash
cd /opt/infrastructure && git pull

sudo mkdir -p /opt/volumes/apps/sajt-za-dvoje/storage/{app/media,framework/{cache/data,sessions,views},logs}
sudo chown -R 82:82 /opt/volumes/apps/sajt-za-dvoje/storage
```

`/up` fails without `app/media`, and Traefik then answers 503 for every site.

Database, as MySQL root:

```sql
CREATE DATABASE sajt_za_dvoje CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'sajt_za_dvoje'@'%' IDENTIFIED BY '<password>';
GRANT ALL PRIVILEGES ON sajt_za_dvoje.* TO 'sajt_za_dvoje'@'%';
FLUSH PRIVILEGES;
```

Then write `.env` next to this file, register the backup (below), and set the repo's GitHub secrets:
`VPS_HOST`, `VPS_PORT`, `VPS_USER`, `VPS_SSH_KEY` and `VPS_KNOWN_HOSTS`
(`ssh-keyscan -p 41922 <VPS_HOST>`, with the exact `VPS_HOST` value). Push the app's `main` to
release.

DNS and TLS, in the `sajtzadvoje.rs` zone:

- A proxied A record for `*` to the VPS, and no AAAA record: over IPv6 every visitor would share one
  of Cloudflare's addresses, and with it the limit on wrong passwords. The records for `@` and `www`
  stay as they are and win over the wildcard.
- The origin certificate `traefik/certs/sajtzadvoje.pem` covers `*.sajtzadvoje.rs`.
- Always Use HTTPS on; Rocket Loader, Email Address Obfuscation and automatic Web Analytics off. They
  add scripts, which the app's content policy refuses.

After the first release:

1. `docker compose exec app php artisan studio:user` makes the studio account. The studio stays closed
   until codes from an app are turned on for it. Add a passkey too: it still opens the studio when
   someone has used up the day's tries.
2. Make a site for a test couple, add yourself as an editor and sign in with the code, which proves the
   mail too.
3. Upload a photo from an iPhone (HEIC), one from Android and a ten-second 4K video, and note how long
   the video takes. Locally, held to 0.8 of a core like `videos`, a second of 4K took about five at 30
   frames a second and ten at 60, so expect one to two minutes, or more if the VPS's core is slower.
   Light H.264, as chat apps send it, is copied instead of encoded. A video longer than 10 seconds is
   refused before it is sent.
4. Open the site on a phone with its password and seek in the video.
5. Stop MySQL for a moment only when no other app minds, and see that `/up` fails.

Watch `https://studio.sajtzadvoje.rs/up` every minute in Uptime Kuma. Look now and then at the free
disk space and at `docker compose exec app php artisan queue:failed`.

## Disk

A site takes up to its limit in originals, as much again in its trash, and about half of both in what
is made from them: 30 GB at worst with the default limit, and an estimated 3 to 4 GB for an ordinary
site of 500 photos and a few short videos. A site has at most 10 videos, each up to 10 seconds and
500 MB (`config/media.php` in the app). Keep 10 GB free beyond that: a packed site is as large as its
originals and stays for a week, and a video is on the disk three times while it is worked on.

## A couple's own domain

1. Add the domain to our Cloudflare account, with a proxied A record to the VPS.
2. Put its origin certificate in `traefik/certs/` and list it in `traefik/dynamic/tls.yml`.
3. Add it to the router's rule in `docker-compose.yml`, `git pull` on the VPS and run
   `docker compose up -d --no-deps nginx` here:

   ```yaml
   - "traefik.http.routers.sajt-za-dvoje.rule=HostRegexp(`^[a-z0-9-]+\\.sajtzadvoje\\.rs$$`) || Host(`primer.rs`)"
   ```

4. In the studio, add it on the site's page and make it the main address, then open it: it asks for
   the site's password.

When a domain is given up, remove it in the studio first. That ends every remembered sign-in, whose
cookies would otherwise go to whoever has the domain next.

## Backups

Included. In `backups/config.example.json`:

```json
"sajt-za-dvoje": {"database": "auto", "owner": [82, 82], "media": "app/media",
                  "excludes": ["app/tmp", "app/media/sites/*/export", "app/media/sites/*/uploads"]}
```

82:82 is `www-data` in `php:8.4-fpm-alpine`, read off the image. The nightly archive holds the
database, `.env` and a list of the photos and videos. The files themselves are copied apart from it,
encrypted one by one, and only the ones Drive does not have yet: see "Media folders" in
`backups/README.md`. Left out are pieces of unfinished uploads, work in progress and packed sites,
which the studio can pack again.

A deleted site stays in the backups. To remove its photos too, delete the folder
`production-vps-media/sajt-za-dvoje/sites/<site id>` on Drive by hand.

Merge the same entry into `/etc/infrastructure-backup/config.json` on the VPS, then run
`sudo /opt/infrastructure/backups/backup.sh check` once the database and storage exist. VPS
registration, preflight, the first uploaded set and a restore test are pending.

## Quirks

- **The router comes last on purpose.** Its pattern matches `www.sajtzadvoje.rs` too, and Traefik
  tries longer rules first, so `priority=1` puts it behind every other router.
- **The media workers take their time to stop.** They finish the job at hand: a video in
  minutes, a site's archive in up to an hour, so `docker compose down` can take that long. A release
  restarts them last, `photos` before `videos`, while the sites already run the new version; its
  GitHub job waits.
- **A killed worker heals by itself.** Its job starts again after about an hour, which is why the
  kernel is told to pick the media workers first when memory runs out (`oom_score_adj`).
- **Rendering gives way to pages.** The media workers have low `cpu_shares`, and `videos` at most
  0.8 of the VPS's only core. Docker refuses to start a container that asks for more than there is.
- **nginx runs as uid 82**, like PHP, because the app keeps the photos' folders private to it. It
  mounts the whole storage read-only: a mount of `app/media` alone would keep showing the old folder
  after a restore.
- **When the VPS is short of memory**, `videos` can do the work of `photos` too: remove `photos` here
  and in the app's `docker/deploy.sh`. A film then holds up everyone's photos.
- **Slow uploads need Traefik's longer `readTimeout`** (`traefik/traefik.yml`): a phone sends a video
  in 5 MB pieces, and on a weak connection one takes longer than the default 60 seconds.

## When something is wrong

| What one sees | Where to look |
|---|---|
| Photos stay on „Priprema se“ | the `photos` and `videos` logs. A lost render is asked for again at night, or at once with `php artisan trash:purge` when it is older than a day |
| Codes or letters do not arrive | `php artisan queue:failed`, then the mail service. `php artisan queue:retry --queue=default` sends them again |
| Everyone is told there were too many tries | `X-Forwarded-For` does not reach the app as it should, so all visitors look like one device |
| Every page answers 502 | php-fpm is down or out of memory: `docker compose logs app` |
| Every page answers 503 | `/up` fails: the database, Redis or `storage/app/media` is missing |
| Photos answer 404 while pages work | `MEDIA_DELIVERY`, or the `/_media/` location in the app's `docker/nginx.conf` |
| „Prijava je istekla“ right after signing in | Redis dropped the sessions because it is full |

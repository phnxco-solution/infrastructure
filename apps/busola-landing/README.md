# busola-landing

busola.phnx-solution.com: Nuxt 4 landing page for Busola (PHNX's AI assistant for travel
agencies) plus a Gmail contact form for the free month. Repo:
`phnxco-solution/busola-landing` (local: `~/Projects/www/personal/busola-landing`,
branch `main`). The repo must stay private: the self-hosted fonts' license forbids
publishing them.

## Services

| Service | Why it exists |
|---|---|
| web | `node .output/server/index.mjs` on :3000. Serves the prerendered `/` and handles `POST /api/contact` |

`/`, `/robots.txt` and `/sitemap.xml` are prerendered at build time
(`nitro.prerender.routes`), so Nitro serves them as static files. Not an nginx-only
site, because the form needs a server. The public address is a constant
(`SITE_URL` in `shared/site.ts`), so the build takes no build args.

`traefik-public` only: the app uses neither MySQL nor Redis (no database client in
`package.json`; rate limiting and duplicate suppression are in-process `Map`s). No
storage mount: nothing writes to disk. It needs **outbound SMTP to smtp.gmail.com:465**
(nodemailer `service: 'gmail'`).

## Required .env

```
GMAIL_USER=<gmail address that sends the requests>
GMAIL_APP_PASSWORD=<16-char Google app password; spaces are stripped>
CONTACT_TO=<the inbox that receives every request>
SITE_ORIGIN=https://busola.phnx-solution.com
```

All read from `process.env` per request, so a change needs `docker compose up -d`
(recreate), not a rebuild. `NODE_ENV` comes from compose.

Traps:

- **A missing or invalid Gmail value doesn't fail the boot.** The container starts
  healthy and the form returns 503 ("Slanje poruka trenutno ne radi"). The addresses
  must also look like email addresses, or they count as missing.
- SMTP failures **are** logged (`[contact] send failed: <reason>`) and return 502.
  Prove delivery with a real submission after the first deploy.
- `SITE_ORIGIN` is one of the accepted `Origin` values. The request's own `Host` is also
  accepted, so a wrong value doesn't break the form behind Traefik.

## First boot

```bash
# Chown by number: the image runs as `node` = uid 1000; deploy is 1001.
mkdir -p /opt/volumes/apps/busola-landing/logs
sudo chown -R 1000:1000 /opt/volumes/apps/busola-landing
```

DNS and TLS: a proxied record for `busola` in the `phnx-solution.com` zone. One label
deep, so the default `origin.pem` covers it and `traefik/dynamic/tls.yml` needs no entry.

## Backups

Excluded at the user's request (2026-11-27): it's a landing page with no database and
nothing persistent on disk. Not listed in `backups/config.example.json` or the VPS's
`/etc/infrastructure-backup/config.json`, so there is no storage directory either.
Rebuilding means redeploying the image and rewriting `.env` (the Gmail app password
lives in the sender account's Google settings).

## Quirks

- **Wrong logs ownership hides all output, including errors.** The entrypoint pipes
  stdout through `awk` into `/app/logs/app-YYYY-MM-DD.log`. If `awk` can't open the
  file, it dies and everything after is lost: no daily file, nothing in `docker logs`.
  The server stays healthy, so nothing alerts. The only trace is
  `awk: can't open '/app/logs/app-…log': Permission denied` at the top of
  `docker logs`. Fix the ownership, then restart the container.
- **Rate limit keys on `CF-Connecting-IP`.** Behind Traefik the socket peer is always
  Traefik, so the per-IP limit (5/min) would otherwise be shared by every visitor. The
  header is trusted only because the origin accepts Cloudflare traffic alone
  (`DOCKER-USER` ipset). Verified locally: visitor A's 6th attempt → 429, visitor B
  → accepted.
- Node 24 (`node:24-alpine`); the other Nuxt landings use 22. Nuxt 4 needs
  `^22.22.3`, `^24.15` or `26+`. No build tools in the image: nothing compiles.
- Memory: ~36 MiB after 400 page and 100 API requests; limit 128M.

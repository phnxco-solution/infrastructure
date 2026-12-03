# phnx-solution

phnx-solution.com: the PHNX landing page (Nuxt 4), Serbian at `/` and English at `/en`,
plus a Gmail contact form. Repo: `phnxco-solution/phnx-solution-landing` (local:
`~/Projects/www/personal/phnx-solution-landing`, branch `main`). The image keeps the old
name, `ghcr.io/phnxco-solution/phnx-solution`. The repo must stay private: the
self-hosted fonts' license (Clash Display, Satoshi) forbids publishing them.

## Services

| Service | Why it exists |
|---|---|
| web | `dumb-init node .output/server/index.mjs` on :3000. Serves the prerendered pages and handles `POST /api/contact` |

`/`, `/en` and `/sitemap.xml` are prerendered at build time (`nitro.prerender.routes`),
so Nitro serves them as static files. Not an nginx-only site, because the form needs a
server. The public address is a constant (`SITE_URL` in `shared/site.ts`), so the build
takes no build args.

`traefik-public` only: the app uses neither MySQL nor Redis (rate limiting and duplicate
suppression are in-process `Map`s). Only the logs directory is mounted: nothing else
writes to disk. It needs **outbound SMTP to smtp.gmail.com:465** (nodemailer
`service: 'gmail'`).

## Required .env

```
GMAIL_USER=<gmail address that sends the inquiries>
GMAIL_APP_PASSWORD=<16-char Google app password; spaces are stripped>
CONTACT_TO=<the inbox that receives every inquiry>
SITE_ORIGIN=https://phnx-solution.com
```

All read from `process.env` per request, so a change needs `docker compose up -d`
(recreate), not a rebuild. `NODE_ENV` comes from compose. Compose refuses to start
without the file, so it must exist before the first deploy.

Traps:

- **A missing or invalid Gmail value doesn't fail the boot.** The container starts
  healthy and the form returns 503 (`unavailable`), and the page tells the visitor to
  write by email or Viber. The addresses must also look like email addresses, or they
  count as missing.
- SMTP failures **are** logged (`[contact] send failed: <reason>`) and return 502.
  Prove delivery with a real submission after the first deploy.
- `SITE_ORIGIN` is one of the accepted `Origin` values. The request's own `Host` is also
  accepted, so a wrong value doesn't break the form behind Traefik.

## First boot

```bash
# Chown by number: the image runs as `node` = uid 1000; deploy is 1001.
mkdir -p /opt/volumes/apps/phnx-solution/logs
sudo chown -R 1000:1000 /opt/volumes/apps/phnx-solution/logs
```

DNS and TLS: proxied `@` and `www` records of the `phnx-solution.com` zone, both
covered by the default `origin.pem`. Traefik answers `www` with a 301 to the apex,
path and query kept.

`phnx.rs` is its own Cloudflare zone that only redirects: proxied A records for `@` and
`www` to the VPS, SSL Full (strict), and an Origin Certificate for `phnx.rs` and
`*.phnx.rs` saved as `traefik/certs/phnx.pem` and `phnx-key.pem` (listed in
`traefik/dynamic/tls.yml`). Traefik answers both hosts with a 301 to
`https://phnx-solution.com`, path and query kept.

## Backups

This app is intentionally excluded from app backups at the user's request. Its
deployment remains in the infrastructure repository. Keep it out of the `apps`
mapping in both `backups/config.example.json` and the active VPS backup configuration
unless the user changes this decision. Rebuilding means redeploying the image and
rewriting `.env` (the Gmail app password lives in the sender account's Google settings).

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
  (`DOCKER-USER` ipset).
- Node 24 (`node:24-alpine`). Nuxt 4 needs `^22.22.3`, `^24.15` or `26+`. No build tools
  in the image: nothing compiles.
- Memory: ~28 MiB after 400 page, 100 asset and 100 API requests plus a 20-way burst
  (cgroup peak 37 MiB); limit 128M. Measured without Gmail credentials, so the SMTP send
  itself is not in that figure.

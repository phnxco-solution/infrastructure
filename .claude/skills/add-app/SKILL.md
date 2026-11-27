---
name: add-app
description: Onboard a new website/app onto the shared Hostinger VPS — detect what the app needs, scaffold Docker and deployment files, register its backup coverage, verify locally, and hand back deployment steps. Use when adding a new app/project/website/service to the infrastructure, deploying an existing repo to the VPS for the first time, wiring an app into Traefik/MySQL/Redis, or invoking /add-app or $add-app.
---

# Add an app to the shared VPS

Onboarding is not scaffolding. Copying template files is the easy part; the work is
**finding out what this particular app needs** and **proving the stack runs before it
reaches the VPS**. The files in `templates/` are sources, not a plan.

## Two repos

Work spans two repos and it is easy to run a command in the wrong one:

- **the infra repo** — holds `apps/`, `templates/`, `backups/`, and `CLAUDE.md`.
  Resolve it from the session's repository or a supplied path, and read its agent
  instructions. The installed skill may live outside this repo; do not infer the
  infra path from the skill's location.
- **the app repo** — somewhere else entirely, e.g. `~/Projects/www/clients/<app>` or
  `~/Projects/www/personal/<app>`.

Phase 0's checks run **in the app repo**. Phase 3 writes to the **infra repo**. Phase 4
builds from the app repo but mounts files out of the infra repo. Use absolute paths
rather than leaning on cwd, and `cd` explicitly in each Bash call — working directory
persists between calls and drifts.

Never assume the app repo's directory name is the app name: `~/…/personal/phnx-solution`
is an unrelated workspace, while the deployed `phnx-solution` app builds from
`phnx-solution-coming-soon`. Match the repo to `image:` in `apps/<name>/docker-compose.yml`.

## Arguments

Anything given is a head start, not a spec — verify each against the repo, and ask for
what's missing. Accepted in any order:

- **a path** → the app repo (`~/Projects/www/clients/foo`)
- **a hostname** → the production domain (`foo.phnx-solution.com`)
- **a bare name** → the app name; find the repo before assuming a path

With no arguments, ask for the repo path first — everything in Phase 0 needs it.
Derive the app name from the repo directory and confirm it: it becomes the compose
project name, the image name, the Traefik router and the volume path, and it is
painful to change later.

## Four rules

1. **Detect, don't assume.** Every claim about the app (needs a worker, needs intl,
   builds with Node alone) must come from a command whose output was actually seen. The
   template is a hypothesis, not evidence.
2. **Verify by running it.** A green build proves almost nothing — see
   `references/verify.md`. Do not commit before the stack serves a real page locally.
3. **Never commit a secret.** `.env` lives on the VPS only. A value needed at image
   build time is a build arg, not a baked file.
4. **Make the backup decision explicit.** Add each new project to backups as part of
   onboarding. If coverage is unclear or an exclusion is proposed, ask the user and
   record the answer; never silently omit a project. Respect existing exclusions:
   `phnx-solution` remains deployed but is intentionally excluded from app backups.

## Claim the name, and check it isn't already done

Both checks are cheap, and skipping either can **remove a running production app**. Every
app's `docker/deploy.sh` runs `docker compose up -d --remove-orphans`, and Compose scopes
orphans by the `name:` label, **not the directory** — so a second project sharing a name
stops and removes the first one's containers, from a deploy that reports green.

**Is this already onboarded?**

```bash
ls apps/<name>/ 2>/dev/null
ls <app-repo>/docker/ <app-repo>/docker/deploy.sh <app-repo>/.github/workflows/deploy.yml 2>/dev/null
```

Anything present → this is an **edit, not a scaffold**. Diff the live file against what
you'd generate, change only what was asked, skip the CLAUDE.md row. **Never regenerate
`apps/<name>/docker-compose.yml` from the template**: the live one carries hand-tuned
services the template has never heard of (`unimaginable`'s `content-worker` with
`--timeout=1500` and `stop_grace_period: 1530s`). Dropping a service from that file isn't
a diff the user can review away — the next deploy's `--remove-orphans` kills the running
container, mid-job.

**Is the name free?** It's four namespaces at once, none checked for you:

```bash
NAME=<name>
grep -l "^name: $NAME$" apps/*/docker-compose.yml                          # compose project
grep -rn "routers\.$NAME\.\|services\.$NAME\." apps/*/docker-compose.yml   # Traefik router/service
ls -d apps/$NAME 2>/dev/null                                               # infra dir
```

Any hit → **stop and ask for a different name.** Never append a suffix silently. Two
containers publishing the same `traefik.http.services.<name>` become two servers of one
load balancer, and requests for one host get answered by the other app.

## Phase 0 — Detect

Read `references/detect.md` and run every check. Report a short findings table before
touching anything: stack, services needed, PHP extensions, build-time env, health path,
and any template assumption this app breaks.

Do not skip checks because the app "looks standard".

## Phase 1 — Ask

Ask **only** what detection cannot answer. Use the available question tool or a concise
message, batching related questions when useful.
Typical: the production domain; SSR yes/no when the framework supports it but it costs
RAM; memory limits when the box is tight; the backup decision when coverage is unclear
or exclusion is requested. Never ask what a repository search can answer.

Check RAM headroom before proposing an optional service — the VPS is 4GB and committed
limits already sit near it. `docker stats` on the VPS is the only real number; compose
limits are ceilings, not usage.

## Phase 2 — Scaffold the app repo

Read the stack reference: `references/laravel.md`, `references/nuxt.md`, or
`references/spa.md`. Copy from `templates/<stack>/` and **customise against Phase 0** —
drop services the app doesn't need, trim extensions it doesn't use, fix the frontend
stage if its build needs PHP.

Confirm the app's default branch matches the deploy workflow trigger (`master` vs `main`).

Every app gets the full pipeline from `references/ci.md`: `ci.yml`, `deploy.yml`,
`dependabot.yml`, `docker/smoke-test.sh` + `smoke-test.yml` and the rolling-back
`docker/deploy.sh`. Customise the checks to the tools the app actually has and the smoke
test to what it must do; never drop the audit, the smoke test, the rollback or the pins.
An app that already has its own CI keeps it: merge these practices in, don't clobber it.

## Phase 3 — Scaffold the infrastructure

- `apps/<name>/docker-compose.yml` — production compose
- `apps/<name>/README.md` — per-app doc; shape in `references/handoff.md`
- `CLAUDE.md` — add the row to Current Apps, using the real host from the Traefik rule
- `backups/config.example.json` — register the app and its storage owner/database
  mapping. Read `references/backups.md` for required runtime configuration and proof.
  Record an explicit user-approved exclusion instead when applicable.

**TLS — count the labels in the host.** A wildcard matches exactly one label. So
`app.phnx-solution.com` rides the default `origin.pem` and needs nothing, but
`api.app.phnx-solution.com` is **two** labels deep, outside both Cloudflare's Universal
SSL and the origin cert, and serves a 526.

This repo already hit it — commit `2a06db0`, *"flatten host to
unimaginable-api.phnx-solution.com for Universal SSL coverage"*. **Flatten the host to a
single label** (`app-api.phnx-solution.com`) rather than issuing a cert. Say so in Phase 1
if the domain the user asks for is multi-label; it's much cheaper to agree the hostname
before anything is built.

A separate zone (`megacatering.rs`) generally needs its own origin cert plus an entry in
`traefik/dynamic/tls.yml`. Not always, though: `unimaginable.rs` runs with `tls=true` and
no entry, which works only if that zone's Cloudflare SSL mode is Full rather than Full
(strict) — the edge then doesn't validate the origin cert. Check the zone's mode instead
of assuming either way.

## Phase 4 — Verify (mandatory, before any commit)

Follow `references/verify.md` in full. Build every target, run the stack, curl a real
page, run the probes, then run the app's own `docker/smoke-test.sh` against the images you
built and prove it fails on a broken one (`references/ci.md`). Report what was observed,
not what was expected.

If verification is genuinely impossible (no Docker), say so plainly and stop. Never
commit unverified work and describe it as done.

## Phase 5 — Commit

Both repos, separately. Re-run `git status` and stage **only your own files by path** —
never `git add -A`. The user often has WIP in flight, and it may have changed since
Phase 0.

That guidance is necessary but **not sufficient**: `git add <path>` stages a whole file,
and this skill edits files a user may be sitting in (`bootstrap/app.php`,
`config/inertia.php`, `resources/js/app.ts`). Compare against the `git status --short`
taken in Phase 0 — if a file you edited was **already dirty then**, staging it commits
their work under your message. Stop and ask; offer `git add -p` and let them choose.

Match each repo's commit style (`git log`). Do not push: pushing the app repo triggers a
deploy, and the Phase 6 VPS prep hasn't happened yet.

## Phase 6 — Hand off

Read `references/handoff.md`. Produce, in this order:

1. **Absolute musts** — the ordered list only the user can do (infra push, VPS prep,
   DNS). Infra must be pushed and pulled *before* the app is pushed, or the deploy step
   dies on a missing `apps/<name>` directory.
2. **Secrets** — offer to run the `gh secret set` commands. Always pipe the SSH key from
   its file (`< ~/.ssh/key`); a mangled trailing newline is the most common deploy
   failure and produces a bare `ssh: handshake failed`.
3. **The `.env`** — the full file, with the silent-default traps called out
   (`references/env-contract.md`, Laravel-specific: its defaults are all
   production-wrong). Getting `DB_CONNECTION` wrong looks like a *successful* deploy.
   For Node apps the equivalent split is runtime `NUXT_*` vs build-time `VITE_*` —
   `references/nuxt.md`.
4. **The check that proves it** — stack-specific:
   - **Laravel**: `docker compose exec -T app php artisan about` — environment,
     database, cache, queue and session drivers in one shot.
   - **Nuxt/SPA**: the service is `web`, and there is no artisan.
     Check the required non-secret runtime settings by name, plus
     `curl -sI https://<domain>`; do not dump the full environment, which contains
     credentials. Anything baked at build time can only be confirmed by
     reading the built output or the page itself.
   - **Always**: `docker compose ps` — all healthy, nothing restarting. A restart loop
     is the loudest signal you have.
5. **Backup coverage** — included or explicitly excluded, with the template change,
   VPS configuration step, and preflight/first-upload result or exact remaining
   command. A template edit alone does not configure the running backup service.

## Reference map

All `references/` and `scripts/` paths are relative to the loaded skill's own directory,
whether it is the repo's `.claude/skills/add-app/` or an installed Codex copy. Paths
starting with `<infra>/` refer to the separately resolved infrastructure repo.

| File | Read when |
|---|---|
| `references/detect.md` | Phase 0, always |
| `references/laravel.md` | Laravel/Inertia apps; file→destination map, placeholders, the Inertia SSR contract |
| `references/nuxt.md` | Nuxt SSR apps |
| `references/spa.md` | Static / Vite SPA apps |
| `references/ci.md` | Phase 2 and Phase 4, every app: the pipeline, the smoke test, the rollback |
| `references/verify.md` | Phase 4, always |
| `references/env-contract.md` | Phase 6, and whenever a deploy "succeeds" but behaves wrong |
| `references/handoff.md` | Phase 6, always |
| `references/backups.md` | Phase 3 and Phase 6, every new app |
| `scripts/probe-proxy.php` | Phase 4, any Laravel app — proves proxy and signed-URL behaviour. Run it, don't read it. |
| `<infra>/templates/<stack>/README.md` | Phase 2 — the per-stack file list and what to customise |

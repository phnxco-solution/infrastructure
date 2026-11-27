# CI and release pipeline

Every app gets the same pipeline, the one `synapse` and `unimaginable-backend` run. The
templates carry it (`templates/<stack>/.github/` and `docker/`). This file says why each
piece is there, so a customisation never drops one quietly.

```
pull request  → ci.yml: audit, the app's own checks, build
push to main  → deploy.yml: checks (ci.yml) → build with load → smoke test → push :<sha>
                → docker/deploy.sh on the VPS → tag :latest
```

## Files

| App repo file | Placeholders | Customise |
|---|---|---|
| `.github/workflows/ci.yml` | none | One step per check the app has; Node and PHP versions as in its Dockerfile |
| `.github/workflows/deploy.yml` | `{{APP_NAME}}` | Branch (`main` or `master`), one build step per image, smoke-test arguments |
| `.github/dependabot.yml` | none | Nothing |
| `docker/smoke-test.sh` | `{{APP_DOMAIN}}` (Laravel) | What this app must do beyond its first page |
| `docker/smoke-test.yml` | `{{APP_NAME}}`, `{{APP_DOMAIN}}` (Laravel) | The services and env the app boots with |
| `docker/deploy.sh` | `{{APP_NAME}}`, `{{APP_DOMAIN}}` | Services, migration step, the path the Traefik check requests |

## The rules

| Practice | Why |
|---|---|
| `deploy.yml` runs `ci.yml` through `workflow_call` and `build-and-push` needs it | A release can't skip a check, and pull requests run the same list. |
| Every action pinned to a full commit SHA, version in a comment | A tag can be moved to other code; a SHA can't. Copy the SHAs from the template, and check a new one with `gh api repos/<owner>/<action>/commits/<tag> --jq .sha`. |
| `.github/dependabot.yml`: github-actions, monthly, grouped, 7-day cooldown | Keeps the pins current in one pull request, never with a release younger than a week. |
| `permissions: {}` at the top of `deploy.yml`; each job asks for what it uses | The token for the SSH step can't write packages, and so on. |
| `persist-credentials: false` on every checkout | No job leaves a git token on disk. |
| `runs-on: ubuntu-24.04` and `timeout-minutes` on every job | No silent runner upgrade; a hung step fails instead of burning six hours. Size the deploy timeout to the slowest real step, such as a worker's `stop_grace_period`. |
| Deploy concurrency `deploy-production`, `cancel-in-progress: false` | Releases queue instead of overlapping, so migrations never race and none is cut off halfway. CI cancels only a superseded pull request run. |
| `npm audit --omit=dev --audit-level=high`, `composer audit --locked` | A known vulnerability in a runtime dependency blocks the release. It really does: `unimaginable-backend`'s release on 2026-11-27 stopped at "Audit dependencies". Update the package; never drop or soften the step to get a deploy out. |
| Only the checks the app has | One step per script in `package.json` or `composer.json` (lint, typecheck, test, Pint, Larastan). Never add a tool just to fill a step. Laravel tests run on a MySQL 8.4 service, not sqlite. |
| Build with `load: true`, smoke-test, then push only `:<sha>` | A broken image never reaches the registry. The GHCR login comes after the smoke test. |
| `tag-latest` after `deploy` | `latest` in the registry is what production runs, so a fresh `docker compose pull` on a new VPS never fetches a release that failed. The VPS tags its own `latest` from `:<sha>` during the deploy. |
| `docker/deploy.sh` rolls back | It records the running image IDs first. Any failure retags them `latest` and restarts the services, so the site keeps serving the previous release. Migrations are not undone: keep every migration compatible with the release before it. |
| `docker/deploy.sh` checks through Traefik | `curl -k --resolve <host>:443:127.0.0.1 https://<host>/` after the switch proves the route, not just the container. A 404 there means the labels or the host are wrong, and the release rolls back. |

## The smoke test

`docker/smoke-test.sh <image(s)>` boots the fresh build with `docker/smoke-test.yml` the
way the VPS runs it, then tears it down, printing the logs when it fails. It must fail
unless:

- the health check passes, using the **same command** as `apps/<name>/docker-compose.yml`
  (Autoheal and `compose up --wait` both depend on it);
- the image runs unprivileged (Node and PHP images; stock nginx starts as root by design);
- the page answers and one of its built scripts loads;
- migrations run against MySQL 8.4 first, when the app has a database;
- each thing this app must do beyond its first page works: an API route, a second host, a
  file served from storage, the worker staying up. Add these per app; the template's lines
  are the floor.

Environment values in `smoke-test.yml` are harmless stand-ins, never real secrets. The
production env goes in the VPS `.env` only.

## Keep the lists in sync

A service exists in up to four places: `apps/<name>/docker-compose.yml`, the up lines and
the rollback in `docker/deploy.sh`, and `docker/smoke-test.yml`. Adding or dropping one
means editing all of them. A service missing from `deploy.sh` exits 1 under `set -e`
after the site is already switched, and the rollback then restarts the old release.

## Proving it (Phase 4)

```bash
docker/smoke-test.sh "$V-production"                       # the image you just built
printf 'FROM %s\nUSER root\n' "$V-production" | docker build -q -t "$V-root" -
docker/smoke-test.sh "$V-root"                             # must fail: "runs as root"
docker run --rm -v "$PWD:/repo:ro" -w /repo rhysd/actionlint:1.7.12 -color=false
docker run --rm -v "$PWD:/mnt:ro" koalaman/shellcheck:v0.11.0 docker/*.sh
```

actionlint needs the directory to be a git repository. Laravel takes the nginx image as a
second argument, as its `deploy.yml` passes it. The root check applies to Node and PHP
images only.

## Cost

Private repos spend GitHub Actions minutes, and each job is billed by the started minute,
so the four jobs cost at least four minutes per release. Don't split jobs for speed alone.

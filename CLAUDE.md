# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. `AGENTS.md` is a 1:1 copy of this file; always change both together.

## What this is

Runtime configuration and deploy logic for the three VMs of the thesis project (org `inzynierka-cdv`). The VMs, bucket, Pub/Sub, IAM and the files under `/etc/app/` come from the `infra` repo (Terraform); this repo decides **what runs on each VM**. Comments are in Polish without diacritics; keep that style.

```
deploy.sh                         # the only deploy entry point on a VM (run as root)
<vm>/compose.yaml                 # one compose project per VM: ingest, loader, api
api/nginx.conf, ingest/nginx.conf # nginx templates (${PUBLIC_HOST} is filled in by the nginx image)
ingest/crontab                    # schedule of ingest pulls (busybox crond, UTC); broken, see Known problems
nginx/reload-loop.sh              # nginx reloads every 6 h to pick up renewed certificates
.github/workflows/build-deploy.yml   # reusable: build image -> Artifact Registry -> deploy.sh over IAP SSH
.github/workflows/deploy-config.yml  # on push to main: git pull + deploy.sh on every VM
```

## How a deploy works

- The repo is cloned to `/opt/deploy` on every VM by the startup script from `infra`. `deploy.sh` reads `/etc/app/config.env` and runs `/opt/deploy/$VM_NAME/compose.yaml`.
- **App deploy (CI):** an app repo calls `build-deploy.yml` with `app` (image and compose service name), `vm` and optional `context` and `build_args` (they end up in the image, so never secrets). It builds `$GCP_REGISTRY/<app>:<git-sha>`, pushes it, and runs `sudo /opt/deploy/deploy.sh <app> <sha>` through `gcloud compute ssh --tunnel-through-iap`. Auth is Workload Identity Federation (org variables `GCP_PROJECT_ID`, `GCP_WIF_PROVIDER`, `GCP_CI_SA`, `GCP_REGISTRY`, `GCP_ZONE`).
- **Config deploy:** a push to `main` here (except `*.md`) runs `deploy-config.yml`: `git pull --ff-only` in `/opt/deploy` on each VM, then `deploy.sh` with no arguments. App deploys never `git pull`, so a config change reaches a VM only through this workflow or at boot (the startup script pulls too). There is no rollback here: a bad config is fixed by another push.
- **Bind-mounted files need a container restart:** `ingest/crontab`, both `nginx.conf` and `nginx/reload-loop.sh` are mounted as single files. After `git pull` a running container still sees the old file, and `docker compose up -d` does not recreate it, because `compose.yaml` did not change. After such a change run `sudo docker restart ingest-cron-1` (or `ingest-nginx-1`, `api-nginx-1`) on the VM. The nginx reload loop is not enough: templates are rendered only when the container starts.
- **Boot:** the startup script runs `deploy.sh` with no arguments, which starts everything with the tags in `tags.env` (and exits quietly when there are none yet).

`deploy.sh` details worth knowing before changing it:
- one deploy per VM at a time: `flock` on `/run/lock/app-deploy.lock` (GitHub `concurrency` only works within one repo);
- `compose()` always passes `--env-file` for `config.env`, `secrets.env` and `tags.env`. Running `docker compose` by hand on a VM without them fails on `${VAR:?}` interpolation, so use `docker logs <container>` for debugging;
- `<SERVICE>_TAG` in `tags.env` is written only by `deploy.sh` (`set_tag`); dashes in service names become underscores;
- `up -d --wait` waits (max 180 s) for **all** healthchecks in the project; on failure it prints `ps` and logs of the new version, then rolls back to the previous tag (only when deploying one service that already had a tag);
- `ensure_cert` (only for compose files with a `certbot` service and a `PUBLIC_HOST`): a self-signed placeholder first, so nginx can start, then Let's Encrypt HTTP-01 through nginx;
- `docker image prune -af` after each successful deploy (20 GB disks).

## Per VM

| VM | Services | Exposed | Secrets used |
|---|---|---|---|
| `ingest` | `ingest` (SQLite on a volume), `nginx`, `certbot`, `cron` | 80/443 | `INGEST_API_TOKEN` |
| `loader` | `postgres:18`, `loader` (runs `scripts.migrate` before uvicorn) | 8080 → container 8000 | `POSTGRES_PASSWORD` |
| `api` | `postgres:18`, `api`, `frontend`, `nginx`, `certbot` | 80/443 | `POSTGRES_PASSWORD`, `JWT_SECRET` |

- **vm-api routing (`api/nginx.conf`):** `/` → `frontend:3000`, `/api/` → `api:8080` with the `/api` prefix stripped. The frontend image is built with `NEXT_PUBLIC_API_URL=/api`, so the browser talks to one origin (no CORS). The backend reaches loader-api at `LOADER_API_URL` (default `http://vm-loader:8080`).
- **Coupling on vm-api:** `api` and `frontend` share one compose project, so the very first deploy of either needs a tag for both (`${FRONTEND_TAG:?}`, `${API_TAG:?}`), and `--wait` checks both. See `infra/TODO.md` P1 task 8.
- **Loader:** `EXTRACT_ENABLED: "true"` turns on Gemini extraction (each run costs money; set `"false"` and push to stop it without rebuilding the image). Commands come from Cloud Scheduler through `COMMANDS_SUBSCRIPTION` in `config.env`.
- **Schedules:** the pulls in `ingest/crontab` (`:00`, `:20`, `:40` at 0/6/12/18 UTC) are aligned with the loader commands in `infra` (`local.loader_commands`: `refresh_marts` at `:55` of the same hours, `extract_calls` 20 minutes later, at 1:15/7:15/13:15/19:15). Change both together.
- **Google login:** `GOOGLE_CLIENT_ID` comes from Terraform through `config.env`; empty means login with Google is off.

## Known problems

- **Scheduled pulls get 404.** `ingest/crontab` calls `POST /pull/{source}`, but ingest has no such route: `ef7be12` replaced it with `POST /pull`, and since `df47d0e` a single source is pulled with `POST /pull?source=<name>` (repeatable; or `all_sources=true`).
- **Missing sources.** Only `xlsx`, `portal` and `feng` are in the crontab. `call_page`, `call_document`, `govpl` and `sedia` (also `ted` and `bzp`) are enabled in ingest but not scheduled.
- The fix is planned in `loader-api/docs/plan-pobieranie-parsery-llm.md` (part A): the URLs, `call_page` and `call_document`, and the order of pulls and loader commands. It does not cover scheduling `govpl` and `sedia`. Remember the restart of `ingest-cron-1` (see above).

## Conventions

- Every `${VAR}` must come from `/etc/app/*.env`; fail loudly with `${VAR:?message}` for anything required, give optional ones a default (`${VAR:-...}`).
- The repo is public (the VMs clone it without credentials): no secrets in it.
- Every application and Postgres service has a `healthcheck` (nginx, certbot and cron have none; slim Python images have no curl: use `python -c "import urllib.request; ..."`). Every service has `restart: unless-stopped`, and the shared `x-logging` rotation.
- New `config.env` keys are added in `infra` first; this repo only consumes them.
- Postgres 18 volumes mount at `/var/lib/postgresql`, not `.../data`.

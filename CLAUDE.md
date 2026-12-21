# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. `AGENTS.md` is a 1:1 copy of this file; always change both together.

## What this is

Runtime configuration and deploy logic for the three VMs of the thesis project (org `inzynierka-cdv`). The VMs, bucket, Pub/Sub, IAM and the files under `/etc/app/` come from the `infra` repo (Terraform); this repo decides **what runs on each VM**. Comments are in Polish without diacritics; keep that style.

```
deploy.sh                         # the only deploy entry point on a VM (run as root)
<vm>/compose.yaml                 # one compose project per VM: ingest, loader, api
api/nginx.conf, ingest/nginx.conf # nginx templates (${PUBLIC_HOST} is filled in by the nginx image)
api/pgadmin-servers.json          # servers pgAdmin imports on its first start (api + loader, role pgreader)
ingest/crontab                    # schedule of ingest pulls (busybox crond, UTC)
nginx/reload-loop.sh              # nginx reloads every 6 h to pick up renewed certificates
.github/workflows/build-deploy.yml   # reusable: build image -> Artifact Registry -> deploy.sh over IAP SSH
.github/workflows/deploy-config.yml  # on push to main: git pull + deploy.sh on every VM
```

## How a deploy works

- The repo is cloned to `/opt/deploy` on every VM by the startup script from `infra`. `deploy.sh` reads `/etc/app/config.env` and runs `/opt/deploy/$VM_NAME/compose.yaml`.
- **App deploy (CI):** an app repo calls `build-deploy.yml` with `app` (image and compose service name), `vm` and optional `context` and `build_args` (they end up in the image, so never secrets). It builds `$GCP_REGISTRY/<app>:<git-sha>`, pushes it, and runs `sudo /opt/deploy/deploy.sh <app> <sha>` through `gcloud compute ssh --tunnel-through-iap`. Auth is Workload Identity Federation (org variables `GCP_PROJECT_ID`, `GCP_WIF_PROVIDER`, `GCP_CI_SA`, `GCP_REGISTRY`, `GCP_ZONE`).
- **Config deploy:** a push to `main` here (except `*.md`) runs `deploy-config.yml`: `git pull --ff-only` in `/opt/deploy` on each VM, then `deploy.sh` with no arguments. App deploys never `git pull`, so a config change reaches a VM only through this workflow or at boot (the startup script pulls too). There is no rollback here: a bad config is fixed by another push.
- On vm-ingest, deploy.sh exports CRONTAB_SHA from the checked-out file. A change to the Compose label recreates cron and refreshes the single-file mount. For the nginx templates and reload loop a change still requires a container restart.
- **Boot:** the startup script runs `deploy.sh` with no arguments, which starts everything with the tags in `tags.env` (and exits quietly when there are none yet).

`deploy.sh` details worth knowing before changing it:
- one deploy per VM at a time: `flock` on `/run/lock/app-deploy.lock` (GitHub `concurrency` only works within one repo);
- `compose()` always passes `--env-file` for `config.env`, `secrets.env` and `tags.env`. Running `docker compose` by hand on a VM without them fails on `${VAR:?}` interpolation, so use `docker logs <container>` for debugging;
- `<SERVICE>_TAG` in `tags.env` is written only by `deploy.sh` (`set_tag`); dashes in service names become underscores;
- `up -d --wait` waits (max 180 s) for **all** healthchecks in the project; on failure it prints `ps` and logs of the new version, then rolls back to the previous tag (only when deploying one service that already had a tag);
- `ensure_db_reader` (compose files with a `postgres` service and `PG_READER_PASSWORD` in `secrets.env`; otherwise a silent no-op): after a successful `up --wait` it creates or syncs the read-only role `pgreader` (`pg_read_all_data`, `default_transaction_read_only = on`). Idempotent, so every deploy re-syncs the password from Secret Manager; a failure only logs. The password goes in through the environment and psql's `\set ... `printenv``, never through process arguments.
- `ensure_cert` (only for compose files with a `certbot` service and a `PUBLIC_HOST`): a self-signed placeholder first, so nginx can start, then Let's Encrypt HTTP-01 through nginx;
- `docker image prune -af` after each successful deploy (20 GB disks).

## Per VM

| VM | Services | Exposed | Secrets used |
|---|---|---|---|
| `ingest` | `ingest` (SQLite on a volume), `nginx`, `certbot`, `cron` | 80/443 | `INGEST_API_TOKEN` |
| `loader` | `postgres:18`, `loader` (runs `scripts.migrate` before uvicorn) | 8080 → container 8000; Postgres 5432 only from tag `api` (firewall `allow-pg-api-to-loader`) | `POSTGRES_PASSWORD`, `PG_READER_PASSWORD` |
| `api` | `postgres:18`, `api`, `frontend`, `pgadmin`, `nginx`, `certbot` | 80/443 | `POSTGRES_PASSWORD`, `JWT_SECRET`, `PGADMIN_PASSWORD`, `PG_READER_PASSWORD` |

- **vm-api routing (`api/nginx.conf`):** `/` → `frontend:3000`, `/api/` → `api:8080` with the `/api` prefix stripped, `/pgadmin/` → `pgadmin:80` (pgAdmin learns its mount point from `X-Script-Name`; `proxy_set_header` in that location repeats the server-level ones, because a location that sets any header drops the inherited ones). The frontend image is built with `NEXT_PUBLIC_API_URL=/api`, so the browser talks to one origin (no CORS). The backend reaches loader-api at `LOADER_API_URL` (default `http://vm-loader:8080`).
- **pgAdmin (vm-api):** one instance for both databases, server mode with a login (`admin@inzynierka-cdv.pl`, password `PGADMIN_PASSWORD`), `pgreader` only. `pgadmin-servers.json` is read once (first start), so later edits need the `pgadmin-data` volume dropped, or the servers edited in the UI. The `pgreader` password is not stored in pgAdmin's server list: each user types it once and ticks "Save password". Both passwords come from Secret Manager through `infra` (`local.shared_secrets`).
- **Coupling on vm-api:** `api` and `frontend` share one compose project, so the very first deploy of either needs a tag for both (`${FRONTEND_TAG:?}`, `${API_TAG:?}`), and `--wait` checks both. See `infra/TODO.md` P1 task 8.
- **Loader:** `EXTRACT_ENABLED: "true"` turns on Gemini extraction (each run costs money; set `"false"` and push to stop it without rebuilding the image). `EXTRACT_CHAPTERS` defaults to true and takes precedence over `EXTRACT_COMPACT` (default false). The loader uses a separate cache for chapter extraction. Commands come from Cloud Scheduler through `COMMANDS_SUBSCRIPTION` in `config.env`.
- Keep the 6-hour UTC cycle aligned with infra/local.loader_commands. Lists at 00:00/20/40, pages at 01:10 and 02:10, documents at 03:10. The full sequence and rollout checks are in loader-api/docs/plan-pobieranie-parsery-llm.md.
- **Google login:** `GOOGLE_CLIENT_ID` comes from Terraform through `config.env`; empty means login with Google is off.

## Operations

- The scheduled sources are xlsx, portal, feng, call_page and call_document. Verify scheduled runs and actual durations on vm-ingest. The jobs run by time with no dependency checks.

## Conventions

- Except for derived CRONTAB_SHA, every `${VAR}` must come from `/etc/app/*.env`; fail loudly with `${VAR:?message}` for anything required, give optional ones a default (`${VAR:-...}`).
- The repo is public (the VMs clone it without credentials): no secrets in it.
- Every application and Postgres service has a `healthcheck` (nginx, certbot and cron have none; slim Python images have no curl: use `python -c "import urllib.request; ..."`). Every service has `restart: unless-stopped`, and the shared `x-logging` configuration.
- **Logging:** `x-logging` uses the `gcplogs` driver, so each container's stdout lands in Cloud Logging (needs the Logging API and `roles/logging.logWriter` on the VM's service account from `infra`; without them no container starts). `cache-max-size` / `cache-max-file` keep a local copy, so `docker logs` and the `compose logs` in `deploy.sh` still work. A new service without `logging: *logging` logs only on the VM. Changing the logging config recreates every container once.
- New `config.env` keys are added in `infra` first; this repo only consumes them.
- Postgres 18 volumes mount at `/var/lib/postgresql`, not `.../data`.

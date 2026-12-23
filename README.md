# n8n Self-Hosted Stack

[![CI](https://github.com/J-F3diV/n8n-self-hosted-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/J-F3diV/n8n-self-hosted-stack/actions/workflows/ci.yml)
[![n8n](https://img.shields.io/badge/n8n-2.50.7-EA4B71)](https://github.com/n8n-io/n8n/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Self-hosted **n8n** on one server, with **PostgreSQL**, HTTPS through **Caddy**, backups and a **monitor for stuck executions**. It helps you avoid untested backups, executions that hang unnoticed and manual certificate work.

Tested in CI: the full stack starts, a deliberately created stuck execution is found, and a deleted record comes back from a backup. This runs on pushes to main, on pull requests and weekly. See [What CI verifies](#what-ci-verifies) and [`tests/smoke.sh`](tests/smoke.sh).

```mermaid
flowchart LR
    U[Browser / webhooks] -->|HTTPS 443| C[Caddy<br/>auto TLS, headers]
    C -->|/metrics blocked| X((404))
    C --> N[n8n]
    N --> P[(PostgreSQL)]
    B[backup.sh] -. pg_dump .-> P
    B -. data dir .-> N
    M[check-stuck-executions.sh] -. health .-> N
    M -. health + SQL .-> P
    M -. optional alert .-> W[Slack / Discord webhook]
```

## Why this exists

The default `docker run` setup works fine for a demo. In production you can run into these problems:

| Problem | What this stack does |
|---|---|
| n8n uses SQLite by default | PostgreSQL instead; execution pruning limits are visible in `.env` (14 days / 10k rows, same as the n8n defaults) |
| Manual certificates, mixed-content webhooks | Caddy with automatic HTTPS; `WEBHOOK_URL`, `N8N_PROXY_HOPS` set correctly |
| Lost encryption key → credentials can't be decrypted | Key generated once in `.env`; `init-env.sh` and Quick start remind you to save it separately |
| Backups nobody ever tested | `pg_dump` is verified with `pg_restore --list`; CI deletes one test record and restores it from a backup |
| Executions stuck in "running" after a crash or OOM | `check-stuck-executions.sh` finds them in the DB and can send an alert to a webhook |
| `/metrics` reachable from the internet | Blocked in Caddy, available on the internal network for Prometheus |
| Surprise breaking upgrades | n8n pinned to an exact version; PostgreSQL and Caddy use the 17 and 2.11 image tags, so they still get smaller updates; weekly CI run |

## Quick start

Requirements: a Linux server with Docker Engine + Compose v2, Git, Bash, OpenSSL, ports 80/443 open, and a DNS record for your domain pointing to the server. `curl` and Python 3 are needed only for webhook alerts (without Python 3, a shortened message is sent).

```sh
git clone https://github.com/J-F3diV/n8n-self-hosted-stack.git
cd n8n-self-hosted-stack
./scripts/init-env.sh n8n.your-domain.com   # creates .env with strong secrets
docker compose up -d --wait
```

Open `https://n8n.your-domain.com` and create the owner account.

> **Save `N8N_ENCRYPTION_KEY` from `.env` in your password manager now.** Without it, a restored database won't be able to decrypt any stored credentials.

To try it locally, run `./scripts/init-env.sh localhost`. Caddy then uses its internal CA, so your browser will show a certificate warning.

## Operations

### Backups

```sh
./scripts/backup.sh
```

This writes to `./backups/`:
- `n8n-db-<ts>.dump`: PostgreSQL custom-format dump, checked after it's written;
- `n8n-data-<ts>.tar.gz`: the n8n data directory (config, binary data);
- `n8n-<ts>.SHA256SUMS`: checksums.

**Keep the data archive private.** n8n stores a copy of the encryption key in its data directory, so the archive contains it too.

Backups older than `BACKUP_RETENTION_DAYS` (default 14) are removed. Copy `./backups` off the server, e.g. with restic, rclone or your provider's snapshots.

Restore (**replaces the current database**):

```sh
./scripts/restore.sh --yes backups/n8n-db-<ts>.dump backups/n8n-data-<ts>.tar.gz
```

n8n is stopped during the restore; replace `<ts>` with the timestamp from the backup file name.

### Monitoring stuck executions

```sh
./scripts/check-stuck-executions.sh        # threshold from STUCK_AFTER_MINUTES (default 60)
./scripts/check-stuck-executions.sh 15     # custom threshold in minutes
```

It checks the health of the n8n and PostgreSQL containers (not Caddy) and lists up to 20 of the oldest executions in `new`/`running` older than the threshold. Exit codes: `0` healthy, `2` problems found, `1` check failed (even if other problems were found). The monitor prints the report and, if `ALERT_WEBHOOK_URL` is set, sends it to the webhook (Slack/Discord/Mattermost-compatible). A failed webhook does not change the exit code.

> Note: `new` executions can also be waiting legitimately behind `N8N_CONCURRENCY_PRODUCTION_LIMIT`. Set the threshold above your longest expected queue time.

### Cron example

```cron
# daily backup at 03:15, health check every 10 minutes
15 3 * * *  cd /opt/n8n-self-hosted-stack && mkdir -p backups && ./scripts/backup.sh >> backups/backup.log 2>&1
*/10 * * * * cd /opt/n8n-self-hosted-stack && ./scripts/check-stuck-executions.sh > /dev/null
```

The monitor runs on the host, outside n8n, so it keeps working even when n8n itself is down. If Docker or PostgreSQL is unavailable, the report includes the failed check and any other problems found. The cron line discards its stdout, so the report reaches you only if `ALERT_WEBHOOK_URL` is set.

### Upgrades

1. `./scripts/backup.sh`
2. Read the [n8n release notes](https://github.com/n8n-io/n8n/releases) between your version and the target.
3. Change `N8N_VERSION` in `.env`, then `docker compose pull n8n && docker compose up -d --wait`.
4. If something breaks: set the old version back and restore the backup made in step 1. Database migrations are not reversible by downgrading alone.

## What CI verifies

[`tests/monitor.test.sh`](tests/monitor.test.sh) checks monitor reports, exit codes, webhook delivery and the backup cron command without Docker or network access.

On every push to main, on pull requests, and once a week, [`tests/smoke.sh`](tests/smoke.sh) runs on a clean GitHub runner and checks:

- the full stack starts and becomes healthy (`docker compose up --wait`);
- n8n answers through Caddy over HTTPS, and the editor's HTML page is served;
- `/metrics` returns 404 from outside;
- the monitor passes on a fresh stack and **detects a synthetic stuck execution** (exit code 2, execution listed);
- stopping PostgreSQL makes the monitor exit with code 1 and send an alert to a local webhook;
- a backup is created, one test record is deleted, and **restore brings it back**, with n8n healthy afterwards.

Scripts are linted with `shellcheck`, and the compose file is validated.

Not covered: queue mode (Redis + workers), external task runners, multi-node HA, upgrades between n8n versions, public certificate issuance, delivery to a real Slack/Discord. This stack is meant for single-server installs.

## Configuration reference

The main settings live in `.env` (see [`.env.example`](.env.example)). Ports and headers are set in `docker-compose.yml` and `Caddyfile`.

| Variable | Default | Purpose |
|---|---|---|
| `DOMAIN` | `n8n.example.com` | Public hostname; `init-env.sh` replaces it with its argument |
| `N8N_VERSION` / `POSTGRES_VERSION` / `CADDY_VERSION` | `2.50.7` / `17` / `2.11` | Image versions |
| `POSTGRES_USER` / `POSTGRES_DB` / `POSTGRES_PASSWORD` | `n8n` / `n8n` / generated | Database access |
| `TIMEZONE` | `Europe/Berlin` | Schedule trigger timezone |
| `N8N_ENCRYPTION_KEY` | generated | Credential encryption |
| `EXECUTIONS_DATA_MAX_AGE` | `336` h | Prune executions older than this |
| `EXECUTIONS_DATA_PRUNE_MAX_COUNT` | `10000` | Max stored executions |
| `BACKUP_DIR` / `BACKUP_RETENTION_DAYS` | `./backups` / `14` | Backups |
| `STUCK_AFTER_MINUTES` / `ALERT_WEBHOOK_URL` | `60` / empty | Monitoring |

## About

Maintained by **Yevhen Fediv** ([WiQuall](https://wiquall.com)), who contributed a fix to n8n core for executions left without a final status ([#41148](https://github.com/n8n-io/n8n/pull/41148), combined by the n8n team with a related fix in [#41937](https://github.com/n8n-io/n8n/pull/41937), released in 2.46.0).

Need help with setup, migrating from SQLite or n8n Cloud, or debugging hanging executions? Contact me via [wiquall.com](https://wiquall.com) or [Upwork](https://www.upwork.com/freelancers/~019ea5dd5820389ed0).

## License

[MIT](LICENSE)

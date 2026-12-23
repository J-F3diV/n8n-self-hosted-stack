#!/usr/bin/env bash
# End-to-end smoke test of the whole stack on localhost.
# Boots Caddy + n8n + PostgreSQL, checks HTTPS and metrics exposure,
# the stuck-execution monitor, and a backup -> restore round trip.
# Used in CI; safe to run locally on a machine without anything on ports 80/443.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f .env ]] || ./scripts/init-env.sh localhost
set -a
# shellcheck disable=SC1091
. ./.env
set +a
[[ "$DOMAIN" == "localhost" ]] || fail "smoke test expects DOMAIN=localhost"

step "Starting stack"
docker compose up -d --wait --wait-timeout 300

step "HTTPS through Caddy"
code="$(curl -sk -o /dev/null -w '%{http_code}' --retry 10 --retry-delay 3 --retry-all-errors https://localhost/healthz)"
[[ "$code" == "200" ]] || fail "/healthz returned $code"
curl -sk https://localhost/ | grep -qi '<html' || fail "editor UI not served"

step "Metrics are not public"
code="$(curl -sk -o /dev/null -w '%{http_code}' https://localhost/metrics)"
[[ "$code" == "404" ]] || fail "/metrics returned $code, expected 404"

step "Monitor: healthy stack"
./scripts/check-stuck-executions.sh 1 || fail "monitor reported problems on a fresh stack"

step "Monitor: PostgreSQL unavailable"
(
  work="$(mktemp -d)"
  receiver=""
  stopped=0
  # Called by the EXIT trap below.
  # shellcheck disable=SC2329
  cleanup() {
    if [[ -n "$receiver" ]]; then
      kill "$receiver" 2>/dev/null || true
      wait "$receiver" 2>/dev/null || true
    fi
    rm -rf "$work"
    if [[ $stopped == 1 ]]; then
      docker compose up -d --wait --wait-timeout 300
    fi
  }
  trap cleanup EXIT
  python3 - "$work" <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json, sys

work = Path(sys.argv[1])
class Receiver(BaseHTTPRequestHandler):
    def do_POST(self):
        alert = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        (work / "alert").write_text(alert["text"])
        self.send_response(204)
        self.end_headers()

with HTTPServer(("127.0.0.1", 0), Receiver) as server:
    (work / "port").write_text(str(server.server_port))
    server.serve_forever()
PY
  receiver=$!
  for ((i=0; i<100; i++)); do
    [[ -s "$work/port" ]] && break
    sleep 0.1
  done
  [[ -s "$work/port" ]] || fail "webhook receiver did not start"

  # lib.sh reads .env, so override the URL only in a temporary copy.
  cp -R scripts .env "$work/"
  printf '\nALERT_WEBHOOK_URL=http://127.0.0.1:%s/\n' "$(cat "$work/port")" >> "$work/.env"
  stopped=1
  docker compose stop postgres
  rc=0
  COMPOSE_FILE="$PWD/docker-compose.yml" no_proxy=127.0.0.1 \
    "$work/scripts/check-stuck-executions.sh" 60 || rc=$?
  [[ $rc -eq 1 ]] || fail "monitor exit code $rc, expected 1"
  grep -q 'postgres: container not running' "$work/alert" || fail "missing PostgreSQL alert"
  grep -q 'Query failed' "$work/alert" || fail "missing query failure"
  docker compose up -d --wait --wait-timeout 300
  stopped=0
)

step "Monitor: detects a stuck execution"
# Import a real (empty, inactive) workflow via the n8n CLI so foreign keys hold,
# then add a synthetic execution that has been "running" for 3 hours.
docker compose exec -T n8n sh -c 'cat > /tmp/smoke-workflow.json' <<'JSON'
[{"id":"smoketest0000001","name":"smoke-test","active":false,"nodes":[],"connections":{},"settings":{}}]
JSON
docker compose exec -T n8n n8n import:workflow --input=/tmp/smoke-workflow.json
docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" <<'SQL'
INSERT INTO execution_entity (finished, mode, status, "createdAt", "startedAt", "workflowId")
VALUES (false, 'trigger', 'running', now() - interval '3 hours', now() - interval '3 hours', 'smoketest0000001');
SQL
set +e
out="$(./scripts/check-stuck-executions.sh 60)"
rc=$?
set -e
echo "$out"
[[ $rc -eq 2 ]] || fail "monitor exit code $rc, expected 2"
grep -q 'smoketest0000001' <<< "$out" || fail "monitor output does not list the stuck execution"

step "Backup"
db_dump="$(./scripts/backup.sh)"
[[ -s "$db_dump" ]] || fail "empty backup"
ls -l "${BACKUP_DIR:-./backups}"

step "Restore round trip"
docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c "DELETE FROM execution_entity WHERE \"workflowId\" = 'smoketest0000001';"
data_tar="${db_dump/n8n-db-/n8n-data-}"
data_tar="${data_tar%.dump}.tar.gz"
./scripts/restore.sh --yes "$db_dump" "$data_tar"
restored="$(docker compose exec -T postgres psql -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c "SELECT count(*) FROM execution_entity WHERE \"workflowId\" = 'smoketest0000001';")"
[[ "$restored" == "1" ]] || fail "restored row count is '$restored', expected 1"
code="$(curl -sk -o /dev/null -w '%{http_code}' --retry 10 --retry-delay 3 --retry-all-errors https://localhost/healthz)"
[[ "$code" == "200" ]] || fail "n8n unhealthy after restore ($code)"

printf '\nAll smoke tests passed.\n'

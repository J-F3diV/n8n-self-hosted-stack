#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cp -R scripts README.md .env.example "$work/"
cd "$work"
export PATH="$PWD/bin:$PATH"
export ALERT_LOG="$PWD/alerts"

cat > bin/docker <<'MOCK'
#!/usr/bin/env bash
set -eu
error() { echo "failure: $POSTGRES_PASSWORD" >&2; exit 1; }
[[ $CASE != daemon ]] || error
case "$1 $2" in
  'compose ps')
    if [[ $CASE != stopped || $4 != postgres ]]; then echo "$4"; fi ;;
  'inspect --format')
    if [[ $CASE == inspect && $4 == n8n ]]; then error; fi
    echo healthy ;;
  'compose exec')
    case $5 in
      psql)
        case $CASE in
          stopped|query|no_url|hook_error) error ;;
          stuck|hook_stuck) echo '42 | workflow-test | running | 2026-01-01 00:00 UTC' ;;
        esac ;;
      pg_dump) echo dump ;;
      pg_restore) grep -q dump ;;
      *) exit 99 ;;
    esac ;;
  'compose cp') mkdir "$4" ;;
  *) exit 99 ;;
esac
MOCK
cat > bin/curl <<'MOCK'
#!/usr/bin/env bash
set -eu
while [[ $# -gt 0 && $1 != -d ]]; do shift; done
printf '%s\n' "$2" >> "$ALERT_LOG"
[[ $3 == http://monitor.invalid && $CASE != hook_* ]]
MOCK
chmod +x bin/*
failed=0
result() {
  if [[ $1 == 0 ]]; then echo "PASS $2"; else echo "FAIL $2"; failed=1; fi
}

./scripts/init-env.sh localhost >/dev/null
rc=0
[[ -d backups && $(find backups -type d -perm 0700) == backups ]] || rc=1
result "$rc" init
if [[ -d backups ]]; then rmdir backups; fi
cron="$(sed -n 's|^15 3 .*cd /opt/n8n-self-hosted-stack && ||p' README.md)"
rc=0
if ! CASE=backup sh -c "$cron" || ! grep -q 'Done:' backups/backup.log; then rc=1; fi
result "$rc" cron

cp .env base.env
check() {
  export CASE="$1"
  cp base.env .env
  if [[ $CASE != no_url ]]; then echo 'ALERT_WEBHOOK_URL=http://monitor.invalid' >> .env; fi
  : > alerts
  local rc=0
  ./scripts/check-stuck-executions.sh 60 >report 2>&1 || rc=$?
  local status=0
  python3 - "$rc" "$@" <<'PY' || status=1
import json, pathlib, sys
actual, case, expected, count, *parts = sys.argv[1:]
read = lambda name: pathlib.Path(name).read_text()
alerts = read("alerts").splitlines()
report = read("report")
secret = next(s.split("=", 1)[1] for s in read(".env").splitlines()
              if s.startswith("POSTGRES_PASSWORD="))
ok = actual == expected and len(alerts) == int(count)
ok &= secret not in read("alerts")  # raw errors stay in the local output
ok &= ("failure:" in report) == (expected == "1")
ok &= not alerts or "(localhost)" in json.loads(alerts[0])["text"]
messages = [report]
for line in alerts:
    payload = json.loads(line)
    messages.extend([payload["text"], payload["content"]])
ok &= all(part in message for message in messages for part in parts)
ok &= ("WARNING: alert webhook failed" in report) == case.startswith("hook_")
if not ok:
    print(f"  exit={actual}, alerts={len(alerts)} (expected {expected}, {count}); check report and payload")
    sys.exit(1)
PY
  result "$status" "$CASE"
}
check healthy 0 0 'OK: containers healthy'
check stuck 2 1 '1 execution(s)' '42 | workflow-test | running'
check query 1 1 'Query failed'
check stopped 1 1 'postgres: container not running' 'Query failed'
check daemon 1 1 'Docker' 'Query failed'
check inspect 1 1 'n8n: Docker inspect failed'
check hook_error 1 1 'Query failed'
check hook_stuck 2 1 'workflow-test'
check no_url 1 0 'Query failed'
exit "$failed"

#!/usr/bin/env bash
set -u

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
reloader="$root/charts/p2p-host-sync/files/nydus-scheduler-reload"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() {
  echo "FAIL: nydus-scheduler-reload: $*" >&2
  exit 1
}

mkdir -p "$tmp/bin"
cat > "$tmp/bin/systemctl" <<'SYSTEMCTL'
#!/bin/sh
printf '%s\n' "$*" >> "${SYSTEMCTL_LOG:?}"
SYSTEMCTL
chmod 0755 "$tmp/bin/systemctl"

ips="$tmp/scheduler-ips"
config="$tmp/config.yaml"
marker="$tmp/mtls-enabled"
systemctl_log="$tmp/systemctl.log"

write_config() {
  cat > "$config" <<EOF
nydusd:
  config:
    backend:
      config:
        dragonfly:
          scheduler_endpoint: $1
EOF
}

reset_log() {
  : > "$systemctl_log"
}

restart_count() {
  grep -c 'restart nydus-snapshotter.service' "$systemctl_log" 2>/dev/null || true
}

run_reload() {
  SYSTEMCTL_LOG="$systemctl_log" \
  SCHEDULER_IPS_FILE="$ips" \
  MTLS_MARKER="$marker" \
  NYDUS_CONFIG="$config" \
  SYSTEMCTL="$tmp/bin/systemctl" \
    sh "$reloader" || fail "reloader exited nonzero"
}

assert_endpoint() {
  grep -Fq "scheduler_endpoint: $1" "$config" || fail "config does not contain scheduler_endpoint: $1"
}

# Empty config + IP list -> first endpoint and one restart.
printf '203.0.113.10,203.0.113.11\n' > "$ips"
write_config "''"
reset_log
run_reload
assert_endpoint 'http://203.0.113.10:8002'
[ "$(restart_count)" = 1 ] || fail "first run did not restart exactly once"

# Second run with the matching endpoint -> no restart.
reset_log
run_reload
[ "$(restart_count)" = 0 ] || fail "idempotent rerun restarted the snapshotter"

# Scheduler mTLS marker present and a stale endpoint -> clear once, restart once.
printf '203.0.113.10,203.0.113.11\n' > "$ips"
write_config 'http://203.0.113.99:8002'
printf '1\n' > "$marker"
reset_log
run_reload
assert_endpoint "''"
[ "$(restart_count)" = 1 ] || fail "mTLS marker did not clear the endpoint with one restart"
reset_log
run_reload
[ "$(restart_count)" = 0 ] || fail "mTLS marker restarted on an already-empty endpoint"
rm -f "$marker"

# Current second IP (quoted) is a valid candidate -> no restart.
printf '203.0.113.10,203.0.113.11\n' > "$ips"
write_config '"http://203.0.113.11:8002"'
reset_log
run_reload
assert_endpoint '"http://203.0.113.11:8002"'
[ "$(restart_count)" = 0 ] || fail "second-IP endpoint was rewritten"

# Unknown endpoint -> first IP and one restart.
printf '203.0.113.10,203.0.113.11\n' > "$ips"
write_config 'http://203.0.113.99:8002'
reset_log
run_reload
assert_endpoint 'http://203.0.113.10:8002'
[ "$(restart_count)" = 1 ] || fail "unknown endpoint did not restart exactly once"

# Explicit host:port entry is kept as-is.
printf '203.0.113.10:9000\n' > "$ips"
write_config "''"
reset_log
run_reload
assert_endpoint 'http://203.0.113.10:9000'
[ "$(restart_count)" = 1 ] || fail "host:port entry did not restart exactly once"

# Empty scheduler-ips -> no change, no restart.
: > "$ips"
write_config 'http://203.0.113.99:8002'
reset_log
run_reload
assert_endpoint 'http://203.0.113.99:8002'
[ "$(restart_count)" = 0 ] || fail "empty scheduler-ips triggered a restart"

# Missing scheduler-ips -> no change, no restart.
rm -f "$ips"
reset_log
run_reload
[ "$(restart_count)" = 0 ] || fail "missing scheduler-ips triggered a restart"

# Missing scheduler_endpoint line -> nonzero exit.
printf '203.0.113.10\n' > "$ips"
printf 'nydusd:\n  config: {}\n' > "$config"
reset_log
if SYSTEMCTL_LOG="$systemctl_log" SCHEDULER_IPS_FILE="$ips" NYDUS_CONFIG="$config" \
  SYSTEMCTL="$tmp/bin/systemctl" sh "$reloader" 2>/dev/null; then
  fail "missing scheduler_endpoint line did not fail"
fi

echo "nydus-scheduler-reload tests passed"

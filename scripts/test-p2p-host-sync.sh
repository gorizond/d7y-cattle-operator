#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
chart="$root/charts/p2p-host-sync"
values="$root/scripts/testdata/p2p-host-sync-operator-values.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

bash -n "$chart/files/nydus-updater" || fail "nydus-updater has a syntax error"
bash -n "$chart/files/nydus-scheduler-reload" || fail "nydus-scheduler-reload has a syntax error"
{
  sed -n "/^write_file .*nydus-updater.*<<'UPDATER'$/,/^UPDATER$/p" "$root/charts/p2p-static/files/p2p-install.sh" | sed '1d;$d'
} > "$tmp/embedded-updater"
cmp -s "$chart/files/nydus-updater" "$tmp/embedded-updater" \
  || fail "host-sync nydus-updater differs from the embedded v3 updater"

if grep -Eq 'v1\.5\.14|v2\.4\.5|v0\.16\.0|ba080e62|370ff792|1ad7b793|85925af7|24e4ceaa|136e9c64|dragonflyoss/(client|nydus)|containerd/nydus-snapshotter' "$chart/values.yaml"; then
  fail "p2p-host-sync values must not duplicate operator version/repo/checksum defaults"
fi

helm template p2p-host-sync "$chart" --namespace dragonfly-system --values "$values" \
  --set 'schedulerIPs[0]=203.0.113.10:8002' \
  > "$tmp/host-sync.yaml"
grep -q 'hostPID: true' "$tmp/host-sync.yaml" || fail "host-sync must use hostPID for nsenter"
grep -q 'nsenter -t 1 -m -u -i -n -p -- systemctl start nydus-updater.service' "$tmp/host-sync.yaml" \
  || fail "host-sync does not trigger nydus-updater via nsenter"
grep -q 'STATIC_URL=https://static.example.test' "$tmp/host-sync.yaml" || fail "versions.env misses STATIC_URL"
grep -q 'CLIENT_VERSION=v1.5.14' "$tmp/host-sync.yaml" || fail "versions.env misses client version"
grep -q 'NYDUS_VERSION=v3.0.0-rc.1-gorizond.1' "$tmp/host-sync.yaml" || fail "versions.env misses nydus version"
grep -q 'NYDUS_SNAPSHOTTER_VERSION=v3.0.0-rc.1-gorizond.1' "$tmp/host-sync.yaml" || fail "versions.env misses snapshotter version"
grep -q 'NYDUS_SNAPSHOTTER_BINARY_SHA256_AMD64=ff9b125ff4ee584d16a814d688ad93f833b3d7788bcd32ef06b5d0c937754992' "$tmp/host-sync.yaml" || fail "versions.env misses the verified amd64 snapshotter binary checksum"
grep -q 'nydus-updater: |-' "$tmp/host-sync.yaml" || fail "host-sync is missing the v3 nydus-updater ConfigMap key"
grep -q 'nydus-scheduler-reload: |-' "$tmp/host-sync.yaml" || fail "host-sync is missing the nydus-scheduler-reload ConfigMap key"
grep -q 'key: nydus-scheduler-reload' "$tmp/host-sync.yaml" || fail "host-sync daemonset does not mount nydus-scheduler-reload"
grep -q 'mtls-enabled: "false"' "$tmp/host-sync.yaml" || fail "host-sync ConfigMap is missing the mtls-enabled key"
grep -q 'key: mtls-enabled' "$tmp/host-sync.yaml" || fail "host-sync daemonset does not mount mtls-enabled"
if grep -q 'nydus-fs-select' "$tmp/host-sync.yaml"; then
  fail "host-sync must not ship nydus-fs-select"
fi
if grep -q 'p2p.2' "$tmp/host-sync.yaml"; then
  fail "host-sync still references p2p.2"
fi

awk '
  /^  sync\.sh: \|$/ { capture=1; next }
  capture && /^  [A-Za-z0-9_.-]+: / { capture=0 }
  capture && /^---$/ { capture=0 }
  capture { sub(/^    /, ""); print }
' "$tmp/host-sync.yaml" > "$tmp/sync.sh"
bash -n "$tmp/sync.sh" || fail "rendered sync.sh has a syntax error"
grep -q 'versions.env' "$tmp/sync.sh" || fail "sync.sh does not write versions.env"
grep -q 'updater.env' "$tmp/sync.sh" || fail "sync.sh does not write updater.env"
grep -q 'sync_file "$SRC_CONFIG/nydus-updater" "$HOST_BIN/nydus-updater"' "$tmp/sync.sh" \
  || fail "sync.sh does not install nydus-updater"
grep -q 'sync_file "$SRC_CONFIG/nydus-scheduler-reload" "$HOST_BIN/nydus-scheduler-reload" 0755' "$tmp/sync.sh" \
  || fail "sync.sh does not install nydus-scheduler-reload"
grep -q 'nsenter -t 1 -m -u -i -n -p -- /usr/local/bin/nydus-scheduler-reload' "$tmp/sync.sh" \
  || fail "sync.sh does not invoke nydus-scheduler-reload via nsenter"
grep -q '$HOST_DIR/mtls-enabled' "$tmp/sync.sh" || fail "sync.sh does not manage the mTLS marker"
grep -q 'SRC_CONFIG/mtls-enabled' "$tmp/sync.sh" || fail "sync.sh does not read the mtls-enabled key"
grep -q 'SRC_CONFIG/nydus-updater' "$tmp/sync.sh" || fail "sync.sh revision does not include nydus-updater"
if grep -q 'nydus-fs-select' "$tmp/sync.sh"; then
  fail "sync.sh must not reference nydus-fs-select"
fi
grep -q 'host-sync-revision' "$tmp/sync.sh" || fail "sync.sh lacks the trigger marker"
grep -q 'systemctl start nydus-updater.service' "$tmp/sync.sh" || fail "sync.sh lacks the updater trigger"

echo "p2p-host-sync render checks passed"

#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
chart="$root/charts/p2p-host-sync"
values="$root/scripts/testdata/p2p-host-sync-operator-values.yaml"
install="$root/pkg/machinebootstrap/assets/p2p-install.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

bash -n "$chart/files/nydus-updater" || fail "nydus-updater has a syntax error"
bash -n "$chart/files/nydus-fs-select.sh" || fail "nydus-fs-select.sh has a syntax error"
for flag in enable_index_detect enable_referrer_detect; do
  grep -q "^  ${flag} = true$" "$chart/files/nydus-fs-select.sh" \
    || fail "host-sync nydus-fs-select.sh does not set ${flag} = true"
  if grep -q "^  ${flag} = false$" "$chart/files/nydus-fs-select.sh"; then
    fail "host-sync ${flag} is hardcoded false"
  fi
done
cmp -s "$chart/files/nydus-fs-select.sh" "$root/pkg/machinebootstrap/assets/nydus-fs-select.sh" \
  || fail "host-sync nydus-fs-select.sh differs from the embedded asset"
{
  sed -n "/^write_file .*nydus-updater.*<<'UPDATER'$/,/^UPDATER$/p" "$install" | sed '1d;$d'
} > "$tmp/embedded-updater"
cmp -s "$chart/files/nydus-updater" "$tmp/embedded-updater" \
  || fail "host-sync nydus-updater differs from the embedded updater"
if grep -Eq 'v1\.5\.14|v2\.4\.7|v0\.16\.1|ba080e62|370ff792|45cc550c|72ba26c7|6e892564|28699adf|dragonflyoss/(client|nydus)|containerd/nydus-snapshotter' "$chart/values.yaml"; then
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
grep -q 'NYDUS_VERSION=v2.4.7' "$tmp/host-sync.yaml" || fail "versions.env misses nydus version"
grep -q 'NYDUS_SNAPSHOTTER_VERSION=v0.16.1' "$tmp/host-sync.yaml" || fail "versions.env misses snapshotter version"
grep -q 'NYDUS_SNAPSHOTTER_BINARY_SHA256_AMD64=d03b6b288e576fb5a65358b4f9b51ca8e867eeeb92d89a6c0f68659bf52cc7e6' "$tmp/host-sync.yaml" || fail "versions.env misses the verified amd64 snapshotter binary checksum"
grep -q 'NYDUS_SNAPSHOTTER_BINARY_SHA256_ARM64=768ce04ab57e0f29eab54155a915d58b6fe02e5b147f1c4dc80bbeaf9e58b65d' "$tmp/host-sync.yaml" || fail "versions.env misses the verified arm64 snapshotter binary checksum"
grep -q 'nydus-snapshotter' "$tmp/host-sync.yaml" || fail "updater does not carry snapshotter update"
grep -q 'nydus-updater: |-' "$tmp/host-sync.yaml" || fail "host-sync is missing the nydus-updater ConfigMap key"
grep -q 'nydus-fs-select.sh: |-' "$tmp/host-sync.yaml" || fail "host-sync is missing the nydus-fs-select.sh ConfigMap key"
for flag in enable_index_detect enable_referrer_detect; do
  grep -q "  ${flag} = true" "$tmp/host-sync.yaml" \
    || fail "rendered host-sync drops ${flag} = true"
done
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
grep -q 'sync_file "$SRC_CONFIG/nydus-fs-select.sh" "$HOST_BIN/nydus-fs-select" 0755' "$tmp/sync.sh" \
  || fail "sync.sh does not install nydus-fs-select"
grep -q 'SRC_CONFIG/nydus-updater' "$tmp/sync.sh" || fail "sync.sh revision does not include nydus-updater"
grep -q 'host-sync-revision' "$tmp/sync.sh" || fail "sync.sh lacks the trigger marker"
grep -q 'systemctl start nydus-updater.service' "$tmp/sync.sh" || fail "sync.sh lacks the updater trigger"

echo "p2p-host-sync render checks passed"

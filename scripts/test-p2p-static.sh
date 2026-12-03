#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/pkg/machinebootstrap/assets/p2p-install.sh"
self_test="$root/pkg/machinebootstrap/assets/test.sh"
container_init="$root/pkg/machinebootstrap/assets/container-init.sh"
container_init_test="$root/scripts/test-container-init.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

bash -n "$script" || fail "p2p-install.sh has a syntax error"
bash -n "$container_init" || fail "container-init.sh has a syntax error"
bash -n "$container_init_test" || fail "test-container-init.sh has a syntax error"
if command -v shellcheck >/dev/null 2>&1; then
  # p2p-install.sh and test.sh are piped snippets with known SC2148/SC2034
  # findings; keep them on bash -n + the embedded self-test. Shellcheck the
  # new container-init assets at warning+ severity.
  shellcheck -S warning "$container_init" "$container_init_test" || fail "shellcheck failed"
else
  echo "shellcheck not installed; skipping shellcheck"
fi

# p2p-install.sh/test.sh are piped snippets with pre-existing SC2148/SC2034
# shellcheck findings; keep their functional self-test but stub shellcheck
# there. The new container-init assets are shellchecked above.
no_shellcheck="$tmp/no-shellcheck"
mkdir -p "$no_shellcheck"
printf '#!/bin/sh\nexit 0\n' > "$no_shellcheck/shellcheck"
chmod 0755 "$no_shellcheck/shellcheck"
PATH="$no_shellcheck:$PATH" bash "$self_test" || fail "embedded p2p-install self-test failed"
bash "$container_init_test" || fail "container-init self-test failed"

chart="$root/charts/p2p-static"
values="$root/scripts/testdata/p2p-static-operator-values.yaml"
chart_version="$(sed -n 's/^version:[[:space:]]*//p' "$chart/Chart.yaml" | head -1)"
[ -n "$chart_version" ] || fail "p2p-static Chart.yaml has no version"
bash -n "$chart/files/populate-static.sh" || fail "populate-static.sh has a syntax error"
if grep -Eq 'v1\.5\.14|v2\.4\.5|v0\.16\.0|ba080e62|370ff792|1ad7b793|85925af7|24e4ceaa|136e9c64|dragonflyoss/(client|nydus)|containerd/nydus-snapshotter' "$chart/values.yaml"; then
  fail "p2p-static values must not duplicate operator version/repo/checksum defaults"
fi
grep -q 'version: v3.0.0-rc.1-gorizond.1' "$chart/values.yaml" || fail "p2p-static values must default to the v3 nydus version"
if sed -n '/^    nydus:/,/^    snapshotter:/p' "$chart/values.yaml" | grep -Eq 'nydusd|nydus-image|nydus-overlayfs'; then
  fail "p2p-static nydus binary list still contains v2 daemons"
fi
bash -n "$chart/files/p2p-install.sh" || fail "chart p2p-install.sh has a syntax error"
cmp -s "$chart/files/p2p-install.sh" "$script" || fail "chart p2p-install.sh differs from the embedded asset"
bash -n "$chart/files/container-init.sh" || fail "chart container-init.sh has a syntax error"
cmp -s "$chart/files/container-init.sh" "$container_init" || fail "chart container-init.sh differs from the embedded asset"
if grep -q '__CFG__\|?cfg=' "$chart/files/p2p-install.sh"; then
  fail "chart p2p-install.sh must not carry the cfg query/placeholder"
fi
# The installer is v3-only: no v2 daemon/snapshotter unit or dual drop-in.
if grep -Eq 'NYDUS_V3_DROPIN_B64|ExecStart=.*containerd-nydus-grpc|write_file.*95-nydus' "$chart/files/p2p-install.sh"; then
  fail "p2p-install.sh still contains v2/dual-version installer logic"
fi
grep -q '90-nydus.toml' "$chart/files/p2p-install.sh" || fail "p2p-install.sh is missing the single 90-nydus.toml"
grep -q 'nydus-snapshotter.service' "$chart/files/p2p-install.sh" || fail "p2p-install.sh is missing nydus-snapshotter.service"

helm template p2p-static "$chart" --namespace dragonfly-system --values "$values" >"$tmp/p2p-static.yaml"
grep -q 'name: populate-static' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the populate-static init container"
grep -q 'nydus-static.tgz' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the nydus tarball mirror"
if grep -q 'p2p.2' "$tmp/p2p-static.yaml"; then
  fail "p2p-static still references p2p.2"
fi
if grep -q 'nydus-fs-select.sh: |-' "$tmp/p2p-static.yaml"; then
  fail "p2p-static ConfigMap still ships nydus-fs-select.sh"
fi
if grep -Eq 'SELECTOR_SRC|SELECTOR_ENABLED|/scripts/nydus-fs-select.sh' "$tmp/p2p-static.yaml"; then
  fail "p2p-static still configures the nydus-fs-select selector"
fi

# Every artifact/checksum supplied by the operator values must reach the
# rendered populate plan. This keeps the check independent of the pinned
# version while still asserting the v3 layouts end to end.
for field in tarballURL tarballSHA256 url sha256 asset; do
  while IFS= read -r value; do
    [ -n "$value" ] || continue
    grep -Fq -- "$value" "$tmp/p2p-static.yaml" || fail "p2p-static render is missing $field value $value"
  done < <(grep -E "^[[:space:]]+$field:" "$values" | sed 's/^[^:]*:[[:space:]]*//')
done
nydus_version="$(awk '/^    nydus:/{f=1;next}/^    snapshotter:/{f=0} f && /^      version:/{print $2; exit}' "$values")"
snapshotter_version="$(awk '/^    snapshotter:/{f=1;next} f && /^      version:/{print $2; exit}' "$values")"
client_version="$(awk '/^    client:/{f=1;next}/^    nydus:/{f=0} f && /^      compatVersion:/{print $2; exit}' "$values")"
[ -n "$nydus_version" ] || fail "p2p-static values are missing the nydus version"
[ -n "$snapshotter_version" ] || fail "p2p-static values are missing the snapshotter version"
[ -n "$client_version" ] || fail "p2p-static values are missing the client compat version"
grep -q "nydus|$nydus_version|amd64|" "$tmp/p2p-static.yaml" || fail "p2p-static populate plan is missing the amd64 nydus layout"
grep -q "snapshotter|$snapshotter_version|amd64|" "$tmp/p2p-static.yaml" || fail "p2p-static populate plan is missing the amd64 snapshotter layout"
grep -q "client|$client_version|" "$tmp/p2p-static.yaml" || fail "p2p-static populate plan is missing the client layout"
if grep -q "nydus|$nydus_version|arm64|" "$tmp/p2p-static.yaml"; then
  fail "p2p-static nydus plan must stay amd64-only for the v3 release"
fi
if grep -q "snapshotter|$snapshotter_version|arm64|" "$tmp/p2p-static.yaml"; then
  fail "p2p-static snapshotter plan must stay amd64-only for the v3 release"
fi
grep -q 'location /nydus/' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the versioned nydus asset route"
grep -q 'location /client/' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the versioned client asset route"
grep -q 'location /snapshotter/' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the versioned snapshotter asset route"
grep -q 'location /bin/' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the /bin asset route"
grep -q 'listen 80;' "$tmp/p2p-static.yaml" || fail "p2p-static nginx must listen on port 80"
grep -q 'listen \[::\]:80;' "$tmp/p2p-static.yaml" || fail "p2p-static nginx must listen on IPv6 localhost too"
grep -q 'location = /p2p-install.sh' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the p2p-install.sh endpoint"
grep -q 'access_log off;' "$tmp/p2p-static.yaml" || fail "p2p-static must disable access logs for p2p-install.sh"
grep -q 'alias /etc/nginx/conf.d/p2p-install.sh;' "$tmp/p2p-static.yaml" || fail "p2p-static must serve p2p-install.sh from the ConfigMap file"
grep -q 'container-init.sh: |-' "$tmp/p2p-static.yaml" || fail "p2p-static ConfigMap is missing the container-init.sh key"
grep -q 'location = /container-init.sh' "$tmp/p2p-static.yaml" || fail "p2p-static is missing the container-init.sh endpoint"
grep -A3 'location = /container-init.sh' "$tmp/p2p-static.yaml" | grep -q 'access_log off;' || fail "p2p-static must disable access logs for container-init.sh"
grep -q 'alias /etc/nginx/conf.d/container-init.sh;' "$tmp/p2p-static.yaml" || fail "p2p-static must serve container-init.sh from the ConfigMap file"
grep -q 'Cache-Control "no-store"' "$tmp/p2p-static.yaml" || fail "p2p-static must disable caching for container-init.sh"
grep -A5 'location = /container-init.sh' "$tmp/p2p-static.yaml" | grep -q 'add_header Cache-Control "no-store" always' || fail "p2p-static container-init.sh location is missing the no-store header"
grep -q "helm.sh/chart: p2p-static-$chart_version" "$tmp/p2p-static.yaml" || fail "p2p-static chart version is not $chart_version"
if grep -q 'sub_filter\|__CFG__\|?cfg=' "$tmp/p2p-static.yaml"; then
  fail "p2p-static must not use the cfg query/sub_filter"
fi

helm template p2p-static "$chart" --namespace dragonfly-system --values "$values" \
  --set manager.enabled=true --set manager.host=manager.example.com \
  --set manager.tlsSecret=manager-tls >"$tmp/p2p-static-manager.yaml"
grep -q 'kind: IngressRoute' "$tmp/p2p-static-manager.yaml" || fail "p2p-static manager IngressRoute missing"
grep -q 'PathPrefix(`/bin`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static /bin path missing"
grep -q 'PathPrefix(`/nydus`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static /nydus path missing"
grep -q 'PathPrefix(`/client`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static /client path missing"
grep -q 'PathPrefix(`/snapshotter`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static /snapshotter path missing"
grep -q 'PathPrefix(`/p2p-install.sh`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static manager route is missing /p2p-install.sh"
grep -q 'PathPrefix(`/container-init.sh`)' "$tmp/p2p-static-manager.yaml" || fail "p2p-static manager route is missing /container-init.sh"

# Exercise the populate script with a fake downloader: v3 amd64 layouts,
# legacy /bin from the node arch, existing dfdaemon kept.
populate="$chart/files/populate-static.sh"
static_dir="$tmp/static"
populate_bin="$tmp/populate-bin"
populate_plan="$tmp/populate-plan.txt"
nyd_version="v3.0.0-rc.1-gorizond.1"
snap_version="$nyd_version"
snap_asset="nydus-snapshotter-${snap_version}-linux-amd64.tar.gz"
cli_amd_src="$tmp/cli-amd/dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu"
nyd_amd_src="$tmp/nyd-amd/nydus-static"
snap_amd_src="$tmp/snap-amd/bin"
mkdir -p "$static_dir/bin" "$populate_bin" "$cli_amd_src" "$nyd_amd_src" "$snap_amd_src"
printf 'existing-dfdaemon\n' > "$static_dir/bin/dfdaemon"
printf 'amd64-nydus\n' > "$nyd_amd_src/nydus"
printf '#!/bin/sh\nexit 0\n' > "$snap_amd_src/nydus-snapshotter"
for binary in dfdaemon dfget; do
  printf 'amd64-%s\n' "$binary" > "$cli_amd_src/$binary"
done
tar -czf "$tmp/cli-amd.tar.gz" -C "$tmp/cli-amd" dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu
tar -czf "$tmp/nyd-amd.tgz" -C "$tmp/nyd-amd" nydus-static
tar -czf "$tmp/$snap_asset" -C "$tmp/snap-amd" bin
sha_cli_amd="$(sha256sum "$tmp/cli-amd.tar.gz" | cut -d' ' -f1)"
sha_nyd_amd="$(sha256sum "$tmp/nyd-amd.tgz" | cut -d' ' -f1)"
sha_snap_amd="$(sha256sum "$tmp/$snap_asset" | cut -d' ' -f1)"
cat > "$populate_plan" <<EOF
client|v1.5.14|amd64|https://example.test/cli-amd.tar.gz|${sha_cli_amd}|dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu
compat-client|v1.5.14
nydus|${nyd_version}|amd64|https://example.test/nyd-amd.tgz|${sha_nyd_amd}|nydus-static
snapshotter|${snap_version}|amd64|https://example.test/${snap_asset}|${sha_snap_amd}|${snap_asset}
EOF
cat > "$populate_bin/curl" <<'POPULATECURL'
#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --retry|--retry-delay|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [ -n "${POPULATE_CURL_LOG:-}" ]; then
  printf '%s\n' "$url" >> "$POPULATE_CURL_LOG"
fi
case "$url" in
  *cli-amd.tar.gz.sha256*|*cli-amd.tar.gz.sha256sum)
    sha="$(sha256sum "${POPULATE_CLI_AMD:?}")"; sha="${sha%% *}"
    printf '%s  cli-amd.tar.gz\n' "$sha" > "$out" ;;
  *nyd-amd.tgz.sha256*|*nyd-amd.tgz.sha256sum)
    sha="$(sha256sum "${POPULATE_NYD_AMD:?}")"; sha="${sha%% *}"
    printf '%s  nyd-amd.tgz\n' "$sha" > "$out" ;;
  *nydus-snapshotter-v3.0.0-rc.1-gorizond.1-linux-amd64.tar.gz.sha256*|*nydus-snapshotter-v3.0.0-rc.1-gorizond.1-linux-amd64.tar.gz.sha256sum)
    sha="$(sha256sum "${POPULATE_SNAPSHOTTER_AMD:?}")"; sha="${sha%% *}"
    printf '%s  snapshotter\n' "$sha" > "$out" ;;
  *cli-amd.tar.gz) cp "${POPULATE_CLI_AMD:?}" "$out" ;;
  *nyd-amd.tgz) cp "${POPULATE_NYD_AMD:?}" "$out" ;;
  *nydus-snapshotter-v3.0.0-rc.1-gorizond.1-linux-amd64.tar.gz) cp "${POPULATE_SNAPSHOTTER_AMD:?}" "$out" ;;
  *) exit 22 ;;
esac
POPULATECURL
chmod 0755 "$populate_bin/curl"
STATIC_DIR="$static_dir" \
  POPULATE_PLAN="$populate_plan" DOWNLOAD_RETRIES=1 TARGET_ARCH=x86_64 \
  NYDUS_BINARIES="nydus" \
  POPULATE_CLI_AMD="$tmp/cli-amd.tar.gz" \
  POPULATE_NYD_AMD="$tmp/nyd-amd.tgz" \
  POPULATE_SNAPSHOTTER_AMD="$tmp/$snap_asset" \
  POPULATE_CURL_LOG="$tmp/populate-curl.log" \
  PATH="$populate_bin:$PATH" \
  sh "$populate" >"$tmp/populate.log" 2>&1
for binary in dfdaemon dfget; do
  [ -s "$static_dir/client/v1.5.14/amd64/$binary" ] || fail "populate-static did not create client/v1.5.14/amd64/$binary"
done
[ -s "$static_dir/nydus/$nyd_version/amd64/nydus" ] || fail "populate-static did not create the amd64 nydus binary"
[ -s "$static_dir/nydus/$nyd_version/amd64/nydus-static.tgz" ] || fail "populate-static did not mirror the amd64 nydus-static.tgz"
[ -s "$static_dir/snapshotter/$snap_version/amd64/$snap_asset" ] || fail "populate-static did not mirror the amd64 snapshotter"
for binary in dfget nydus "$snap_asset"; do
  [ -s "$static_dir/bin/$binary" ] || fail "populate-static did not create the /bin compatibility $binary"
done
[ -s "$static_dir/nydus/$nyd_version/nydus" ] || fail "populate-static did not create the legacy nydus/$nyd_version/nydus"
[ -s "$static_dir/nydus/$nyd_version/nydus-static.tgz" ] || fail "populate-static did not create the legacy nydus/$nyd_version/nydus-static.tgz"
if [ -e "$static_dir/bin/nydusd" ] || [ -e "$static_dir/bin/containerd-nydus-grpc" ] || [ -e "$static_dir/bin/nydus-fs-select" ]; then
  fail "populate-static produced v2 binary compatibility paths"
fi
if [ -e "$static_dir/nydus/$nyd_version/arm64" ] || [ -e "$static_dir/snapshotter/$snap_version/arm64" ]; then
  fail "populate-static produced arm64 nydus assets for the amd64-only v3 release"
fi
grep -q 'preserving existing' "$tmp/populate.log" || fail "populate-static did not preserve the existing dfdaemon"
if grep -q 'cli-amd.tar.gz.sha256' "$tmp/populate-curl.log"; then
  fail "populate-static probed a nonexistent client checksum sidecar"
fi
grep -q 'nyd-amd.tgz.sha256' "$tmp/populate-curl.log" || fail "populate-static did not fetch the nydus checksum sidecar"
[ "$(cat "$static_dir/bin/dfdaemon")" = "existing-dfdaemon" ] || fail "populate-static overwrote the existing dfdaemon"
[ "$(cat "$static_dir/bin/nydus")" = "amd64-nydus" ] || fail "populate-static did not fill /bin from the amd64 layout"

echo "p2p-static render checks passed"

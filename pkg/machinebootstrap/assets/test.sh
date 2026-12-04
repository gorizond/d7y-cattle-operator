#!/usr/bin/env bash
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${HERE}/p2p-install.sh"
# Keep the staging tests on amd64; architecture tests below override this.
export TARGET_ARCH=amd64

if [ ! -f "$INSTALL" ]; then
  echo "p2p-static self-test: missing ${INSTALL}" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

RUNNER="${WORK}/run-install"
cat > "$RUNNER" <<'RUNNER_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
install="$1"
cfg="$2"
shift 2
set -a
eval "$(printf '%s' "$cfg" | tr '_-' '/+' | base64 -d)"
exec bash "$install" "$@"
RUNNER_EOF
chmod +x "$RUNNER"

snapshotter_config() {
  cat <<'YAML'
root_dir: /var/lib/nydus-snapshotter
runtime_dir: /run/nydus-snapshotter

grpc:
  addr: /run/nydus-snapshotter/nydus-snapshotter.sock

log:
  level: info

metrics:
  addr: 127.0.0.1:4010

containerd:
  addr: /run/k3s/containerd/containerd.sock

registry:
  config_path: /etc/nydus-snapshotter/certs.d

keychain:
  docker_config:
    path: ''
  kube_secret:
    enable: false
    kubeconfig: /run/nydus-snapshotter/kubernetes/kubeconfig
    label_selector: ''

cgroup:
  slice: system-nydusd.slice
  memory_max: 8GiB
  memory_high: 6GiB
  cpus: 4
  daemon:
    memory_high: 1GiB
    cpus: 1

gc:
  interval: 15m
  policy:
    blob_ttl: 720h
    disk_threshold: '0'
    disk_high_threshold_percent: 80
    disk_low_threshold_percent: 60

preheat:
  max_concurrent_images: 1

installer:
  service_account_path: /var/run/secrets/kubernetes.io/serviceaccount
  sync_interval: 1m
  registries:
    enable: false
  node_label:
    enable: false

nydusd:
  driver: fuse
  binary: /opt/nydus-snapshotter/bin/current/nydus
  log:
    level: info
  mount_timeout: 10s
  watchdog_timeout: 3m
  config:
    runtime_dir: /run/nydus
    backend:
      config:
        http:
          request_timeout: 1m
          request_read_timeout: 5s
          max_retries: 3
          proxy:
            addr: ''
        dragonfly:
          scheduler_endpoint: ''
          request_timeout: 1m
          request_read_timeout: 5s
          max_retries: 1
        fallback:
          request_timeout: 1m
          request_read_timeout: 5s
          max_retries: 0
          rate_limit: 1
    storage:
      dir: ''
      skip_verify_checksums: false
      fetch_size: 2097152
    prefetch:
      concurrent_blob_count: 10
      request_timeout: 1h
      retry_interval: 6h
      scope: auto
YAML
}

payload() {
  local ips id dropin snapcfg mtls ca cert key env
  ips="${1-203.0.113.10,203.0.113.11}"
  id="${2:-2}"
  dropin="${3:-$(printf '[proxy_plugins.nydus-v3]\n  type = "snapshot"\n  address = "/run/nydus-snapshotter/nydus-snapshotter.sock"\n\n[plugins."io.containerd.cri.v1.images"]\n  use_local_image_pull = true\n  disable_snapshot_annotations = false\n\n[plugins."io.containerd.cri.v1.images".pinned_images]\n  sandbox = "registry.example.test/pause:3.10"\n\n[plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runc-nydus-v3]\n  runtime_type = "io.containerd.runc.v2"\n  snapshotter = "nydus-v3"\n' | base64 | tr -d '\n')}"
  snapcfg="${4:-$(snapshotter_config)}"
  mtls="${5:-0}"
  ca="$(printf 'dummy-ca\n' | base64 | tr -d '\n')"
  cert="$(printf 'dummy-cert\n' | base64 | tr -d '\n')"
  key="$(printf 'dummy-key\n' | base64 | tr -d '\n')"
  env="$(printf 'MANAGER_GRPC=https://manager-grpc.example.test:443\nSTATIC_URL=http://static.example.test\nSCHEDULER_CLUSTER_ID=%s\nSCHEDULER_IPS=%s\nMTLS_ENABLED=%s\nCA_CRT_B64=%s\nCLIENT_CRT_B64=%s\nCLIENT_KEY_B64=%s\nNYDUS_DROPIN_B64=%s\nNYDUS_SNAPSHOTTER_CONFIG_B64=%s\n' "$id" "$ips" "$mtls" "$ca" "$cert" "$key" "$dropin" "$(printf '%s\n' "$snapcfg" | base64 | tr -d '\n')")"
  printf '%s' "$env" | base64 | tr -d '\n' | tr '+/' '-_'
}

assert_file() {
  if [ ! -f "$1" ]; then
    echo "p2p-static self-test: missing $1" >&2
    exit 1
  fi
}

assert_not_file() {
  if [ -e "$1" ]; then
    echo "p2p-static self-test: unexpected $1" >&2
    exit 1
  fi
}

assert_mode() {
  local actual
  actual="$(stat -c '%a' "$1")"
  if [ "$actual" != "$2" ]; then
    echo "p2p-static self-test: $1 is mode $actual, want $2" >&2
    exit 1
  fi
}

assert_contains() {
  if ! grep -Fq -- "$2" "$1"; then
    echo "p2p-static self-test: $1 does not contain '$2'" >&2
    exit 1
  fi
}

assert_not_contains() {
  if grep -Fq -- "$2" "$1"; then
    echo "p2p-static self-test: $1 unexpectedly contains '$2'" >&2
    exit 1
  fi
}

assert_count() {
  local file pattern expected actual
  file="$1"
  pattern="$2"
  expected="$3"
  actual="$(grep -Fc -- "$pattern" "$file" || true)"
  if [ "$actual" -ne "$expected" ]; then
    echo "p2p-static self-test: $file has $actual occurrences of '$pattern', want $expected" >&2
    exit 1
  fi
}

assert_same() {
  if ! cmp -s "$1" "$2"; then
    echo "p2p-static self-test: $1 differs from $2" >&2
    exit 1
  fi
}

CFG="$(payload)"

# --- v3-only staging run ----------------------------------------------------
ROOT_ONE="${WORK}/root-v3"
P2P_ROOT="$ROOT_ONE" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/run1.log" 2>&1

DROPIN="${ROOT_ONE}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-nydus.toml"
assert_file "$DROPIN"
assert_mode "$DROPIN" 644
assert_contains "$DROPIN" '[proxy_plugins.nydus-v3]'
assert_contains "$DROPIN" 'address = "/run/nydus-snapshotter/nydus-snapshotter.sock"'
assert_contains "$DROPIN" 'sandbox = "registry.example.test/pause:3.10"'
assert_not_contains "$DROPIN" '[proxy_plugins.nydus]'

CONFIG="${ROOT_ONE}/etc/nydus-snapshotter/config.yaml"
UNIT="${ROOT_ONE}/etc/systemd/system/nydus-snapshotter.service"
assert_file "$CONFIG"
assert_mode "$CONFIG" 644
assert_file "$UNIT"
assert_mode "$UNIT" 644
snapshotter_config | sed "s|scheduler_endpoint: ''|scheduler_endpoint: http://203.0.113.10:8002|" > "${WORK}/expected-config.yaml"
assert_same "${WORK}/expected-config.yaml" "$CONFIG"
assert_contains "$CONFIG" 'scheduler_endpoint: http://203.0.113.10:8002'
assert_not_contains "$CONFIG" 'scheduler_endpoint: http://203.0.113.11:8002'
cat > "${WORK}/expected-unit.service" <<'UNIT'
[Unit]
Description=nydus snapshotter for containerd
Documentation=https://github.com/dragonflyoss/nydus/blob/main/docs/snapshotter.md
After=network.target
Before=containerd.service

[Service]
Type=notify
ExecStart=/usr/local/bin/nydus-snapshotter --config /etc/nydus-snapshotter/config.yaml
Restart=always
RestartSec=5
OOMScoreAdjust=-999
LimitNOFILE=1048576
LimitCORE=0
Delegate=no

[Install]
WantedBy=multi-user.target
UNIT
assert_same "${WORK}/expected-unit.service" "$UNIT"
assert_contains "$UNIT" 'ExecStart=/usr/local/bin/nydus-snapshotter --config /etc/nydus-snapshotter/config.yaml'
assert_not_contains "$UNIT" '-v3'

assert_file "${ROOT_ONE}/etc/dragonfly/certs/ca.crt"
assert_file "${ROOT_ONE}/etc/dragonfly/certs/tls.crt"
assert_file "${ROOT_ONE}/etc/dragonfly/certs/tls.key"
assert_mode "${ROOT_ONE}/etc/dragonfly/certs/tls.key" 600
assert_file "${ROOT_ONE}/etc/dragonfly/dfget.yaml"
assert_file "${ROOT_ONE}/etc/dragonfly/dynconfig.yaml"
assert_contains "${ROOT_ONE}/etc/dragonfly/dfget.yaml" 'schedulerClusterID: 2'
assert_contains "${ROOT_ONE}/etc/dragonfly/dynconfig.yaml" 'addrs: ["203.0.113.10:8002", "203.0.113.11:8002"]'
assert_contains "${ROOT_ONE}/etc/modules-load.d/nydus.conf" 'erofs'
assert_contains "${ROOT_ONE}/etc/modules-load.d/nydus.conf" 'fuse'
assert_not_contains "${ROOT_ONE}/etc/modules-load.d/nydus.conf" 'cachefiles'
assert_file "${ROOT_ONE}/usr/local/bin/nydus-updater"
assert_file "${ROOT_ONE}/etc/nydus/updater.env"
assert_file "${ROOT_ONE}/etc/nydus/versions.env"
assert_contains "${ROOT_ONE}/etc/nydus/updater.env" 'NYDUS_VERSION=v3.0.0-rc.1-gorizond.1'
assert_contains "${ROOT_ONE}/etc/nydus/updater.env" 'NYDUS_SNAPSHOTTER_VERSION=v3.0.0-rc.1-gorizond.1'
assert_contains "${ROOT_ONE}/usr/local/bin/nydus-updater" '"/nydus/${NYDUS_VERSION}/${HOST_ARCH}/nydus-static.tgz"'
assert_contains "${ROOT_ONE}/usr/local/bin/nydus-updater" 'nydus-static/nydus'
assert_contains "${ROOT_ONE}/usr/local/bin/nydus-updater" 'bin/nydus-snapshotter'
assert_contains "${ROOT_ONE}/usr/local/bin/nydus-updater" 'systemctl restart nydus-snapshotter.service'

# Scheduler mTLS is opt-in: the default dfget config has no scheduler TLS
# material, while MTLS_ENABLED=1 restores it.
DFGET="${ROOT_ONE}/etc/dragonfly/dfget.yaml"
assert_not_contains "$DFGET" 'scheduler:'
assert_not_contains "$DFGET" 'caCert:'
assert_not_contains "$DFGET" 'tls.crt'
assert_not_file "${ROOT_ONE}/etc/dragonfly/mtls-enabled"

MTLS_CFG="$(payload "203.0.113.10,203.0.113.11" 2 "" "" 1)"
ROOT_MTLS="${WORK}/root-mtls"
P2P_ROOT="$ROOT_MTLS" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$MTLS_CFG" > "${WORK}/mtls.log" 2>&1
MTLS_DFGET="${ROOT_MTLS}/etc/dragonfly/dfget.yaml"
assert_contains "$MTLS_DFGET" 'scheduler:'
assert_contains "$MTLS_DFGET" 'caCert: "/etc/dragonfly/certs/ca.crt"'
assert_contains "$MTLS_DFGET" 'cert: "/etc/dragonfly/certs/tls.crt"'
assert_contains "$MTLS_DFGET" 'key: "/etc/dragonfly/certs/tls.key"'
assert_contains "$MTLS_DFGET" 'schedulerClusterID: 2'
assert_contains "${WORK}/mtls.log" 'nydusd has no mTLS support'
MTLS_CONFIG="${ROOT_MTLS}/etc/nydus-snapshotter/config.yaml"
assert_contains "$MTLS_CONFIG" "scheduler_endpoint: ''"
assert_not_contains "$MTLS_CONFIG" 'scheduler_endpoint: http://'
assert_file "${ROOT_MTLS}/etc/dragonfly/mtls-enabled"

# Turning scheduler mTLS off removes the marker and restores the fill path.
P2P_ROOT="$ROOT_MTLS" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/mtls-off.log" 2>&1
assert_not_file "${ROOT_MTLS}/etc/dragonfly/mtls-enabled"
assert_contains "$MTLS_CONFIG" 'scheduler_endpoint: http://203.0.113.10:8002'

# Empty SCHEDULER_IPS leaves the snapshotter endpoint empty.
EMPTY_IPS_CFG="$(payload "")"
ROOT_EMPTY_IPS="${WORK}/root-empty-ips"
P2P_ROOT="$ROOT_EMPTY_IPS" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$EMPTY_IPS_CFG" > "${WORK}/empty-ips.log" 2>&1
assert_contains "${ROOT_EMPTY_IPS}/etc/nydus-snapshotter/config.yaml" "scheduler_endpoint: ''"
assert_not_file "${ROOT_EMPTY_IPS}/etc/dragonfly/scheduler-ips"

# The drop-in is required and invalid material must fail before any install.
NO_DROPIN="$(printf 'MANAGER_GRPC=https://manager-grpc.example.test:443\nSTATIC_URL=http://static.example.test\nSCHEDULER_CLUSTER_ID=2\nSCHEDULER_IPS=203.0.113.10\nCA_CRT_B64=ZHVtbXktY2E=\nCLIENT_CRT_B64=ZHVtbXktY2VydA==\nCLIENT_KEY_B64=ZHVtbXkta2V5\n' | base64 | tr -d '\n' | tr '+/' '-_')"
if P2P_ROOT="${WORK}/root-no-dropin" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$NO_DROPIN" > "${WORK}/no-dropin.log" 2>&1; then
  echo "p2p-static self-test: missing NYDUS_DROPIN_B64 did not fail" >&2
  exit 1
fi
assert_contains "${WORK}/no-dropin.log" 'bootstrap env is missing NYDUS_DROPIN_B64'

BAD_DROPIN="$(printf '[proxy_plugins.nydus-v3]\n' | base64 | tr -d '\n' | sed 's/^/%%%/' )"
BAD_DROPIN_CFG="$(printf 'MANAGER_GRPC=https://manager-grpc.example.test:443\nSTATIC_URL=http://static.example.test\nSCHEDULER_CLUSTER_ID=2\nSCHEDULER_IPS=203.0.113.10\nCA_CRT_B64=ZHVtbXktY2E=\nCLIENT_CRT_B64=ZHVtbXktY2VydA==\nCLIENT_KEY_B64=ZHVtbXkta2V5\nNYDUS_DROPIN_B64=%s\nNYDUS_SNAPSHOTTER_CONFIG_B64=%s\n' "$BAD_DROPIN" "$(printf '%s\n' "$(snapshotter_config)" | base64 | tr -d '\n')" | base64 | tr -d '\n' | tr '+/' '-_')"
if P2P_ROOT="${WORK}/root-bad-dropin" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$BAD_DROPIN_CFG" > "${WORK}/bad-dropin.log" 2>&1; then
  echo "p2p-static self-test: invalid NYDUS_DROPIN_B64 did not fail" >&2
  exit 1
fi
assert_contains "${WORK}/bad-dropin.log" 'NYDUS_DROPIN_B64 is not valid base64'

NO_CONFIG="$(printf '%s' "$CFG" | tr '_-' '/+' | base64 -d | grep -v '^NYDUS_SNAPSHOTTER_CONFIG_B64=' | base64 | tr -d '\n' | tr '+/' '-_')"
if P2P_ROOT="${WORK}/root-no-config" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  "$RUNNER" "$INSTALL" "$NO_CONFIG" > "${WORK}/no-config.log" 2>&1; then
  echo "p2p-static self-test: missing NYDUS_SNAPSHOTTER_CONFIG_B64 did not fail" >&2
  exit 1
fi
assert_contains "${WORK}/no-config.log" 'bootstrap env is missing NYDUS_SNAPSHOTTER_CONFIG_B64'

# --- v3 release download ----------------------------------------------------
ASSET_DIR="${WORK}/assets"
FAKE_BIN="${WORK}/fake-bin"
CURL_LOG="${WORK}/curl.log"
mkdir -p "$ASSET_DIR" "$FAKE_BIN"
: > "$CURL_LOG"

cat > "${FAKE_BIN}/curl" <<'FAKECURL'
#!/usr/bin/env bash
set -Eeuo pipefail
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) printf 'curl 8.5.0 (fake)\n'; exit 0 ;;
    -o) out="$2"; shift 2 ;;
    --retry|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [ -z "$out" ] || [ -z "$url" ]; then
  echo "fake curl: missing -o or URL" >&2
  exit 2
fi
printf '%s\n' "$url" >> "${CURL_LOG:?}"
asset="${url##*/}"
case "$asset" in
  *.sha256sum|*.sha256)
    target="${asset%.sha256sum}"
    target="${target%.sha256}"
    if [ ! -f "${ASSET_DIR:?}/${target}" ]; then
      exit 22
    fi
    hash="$(sha256sum "${ASSET_DIR}/${target}")"
    printf '%s  %s\n' "${hash%% *}" "$target" > "$out"
    ;;
  *)
    if [ -f "${ASSET_DIR:?}/${asset}" ]; then
      cp "${ASSET_DIR}/${asset}" "$out"
    else
      exit 22
    fi
    ;;
esac
FAKECURL
chmod 0755 "${FAKE_BIN}/curl"

NYDUS_SRC="${WORK}/nydus-src"
SNAP_SRC="${WORK}/snap-src/bin"
CLIENT_SRC="${WORK}/client-src/dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu"
mkdir -p "$NYDUS_SRC" "$SNAP_SRC" "$CLIENT_SRC"
printf '#!/bin/sh\necho nydus v3\n' > "${NYDUS_SRC}/nydus"
printf '#!/bin/sh\necho snapshotter v3\n' > "${SNAP_SRC}/nydus-snapshotter"
printf '#!/bin/sh\necho dfdaemon\n' > "${CLIENT_SRC}/dfdaemon"
printf '#!/bin/sh\necho dfget\n' > "${CLIENT_SRC}/dfget"
NYDUS_TGZ="${WORK}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
SNAP_TGZ="${WORK}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz"
CLIENT_TGZ="${WORK}/dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu.tar.gz"
tar -czf "$NYDUS_TGZ" -C "${WORK}/nydus-src" nydus
tar -czf "$SNAP_TGZ" -C "${WORK}/snap-src" bin
tar -czf "$CLIENT_TGZ" -C "${WORK}/client-src" dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu
NYDUS_SHA="$(sha256sum "$NYDUS_TGZ" | cut -d' ' -f1)"
SNAP_SHA="$(sha256sum "$SNAP_TGZ" | cut -d' ' -f1)"
SNAP_BIN_SHA="$(sha256sum "${SNAP_SRC}/nydus-snapshotter" | cut -d' ' -f1)"
CLIENT_SHA="$(sha256sum "$CLIENT_TGZ" | cut -d' ' -f1)"
cp "$NYDUS_TGZ" "${ASSET_DIR}/nydus-static.tgz"
cp "$NYDUS_TGZ" "${ASSET_DIR}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
cp "$SNAP_TGZ" "${ASSET_DIR}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz"
cp "$CLIENT_TGZ" "${ASSET_DIR}/dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu.tar.gz"
cp "${CLIENT_SRC}/dfdaemon" "${ASSET_DIR}/dfdaemon"
cp "${CLIENT_SRC}/dfget" "${ASSET_DIR}/dfget"

release_env() {
  printf 'NYDUS_VERSION=v3.0.0-rc.1-test\nNYDUS_RELEASE_REPO=example-org/example-repo\nNYDUS_GITHUB_REPO=example-org/example-repo\nNYDUS_GITHUB_SHA256=%s\nNYDUS_SNAPSHOTTER_VERSION=v3.0.0-rc.1-test\nNYDUS_SNAPSHOTTER_REPO=example-org/example-repo\nNYDUS_SNAPSHOTTER_SHA256=%s\nNYDUS_SNAPSHOTTER_BINARY_SHA256=%s\nCLIENT_VERSION=v1.5.14\nCLIENT_RELEASE_REPO=dragonflyoss/client\nCLIENT_SHA256=%s\nNYDUS_ALLOW_GITHUB=0\n' \
    "$NYDUS_SHA" "$SNAP_SHA" "$SNAP_BIN_SHA" "$CLIENT_SHA"
}

ROOT_RELEASE="${WORK}/root-release"
env P2P_ROOT="$ROOT_RELEASE" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="$CURL_LOG" ASSET_DIR="$ASSET_DIR" \
  P2P_ASSETS=0 $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/release.log" 2>&1

assert_file "${ROOT_RELEASE}/opt/nydus-snapshotter/bin/current/nydus"
assert_mode "${ROOT_RELEASE}/opt/nydus-snapshotter/bin/current/nydus" 755
assert_file "${ROOT_RELEASE}/usr/local/bin/nydus-snapshotter"
assert_mode "${ROOT_RELEASE}/usr/local/bin/nydus-snapshotter" 755
assert_file "${ROOT_RELEASE}/usr/local/bin/dfdaemon"
assert_file "${ROOT_RELEASE}/usr/local/bin/dfget"
assert_contains "$CURL_LOG" 'http://static.example.test/nydus/v3.0.0-rc.1-test/amd64/nydus-static.tgz'
assert_contains "$CURL_LOG" 'http://static.example.test/snapshotter/v3.0.0-rc.1-test/amd64/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz'
assert_contains "${WORK}/release.log" 'nydus tarball: using static store'
assert_contains "${WORK}/release.log" 'nydus-snapshotter: using http://static.example.test/snapshotter/'

# Missing dfdaemon/dfget must not force overlayfs: Nydus stays the snapshotter.
NO_CLIENT_ASSETS="${WORK}/assets-no-client"
mkdir -p "$NO_CLIENT_ASSETS"
cp "$NYDUS_TGZ" "${NO_CLIENT_ASSETS}/nydus-static.tgz"
cp "$NYDUS_TGZ" "${NO_CLIENT_ASSETS}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
cp "$SNAP_TGZ" "${NO_CLIENT_ASSETS}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz"
ROOT_NO_CLIENT="${WORK}/root-no-client"
env P2P_ROOT="$ROOT_NO_CLIENT" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-no-client.log" ASSET_DIR="$NO_CLIENT_ASSETS" \
  P2P_ASSETS=0 $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/no-client.log" 2>&1
assert_contains "${WORK}/no-client.log" 'dfdaemon v1.5.14 is unavailable'
assert_contains "${WORK}/no-client.log" 'dfdaemon/dfget client binaries are incomplete; nydus v3 stays installed'
assert_not_contains "${WORK}/no-client.log" 'overlayfs fallback'
assert_file "${ROOT_NO_CLIENT}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-nydus.toml"
assert_not_file "${ROOT_NO_CLIENT}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-overlayfs-sandbox.toml"
assert_not_file "${ROOT_NO_CLIENT}/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl"

# A client tarball checksum failure must not abort the install: Nydus stays the
# snapshotter and the client helpers are skipped via fallback_direct.
BAD_CLIENT_ASSETS="${WORK}/assets-bad-client"
mkdir -p "$BAD_CLIENT_ASSETS"
cp "$NYDUS_TGZ" "${BAD_CLIENT_ASSETS}/nydus-static.tgz"
cp "$NYDUS_TGZ" "${BAD_CLIENT_ASSETS}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
cp "$SNAP_TGZ" "${BAD_CLIENT_ASSETS}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz"
cp "$CLIENT_TGZ" "${BAD_CLIENT_ASSETS}/dragonfly-client-v1.5.14-x86_64-unknown-linux-gnu.tar.gz"
ROOT_BAD_CLIENT="${WORK}/root-bad-client"
env P2P_ROOT="$ROOT_BAD_CLIENT" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-bad-client.log" ASSET_DIR="$BAD_CLIENT_ASSETS" \
  P2P_ASSETS=0 $(release_env) CLIENT_SHA256=deadbeef \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/bad-client.log" 2>&1
assert_contains "${WORK}/bad-client.log" 'direct client tarball checksum verification failed'
assert_not_contains "${WORK}/bad-client.log" 'overlayfs fallback'
assert_file "${ROOT_BAD_CLIENT}/opt/nydus-snapshotter/bin/current/nydus"
assert_file "${ROOT_BAD_CLIENT}/usr/local/bin/nydus-snapshotter"
assert_not_file "${ROOT_BAD_CLIENT}/usr/local/bin/dfdaemon"

# Old curl (<7.71) has no --retry-all-errors: the explicit retry loop must
# still retry a transient static-store failure.
OLD_CURL_BIN="${WORK}/old-curl-bin"
mkdir -p "$OLD_CURL_BIN"
cat > "${OLD_CURL_BIN}/curl" <<'OLDCURL'
#!/bin/sh
if [ "${1-}" = "--version" ]; then
  printf 'curl 7.70.0 (fake)\n'
  exit 0
fi
case "$*" in
  *dfdaemon*)
    count_file="${OLD_CURL_COUNT:?}"
    n="$(cat "$count_file" 2>/dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$count_file"
    if [ "$n" -le 1 ]; then
      exit 22
    fi
    ;;
esac
exec "${REAL_CURL:?}" "$@"
OLDCURL
chmod 0755 "${OLD_CURL_BIN}/curl"
ROOT_OLD_CURL="${WORK}/root-old-curl"
OLD_CURL_COUNT="${WORK}/old-curl-count"
: > "$OLD_CURL_COUNT"
env P2P_ROOT="$ROOT_OLD_CURL" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${OLD_CURL_BIN}:${FAKE_BIN}:${PATH}" CURL_RETRY_DELAY=0 CURL_RETRY_ALL_ERRORS= \
  REAL_CURL="${FAKE_BIN}/curl" OLD_CURL_COUNT="$OLD_CURL_COUNT" \
  CURL_LOG="${WORK}/curl-old.log" ASSET_DIR="$ASSET_DIR" P2P_ASSETS=0 $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/old-curl.log" 2>&1
assert_file "${ROOT_OLD_CURL}/usr/local/bin/dfdaemon"
assert_contains "${WORK}/old-curl.log" 'direct client dfdaemon: using static store'
[ "$(cat "$OLD_CURL_COUNT")" -ge 2 ] || { echo "p2p-static self-test: old curl retry loop did not retry" >&2; exit 1; }

# A genuine Nydus failure falls back to overlayfs with a pinned sandbox image.
EMPTY_ASSETS="${WORK}/assets-empty"
mkdir -p "$EMPTY_ASSETS"
ROOT_OVERLAY="${WORK}/root-overlayfs"
env P2P_ROOT="$ROOT_OVERLAY" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-overlay.log" ASSET_DIR="$EMPTY_ASSETS" \
  P2P_ASSETS=0 $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/overlay.log" 2>&1
assert_contains "${WORK}/overlay.log" 'overlayfs fallback'
OVERLAY_DROPIN="${ROOT_OVERLAY}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-overlayfs-sandbox.toml"
assert_file "$OVERLAY_DROPIN"
assert_mode "$OVERLAY_DROPIN" 644
assert_contains "$OVERLAY_DROPIN" 'sandbox = "nydus.negash.ru/rancher/mirrored-pause:3.10.2-oci"'
assert_not_file "${ROOT_OVERLAY}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-nydus.toml"

ROOT_OVERLAY_V1="${WORK}/root-overlayfs-v1"
env P2P_ROOT="$ROOT_OVERLAY_V1" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=1 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-overlay-v1.log" ASSET_DIR="$EMPTY_ASSETS" \
  P2P_ASSETS=0 $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/overlay-v1.log" 2>&1
assert_contains "${WORK}/overlay-v1.log" 'overlayfs containerd template written'
OVERLAY_TEMPLATE="${ROOT_OVERLAY_V1}/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl"
assert_file "$OVERLAY_TEMPLATE"
assert_contains "$OVERLAY_TEMPLATE" '{{ template "base" . }}'
OVERLAY_V1_DROPIN="${ROOT_OVERLAY_V1}/var/lib/rancher/rke2/agent/etc/containerd/config.toml.d/90-overlayfs.toml"
assert_file "$OVERLAY_V1_DROPIN"
assert_mode "$OVERLAY_V1_DROPIN" 644
assert_contains "$OVERLAY_V1_DROPIN" 'plugins."io.containerd.grpc.v1.cri".sandbox_image = "nydus.negash.ru/rancher/mirrored-pause:3.10.2-oci"'
assert_contains "$OVERLAY_V1_DROPIN" 'plugins."io.containerd.grpc.v1.cri".containerd.snapshotter = "overlayfs"'

# Render the 1.x template over a realistic RKE2 base and parse it with a TOML
# parser; also parse the imported drop-in that carries the root dotted keys.
command -v python3 >/dev/null 2>&1 || { echo "p2p-static self-test: python3 is required for the TOML fallback check" >&2; exit 1; }
cat > "${WORK}/rke2-base-v2.toml" <<'TOML'
version = 2
imports = ["/var/lib/rancher/rke2/agent/etc/containerd/config.toml.d/*.toml"]
root = "/var/lib/rancher/rke2/agent/containerd"
state = "/run/k3s/containerd"
[grpc]
  address = "/run/k3s/containerd/containerd.sock"
[plugins."io.containerd.grpc.v1.cri"]
  stream_server_address = "127.0.0.1"
  sandbox_image = "rancher/mirrored-pause:3.10"
[plugins."io.containerd.grpc.v1.cri".containerd]
  snapshotter = "overlayfs"
[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc]
  runtime_type = "io.containerd.runc.v2"
TOML
python3 - "$OVERLAY_TEMPLATE" "${WORK}/rke2-base-v2.toml" "$OVERLAY_V1_DROPIN" <<'PY'
import sys
import tomllib

template = open(sys.argv[1], encoding="utf-8").read()
base = open(sys.argv[2], encoding="utf-8").read()
marker = '{{ template "base" . }}'
assert marker in template, "1.x template lost the base marker"
rendered = template.replace(marker, base, 1)
assert "{{" not in rendered, "unexpanded template action"
tomllib.loads(rendered)
dropin = tomllib.loads(open(sys.argv[3], encoding="utf-8").read())
cri = dropin["plugins"]["io.containerd.grpc.v1.cri"]
assert cri["sandbox_image"] == "nydus.negash.ru/rancher/mirrored-pause:3.10.2-oci", cri
assert cri["containerd"]["snapshotter"] == "overlayfs", cri
PY

# The upstream nydus-static/ tarball root is accepted too.
ROOT_LAYOUT="${WORK}/nydus-root-layout/nydus-static"
mkdir -p "$ROOT_LAYOUT"
printf '#!/bin/sh\necho nydus static root\n' > "${ROOT_LAYOUT}/nydus"
ROOT_LAYOUT_TGZ="${WORK}/nydus-root-layout.tgz"
tar -czf "$ROOT_LAYOUT_TGZ" -C "${WORK}/nydus-root-layout" nydus-static
ROOT_LAYOUT_SHA="$(sha256sum "$ROOT_LAYOUT_TGZ" | cut -d' ' -f1)"
cp "$ROOT_LAYOUT_TGZ" "${ASSET_DIR}/nydus-static.tgz"
cp "$ROOT_LAYOUT_TGZ" "${ASSET_DIR}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
ROOT_ROOT_LAYOUT="${WORK}/root-root-layout"
env P2P_ROOT="$ROOT_ROOT_LAYOUT" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-root-layout.log" ASSET_DIR="$ASSET_DIR" \
  P2P_ASSETS=0 $(release_env) NYDUS_GITHUB_SHA256="$ROOT_LAYOUT_SHA" \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/root-layout.log" 2>&1
assert_file "${ROOT_ROOT_LAYOUT}/opt/nydus-snapshotter/bin/current/nydus"
assert_contains "${ROOT_ROOT_LAYOUT}/opt/nydus-snapshotter/bin/current/nydus" 'nydus static root'
cp "$NYDUS_TGZ" "${ASSET_DIR}/nydus-static.tgz"
cp "$NYDUS_TGZ" "${ASSET_DIR}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"

# A wrong snapshotter binary checksum must fail before installing it.
ROOT_BAD_BIN="${WORK}/root-bad-bin"
if env P2P_ROOT="$ROOT_BAD_BIN" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-bad.log" ASSET_DIR="$ASSET_DIR" \
  P2P_ASSETS=0 $(release_env) NYDUS_SNAPSHOTTER_BINARY_SHA256=deadbeef \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/bad-bin.log" 2>&1; then
  echo "p2p-static self-test: bad snapshotter binary checksum was accepted" >&2
  exit 1
fi
assert_contains "${WORK}/bad-bin.log" 'checksum mismatch'
assert_not_file "${ROOT_BAD_BIN}/usr/local/bin/nydus-snapshotter"

# --- P2P delivery and direct fallback --------------------------------------
cat > "${FAKE_BIN}/dfget" <<'FAKEDFGET'
#!/usr/bin/env bash
set -Eeuo pipefail
out=""
url=""
digest=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --scheduling-policy|--endpoint|--timeout|--digest) shift 2 ;;
    -O) out="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf 'url=%s out=%s\n' "$url" "$out" >> "${DFGET_LOG:?}"
[ "${FAKE_DFGET_FAIL:-0}" = "1" ] && exit 22
case "$url" in
  *nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz) cp "${FAKE_NYDUS_TGZ:?}" "$out" ;;
  *nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz) cp "${FAKE_SNAP_TGZ:?}" "$out" ;;
  *) exit 22 ;;
esac
FAKEDFGET
chmod 0755 "${FAKE_BIN}/dfget"

DFGET_LOG="${WORK}/dfget.log"
ROOT_P2P="${WORK}/root-p2p"
: > "$DFGET_LOG"
env P2P_ROOT="$ROOT_P2P" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  P2P_ASSETS=1 DFGET_BIN="${FAKE_BIN}/dfget" DFGET_LOG="$DFGET_LOG" \
  FAKE_NYDUS_TGZ="$NYDUS_TGZ" FAKE_SNAP_TGZ="$SNAP_TGZ" \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-p2p.log" ASSET_DIR="$ASSET_DIR" \
  $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/p2p.log" 2>&1
assert_file "${ROOT_P2P}/opt/nydus-snapshotter/bin/current/nydus"
assert_file "${ROOT_P2P}/usr/local/bin/nydus-snapshotter"
assert_contains "${WORK}/p2p.log" 'nydus tarball: using P2P'
assert_contains "${WORK}/p2p.log" 'nydus-snapshotter: using P2P'
assert_contains "$DFGET_LOG" 'nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz'

ROOT_P2P_FALLBACK="${WORK}/root-p2p-fallback"
env P2P_ROOT="$ROOT_P2P_FALLBACK" SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  P2P_ASSETS=1 DFGET_BIN="${FAKE_BIN}/dfget" DFGET_LOG="${WORK}/dfget-fail.log" \
  FAKE_DFGET_FAIL=1 FAKE_NYDUS_TGZ="$NYDUS_TGZ" FAKE_SNAP_TGZ="$SNAP_TGZ" \
  PATH="${FAKE_BIN}:${PATH}" CURL_LOG="${WORK}/curl-p2p-fail.log" ASSET_DIR="$ASSET_DIR" \
  $(release_env) \
  "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/p2p-fallback.log" 2>&1
assert_file "${ROOT_P2P_FALLBACK}/opt/nydus-snapshotter/bin/current/nydus"
assert_file "${ROOT_P2P_FALLBACK}/usr/local/bin/nydus-snapshotter"
assert_contains "${WORK}/p2p-fallback.log" 'nydus tarball: using static store'

# Preflight failure keeps v3 installed in direct-registry mode.
ROOT_DIRECT="${WORK}/root-direct"
P2P_ROOT="$ROOT_DIRECT" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 CONTAINERD_MAJOR=2 \
  P2P_PREFLIGHT_TIMEOUT=1 "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/direct.log" 2>&1
assert_contains "${WORK}/direct.log" 'direct-registry'
assert_file "${ROOT_DIRECT}/var/lib/rancher/rke2/agent/etc/containerd/config-v3.toml.d/90-nydus.toml"
assert_file "${ROOT_DIRECT}/etc/systemd/system/nydus-snapshotter.service"
assert_not_file "${ROOT_DIRECT}/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl"

# --- nydus-updater updates v3 paths ----------------------------------------
UPDATER_ROOT="${WORK}/updater"
UPDATER_BIN="${UPDATER_ROOT}/bin"
UPDATER_NYDUS="${UPDATER_ROOT}/nydus"
mkdir -p "$UPDATER_BIN" "$UPDATER_NYDUS" "${UPDATER_ROOT}/client"
cp "${ASSET_DIR}/dfdaemon" "${UPDATER_BIN}/"
cp "${ASSET_DIR}/dfget" "${UPDATER_BIN}/"
NEW_NYDUS="${WORK}/new-nydus"
NEW_SNAP="${WORK}/new-snap/bin"
mkdir -p "$NEW_NYDUS" "$NEW_SNAP"
printf '#!/bin/sh\necho nydus updated\n' > "${NEW_NYDUS}/nydus"
printf '#!/bin/sh\necho snapshotter updated\n' > "${NEW_SNAP}/nydus-snapshotter"
NEW_NYDUS_TGZ="${WORK}/nydus-static-v3.0.0-rc.1-test-linux-amd64-updated.tgz"
NEW_SNAP_TGZ="${WORK}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64-updated.tar.gz"
tar -czf "$NEW_NYDUS_TGZ" -C "${WORK}/new-nydus" nydus
tar -czf "$NEW_SNAP_TGZ" -C "${WORK}/new-snap" bin
cp "$NEW_NYDUS_TGZ" "${ASSET_DIR}/nydus-static-v3.0.0-rc.1-test-linux-amd64.tgz"
cp "$NEW_SNAP_TGZ" "${ASSET_DIR}/nydus-snapshotter-v3.0.0-rc.1-test-linux-amd64.tar.gz"
NEW_NYDUS_SHA="$(sha256sum "$NEW_NYDUS_TGZ" | cut -d' ' -f1)"
NEW_SNAP_SHA="$(sha256sum "$NEW_SNAP_TGZ" | cut -d' ' -f1)"
NEW_SNAP_BIN_SHA="$(sha256sum "${NEW_SNAP}/nydus-snapshotter" | cut -d' ' -f1)"

cat > "${UPDATER_ROOT}/updater.env" <<EOF
STATIC_URL=
CLIENT_VERSION=v1.5.14
CLIENT_RELEASE_REPO=dragonflyoss/client
CLIENT_SHA256=${CLIENT_SHA}
NYDUS_VERSION=v3.0.0-rc.1-test
NYDUS_RELEASE_REPO=example-org/example-repo
NYDUS_GITHUB_REPO=example-org/example-repo
NYDUS_SHA256=${NEW_NYDUS_SHA}
NYDUS_GITHUB_SHA256=${NEW_NYDUS_SHA}
NYDUS_SNAPSHOTTER_VERSION=v3.0.0-rc.1-test
NYDUS_SNAPSHOTTER_REPO=example-org/example-repo
NYDUS_SNAPSHOTTER_SHA256=${NEW_SNAP_SHA}
NYDUS_SNAPSHOTTER_BINARY_SHA256=${NEW_SNAP_BIN_SHA}
NYDUS_ALLOW_GITHUB=1
EOF

cat > "${UPDATER_BIN}/systemctl" <<'SYSTEMCTL'
#!/bin/sh
printf '%s\n' "$*" >> "${SYSTEMCTL_LOG:?}"
case "$1" in
  is-active) exit 0 ;;
  *) exit 0 ;;
esac
SYSTEMCTL
chmod 0755 "${UPDATER_BIN}/systemctl"
SYSTEMCTL_LOG="${WORK}/updater-systemctl.log"
: > "$SYSTEMCTL_LOG"
NYDUS_UPDATER_ENV="${UPDATER_ROOT}/updater.env" \
NYDUS_UPDATER_BIN_DIR="${UPDATER_ROOT}/bin" \
NYDUS_UPDATER_NYDUS_BIN_DIR="${UPDATER_NYDUS}" \
PATH="${FAKE_BIN}:${UPDATER_ROOT}/bin:${PATH}" \
CURL_LOG="${WORK}/curl-updater.log" ASSET_DIR="$ASSET_DIR" \
SYSTEMCTL_LOG="$SYSTEMCTL_LOG" \
  bash "${ROOT_ONE}/usr/local/bin/nydus-updater" > "${WORK}/updater.log" 2>&1
assert_contains "${WORK}/updater.log" 'updated nydus v3.0.0-rc.1-test'
assert_contains "${WORK}/updater.log" 'updated nydus-snapshotter v3.0.0-rc.1-test'
assert_contains "$SYSTEMCTL_LOG" 'restart nydus-snapshotter.service'
assert_file "${UPDATER_NYDUS}/nydus"
assert_file "${UPDATER_ROOT}/bin/nydus-snapshotter"

# --- architecture ----------------------------------------------------------
make_uname() {
  local dir="$1" machine="$2"
  mkdir -p "$dir"
  printf '#!/bin/sh\necho %s\n' "$machine" > "$dir/uname"
  chmod 0755 "$dir/uname"
}
make_uname "${WORK}/uname-armv7" armv7l
if env TARGET_ARCH= P2P_ROOT="${WORK}/root-armv7" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  PATH="${WORK}/uname-armv7:${PATH}" "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/armv7.log" 2>&1; then
  echo "p2p-static self-test: armv7 did not fail" >&2
  exit 1
fi
assert_contains "${WORK}/armv7.log" 'unsupported architecture armv7l'

# The v3-only installer rejects stale v2 pins instead of downgrading a node.
if env P2P_ROOT="${WORK}/root-v2-version" SKIP_DOWNLOAD=1 SKIP_MODULES=1 SKIP_SYSTEMD=1 SKIP_PREFLIGHT=1 CONTAINERD_MAJOR=2 \
  NYDUS_VERSION=v2.4.5 "$RUNNER" "$INSTALL" "$CFG" > "${WORK}/v2-version.log" 2>&1; then
  echo "p2p-static self-test: v2 nydus version was accepted" >&2
  exit 1
fi
assert_contains "${WORK}/v2-version.log" 'v3-only installer: unsupported nydus version v2.4.5'

# --- static invariants -----------------------------------------------------
assert_not_contains "$INSTALL" 'NYDUS_V3_DROPIN_B64'
assert_contains "$INSTALL" '90-nydus.toml'
assert_contains "$INSTALL" 'nydus-snapshotter.service'
assert_contains "$INSTALL" 'curl_retry()'
assert_contains "$INSTALL" '--retry-all-errors'
assert_contains "$INSTALL" 'curl --connect-timeout 10 --max-time 600 "$@"'
assert_contains "$INSTALL" 'nydus.negash.ru/rancher/mirrored-pause:3.10.2-oci'
assert_contains "$INSTALL" 'MTLS_ENABLED="${MTLS_ENABLED:-0}"'

if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning "$INSTALL" "$0" || {
    echo "p2p-static self-test: shellcheck failed" >&2
    exit 1
  }
else
  echo "p2p-static self-test: shellcheck not installed; skipping"
fi

echo "p2p-static self-test: OK"

# Bootstrap a new RKE2/k3s node before the Kubernetes services start.
set -Eeuo pipefail
IFS=$'\n\t'

P2P_ROOT="${P2P_ROOT:-/}"
REAL_ROOT=0
if [ "$P2P_ROOT" = "/" ]; then
  REAL_ROOT=1
fi
ROOT="${P2P_ROOT%/}"

# The operator supplies P2P_DISTRO from the provisioning Cluster version; the
# filesystem check is the fallback for manual runs on an already-installed node.
DISTRO="${P2P_DISTRO:-}"
if [ -z "$DISTRO" ]; then
  DISTRO="rke2"
  if [ -d "${ROOT}/var/lib/rancher/k3s" ]; then
    DISTRO="k3s"
  fi
fi
case "$DISTRO" in
  k3s|rke2) ;;
  *) DISTRO="k3s" ;;
esac
DISTRO_SERVICE_TARGETS="rke2-server.service rke2-agent.service"
if [ "$DISTRO" = "k3s" ]; then
  DISTRO_SERVICE_TARGETS="k3s.service k3s-agent.service"
fi

CERT_DIR="/etc/dragonfly/certs"
DFGET_CONFIG="/etc/dragonfly/dfget.yaml"
DYNCONFIG="/etc/dragonfly/dynconfig.yaml"
# Bootstrap env is the only version source. The old /etc/nydus/versions.env
# convergence file may still carry v2 pins; it is not read by the v3 installer.
# Defaults live in the operator chart values; these constants only identify
# when the per-architecture checksum fallbacks below still apply.
DEFAULT_DRAGONFLY_CLIENT_VERSION="v1.5.14"
DEFAULT_NYDUS_VERSION="v3.0.0-rc.1-gorizond.1"
DEFAULT_NYDUS_SNAPSHOTTER_VERSION="v3.0.0-rc.1-gorizond.1"
DEFAULT_NYDUS_REPO="gorizond/nydus-assets"
# Nydus v3 ships the CLI/daemon as `nydus` (tarball root nydus-static) and the
# containerd proxy snapshotter as `nydus-snapshotter` (tarball root bin/).
NYDUS_VERSION="${NYDUS_VERSION:-${DEFAULT_NYDUS_VERSION}}"
NYDUS_BINARY="nydus"
NYDUS_SNAPSHOTTER_REPO="${NYDUS_SNAPSHOTTER_REPO:-${NYDUS_RELEASE_REPO:-${DEFAULT_NYDUS_REPO}}}"
NYDUS_SNAPSHOTTER_VERSION="${NYDUS_SNAPSHOTTER_VERSION:-${DEFAULT_NYDUS_SNAPSHOTTER_VERSION}}"
NYDUS_SNAPSHOTTER_BINARY="nydus-snapshotter"
# Optional official Nydus release fallback when the static store is not
# populated. The v3 tarball keeps `nydus` at its root (the upstream
# nydus-static/ layout is accepted too).
NYDUS_ALLOW_GITHUB="${NYDUS_ALLOW_GITHUB:-1}"
NYDUS_GITHUB_REPO="${NYDUS_GITHUB_REPO:-${NYDUS_RELEASE_REPO:-${DEFAULT_NYDUS_REPO}}}"
# Direct Dragonfly client tarball for dfdaemon/dfget. The first delivery must
# stay direct: dfget cannot use dfdaemon before dfdaemon exists.
DRAGONFLY_CLIENT_REPO="${DRAGONFLY_CLIENT_REPO:-${CLIENT_RELEASE_REPO:-dragonflyoss/client}}"
DRAGONFLY_CLIENT_VERSION="${DRAGONFLY_CLIENT_VERSION:-${CLIENT_VERSION:-${DEFAULT_DRAGONFLY_CLIENT_VERSION}}}"
DRAGONFLY_CLIENT_LIBC="${DRAGONFLY_CLIENT_LIBC:-gnu}"
DRAGONFLY_CLIENT_BINARIES="dfdaemon
dfget"
SCHEDULER_PORT=8002
# Scheduler server mTLS is opt-in through the Cluster annotation and is passed
# in as MTLS_ENABLED=1. dfdaemon talks to the scheduler over TLS only then;
# nydusd has no client mTLS, so Nydus scheduler P2P stays plaintext/unusable.
MTLS_ENABLED="${MTLS_ENABLED:-0}"
# Last-resort overlayfs fallback sandbox image. The node must be able to start
# even when the Nydus snapshotter cannot be installed and the cluster image
# registry is unreachable; this mirror-pinned OCI image is already published by
# the d7y stack.
FALLBACK_SANDBOX_IMAGE="nydus.negash.ru/rancher/mirrored-pause:3.10.2-oci"
PREFLIGHT_TIMEOUT="${P2P_PREFLIGHT_TIMEOUT:-3}"
BIN_DIR="${ROOT}/usr/local/bin"
NYDUS_BIN_DIR="${ROOT}/opt/nydus-snapshotter/bin/current"
NYDUS_BIN="${NYDUS_BIN_DIR}/nydus"
SNAPSHOTTER_BIN="${BIN_DIR}/nydus-snapshotter"
NYDUS_CONFIG_DIR="${ROOT}/etc/nydus-snapshotter"
NYDUS_CONFIG="${NYDUS_CONFIG_DIR}/config.yaml"
# P2P_ASSETS: auto (default) enables P2P asset fetch only with scheduler IPs
# and dfget; 1 forces it when prerequisites exist; 0 disables it.
P2P_ASSETS="${P2P_ASSETS:-auto}"
P2P_ASSETS_READY_TIMEOUT="${P2P_ASSETS_READY_TIMEOUT:-60}"
P2P_DFDAEMON_SOCKET="${P2P_DFDAEMON_SOCKET:-/var/run/dragonfly/dfdaemon.sock}"
P2P_DFGET_TIMEOUT="${P2P_DFGET_TIMEOUT:-10m}"
DFGET_BIN="${DFGET_BIN:-${BIN_DIR}/dfget}"
SERVICE_DIR="${ROOT}/etc/systemd/system"
RKE2_CONTAINERD_DIR="${ROOT}/var/lib/rancher/${DISTRO}/agent/etc/containerd"
NYDUS_DROPIN_DIR="${RKE2_CONTAINERD_DIR}/config-v3.toml.d"
NYDUS_DROPIN="${NYDUS_DROPIN_DIR}/90-nydus.toml"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
NYDUS_DROPIN_DECODED="${TMP}/90-nydus.toml"
NYDUS_SNAPSHOTTER_CONFIG_DECODED="${TMP}/nydus-snapshotter-config.yaml"

log() {
  printf 'p2p-install: %s\n' "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

write_file() {
  local path mode dir tmp
  path="$1"
  mode="$2"
  dir="$(dirname "$path")"
  mkdir -p "$dir"
  tmp="${path}.tmp.$$"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    chmod "$mode" "$path"
  else
    mv -f "$tmp" "$path"
  fi
}

# Nydus accepts a single scheduler_endpoint URL. SCHEDULER_IPS may carry
# several scheduler IPs; pick the first usable one, add :8002 when the entry
# has no port, and keep the YAML indentation when rewriting the value. With
# scheduler mTLS enabled, nydusd cannot authenticate, so the endpoint must stay
# empty instead of pointing at a TLS-only scheduler.
set_scheduler_endpoint() {
  local entry endpoint tmp
  entry=""
  if [ "$MTLS_ENABLED" = "1" ]; then
    # Never derive the Nydus endpoint from SCHEDULER_IPS on mTLS clusters.
    endpoint="''"
  else
    if [ -n "${SCHEDULER_IPS:-}" ]; then
      for entry in $(printf '%s' "$SCHEDULER_IPS" | tr ',' '\n' | tr -s '[:space:]' '\n'); do
        [ -n "$entry" ] || continue
        break
      done
    fi
    if [ -z "$entry" ]; then
      return 0
    fi
    case "$entry" in
      *:*) ;;
      *) entry="${entry}:${SCHEDULER_PORT:-8002}" ;;
    esac
    endpoint="http://${entry}"
  fi
  if [ ! -f "$NYDUS_CONFIG" ]; then
    log "warning: ${NYDUS_CONFIG} is missing; scheduler_endpoint left unchanged"
    return 0
  fi
  if ! grep -q '^[[:space:]]*scheduler_endpoint:' "$NYDUS_CONFIG"; then
    log "warning: ${NYDUS_CONFIG} has no scheduler_endpoint line; left unchanged"
    return 0
  fi
  tmp="${NYDUS_CONFIG}.tmp.$$"
  sed "s|^\([[:space:]]*scheduler_endpoint:\).*|\1 ${endpoint}|" "$NYDUS_CONFIG" > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$NYDUS_CONFIG"
  if [ "$MTLS_ENABLED" = "1" ]; then
    log "scheduler mTLS enabled; scheduler_endpoint left empty"
  else
    log "scheduler_endpoint set to ${endpoint}"
  fi
}


# curl <7.71 lacks --retry-all-errors, so transient 404s would not retry.
# Detect support once and fall back to an explicit retry loop on older curl.
CURL_RETRY_DELAY="${CURL_RETRY_DELAY:-2}"
CURL_RETRY_ALL_ERRORS="${CURL_RETRY_ALL_ERRORS:-}"

curl_supports_retry_all_errors() {
  local version major minor rest
  version="$(curl --version 2>/dev/null | head -n 1 | awk '{print $2}')"
  case "$version" in
    ""|*[!0-9.]*) return 1 ;;
  esac
  major="${version%%.*}"
  rest="${version#*.}"
  minor="${rest%%.*}"
  case "$major$minor" in
    *[!0-9]*) return 1 ;;
  esac
  [ "$major" -gt 7 ] || { [ "$major" -eq 7 ] && [ "$minor" -ge 71 ]; }
}

# curl_retry <curl args...>: retries static-store/client/nydus/snapshotter
# downloads without breaking older node curl.
curl_retry() {
  local attempts status
  if [ -z "$CURL_RETRY_ALL_ERRORS" ]; then
    if curl_supports_retry_all_errors; then
      CURL_RETRY_ALL_ERRORS=1
    else
      CURL_RETRY_ALL_ERRORS=0
    fi
  fi
  if [ "$CURL_RETRY_ALL_ERRORS" = "1" ]; then
    curl --retry 5 --retry-delay "$CURL_RETRY_DELAY" --retry-all-errors       --connect-timeout 10 --max-time 600 "$@"
    return
  fi
  attempts=0
  status=0
  while [ "$attempts" -lt 5 ]; do
    if curl --connect-timeout 10 --max-time 600 "$@"; then
      return 0
    fi
    status=$?
    attempts=$((attempts + 1))
    [ "$attempts" -lt 5 ] && sleep "$CURL_RETRY_DELAY"
  done
  return "$status"
}

# This installer is v3-only; a stale v2 pin is a hard error, not a downgrade.
case "$NYDUS_VERSION" in
  v3.*|latest) ;;
  *) die "v3-only installer: unsupported nydus version ${NYDUS_VERSION}" ;;
esac
case "$NYDUS_SNAPSHOTTER_VERSION" in
  v3.*|latest) ;;
  *) die "v3-only installer: unsupported nydus-snapshotter version ${NYDUS_SNAPSHOTTER_VERSION}" ;;
esac

# Match the RKE2/k3s node architecture instead of assuming amd64. armv7/armhf
# are called out explicitly because neither the Rust client nor the nydus
# release publishes an armv7 asset.
TARGET_ARCH="${TARGET_ARCH:-$(uname -m)}"
case "$TARGET_ARCH" in
  x86_64|amd64)
    HOST_ARCH="amd64"
    DRAGONFLY_CLIENT_ARCH_DEFAULT="x86_64"
    NYDUS_ARCH="amd64"
    ;;
  aarch64|arm64)
    HOST_ARCH="arm64"
    DRAGONFLY_CLIENT_ARCH_DEFAULT="aarch64"
    NYDUS_ARCH="arm64"
    ;;
  armv7l|armhf|armv6l)
    die "unsupported architecture ${TARGET_ARCH}: no armv7/armhf Dragonfly client or nydus assets; supported architectures are x86_64/amd64 and aarch64/arm64"
    ;;
  *)
    die "unsupported architecture ${TARGET_ARCH}: supported architectures are x86_64/amd64 and aarch64/arm64"
    ;;
esac
DRAGONFLY_CLIENT_ARCH="${DRAGONFLY_CLIENT_ARCH:-${DRAGONFLY_CLIENT_ARCH_DEFAULT}}"
DRAGONFLY_CLIENT_ROOT="${DRAGONFLY_CLIENT_ROOT:-dragonfly-client-${DRAGONFLY_CLIENT_VERSION}-${DRAGONFLY_CLIENT_ARCH}-unknown-linux-${DRAGONFLY_CLIENT_LIBC}}"
DRAGONFLY_CLIENT_ASSET="${DRAGONFLY_CLIENT_ASSET:-${DRAGONFLY_CLIENT_ROOT}.tar.gz}"
DRAGONFLY_CLIENT_URL="${DRAGONFLY_CLIENT_URL:-https://github.com/${DRAGONFLY_CLIENT_REPO}/releases/download/${DRAGONFLY_CLIENT_VERSION}/${DRAGONFLY_CLIENT_ASSET}}"
NYDUS_SNAPSHOTTER_ARCH="$HOST_ARCH"
case "$HOST_ARCH" in
  amd64)
    : "${CLIENT_SHA256:=${CLIENT_SHA256_AMD64:-}}"
    : "${NYDUS_SHA256:=${NYDUS_SHA256_AMD64:-}}"
    : "${NYDUS_SNAPSHOTTER_SHA256:=${NYDUS_SNAPSHOTTER_SHA256_AMD64:-}}"
    : "${NYDUS_SNAPSHOTTER_BINARY_SHA256:=${NYDUS_SNAPSHOTTER_BINARY_SHA256_AMD64:-}}"
    ;;
  arm64)
    : "${CLIENT_SHA256:=${CLIENT_SHA256_ARM64:-}}"
    : "${NYDUS_SHA256:=${NYDUS_SHA256_ARM64:-}}"
    : "${NYDUS_SNAPSHOTTER_SHA256:=${NYDUS_SNAPSHOTTER_SHA256_ARM64:-}}"
    : "${NYDUS_SNAPSHOTTER_BINARY_SHA256:=${NYDUS_SNAPSHOTTER_BINARY_SHA256_ARM64:-}}"
    ;;
esac
if [ -n "${CLIENT_SHA256:-}" ]; then
  DRAGONFLY_CLIENT_SHA256="${DRAGONFLY_CLIENT_SHA256:-${CLIENT_SHA256}}"
fi
if [ -n "${NYDUS_SHA256:-}" ]; then
  NYDUS_GITHUB_SHA256="${NYDUS_GITHUB_SHA256:-${NYDUS_SHA256}}"
fi
NYDUS_SNAPSHOTTER_ASSET="${NYDUS_SNAPSHOTTER_ASSET:-nydus-snapshotter-${NYDUS_SNAPSHOTTER_VERSION}-linux-${NYDUS_SNAPSHOTTER_ARCH}.tar.gz}"

# Per-architecture SHA-256 pins are only a last-resort fallback for the v3
# version shipped in the operator chart. Any other version must provide its
# checksums through the environment (the operator/host-sync does).
case "$HOST_ARCH" in
  amd64)
    if [ "$DRAGONFLY_CLIENT_VERSION" = "$DEFAULT_DRAGONFLY_CLIENT_VERSION" ]; then
      : "${DRAGONFLY_CLIENT_SHA256:=ba080e62f1626ab2fc2a5a0629a5cd912cc15099508820403108abbe2f75b1f7}"
    fi
    if [ "$NYDUS_VERSION" = "$DEFAULT_NYDUS_VERSION" ]; then
      : "${NYDUS_GITHUB_SHA256:=c45cb5177e57dc337ecc2d36fdb2db8344507ec521f685ad0989fe30a70db1cc}"
    fi
    if [ "$NYDUS_SNAPSHOTTER_VERSION" = "$DEFAULT_NYDUS_SNAPSHOTTER_VERSION" ]; then
      : "${NYDUS_SNAPSHOTTER_SHA256:=8ba353c4b8e900baeb3143c8f2ae9a91c150268470d559086165d98b584e2225}"
      : "${NYDUS_SNAPSHOTTER_BINARY_SHA256:=ff9b125ff4ee584d16a814d688ad93f833b3d7788bcd32ef06b5d0c937754992}"
    fi
    ;;
  arm64)
    if [ "$DRAGONFLY_CLIENT_VERSION" = "$DEFAULT_DRAGONFLY_CLIENT_VERSION" ]; then
      : "${DRAGONFLY_CLIENT_SHA256:=370ff792a1c6957a7244b770d6cd12792668e326b2282b3017fea2cbfa3510af}"
    fi
    ;;
esac
if [ "$DRAGONFLY_CLIENT_VERSION" != "$DEFAULT_DRAGONFLY_CLIENT_VERSION" ] && [ -z "${DRAGONFLY_CLIENT_SHA256:-}" ]; then
  die "DRAGONFLY_CLIENT_SHA256 is required for non-default dragonfly-client ${DRAGONFLY_CLIENT_VERSION}"
fi
[ -n "${NYDUS_GITHUB_SHA256:-}" ] || die "NYDUS_GITHUB_SHA256 is required for nydus ${NYDUS_VERSION} ${HOST_ARCH}"
[ -n "${NYDUS_SNAPSHOTTER_SHA256:-}" ] || die "NYDUS_SNAPSHOTTER_SHA256 is required for nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${HOST_ARCH}"
[ -n "${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}" ] || die "NYDUS_SNAPSHOTTER_BINARY_SHA256 is required for nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${HOST_ARCH}"

log "target ${TARGET_ARCH}: host=${HOST_ARCH} client=${DRAGONFLY_CLIENT_ARCH} nydus=${NYDUS_ARCH} snapshotter=${NYDUS_SNAPSHOTTER_ARCH}"
log "pins: client ${DRAGONFLY_CLIENT_VERSION} ${DRAGONFLY_CLIENT_SHA256}, nydus ${NYDUS_VERSION} ${NYDUS_GITHUB_SHA256:-unavailable}, snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${NYDUS_SNAPSHOTTER_SHA256:-unavailable} (binary ${NYDUS_SNAPSHOTTER_BINARY_SHA256:-unavailable})"

detect_containerd_major() {
  local candidate version
  candidate="${ROOT}/var/lib/rancher/${DISTRO}/bin/containerd"
  if [ ! -x "$candidate" ]; then
    candidate="$(command -v containerd || true)"
  fi
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    version="$("$candidate" --version 2>/dev/null || true)"
    case " $version " in
      *" v2."*|*" 2."*) printf '2'; return ;;
      *) printf '1'; return ;;
    esac
  fi
  # New VMs usually run this script before RKE2/k3s installs containerd. The
  # target releases use containerd 2.x, so prefer the v3 drop-in path.
  log "warning: containerd version not detected; using the containerd 2.x v3 config"
  printf '2'
}

# Direct asset helpers. The first dfdaemon/dfget delivery is always direct;
# P2P is only used for the nydus/snapshotter payloads after that.
sha256_of() {
  local sum
  sum="$(sha256sum "$1")"
  printf '%s' "${sum%% *}"
}

verify_sha256() {
  local file expected label actual
  file="$1"
  expected="$2"
  label="$3"
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to verify ${label}"
  [ -n "$expected" ] || die "missing SHA256 for ${label}"
  actual="$(sha256_of "$file")"
  if [ "$actual" != "$expected" ]; then
    log "checksum mismatch for ${label}: got ${actual} want ${expected}"
    return 1
  fi
  return 0
}

# Prefer the release-provided checksum sidecar (.sha256sum or .sha256). The
# caller's pinned fallback is used only when the release publishes no checksum
# asset (the Dragonfly client release has none).
resolve_checksum() {
  local url fallback suffix sum_file sum
  url="$1"
  fallback="${2:-}"
  case "$url" in
    *dragonfly-client*)
      if [ -n "$fallback" ]; then
        printf '%s' "$fallback"
        return 0
      fi
      ;;
  esac
  for suffix in .sha256sum .sha256; do
    sum_file="${TMP}/checksum.$$"
    if curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 -o "$sum_file" "${url}${suffix}" && [ -s "$sum_file" ]; then
      IFS=' ' read -r sum _ < "$sum_file"
      rm -f "$sum_file"
      if [ -n "$sum" ]; then
        printf '%s' "$sum"
        return 0
      fi
    fi
    rm -f "$sum_file"
  done
  if [ -n "$fallback" ]; then
    printf '%s' "$fallback"
    return 0
  fi
  return 1
}

nydus_github_tarball_url() {
  local base="https://github.com/${NYDUS_GITHUB_REPO}/releases"
  if [ "$NYDUS_VERSION" = "latest" ]; then
    printf '%s/latest/download/nydus-static-latest-linux-%s.tgz' "$base" "$NYDUS_ARCH"
  else
    printf '%s/download/%s/nydus-static-%s-linux-%s.tgz' "$base" "$NYDUS_VERSION" "$NYDUS_VERSION" "$NYDUS_ARCH"
  fi
}

DRAGONFLY_CLIENT_DIR=""

ensure_dragonfly_client_assets() {
  local dir tarball
  if [ -n "$DRAGONFLY_CLIENT_DIR" ]; then
    return 0
  fi
  dir="${TMP}/dragonfly-client"
  tarball="${dir}/${DRAGONFLY_CLIENT_ASSET}"
  mkdir -p "$dir"
  log "downloading direct Dragonfly client ${DRAGONFLY_CLIENT_VERSION}: ${DRAGONFLY_CLIENT_URL}"
  if ! curl_retry -fL -o "$tarball" "$DRAGONFLY_CLIENT_URL"; then
    log "Dragonfly client tarball unavailable: ${DRAGONFLY_CLIENT_URL}"
    return 1
  fi
  if ! resolved="$(resolve_checksum "$DRAGONFLY_CLIENT_URL" "$DRAGONFLY_CLIENT_SHA256")"; then
    log "warning: no checksum available for dragonfly-client ${DRAGONFLY_CLIENT_VERSION}: ${DRAGONFLY_CLIENT_URL}; continuing without dfdaemon/dfget"
    return 1
  fi
  if ! verify_sha256 "$tarball" "$resolved" "dragonfly-client ${DRAGONFLY_CLIENT_VERSION}"; then
    log "warning: direct client tarball checksum verification failed: ${DRAGONFLY_CLIENT_URL}; continuing without dfdaemon/dfget"
    return 1
  fi
  if ! tar -xzf "$tarball" -C "$dir"; then
    log "invalid Dragonfly client tarball: ${DRAGONFLY_CLIENT_URL}"
    return 1
  fi
  if [ ! -d "${dir}/${DRAGONFLY_CLIENT_ROOT}" ]; then
    log "Dragonfly client tarball has no ${DRAGONFLY_CLIENT_ROOT} directory"
    return 1
  fi
  DRAGONFLY_CLIENT_DIR="${dir}/${DRAGONFLY_CLIENT_ROOT}"
}

# dfdaemon/dfget come from the static store or the pinned client tarball. Both
# are direct; using dfget here would be the chicken-and-egg case.
install_direct_client_binary() {
  local name out url
  name="$1"
  out="$2"
  for url in \
    "${STATIC_URL%/}/client/${DRAGONFLY_CLIENT_VERSION}/${HOST_ARCH}/${name}" \
    "${STATIC_URL%/}/bin/${name}"; do
    if curl_retry -fsSL -o "$out" "$url" && [ -s "$out" ]; then
      chmod 0755 "$out"
      log "direct client ${name}: using static store ${url}"
      return 0
    fi
  done
  rm -f "$out"
  if ensure_dragonfly_client_assets && [ -s "${DRAGONFLY_CLIENT_DIR}/${name}" ]; then
    cp "${DRAGONFLY_CLIENT_DIR}/${name}" "$out"
    chmod 0755 "$out"
    log "direct client ${name}: using client tarball ${DRAGONFLY_CLIENT_VERSION}"
    return 0
  fi
  return 1
}

install_direct_client_binaries() {
  local binary tmp dfdaemon_ok dfget_ok
  dfdaemon_ok=1
  dfget_ok=1
  for binary in $DRAGONFLY_CLIENT_BINARIES; do
    tmp="${BIN_DIR}/.${binary}.tmp.$$"
    if install_direct_client_binary "$binary" "$tmp"; then
      mv -f "$tmp" "${BIN_DIR}/${binary}"
      continue
    fi
    rm -f "$tmp"
    if [ "$binary" = "dfdaemon" ]; then
      dfdaemon_ok=0
      log "warning: dfdaemon ${DRAGONFLY_CLIENT_VERSION} is unavailable; host dfdaemon services will stay disabled"
    else
      dfget_ok=0
      log "warning: dfget ${DRAGONFLY_CLIENT_VERSION} is unavailable; P2P asset fetch will be disabled"
    fi
  done
  if [ "$dfdaemon_ok" != "1" ] || [ "$dfget_ok" != "1" ]; then
    # Missing client binaries never force the overlayfs fallback. Nydus is the
    # CRI snapshotter and must stay installed; only the dfdaemon helpers and
    # P2P asset fetch are optional.
    fallback_direct "dfdaemon/dfget client binaries are incomplete; nydus v3 stays installed"
  fi
}

p2p_assets_requested() {
  case "${P2P_ASSETS:-auto}" in
    0|false|no|off)
      return 1
      ;;
    1|true|yes|on|auto|"")
      return 0
      ;;
    *)
      log "warning: invalid P2P_ASSETS=${P2P_ASSETS}; treating as auto"
      P2P_ASSETS="auto"
      return 0
      ;;
  esac
}

p2p_assets_available() {
  p2p_assets_requested || return 1
  if [ "$DIRECT_REGISTRY" = "1" ]; then
    return 1
  fi
  if [ -z "${SCHEDULER_IPS:-}" ]; then
    [ "${P2P_ASSETS}" = "1" ] && log "P2P_ASSETS=1 but SCHEDULER_IPS is empty; using direct asset downloads"
    return 1
  fi
  if [ ! -x "$DFGET_BIN" ]; then
    [ "${P2P_ASSETS}" = "1" ] && log "P2P_ASSETS=1 but dfget is missing at ${DFGET_BIN}; using direct asset downloads"
    return 1
  fi
  return 0
}

p2p_fetch() {
  local url out digest
  local -a args
  url="$1"
  out="$2"
  digest="${3:-}"
  [ -x "$DFGET_BIN" ] || return 1
  args=(--scheduling-policy always --endpoint "$P2P_DFDAEMON_SOCKET" --timeout "$P2P_DFGET_TIMEOUT")
  if [ -n "$digest" ]; then
    case "$digest" in
      sha256:*) ;;
      *) digest="sha256:${digest}" ;;
    esac
    args+=(--digest "$digest")
  fi
  log "P2P fetch: ${url}"
  if "$DFGET_BIN" "${args[@]}" "$url" -O "$out" && [ -s "$out" ]; then
    log "P2P fetch ok: ${url}"
    return 0
  fi
  log "P2P fetch failed; using direct fallback: ${url}"
  rm -f "$out"
  return 1
}

wait_for_dfdaemon_socket() {
  local waited=0
  while [ "$waited" -lt "$P2P_ASSETS_READY_TIMEOUT" ]; do
    if [ -S "$P2P_DFDAEMON_SOCKET" ]; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# Start the already-installed first dfdaemon so dfget can fetch the remaining
# assets through P2P. A missing/timed-out socket is not fatal: the caller
# switches to direct downloads.
start_dfdaemon_for_assets() {
  if [ "$REAL_ROOT" != "1" ] || [ "${SKIP_SYSTEMD:-0}" = "1" ]; then
    log "systemd is disabled; assuming the pre-existing dfdaemon socket is usable for P2P asset fetch"
    return 0
  fi
  command -v systemctl >/dev/null 2>&1 || {
    log "systemctl is unavailable; using direct asset downloads"
    return 1
  }
  systemctl daemon-reload || {
    log "systemctl daemon-reload failed; using direct asset downloads"
    return 1
  }
  if ! systemctl start dfdaemon-bootstrap.service; then
    log "dfdaemon-bootstrap.service did not start; using direct asset downloads"
    return 1
  fi
  if wait_for_dfdaemon_socket; then
    log "dfdaemon socket ready for P2P asset fetch: ${P2P_DFDAEMON_SOCKET}"
    return 0
  fi
  log "dfdaemon socket ${P2P_DFDAEMON_SOCKET} was not ready after ${P2P_ASSETS_READY_TIMEOUT}s; falling back to direct asset downloads"
  systemctl stop dfdaemon-bootstrap.service >/dev/null 2>&1 || true
  return 1
}

# Prefer the pinned GitHub tarball over P2P, then the static-store mirror.
# Every source is checked against NYDUS_GITHUB_SHA256.
download_nydus_tarball() {
  local p2p_ready="$1" out="$2" github_url candidate checksum
  github_url="$(nydus_github_tarball_url)"
  checksum="$(resolve_checksum "$github_url" "$NYDUS_GITHUB_SHA256")" \
    || die "no checksum available for nydus ${NYDUS_VERSION}: ${github_url}"
  rm -f "$out"
  if [ "$p2p_ready" = "1" ] && p2p_fetch "$github_url" "$out" "$checksum"; then
    if verify_sha256 "$out" "$checksum" "nydus ${NYDUS_VERSION} (P2P)"; then
      log "nydus tarball: using P2P"
      return 0
    fi
    log "nydus P2P tarball failed checksum verification; discarding"
    rm -f "$out"
  fi
  for candidate in \
    "${STATIC_URL%/}/nydus/${NYDUS_VERSION}/${HOST_ARCH}/nydus-static.tgz" \
    "${STATIC_URL%/}/nydus/${NYDUS_VERSION}/nydus-static.tgz" \
    "${STATIC_URL%/}/bin/nydus-static.tgz"; do
    if curl_retry -fsSL -o "$out" "$candidate" && [ -s "$out" ]; then
      if verify_sha256 "$out" "$checksum" "nydus ${NYDUS_VERSION} (static store)"; then
        log "nydus tarball: using static store ${candidate}"
        return 0
      fi
      die "checksum verification failed for ${candidate}"
    fi
  done
  if [ "${NYDUS_ALLOW_GITHUB:-1}" != "1" ]; then
    log "nydus static store unavailable and NYDUS_ALLOW_GITHUB=0; not trying GitHub"
    return 1
  fi
  log "nydus static store unavailable; trying GitHub release ${github_url}"
  if ! curl_retry -fL -o "$out" "$github_url"; then
    log "nydus GitHub release unavailable: ${github_url}"
    return 1
  fi
  verify_sha256 "$out" "$checksum" "nydus ${NYDUS_VERSION} (GitHub)" \
    || die "checksum verification failed for ${github_url}"
  log "nydus tarball: using GitHub release"
  return 0
}

install_nydus_asset() {
  local p2p_ready="$1" src tmp
  if ! download_nydus_tarball "$p2p_ready" "${TMP}/nydus-static.tgz"; then
    return 1
  fi
  rm -rf "${TMP}/nydus-extract"
  mkdir -p "${TMP}/nydus-extract"
  if ! tar -xzf "${TMP}/nydus-static.tgz" -C "${TMP}/nydus-extract"; then
    log "nydus tarball is invalid"
    return 1
  fi
  src="${TMP}/nydus-extract/nydus-static/${NYDUS_BINARY}"
  if [ ! -s "$src" ]; then
    # The gorizond v3 release keeps the binary at the tarball root; support
    # the upstream nydus-static/ layout as well.
    src="${TMP}/nydus-extract/${NYDUS_BINARY}"
  fi
  if [ ! -s "$src" ]; then
    log "nydus tarball is missing nydus-static/${NYDUS_BINARY} or ${NYDUS_BINARY}"
    return 1
  fi
  if [ -n "${NYDUS_BINARY_SHA256:-}" ] && ! verify_sha256 "$src" "$NYDUS_BINARY_SHA256" "nydus ${NYDUS_VERSION} binary"; then
    return 1
  fi
  mkdir -p "$NYDUS_BIN_DIR"
  tmp="${NYDUS_BIN}.tmp.$$"
  cp "$src" "$tmp"
  chmod 0755 "$tmp"
  mv -f "$tmp" "$NYDUS_BIN"
}

nydus_snapshotter_release_url() {
  local base="https://github.com/${NYDUS_SNAPSHOTTER_REPO}/releases"
  if [ "$NYDUS_SNAPSHOTTER_VERSION" = "latest" ]; then
    printf '%s/latest/download/%s' "$base" "$NYDUS_SNAPSHOTTER_ASSET"
  else
    printf '%s/download/%s/%s' "$base" "$NYDUS_SNAPSHOTTER_VERSION" "$NYDUS_SNAPSHOTTER_ASSET"
  fi
}

# The v3 tarball contains bin/nydus-snapshotter. Verify both the tarball and
# the extracted binary before installing it.
extract_nydus_snapshotter_binary() {
  local tarball="$1" out="$2" extract
  extract="${TMP}/snapshotter-extract-$$"
  rm -rf "$extract"
  mkdir -p "$extract"
  if ! tar -xzf "$tarball" -C "$extract"; then
    log "invalid nydus-snapshotter tarball: ${tarball}"
    rm -rf "$extract"
    return 1
  fi
  if [ ! -s "${extract}/bin/${NYDUS_SNAPSHOTTER_BINARY}" ]; then
    log "nydus-snapshotter tarball is missing bin/${NYDUS_SNAPSHOTTER_BINARY}: ${tarball}"
    rm -rf "$extract"
    return 1
  fi
  cp "${extract}/bin/${NYDUS_SNAPSHOTTER_BINARY}" "$out"
  chmod 0755 "$out"
  rm -rf "$extract"
  if [ -n "${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}" ]; then
    if ! verify_sha256 "$out" "$NYDUS_SNAPSHOTTER_BINARY_SHA256" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} binary"; then
      rm -f "$out"
      return 1
    fi
  fi
  return 0
}

# Fetch the release tarball through P2P, static store, then GitHub; verify the
# tarball SHA-256 and the extracted binary SHA-256 before install.
install_nydus_snapshotter_asset() {
  local p2p_ready="$1" out="$2" url expected candidate tarball
  url="$(nydus_snapshotter_release_url)"
  tarball="${out}.tgz"
  rm -f "$out" "$tarball"
  expected="$(resolve_checksum "$url" "${NYDUS_SNAPSHOTTER_SHA256:-}")" \
    || { log "no checksum available for nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${HOST_ARCH}: ${url}"; return 1; }
  if [ "$p2p_ready" = "1" ] && p2p_fetch "$url" "$tarball" "$expected"; then
    if verify_sha256 "$tarball" "$expected" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} tarball (P2P)" &&
      extract_nydus_snapshotter_binary "$tarball" "$out"; then
      log "nydus-snapshotter: using P2P"
      rm -f "$tarball"
      return 0
    fi
    log "nydus P2P snapshotter failed verification; discarding"
    rm -f "$tarball" "$out"
  fi
  for candidate in \
    "${STATIC_URL%/}/snapshotter/${NYDUS_SNAPSHOTTER_VERSION}/${HOST_ARCH}/${NYDUS_SNAPSHOTTER_ASSET}" \
    "${STATIC_URL%/}/bin/${NYDUS_SNAPSHOTTER_ASSET}" \
    "$url"; do
    if curl_retry -fsSL -o "$tarball" "$candidate" && [ -s "$tarball" ]; then
      if ! verify_sha256 "$tarball" "$expected" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} tarball"; then
        rm -f "$tarball"
        die "checksum verification failed for ${candidate}"
      fi
      if extract_nydus_snapshotter_binary "$tarball" "$out"; then
        log "nydus-snapshotter: using ${candidate}"
        rm -f "$tarball"
        return 0
      fi
      rm -f "$tarball"
      die "nydus-snapshotter tarball failed binary verification: ${candidate}"
    fi
  done
  rm -f "$tarball"
  return 1
}

for key in MANAGER_GRPC STATIC_URL SCHEDULER_CLUSTER_ID CA_CRT_B64 CLIENT_CRT_B64 CLIENT_KEY_B64 NYDUS_DROPIN_B64 NYDUS_SNAPSHOTTER_CONFIG_B64; do
  if [ -z "${!key:-}" ]; then
    die "bootstrap env is missing $key"
  fi
done

# Decode the single v3 drop-in before any download so a bad payload fails fast.
if ! printf '%s' "$NYDUS_DROPIN_B64" | base64 -d > "$NYDUS_DROPIN_DECODED"; then
  die "NYDUS_DROPIN_B64 is not valid base64"
fi
if [ ! -s "$NYDUS_DROPIN_DECODED" ]; then
  die "NYDUS_DROPIN_B64 decoded to an empty drop-in"
fi
if ! printf '%s' "$NYDUS_SNAPSHOTTER_CONFIG_B64" | base64 -d > "$NYDUS_SNAPSHOTTER_CONFIG_DECODED"; then
  die "NYDUS_SNAPSHOTTER_CONFIG_B64 is not valid base64"
fi
if [ ! -s "$NYDUS_SNAPSHOTTER_CONFIG_DECODED" ]; then
  die "NYDUS_SNAPSHOTTER_CONFIG_B64 decoded to an empty config"
fi

case "$MANAGER_GRPC" in
  https://*) ;;
  *) die "manager_grpc must use https://" ;;
esac
MANAGER_ADDR="${MANAGER_GRPC#*://}"
MANAGER_ADDR="${MANAGER_ADDR%%/*}"
case "$MANAGER_ADDR" in
  ""|*[!A-Za-z0-9.:\[\]-]*) die "manager_grpc has an invalid host" ;;
esac
case "$MANAGER_ADDR" in
  *:*) ;;
  *) MANAGER_ADDR="${MANAGER_ADDR}:443" ;;
esac

case "$STATIC_URL" in
  http://*|https://*) ;;
  *) die "static_url must use http:// or https://" ;;
esac
case "$STATIC_URL" in
  *" "*|*$'\t'*) die "static_url contains whitespace" ;;
esac
STATIC_URL="${STATIC_URL%/}"

case "$NYDUS_SNAPSHOTTER_ASSET" in
  ""|*[!A-Za-z0-9._-]*) die "nydus_snapshotter_asset is not a valid release asset name" ;;
esac
case "$NYDUS_SNAPSHOTTER_REPO" in
  ""|*[!A-Za-z0-9._/-]*|*/*/*) die "nydus_snapshotter_repo must be owner/repo" ;;
esac
case "$NYDUS_SNAPSHOTTER_REPO" in
  */*) ;;
  *) die "nydus_snapshotter_repo must be owner/repo" ;;
esac
if [ "$NYDUS_SNAPSHOTTER_VERSION" != "latest" ]; then
  case "$NYDUS_SNAPSHOTTER_VERSION" in
    v[A-Za-z0-9._-]*) ;;
    *) die "nydus_snapshotter_version must be latest or a v* release tag" ;;
  esac
fi

case "$SCHEDULER_CLUSTER_ID" in
  ""|*[!0-9]*) die "scheduler_cluster_id must be a non-negative integer" ;;
esac
# 0 is the pre-registration placeholder for the first seed node.
if [ "$SCHEDULER_CLUSTER_ID" -lt 0 ] 2>/dev/null; then
  die "scheduler_cluster_id must be a non-negative integer"
fi

# 0 = normal P2P path; 1 = P2P unavailable, nydus kept in direct-registry mode.
DIRECT_REGISTRY=0

write_overlayfs_template() {
  local major template sandbox_dropin
  major="${CONTAINERD_MAJOR:-$(detect_containerd_major)}"
  mkdir -p "$RKE2_CONTAINERD_DIR"
  case "$major" in
    2)
      # containerd 2.x reads the nydus drop-in from config-v3.toml.d. Remove it
      # only when nydus itself cannot be installed, so overlayfs remains usable.
      # Pin the sandbox pause image through a separate drop-in so the fallback
      # node can start even when the registry pull path is broken.
      rm -f "$NYDUS_DROPIN"
      sandbox_dropin="${NYDUS_DROPIN_DIR}/90-overlayfs-sandbox.toml"
      write_file "$sandbox_dropin" 0644 <<TOML
[plugins."io.containerd.cri.v1.images".pinned_images]
  sandbox = "$FALLBACK_SANDBOX_IMAGE"
TOML
      log "overlayfs fallback: removed ${NYDUS_DROPIN}; pinned sandbox image ${FALLBACK_SANDBOX_IMAGE}"
      ;;
    *)
      # RKE2's "base" template already defines the CRI tables, so appending
      # them again is invalid TOML. Keep the template to the base and pin the
      # sandbox image/snapshotter through the imported config.toml.d drop-in
      # using root dotted keys.
      template="${RKE2_CONTAINERD_DIR}/config.toml.tmpl"
      write_file "$template" 0644 <<'TOML'
{{ template "base" . }}
TOML
      sandbox_dropin="${RKE2_CONTAINERD_DIR}/config.toml.d/90-overlayfs.toml"
      write_file "$sandbox_dropin" 0644 <<TOML
plugins."io.containerd.grpc.v1.cri".sandbox_image = "$FALLBACK_SANDBOX_IMAGE"
plugins."io.containerd.grpc.v1.cri".containerd.snapshotter = "overlayfs"
TOML
      log "overlayfs containerd template written to ${template}; pinned sandbox image ${FALLBACK_SANDBOX_IMAGE} in ${sandbox_dropin}"
      ;;
  esac
}

start_nydus_timers() {
  if [ "$REAL_ROOT" = "1" ] && [ "${SKIP_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
    if [ -f "${SERVICE_DIR}/nydus-updater.timer" ]; then
      systemctl start nydus-updater.timer >/dev/null 2>&1 || true
    fi
  fi
}

# P2P/dfdaemon unavailable: keep the v3 snapshotter, containerd drop-in, and
# units installed. The snapshotter falls back to the origin registry while the
# dfdaemon proxy endpoint is absent and can use it later if it appears.
fallback_direct() {
  DIRECT_REGISTRY=1
  log "P2P unavailable: $*; keeping nydus v3 in direct-registry mode"
  start_nydus_timers
  if [ "$REAL_ROOT" = "1" ] && [ "${SKIP_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now dfdaemon-bootstrap.service dfdaemon-bootstrap-boot.service dfdaemon-bootstrap-switch.timer >/dev/null 2>&1 || true
  fi
  log "nydus v3 snapshotter, drop-in, and updater stay installed; dfdaemon is optional"
  return 0
}

# Hard nydus install failure: the snapshotter cannot run, so fall back to the
# RKE2 overlayfs snapshotter to keep the node bootable.
fallback_overlayfs() {
  log "nydus v3 unavailable: $*; using overlayfs so the node can boot"
  write_overlayfs_template
  if [ "$REAL_ROOT" = "1" ] && [ "${SKIP_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now dfdaemon-bootstrap.service dfdaemon-bootstrap-boot.service nydus-snapshotter.service nydus-updater.timer dfdaemon-bootstrap-switch.timer >/dev/null 2>&1 || true
  fi
  log "nydus services are disabled; overlayfs is the CRI snapshotter"
  exit 0
}

write_nydus_dropin() {
  mkdir -p "$NYDUS_DROPIN_DIR"
  write_file "$NYDUS_DROPIN" 0644 < "$NYDUS_DROPIN_DECODED"
}

write_nydus_unit() {
  write_file "${SERVICE_DIR}/nydus-snapshotter.service" 0644 <<'UNIT'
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
}

restart_container_runtime() {
  local unit
  for unit in containerd.service $DISTRO_SERVICE_TARGETS; do
    if systemctl list-unit-files --type=service 2>/dev/null | grep -q "^${unit}"; then
      systemctl restart "$unit" || log "warning: failed to restart ${unit}"
    fi
  done
}

tcp_check() {
  local host port
  host="$1"
  port="$2"
  timeout "$PREFLIGHT_TIMEOUT" bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1
}

preflight() {
  local manager_host manager_port ip scheduler_ok
  if [ "${SKIP_PREFLIGHT:-0}" = "1" ]; then
    log "preflight skipped"
    return 0
  fi
  manager_host="${MANAGER_ADDR%:*}"
  manager_port="${MANAGER_ADDR##*:}"
  manager_host="${manager_host#[}"
  manager_host="${manager_host%]}"
  if ! tcp_check "$manager_host" "$manager_port"; then
    fallback_direct "manager gRPC ${manager_host}:${manager_port} is unreachable"
  fi
  scheduler_ok=0
  for ip in $(printf '%s' "$SCHEDULER_IPS" | tr ',' '\n'); do
    ip="${ip//[[:space:]]/}"
    [ -n "$ip" ] || continue
    if tcp_check "$ip" "$SCHEDULER_PORT"; then
      scheduler_ok=1
      break
    fi
  done
  if [ "$scheduler_ok" != "1" ]; then
    fallback_direct "no scheduler IP is reachable on port ${SCHEDULER_PORT}"
  fi
  log "preflight ok: manager ${manager_host}:${manager_port}, scheduler IPs ${SCHEDULER_IPS}"
}

if [ -n "${SCHEDULER_IPS:-}" ]; then
  preflight
else
  log "scheduler IPs are empty; installing nydus and dfdaemon without starting dfdaemon-bootstrap"
fi

# Declarative boot-time module loading for the v3 stack. The snapshotter runs
# its own nydus daemon over FUSE and consumes EROFS images.
write_file "${ROOT}/etc/modules-load.d/nydus.conf" 0644 <<'MODULES'
erofs
fuse
MODULES

mkdir -p \
  "${ROOT}${CERT_DIR}" \
  "$BIN_DIR" \
  "$NYDUS_BIN_DIR" \
  "$NYDUS_CONFIG_DIR" \
  "${ROOT}/etc/nydus-snapshotter/certs.d" \
  "${ROOT}/var/lib/nydus-snapshotter" \
  "${ROOT}/run/nydus-snapshotter" \
  "$SERVICE_DIR" \
  "$RKE2_CONTAINERD_DIR" \
  "${ROOT}/var/lib/dragonfly"

if ! printf '%s' "$CA_CRT_B64" | base64 -d > "$TMP/ca.crt"; then
  die "CA_CRT_B64 is not valid base64"
fi
if ! printf '%s' "$CLIENT_CRT_B64" | base64 -d > "$TMP/tls.crt"; then
  die "CLIENT_CRT_B64 is not valid base64"
fi
if ! printf '%s' "$CLIENT_KEY_B64" | base64 -d > "$TMP/tls.key"; then
  die "CLIENT_KEY_B64 is not valid base64"
fi
for file in "$TMP/ca.crt" "$TMP/tls.crt" "$TMP/tls.key"; do
  if [ ! -s "$file" ]; then
    die "decoded certificate material is empty"
  fi
done

write_file "${ROOT}${CERT_DIR}/ca.crt" 0644 < "$TMP/ca.crt"
write_file "${ROOT}${CERT_DIR}/tls.crt" 0644 < "$TMP/tls.crt"
write_file "${ROOT}${CERT_DIR}/tls.key" 0600 < "$TMP/tls.key"

# P2P data upload is intentionally plaintext here. Scheduler control uses
# client mTLS with caCert/cert/key directly under scheduler only when the
# Cluster opted into scheduler mTLS; the default is plaintext scheduler gRPC.
# The proxy scheduling rules match the chart client config so registry
# blobs/manifests use Dragonfly P2P. The operator's p2p-data-tls annotation
# does not apply to this pre-cluster bootstrap config.
{
  if [ "$MTLS_ENABLED" = "1" ]; then
    printf 'scheduler:\n  caCert: "%s/ca.crt"\n  cert: "%s/tls.crt"\n  key: "%s/tls.key"\n' \
      "$CERT_DIR" "$CERT_DIR" "$CERT_DIR"
  fi
  cat <<EOF
proxy:
  rules:
    - regex: blobs/sha256.*
      schedulingPolicy: always
    - regex: manifests/sha256.*
      schedulingPolicy: always
host:
  schedulerClusterID: $SCHEDULER_CLUSTER_ID
EOF
} | write_file "${ROOT}${DFGET_CONFIG}" 0644

if [ -n "${SCHEDULER_IPS:-}" ]; then
  addrs=""
  old_ifs="$IFS"
  IFS=','
  for ip in $SCHEDULER_IPS; do
    ip="${ip//[[:space:]]/}"
    [ -n "$ip" ] || continue
    addrs="${addrs}${addrs:+, }\"${ip}:${SCHEDULER_PORT}\""
  done
  IFS="$old_ifs"
  write_file "${ROOT}${DYNCONFIG}" 0644 <<EOF
scheduler:
  addrs: [${addrs}]
EOF
  printf '%s\n' "$SCHEDULER_IPS" | write_file "${ROOT}/etc/dragonfly/scheduler-ips" 0644
else
  write_file "${ROOT}${DYNCONFIG}" 0644 <<'EOF'
scheduler:
  addrs: []
EOF
  rm -f "${ROOT}/etc/dragonfly/scheduler-ips"
fi

# v3 snapshotter config and unit. The unit keeps the artifact name without a
# -v3 suffix so the host has one snapshotter service.
write_file "$NYDUS_CONFIG" 0644 < "$NYDUS_SNAPSHOTTER_CONFIG_DECODED"
set_scheduler_endpoint
if [ "$MTLS_ENABLED" = "1" ]; then
  printf '1\n' | write_file "${ROOT}/etc/dragonfly/mtls-enabled" 0644
  log "warning: scheduler mTLS is enabled; nydusd has no mTLS support, so Nydus direct scheduler P2P is unavailable"
else
  rm -f "${ROOT}/etc/dragonfly/mtls-enabled"
fi
write_nydus_unit

# dfdaemon stays installed: it is the first-hop P2P asset fetcher during
# bootstrap and the node's containerd registry mirror. scheduler_endpoint only
# configures Nydus blob reads; it does not replace dfdaemon.
write_file "${SERVICE_DIR}/dfdaemon-bootstrap.service" 0644 <<UNIT
[Unit]
Description=Dragonfly bootstrap dfdaemon
Documentation=https://d7y.io
After=network-online.target
Wants=network-online.target
Before=${DISTRO_SERVICE_TARGETS}
ConditionPathExists=/etc/dragonfly/dfget.yaml
ConditionPathExists=/etc/dragonfly/scheduler-ips

[Service]
Type=simple
ExecStart=/usr/local/bin/dfdaemon --config /etc/dragonfly/dfget.yaml
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT

# A boot helper starts the host bootstrap even if the previous shutdown left it
# disabled after the switch. Wants= starts it regardless of enablement; the
# switch can then disable it when the in-cluster client takes over.
write_file "${SERVICE_DIR}/dfdaemon-bootstrap-boot.service" 0644 <<UNIT
[Unit]
Description=Start host dfdaemon bootstrap before RKE2
Documentation=https://d7y.io
After=local-fs.target
Wants=dfdaemon-bootstrap.service
Before=dfdaemon-bootstrap.service ${DISTRO_SERVICE_TARGETS}
ConditionPathExists=/etc/dragonfly/dfget.yaml

[Service]
Type=oneshot
ExecStart=/bin/true
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

# Host-only switch: the in-cluster client DaemonSet is the steady state. The
# switch disables the host bootstrap only while the client is running, and
# re-enables it when the client disappears. It never touches the nydus units.
write_file "${BIN_DIR}/dfdaemon-bootstrap-switch" 0755 <<'SWITCH'
#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

UNIT="${DFDAEMON_UNIT:-dfdaemon-bootstrap.service}"
MARKER="${BOOTSTRAP_SWITCH_MARKER:-/var/lib/dragonfly/bootstrap-switched}"
NAMESPACE="${DFDAEMON_NAMESPACE:-dragonfly-system}"
CLIENT_PORT="${DFDAEMON_CLIENT_PORT:-4003}"
DISTRO="rke2"
if [ -d /var/lib/rancher/k3s ]; then
  DISTRO="k3s"
fi
CRICTL="${CRICTL:-}"
# RKE2 and k3s both expose the containerd socket at /run/k3s.
SOCKET="${CONTAINERD_SOCKET:-/run/k3s/containerd/containerd.sock}"

resolve_crictl() {
  local candidate
  if [ -n "$CRICTL" ] && [ -x "$CRICTL" ]; then
    return 0
  fi
  if command -v crictl >/dev/null 2>&1; then
    CRICTL="$(command -v crictl)"
    return 0
  fi
  for candidate in /usr/local/bin/crictl /var/lib/rancher/k3s/bin/crictl /var/lib/rancher/rke2/bin/crictl; do
    if [ -x "$candidate" ]; then
      CRICTL="$candidate"
      return 0
    fi
  done
  while IFS= read -r candidate; do
    if [ -x "$candidate" ]; then
      CRICTL="$candidate"
      return 0
    fi
  done < <(ls -1dt /var/lib/rancher/k3s/data/*/bin/crictl 2>/dev/null || true)
  CRICTL=""
  command -v k3s >/dev/null 2>&1
}
resolve_crictl || true

log() {
  printf 'dfdaemon-bootstrap-switch: %s\n' "$*" >&2
}

bootstrap_enabled() {
  systemctl is-enabled --quiet "$UNIT"
}

bootstrap_active() {
  systemctl is-active --quiet "$UNIT"
}

crictl_cmd() {
  if [ -n "$CRICTL" ]; then
    timeout 10 "$CRICTL" --runtime-endpoint "unix://${SOCKET}" "$@"
  else
    timeout 10 k3s crictl --runtime-endpoint "unix://${SOCKET}" "$@"
  fi
}

client_present() {
  local pods
  if [ -z "$CRICTL" ] && ! command -v k3s >/dev/null 2>&1; then
    return 1
  fi

  # The pod may be ContainerCreating while the host dfdaemon holds the
  # metadata lock. Its presence, not a running container, is the handoff signal.
  pods="$(crictl_cmd pods --namespace "$NAMESPACE" --label component=client -q 2>/dev/null || true)"
  [ -n "$pods" ] && return 0
  pods="$(crictl_cmd pods --namespace "$NAMESPACE" --label app.kubernetes.io/name=client -q 2>/dev/null || true)"
  [ -n "$pods" ] && return 0
  pods="$(crictl_cmd pods --namespace "$NAMESPACE" --name '.*-data-client-.*' -q 2>/dev/null || true)"
  [ -n "$pods" ] && return 0

  # Container-name fallback for crictl versions without pod label/name filters.
  for name in '^client$' '^dfdaemon$'; do
    if crictl_cmd ps --state running --label "io.kubernetes.pod.namespace=${NAMESPACE}" --name "$name" -q 2>/dev/null | grep -q .; then
      return 0
    fi
  done
  return 1
}

tcp_ready() {
  timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" >/dev/null 2>&1
}

client_ready() {
  client_present && return 0
  # The host bootstrap and the in-cluster client may use the same local ports,
  # so the port fallback is only meaningful after the host bootstrap is off.
  if ! bootstrap_enabled && tcp_ready "$CLIENT_PORT"; then
    return 0
  fi
  return 1
}

if client_ready; then
  if bootstrap_enabled || bootstrap_active; then
    systemctl disable --now "$UNIT"
    mkdir -p "$(dirname "$MARKER")"
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$MARKER"
    log "in-cluster client pod present; host bootstrap disabled"
  fi
else
  if ! bootstrap_enabled || ! bootstrap_active; then
    systemctl enable --now "$UNIT"
    rm -f "$MARKER"
    log "in-cluster client is absent; host bootstrap re-enabled"
  fi
fi
SWITCH

write_file "${SERVICE_DIR}/dfdaemon-bootstrap-switch.service" 0644 <<'UNIT'
[Unit]
Description=Switch host dfdaemon bootstrap based on the in-cluster client
Documentation=https://d7y.io
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/dfdaemon-bootstrap-switch
Nice=10
IOSchedulingClass=idle
UNIT

write_file "${SERVICE_DIR}/dfdaemon-bootstrap-switch.timer" 0644 <<'UNIT'
[Unit]
Description=Periodic host dfdaemon bootstrap switch check
Documentation=https://d7y.io

[Timer]
OnBootSec=45s
OnUnitActiveSec=30s
AccuracySec=5s
Unit=dfdaemon-bootstrap-switch.service

[Install]
WantedBy=timers.target
UNIT

# Host-only updater: keeps the pinned v3 nydus binaries current and restarts
# the host snapshotter when anything changed. It never touches Kubernetes.
{
  printf 'STATIC_URL=%q\n' "$STATIC_URL"
  printf 'CLIENT_VERSION=%q\n' "$DRAGONFLY_CLIENT_VERSION"
  printf 'CLIENT_RELEASE_REPO=%q\n' "$DRAGONFLY_CLIENT_REPO"
  printf 'CLIENT_SHA256=%q\n' "${DRAGONFLY_CLIENT_SHA256:-}"
  printf 'NYDUS_VERSION=%q\n' "$NYDUS_VERSION"
  printf 'NYDUS_RELEASE_REPO=%q\n' "$NYDUS_GITHUB_REPO"
  printf 'NYDUS_GITHUB_REPO=%q\n' "$NYDUS_GITHUB_REPO"
  printf 'NYDUS_SHA256=%q\n' "${NYDUS_GITHUB_SHA256:-}"
  printf 'NYDUS_GITHUB_SHA256=%q\n' "${NYDUS_GITHUB_SHA256:-}"
  printf 'NYDUS_SNAPSHOTTER_VERSION=%q\n' "$NYDUS_SNAPSHOTTER_VERSION"
  printf 'NYDUS_SNAPSHOTTER_REPO=%q\n' "$NYDUS_SNAPSHOTTER_REPO"
  printf 'NYDUS_SNAPSHOTTER_SHA256=%q\n' "${NYDUS_SNAPSHOTTER_SHA256:-}"
  printf 'NYDUS_SNAPSHOTTER_BINARY_SHA256=%q\n' "${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}"
  printf 'NYDUS_ALLOW_GITHUB=%q\n' "$NYDUS_ALLOW_GITHUB"
} | write_file "${ROOT}/etc/nydus/updater.env" 0644
{
  printf 'STATIC_URL=%q\n' "$STATIC_URL"
  printf 'CLIENT_VERSION=%q\n' "$DRAGONFLY_CLIENT_VERSION"
  printf 'CLIENT_RELEASE_REPO=%q\n' "$DRAGONFLY_CLIENT_REPO"
  printf 'CLIENT_SHA256=%q\n' "${DRAGONFLY_CLIENT_SHA256:-}"
  printf 'NYDUS_VERSION=%q\n' "$NYDUS_VERSION"
  printf 'NYDUS_RELEASE_REPO=%q\n' "$NYDUS_GITHUB_REPO"
  printf 'NYDUS_GITHUB_REPO=%q\n' "$NYDUS_GITHUB_REPO"
  printf 'NYDUS_SHA256=%q\n' "${NYDUS_GITHUB_SHA256:-}"
  printf 'NYDUS_GITHUB_SHA256=%q\n' "${NYDUS_GITHUB_SHA256:-}"
  printf 'NYDUS_SNAPSHOTTER_VERSION=%q\n' "$NYDUS_SNAPSHOTTER_VERSION"
  printf 'NYDUS_SNAPSHOTTER_REPO=%q\n' "$NYDUS_SNAPSHOTTER_REPO"
  printf 'NYDUS_SNAPSHOTTER_SHA256=%q\n' "${NYDUS_SNAPSHOTTER_SHA256:-}"
  printf 'NYDUS_SNAPSHOTTER_BINARY_SHA256=%q\n' "${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}"
  printf 'NYDUS_ALLOW_GITHUB=%q\n' "$NYDUS_ALLOW_GITHUB"
} | write_file "${ROOT}/etc/nydus/versions.env" 0644

write_file "${BIN_DIR}/nydus-updater" 0755 <<'UPDATER'
#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

env_file="${NYDUS_UPDATER_ENV:-/etc/nydus/updater.env}"
if [ ! -f "$env_file" ]; then
  echo "nydus-updater: missing ${env_file}" >&2
  exit 1
fi
# shellcheck disable=SC1090
. "$env_file"
: "${CLIENT_VERSION:?CLIENT_VERSION is required}"
: "${NYDUS_VERSION:?NYDUS_VERSION is required}"
: "${NYDUS_SNAPSHOTTER_VERSION:?NYDUS_SNAPSHOTTER_VERSION is required}"
: "${CLIENT_RELEASE_REPO:?CLIENT_RELEASE_REPO is required}"
: "${NYDUS_RELEASE_REPO:?NYDUS_RELEASE_REPO is required}"
: "${NYDUS_SNAPSHOTTER_REPO:?NYDUS_SNAPSHOTTER_REPO is required}"
CLIENT_SHA256="${CLIENT_SHA256:-}"
NYDUS_SHA256="${NYDUS_SHA256:-}"
NYDUS_SNAPSHOTTER_SHA256="${NYDUS_SNAPSHOTTER_SHA256:-}"
NYDUS_SNAPSHOTTER_BINARY_SHA256="${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}"

bin_dir="${NYDUS_UPDATER_BIN_DIR:-/usr/local/bin}"
nydus_bin_dir="${NYDUS_UPDATER_NYDUS_BIN_DIR:-/opt/nydus-snapshotter/bin/current}"
nydus_bin="${nydus_bin_dir}/nydus"
snapshotter_bin="${bin_dir}/nydus-snapshotter"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log() { echo "nydus-updater: $*" >&2; }

# curl <7.71 lacks --retry-all-errors; fall back to an explicit retry loop.
CURL_RETRY_DELAY="${CURL_RETRY_DELAY:-2}"
CURL_RETRY_ALL_ERRORS="${CURL_RETRY_ALL_ERRORS:-}"

curl_supports_retry_all_errors() {
  local version major minor rest
  version="$(curl --version 2>/dev/null | head -n 1 | awk '{print $2}')"
  case "$version" in
    ""|*[!0-9.]*) return 1 ;;
  esac
  major="${version%%.*}"
  rest="${version#*.}"
  minor="${rest%%.*}"
  case "$major$minor" in
    *[!0-9]*) return 1 ;;
  esac
  [ "$major" -gt 7 ] || { [ "$major" -eq 7 ] && [ "$minor" -ge 71 ]; }
}

curl_retry() {
  local attempts status
  if [ -z "$CURL_RETRY_ALL_ERRORS" ]; then
    if curl_supports_retry_all_errors; then
      CURL_RETRY_ALL_ERRORS=1
    else
      CURL_RETRY_ALL_ERRORS=0
    fi
  fi
  if [ "$CURL_RETRY_ALL_ERRORS" = "1" ]; then
    curl --retry 5 --retry-delay "$CURL_RETRY_DELAY" --retry-all-errors \
      --connect-timeout 10 --max-time 600 "$@"
    return
  fi
  attempts=0
  status=0
  while [ "$attempts" -lt 5 ]; do
    if curl --connect-timeout 10 --max-time 600 "$@"; then
      return 0
    fi
    status=$?
    attempts=$((attempts + 1))
    [ "$attempts" -lt 5 ] && sleep "$CURL_RETRY_DELAY"
  done
  return "$status"
}

case "$(uname -m)" in
  x86_64|amd64) HOST_ARCH="amd64"; CLIENT_ARCH="x86_64" ;;
  aarch64|arm64) HOST_ARCH="arm64"; CLIENT_ARCH="aarch64" ;;
  armv7l|armhf|armv6l) log "unsupported architecture $(uname -m)"; exit 1 ;;
  *) log "unsupported architecture $(uname -m)"; exit 1 ;;
esac
case "$HOST_ARCH" in
  amd64)
    CLIENT_SHA256="${CLIENT_SHA256_AMD64:-${CLIENT_SHA256:-}}"
    NYDUS_SHA256="${NYDUS_SHA256_AMD64:-${NYDUS_SHA256:-}}"
    NYDUS_SNAPSHOTTER_SHA256="${NYDUS_SNAPSHOTTER_SHA256_AMD64:-${NYDUS_SNAPSHOTTER_SHA256:-}}"
    NYDUS_SNAPSHOTTER_BINARY_SHA256="${NYDUS_SNAPSHOTTER_BINARY_SHA256_AMD64:-${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}}"
    ;;
  arm64)
    CLIENT_SHA256="${CLIENT_SHA256_ARM64:-${CLIENT_SHA256:-}}"
    NYDUS_SHA256="${NYDUS_SHA256_ARM64:-${NYDUS_SHA256:-}}"
    NYDUS_SNAPSHOTTER_SHA256="${NYDUS_SNAPSHOTTER_SHA256_ARM64:-${NYDUS_SNAPSHOTTER_SHA256:-}}"
    NYDUS_SNAPSHOTTER_BINARY_SHA256="${NYDUS_SNAPSHOTTER_BINARY_SHA256_ARM64:-${NYDUS_SNAPSHOTTER_BINARY_SHA256:-}}"
    ;;
esac

# Release-provided checksum first; the configured pin is only a fallback.
resolve_checksum() {
  local url="$1" fallback="${2:-}" suffix sum_file sum
  case "$url" in
    *dragonfly-client*)
      if [ -n "$fallback" ]; then
        printf '%s' "$fallback"
        return 0
      fi
      ;;
  esac
  for suffix in .sha256sum .sha256; do
    sum_file="${tmp}/checksum.$$"
    if curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 -o "$sum_file" "${url}${suffix}" && [ -s "$sum_file" ]; then
      IFS=' ' read -r sum _ < "$sum_file"
      rm -f "$sum_file"
      if [ -n "$sum" ]; then
        printf '%s' "$sum"
        return 0
      fi
    fi
    rm -f "$sum_file"
  done
  [ -n "$fallback" ] && { printf '%s' "$fallback"; return 0; }
  return 1
}

verify_sha256() {
  local file="$1" expected="$2" label="$3" actual
  [ -n "$expected" ] || { log "missing checksum for ${label}"; return 1; }
  actual="$(sha256sum "$file")"
  actual="${actual%% *}"
  if [ "$actual" != "$expected" ]; then
    log "checksum mismatch for ${label}: got ${actual} want ${expected}"
    return 1
  fi
}

download_verified() {
  local url="$1" out="$2" checksum="$3" label="$4"
  if ! curl_retry -fL -o "$out" "$url"; then
    log "download failed: ${url}"
    return 1
  fi
  verify_sha256 "$out" "$checksum" "$label"
}

install_if_changed() {
  local src="$1" dst="$2" label="$3"
  if [ -x "$dst" ] && cmp -s "$src" "$dst"; then
    return 0
  fi
  install -m 0755 "$src" "${dst}.new.$$"
  mv -f "${dst}.new.$$" "$dst"
  log "updated ${label}"
  return 1
}

extract_tarball() {
  local tarball="$1" dir="$2"
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xzf "$tarball" -C "$dir"
}

# Client: prefer versioned static-store binaries, then the GitHub tarball.
client_root="dragonfly-client-${CLIENT_VERSION}-${CLIENT_ARCH}-unknown-linux-gnu"
client_url="https://github.com/${CLIENT_RELEASE_REPO}/releases/download/${CLIENT_VERSION}/${client_root}.tar.gz"
client_changed=0
client_static=0
if [ -n "${STATIC_URL:-}" ]; then
  client_static=1
  for binary in dfdaemon dfget; do
    if ! curl_retry -fsSL -o "$tmp/static-${binary}" "${STATIC_URL%/}/client/${CLIENT_VERSION}/${HOST_ARCH}/${binary}"; then
      client_static=0
      break
    fi
  done
fi
if [ "$client_static" = 1 ]; then
  for binary in dfdaemon dfget; do
    install_if_changed "$tmp/static-${binary}" "${bin_dir}/${binary}" "client ${binary} ${CLIENT_VERSION}" || client_changed=1
  done
  log "client ${CLIENT_VERSION} using static store"
else
  client_checksum="$(resolve_checksum "$client_url" "$CLIENT_SHA256")" \
    || { log "no checksum available for client ${CLIENT_VERSION} ${HOST_ARCH}"; exit 1; }
  if ! download_verified "$client_url" "$tmp/client.tgz" "$client_checksum" "client ${CLIENT_VERSION}"; then
    exit 1
  fi
  extract_tarball "$tmp/client.tgz" "$tmp/client"
  for binary in dfdaemon dfget; do
    src="$tmp/client/${client_root}/${binary}"
    [ -s "$src" ] || { log "client tarball is missing ${binary}"; exit 1; }
    install_if_changed "$src" "${bin_dir}/${binary}" "client ${binary} ${CLIENT_VERSION}" || client_changed=1
  done
  log "client ${CLIENT_VERSION} using GitHub release"
fi

# Nydus v3: static tarball root nydus-static, binary nydus.
nydus_url="https://github.com/${NYDUS_RELEASE_REPO}/releases/download/${NYDUS_VERSION}/nydus-static-${NYDUS_VERSION}-linux-${HOST_ARCH}.tgz"
nydus_checksum="$(resolve_checksum "$nydus_url" "$NYDUS_SHA256")" \
  || { log "no checksum available for nydus ${NYDUS_VERSION} ${HOST_ARCH}"; exit 1; }
nydus_tarball=""
nydus_source=""
if [ -n "${STATIC_URL:-}" ]; then
  for path in \
    "/nydus/${NYDUS_VERSION}/${HOST_ARCH}/nydus-static.tgz" \
    "/nydus/${NYDUS_VERSION}/nydus-static.tgz" \
    "/bin/nydus-static.tgz"; do
    if curl_retry -fsSL -o "$tmp/nydus.tgz" "${STATIC_URL%/}${path}"; then
      nydus_tarball="$tmp/nydus.tgz"
      nydus_source="static store ${path}"
      break
    fi
  done
fi
if [ -z "$nydus_tarball" ]; then
  if ! download_verified "$nydus_url" "$tmp/nydus.tgz" "$nydus_checksum" "nydus ${NYDUS_VERSION}"; then
    exit 1
  fi
  nydus_tarball="$tmp/nydus.tgz"
  nydus_source="GitHub release"
else
  verify_sha256 "$nydus_tarball" "$nydus_checksum" "nydus ${NYDUS_VERSION} (static)" || exit 1
fi
extract_tarball "$nydus_tarball" "$tmp/nydus"
nydus_changed=0
src="$tmp/nydus/nydus-static/nydus"
[ -s "$src" ] || src="$tmp/nydus/nydus"
[ -s "$src" ] || { log "nydus tarball is missing nydus-static/nydus or nydus"; exit 1; }
install_if_changed "$src" "$nydus_bin" "nydus ${NYDUS_VERSION}" || nydus_changed=1
log "nydus ${NYDUS_VERSION} using ${nydus_source}"

# Nydus v3 snapshotter: tarball root bin/, binary nydus-snapshotter.
snapshotter_asset="nydus-snapshotter-${NYDUS_SNAPSHOTTER_VERSION}-linux-${HOST_ARCH}.tar.gz"
snapshotter_url="https://github.com/${NYDUS_SNAPSHOTTER_REPO}/releases/download/${NYDUS_SNAPSHOTTER_VERSION}/${snapshotter_asset}"
snapshotter_checksum="$(resolve_checksum "$snapshotter_url" "$NYDUS_SNAPSHOTTER_SHA256")" \
  || { log "no checksum available for nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${HOST_ARCH}"; exit 1; }
snapshotter_tarball=""
snapshotter_source=""
if [ -n "${STATIC_URL:-}" ]; then
  for path in \
    "/snapshotter/${NYDUS_SNAPSHOTTER_VERSION}/${HOST_ARCH}/${snapshotter_asset}" \
    "/bin/${snapshotter_asset}"; do
    if curl_retry -fsSL -o "$tmp/snapshotter.tgz" "${STATIC_URL%/}${path}"; then
      snapshotter_tarball="$tmp/snapshotter.tgz"
      snapshotter_source="static store ${path}"
      break
    fi
  done
fi
if [ -z "$snapshotter_tarball" ]; then
  if ! download_verified "$snapshotter_url" "$tmp/snapshotter.tgz" "$snapshotter_checksum" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION}"; then
    exit 1
  fi
  snapshotter_tarball="$tmp/snapshotter.tgz"
  snapshotter_source="GitHub release"
else
  verify_sha256 "$snapshotter_tarball" "$snapshotter_checksum" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} (static)" || exit 1
fi
extract_tarball "$snapshotter_tarball" "$tmp/snapshotter"
snapshotter_src="$tmp/snapshotter/bin/nydus-snapshotter"
[ -s "$snapshotter_src" ] || { log "nydus-snapshotter tarball is missing bin/nydus-snapshotter"; exit 1; }
if [ -n "$NYDUS_SNAPSHOTTER_BINARY_SHA256" ]; then
  verify_sha256 "$snapshotter_src" "$NYDUS_SNAPSHOTTER_BINARY_SHA256" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} binary" || exit 1
fi
snapshotter_changed=0
install_if_changed "$snapshotter_src" "$snapshotter_bin" "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION}" || snapshotter_changed=1
log "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} using ${snapshotter_source}"

if [ "$nydus_changed" = 1 ] || [ "$snapshotter_changed" = 1 ]; then
  systemctl restart nydus-snapshotter.service
  systemctl is-active --quiet nydus-snapshotter.service || {
    log "nydus-snapshotter.service is not active after restart"
    exit 1
  }
  log "updated nydus v3 binaries and restarted the host snapshotter"
else
  log "nydus v3 binaries already current"
fi

if [ "$client_changed" = 1 ]; then
  if systemctl is-active --quiet dfdaemon-bootstrap.service; then
    systemctl restart dfdaemon-bootstrap.service
    log "updated client binaries and restarted dfdaemon-bootstrap"
  else
    log "updated client binaries; dfdaemon-bootstrap is inactive"
  fi
fi
UPDATER

write_file "${SERVICE_DIR}/nydus-updater.service" 0644 <<'UNIT'
[Unit]
Description=Update host nydus v3 snapshotter binaries
Documentation=https://d7y.io
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/nydus-updater
Nice=10
IOSchedulingClass=idle
UNIT

write_file "${SERVICE_DIR}/nydus-updater.timer" 0644 <<'UNIT'
[Unit]
Description=Daily host nydus v3 snapshotter binary update check
Documentation=https://d7y.io

[Timer]
OnBootSec=10min
OnUnitActiveSec=24h
RandomizedDelaySec=30min
Unit=nydus-updater.service

[Install]
WantedBy=timers.target
UNIT

if [ "${SKIP_DOWNLOAD:-0}" = "1" ]; then
  log "SKIP_DOWNLOAD=1: skipping binary downloads (nydus ${NYDUS_VERSION}, snapshotter ${NYDUS_SNAPSHOTTER_VERSION})"
else
  command -v curl >/dev/null 2>&1 || fallback_overlayfs "curl is required to download binaries"
  # First delivery stays direct: dfdaemon and dfget come from the static store
  # or the pinned client tarball. Only after dfdaemon is installed and its
  # socket exists may the remaining payloads use dfget/P2P.
  install_direct_client_binaries

  p2p_ready=0
  if p2p_assets_available; then
    if start_dfdaemon_for_assets; then
      p2p_ready=1
    fi
  else
    log "P2P asset fetch disabled; downloading nydus v3/snapshotter directly"
  fi

  if ! install_nydus_asset "$p2p_ready"; then
    fallback_overlayfs "failed to download nydus v3 ${NYDUS_VERSION} (P2P/static/GitHub)"
  fi

  snapshotter_tmp="${BIN_DIR}/.${NYDUS_SNAPSHOTTER_BINARY}.tmp.$$"
  if ! install_nydus_snapshotter_asset "$p2p_ready" "$snapshotter_tmp"; then
    rm -f "$snapshotter_tmp" "${snapshotter_tmp}.tgz" "${snapshotter_tmp}.sha256sum"
    fallback_overlayfs "nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} ${HOST_ARCH} tarball ${NYDUS_SNAPSHOTTER_ASSET} is unavailable from ${NYDUS_SNAPSHOTTER_REPO}"
  fi
  chmod 0755 "$snapshotter_tmp"
  mv -f "$snapshotter_tmp" "$SNAPSHOTTER_BIN"
fi

if [ "${SKIP_DOWNLOAD:-0}" != "1" ]; then
  # Nydus is the mandatory CRI snapshotter. dfdaemon/dfget are optional
  # helpers: a missing client binary only disables host dfdaemon services and
  # P2P asset fetch, never the Nydus install.
  for binary in "$NYDUS_BIN" "$SNAPSHOTTER_BIN"; do
    if [ ! -x "$binary" ]; then
      fallback_overlayfs "${binary} is not executable"
    fi
  done
fi

# The v3 drop-in is mandatory and was validated before the downloads.
write_nydus_dropin

if [ "$REAL_ROOT" = "1" ] && [ "${SKIP_SYSTEMD:-0}" != "1" ]; then
  command -v systemctl >/dev/null 2>&1 || fallback_overlayfs "systemctl is required"
  systemctl daemon-reload || fallback_overlayfs "systemctl daemon-reload failed"
  if [ "$DIRECT_REGISTRY" = "0" ] && [ -n "${SCHEDULER_IPS:-}" ]; then
    systemctl enable dfdaemon-bootstrap.service dfdaemon-bootstrap-boot.service nydus-snapshotter.service nydus-updater.timer dfdaemon-bootstrap-switch.timer || \
      fallback_overlayfs "failed to enable bootstrap services"
    systemctl start nydus-updater.timer dfdaemon-bootstrap-switch.timer || \
      log "warning: failed to start host timers"
    systemctl restart nydus-snapshotter.service || \
      fallback_overlayfs "failed to start nydus-snapshotter.service"
    systemctl restart dfdaemon-bootstrap.service || \
      fallback_direct "dfdaemon bootstrap failed to start"
    sleep 2
    systemctl is-active --quiet dfdaemon-bootstrap.service || fallback_direct "dfdaemon bootstrap failed to start"
  else
    systemctl enable nydus-snapshotter.service nydus-updater.timer || \
      fallback_overlayfs "failed to enable nydus services"
    systemctl start nydus-updater.timer || \
      log "warning: failed to start nydus-updater.timer"
    systemctl restart nydus-snapshotter.service || \
      fallback_overlayfs "failed to start nydus-snapshotter.service"
    sleep 2
  fi
  systemctl is-active --quiet nydus-snapshotter.service || fallback_overlayfs "nydus-snapshotter.service failed to start"
  restart_container_runtime
fi

log "certificates written to ${CERT_DIR}"
if [ "$DIRECT_REGISTRY" = "1" ]; then
  log "P2P unavailable; nydus v3 remains the CRI snapshotter in direct-registry mode"
else
  log "dfget.yaml written with scheduler cluster ID ${SCHEDULER_CLUSTER_ID}"
  log "dynconfig written with scheduler IPs ${SCHEDULER_IPS:-}"
fi
log "nydus ${NYDUS_VERSION} installed at ${NYDUS_BIN}; nydus-snapshotter ${NYDUS_SNAPSHOTTER_VERSION} installed at ${SNAPSHOTTER_BIN}"
log "nydus-snapshotter config written to ${NYDUS_CONFIG}; unit installed at ${SERVICE_DIR}/nydus-snapshotter.service"
log "containerd v3 nydus drop-in written to ${NYDUS_DROPIN}"
log "host nydus units and updater installed in ${SERVICE_DIR}; dfdaemon is optional"

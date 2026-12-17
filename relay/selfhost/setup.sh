#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BUNDLE_INPUT=""
INPUT_IP=""
ENROLL_TOKEN_INPUT=""
ENROLL_TOKEN_WAS_SET=0
DRY_RUN=0
NO_START=0

usage() {
  cat <<'USAGE'
Usage: setup.sh --bundle PATH [options]

Install or update the Homecell self-hosted relay on Ubuntu 24.04 as root.

Options:
  --bundle PATH          Prebuilt relay-node.mjs bundle (required)
  --ip IPv4              Public IPv4 address (otherwise auto-detected)
  --enroll-token TOKEN   Set the relay enrollment token (generated on first run)
  --dry-run              Print the planned actions without changing the system
  --no-start             Install/configure, but do not enable or start services
  -h, --help             Show this help
USAGE
}

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'setup.sh: %s\n' "$*" >&2; exit 1; }

while (($#)); do
  case "$1" in
    --bundle)
      (($# >= 2)) || die "--bundle needs a path"
      BUNDLE_INPUT=$2
      shift 2
      ;;
    --ip)
      (($# >= 2)) || die "--ip needs an address"
      INPUT_IP=$2
      shift 2
      ;;
    --enroll-token)
      (($# >= 2)) || die "--enroll-token needs a value"
      ENROLL_TOKEN_INPUT=$2
      ENROLL_TOKEN_WAS_SET=1
      shift 2
      ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-start) NO_START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done

[[ -n "$BUNDLE_INPUT" ]] || die "--bundle is required"
[[ -f "$SCRIPT_DIR/homecell-relay.service" ]] || die "missing template: $SCRIPT_DIR/homecell-relay.service"
[[ -f "$SCRIPT_DIR/turnserver.conf" ]] || die "missing template: $SCRIPT_DIR/turnserver.conf"
[[ -f "$BUNDLE_INPUT" && -r "$BUNDLE_INPUT" ]] || die "bundle is not a readable file: $BUNDLE_INPUT"
BUNDLE_PATH="$(realpath -e -- "$BUNDLE_INPUT")"

normalize_public_ipv4() {
  local input=$1
  [[ "$input" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  local -a octets
  IFS=. read -r -a octets <<< "$input"
  ((${#octets[@]} == 4)) || return 1
  local i value
  for i in 0 1 2 3; do
    value=$((10#${octets[$i]}))
    ((value <= 255)) || return 1
    octets[$i]=$value
  done

  local a=${octets[0]} b=${octets[1]} c=${octets[2]}
  # Refuse private, link-local, loopback, benchmarking, documentation and multicast ranges.
  ((a != 0 && a != 10 && a != 127 && a < 224)) || return 1
  ! ((a == 100 && b >= 64 && b <= 127)) || return 1
  ! ((a == 169 && b == 254)) || return 1
  ! ((a == 172 && b >= 16 && b <= 31)) || return 1
  ! ((a == 192 && b == 168)) || return 1
  ! ((a == 192 && b == 0 && c == 2)) || return 1
  ! ((a == 198 && (b == 18 || b == 19))) || return 1
  ! ((a == 198 && b == 51 && c == 100)) || return 1
  ! ((a == 203 && b == 0 && c == 113)) || return 1
  printf '%d.%d.%d.%d' "${octets[0]}" "${octets[1]}" "${octets[2]}" "${octets[3]}"
}

if [[ -n "$INPUT_IP" ]]; then
  PUBLIC_IP="$(normalize_public_ipv4 "$INPUT_IP")" || die "--ip must be a public IPv4 address"
else
  PUBLIC_IP=""
fi

if [[ "$ENROLL_TOKEN_WAS_SET" == 1 ]]; then
  [[ "$ENROLL_TOKEN_INPUT" =~ ^[A-Za-z0-9._~:/+=-]+$ ]] || die "--enroll-token may contain only letters, digits, and . _ ~ : / + = - (or omit it to generate a token)"
fi

if [[ "$DRY_RUN" == 1 ]]; then
  [[ -n "$PUBLIC_IP" ]] || PUBLIC_IP="<auto-detected-public-ip>"
  cat <<PLAN
Dry run: no packages, files, users, firewall rules, secrets, certificates, or services will be changed.

Would install/update the Node 22 relay and coturn on Ubuntu 24.04 for $PUBLIC_IP, create the homecell service account, and install these templates:
  $SCRIPT_DIR/homecell-relay.service
  $SCRIPT_DIR/turnserver.conf
Would copy $BUNDLE_PATH to /opt/homecell-relay/relay-node.mjs, preserve existing enrollment/TURN secrets and TLS certificate when present, and generate only missing values.
Would open 443/tcp, 3478/tcp+udp and 49152:65535/udp in ufw only if ufw is active.
Would enable/restart services unless --no-start is specified or systemd is unavailable.
PLAN
  exit 0
fi

[[ $EUID -eq 0 ]] || die "run as root (for example: sudo bash setup.sh --bundle /path/to/relay-node.mjs)"
[[ -r /etc/os-release ]] || die "cannot identify operating system; this installer requires Ubuntu 24.04"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] || die "requires Ubuntu 24.04 (found ${PRETTY_NAME:-unknown})"

log "Installing system prerequisites and coturn"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl iproute2 openssl xz-utils coturn

if [[ -z "$PUBLIC_IP" ]]; then
  log "Detecting public IPv4 address"
  route_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
  if [[ -n "$route_ip" ]]; then
    PUBLIC_IP="$(normalize_public_ipv4 "$route_ip" 2>/dev/null || true)"
  fi
  if [[ -z "$PUBLIC_IP" ]]; then
    for endpoint in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
      candidate="$(curl -fsS --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)"
      if PUBLIC_IP="$(normalize_public_ipv4 "$candidate" 2>/dev/null)"; then
        break
      fi
      PUBLIC_IP=""
    done
  fi
  [[ -n "$PUBLIC_IP" ]] || die "could not detect a public IPv4 address; rerun with --ip <public-ip>"
fi
log "Using public IPv4 $PUBLIC_IP"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT

log "Creating the homecell service account and data directory"
if ! getent group homecell >/dev/null; then
  groupadd --system homecell
fi
if ! id -u homecell >/dev/null 2>&1; then
  useradd --system --gid homecell --home-dir /var/lib/homecell-relay --no-create-home --shell /usr/sbin/nologin homecell
else
  usermod --gid homecell homecell
fi
install -d -o homecell -g homecell -m 0750 /var/lib/homecell-relay
install -d -o root -g homecell -m 0750 /opt/homecell-relay
install -d -o root -g homecell -m 0750 /etc/homecell-relay

log "Installing Node.js 22 from nodejs.org"
case "$(uname -m)" in
  x86_64) NODE_ARCH=x64 ;;
  aarch64|arm64) NODE_ARCH=arm64 ;;
  *) die "unsupported CPU architecture: $(uname -m) (supported: x86_64, aarch64)" ;;
esac
NODE_VERSION="$(/opt/node/bin/node --version 2>/dev/null || true)"
if [[ "$NODE_VERSION" =~ ^v22\. ]]; then
  log "Node.js $NODE_VERSION is already installed; keeping it"
else
  NODE_VERSION="$(curl -fsSL https://nodejs.org/dist/index.tab | awk 'NR > 1 && $1 ~ /^v22\./ { print $1; exit }')"
  [[ "$NODE_VERSION" =~ ^v22\.[0-9]+\.[0-9]+$ ]] || die "could not find a Node.js 22 release at nodejs.org"
  NODE_TOP="node-${NODE_VERSION}-linux-${NODE_ARCH}"
  NODE_ARCHIVE="${NODE_TOP}.tar.xz"
  NODE_BASE="https://nodejs.org/dist/${NODE_VERSION}"
  curl -fsSL "$NODE_BASE/$NODE_ARCHIVE" -o "$TMP_DIR/$NODE_ARCHIVE"
  curl -fsSL "$NODE_BASE/SHASUMS256.txt" -o "$TMP_DIR/SHASUMS256.txt"
  awk -v file="$NODE_ARCHIVE" '$2 == file { print; found = 1 } END { if (!found) exit 1 }' \
    "$TMP_DIR/SHASUMS256.txt" > "$TMP_DIR/node.sha256" || die "Node.js SHASUMS256.txt has no entry for $NODE_ARCHIVE"
  (cd "$TMP_DIR" && sha256sum --check node.sha256)
  tar -xJf "$TMP_DIR/$NODE_ARCHIVE" -C "$TMP_DIR"
  NODE_ROOT="/opt/$NODE_TOP"
  if [[ -e "$NODE_ROOT" && ! -x "$NODE_ROOT/bin/node" ]]; then
    mv -- "$NODE_ROOT" "${NODE_ROOT}.invalid.$(date +%s)"
  fi
  if [[ ! -x "$NODE_ROOT/bin/node" ]]; then
    mv -- "$TMP_DIR/$NODE_TOP" "$NODE_ROOT"
  fi
  if [[ -e /opt/node && ! -L /opt/node ]]; then
    mv -- /opt/node "/opt/node.previous.$(date +%s)"
  fi
  ln -sfn -- "$NODE_ROOT" /opt/node
  [[ "$(/opt/node/bin/node --version)" == "$NODE_VERSION" ]] || die "Node.js installation did not verify"
fi

ENV_FILE=/etc/homecell-relay/env
TLS_KEY=/etc/homecell-relay/tls.key
TLS_CERT=/etc/homecell-relay/tls.crt
read_env_value() {
  local name=$1
  [[ -f "$ENV_FILE" ]] || return 0
  awk -F= -v key="$name" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE"
}

PREVIOUS_ENROLL_TOKEN="$(read_env_value ENROLL_TOKEN)"
PREVIOUS_TURN_SECRET="$(read_env_value TURN_SECRET)"
ENROLL_TOKEN=$PREVIOUS_ENROLL_TOKEN
GENERATED_ENROLL_TOKEN=0
if [[ "$ENROLL_TOKEN_WAS_SET" == 1 ]]; then
  ENROLL_TOKEN=$ENROLL_TOKEN_INPUT
elif [[ -z "$ENROLL_TOKEN" ]]; then
  ENROLL_TOKEN="$(openssl rand -hex 32)"
  GENERATED_ENROLL_TOKEN=1
else
  GENERATED_ENROLL_TOKEN=0
fi
TURN_SECRET=$PREVIOUS_TURN_SECRET
if [[ -z "$TURN_SECRET" ]]; then
  TURN_SECRET="$(openssl rand -hex 32)"
fi
[[ "$ENROLL_TOKEN" =~ ^[A-Za-z0-9._~:/+=-]+$ ]] || die "existing ENROLL_TOKEN contains unsupported characters; rerun with --enroll-token using letters, digits, and . _ ~ : / + = -"
[[ "$TURN_SECRET" =~ ^[A-Za-z0-9._~:/+=-]+$ ]] || die "existing TURN_SECRET contains unsupported characters; inspect $ENV_FILE"

log "Creating or preserving the pinned TLS certificate"
if [[ -e "$TLS_KEY" || -e "$TLS_CERT" ]]; then
  [[ -s "$TLS_KEY" && -s "$TLS_CERT" ]] || die "only one TLS file exists; refusing to overwrite the partial certificate pair"
  openssl x509 -in "$TLS_CERT" -noout >/dev/null || die "existing TLS certificate is invalid: $TLS_CERT"
  openssl x509 -in "$TLS_CERT" -checkip "$PUBLIC_IP" -noout >/dev/null 2>&1 || \
    die "existing TLS certificate does not cover $PUBLIC_IP; preserve it or intentionally replace the certificate pair"
  log "Keeping the existing certificate and key"
else
  openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -days 1095 -keyout "$TMP_DIR/tls.key" -out "$TMP_DIR/tls.crt" \
    -subj "/CN=$PUBLIC_IP" -addext "subjectAltName=IP:$PUBLIC_IP"
  install -o root -g homecell -m 0640 "$TMP_DIR/tls.key" "$TLS_KEY"
  install -o root -g homecell -m 0640 "$TMP_DIR/tls.crt" "$TLS_CERT"
fi
chown root:homecell "$TLS_KEY" "$TLS_CERT"
chmod 0640 "$TLS_KEY" "$TLS_CERT"

log "Writing relay environment and installing the bundle and service templates"
printf 'ENROLL_TOKEN=%s\nTURN_SECRET=%s\nPUBLIC_HOST=%s\nTLS_KEY=%s\nTLS_CERT=%s\nDATA_DIR=/var/lib/homecell-relay\n' \
  "$ENROLL_TOKEN" "$TURN_SECRET" "$PUBLIC_IP" "$TLS_KEY" "$TLS_CERT" > "$TMP_DIR/env"
install -o root -g root -m 0600 "$TMP_DIR/env" "$ENV_FILE"
install -o root -g homecell -m 0644 "$BUNDLE_PATH" "/opt/homecell-relay/.relay-node.mjs.$$"
mv -f -- "/opt/homecell-relay/.relay-node.mjs.$$" /opt/homecell-relay/relay-node.mjs
sed -e "s/YOUR_PUBLIC_IP/$PUBLIC_IP/g" \
    -e "s/CHANGE_ME_SAME_AS_TURN_SECRET/$TURN_SECRET/g" \
    "$SCRIPT_DIR/turnserver.conf" > "$TMP_DIR/turnserver.conf"
if grep -Eq 'YOUR_PUBLIC_IP|CHANGE_ME_SAME_AS_TURN_SECRET' "$TMP_DIR/turnserver.conf"; then
  die "coturn template still contains an unfilled placeholder"
fi
install -o root -g root -m 0644 "$TMP_DIR/turnserver.conf" /etc/turnserver.conf
install -o root -g root -m 0644 "$SCRIPT_DIR/homecell-relay.service" /etc/systemd/system/homecell-relay.service
chown -R homecell:homecell /var/lib/homecell-relay

if [[ "$GENERATED_ENROLL_TOKEN" == 1 ]]; then
  printf '\nSave this new enrollment token now (it will not be printed again):\n%s\n' "$ENROLL_TOKEN"
fi

log "Enabling coturn in its package defaults"
if [[ -f /etc/default/coturn ]]; then
  if grep -Eq '^[[:space:]]*#?[[:space:]]*TURNSERVER_ENABLED=' /etc/default/coturn; then
    sed -i -E 's/^[[:space:]]*#?[[:space:]]*TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
  else
    printf '\nTURNSERVER_ENABLED=1\n' >> /etc/default/coturn
  fi
else
  printf 'TURNSERVER_ENABLED=1\n' > /etc/default/coturn
fi

log "Opening firewall ports when ufw is active"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 443/tcp
  ufw allow 3478/tcp
  ufw allow 3478/udp
  ufw allow 49152:65535/udp
else
  printf 'ufw is not active; no ufw rules changed. Allow the same ports in your VM provider firewall if applicable.\n'
fi

SYSTEMD_ACTIVE=0
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
  SYSTEMD_ACTIVE=1
fi
if [[ "$NO_START" == 1 || "$SYSTEMD_ACTIVE" == 0 ]]; then
  if [[ "$NO_START" == 1 ]]; then
    printf '\nServices were not enabled or started (--no-start).\n'
  else
    printf '\nsystemd is not running; service files are installed but services were not enabled or started.\n'
  fi
  SERVICES_STARTED=0
else
  log "Enabling and restarting coturn and homecell-relay"
  systemctl daemon-reload
  systemctl enable coturn homecell-relay.service
  systemctl restart coturn
  systemctl restart homecell-relay.service
  SERVICES_STARTED=1
fi

CERT_PIN="$(openssl x509 -in "$TLS_CERT" -outform der | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=\n')"
printf '\nApp relay URL:\nhttps://%s#sha256=%s\n' "$PUBLIC_IP" "$CERT_PIN"

if [[ "$SERVICES_STARTED" == 1 ]]; then
  log "Checking the local HTTPS relay endpoint"
  HEALTH_BODY="$TMP_DIR/health.json"
  HEALTH_CODE="$(curl --noproxy '*' --resolve "$PUBLIC_IP:443:127.0.0.1" -k -sS --max-time 5 \
    -o "$HEALTH_BODY" -w '%{http_code}' "https://$PUBLIC_IP/v1/rooms" || true)"
  if [[ "$HEALTH_CODE" == 405 || "$HEALTH_CODE" == 401 ]] && grep -Eq '"error"[[:space:]]*:' "$HEALTH_BODY"; then
    printf 'Health check: HTTP %s %s\n' "$HEALTH_CODE" "$(cat "$HEALTH_BODY")"
  else
    printf 'Health check failed: HTTP %s %s\n' "$HEALTH_CODE" "$(cat "$HEALTH_BODY" 2>/dev/null || true)" >&2
    die "relay did not return the expected JSON response"
  fi
else
  printf 'Health check skipped because the service was not started. After starting it, curl -k https://%s/v1/rooms should return HTTP 405 JSON.\n' "$PUBLIC_IP"
fi

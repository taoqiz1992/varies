#!/usr/bin/env bash
# Hysteria 2 IP-direct installer for Debian and Ubuntu.
# Uses a self-signed certificate. No domain, Cloudflare, or Argo is required.

set -Eeuo pipefail
IFS=$'\n\t'

INSTALL_DIR="/etc/hysteria"
CONFIG_FILE="${INSTALL_DIR}/config.yaml"
STATE_FILE="${INSTALL_DIR}/hy2-ip-direct.env"
CERT_FILE="${INSTALL_DIR}/server.crt"
KEY_FILE="${INSTALL_DIR}/server.key"
BIN_FILE="/usr/local/bin/hysteria"
SERVICE_FILE="/etc/systemd/system/hysteria-server.service"
DEFAULT_PORT="443"
SNI_NAME="hy2.local"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

warn() {
    echo "WARNING: $*" >&2
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || fail "Run this script as root."
}

require_supported_os() {
    [[ -r /etc/os-release ]] || fail "This script supports Debian or Ubuntu only."
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu) ;;
        *) fail "Unsupported operating system: ${ID:-unknown}. Use Debian or Ubuntu." ;;
    esac
}

install_dependencies() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl openssl
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l|armv7) echo "arm" ;;
        i386|i686) echo "386" ;;
        *) fail "Unsupported CPU architecture: $(uname -m)" ;;
    esac
}

validate_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 )) || fail "HY2_PORT must be an integer from 1 to 65535."
}

load_saved_state() {
    if [[ -f "${STATE_FILE}" ]]; then
        # The state file is created by this script with root-only permissions.
        . "${STATE_FILE}"
    fi
}

choose_settings() {
    load_saved_state

    PORT="${HY2_PORT:-${SAVED_PORT:-${DEFAULT_PORT}}}"
    validate_port "${PORT}"

    if [[ -n "${HY2_PASSWORD:-}" ]]; then
        PASSWORD="${HY2_PASSWORD}"
    elif [[ -n "${SAVED_PASSWORD:-}" ]]; then
        PASSWORD="${SAVED_PASSWORD}"
    else
        PASSWORD="$(openssl rand -hex 24)"
    fi

    [[ "${PASSWORD}" =~ ^[A-Za-z0-9._~-]{12,128}$ ]] || fail "HY2_PASSWORD must be 12-128 URL-safe characters: A-Z a-z 0-9 . _ ~ -"
}

get_public_ipv4() {
    local candidate=""
    local endpoint
    for endpoint in "https://api.ipify.org" "https://icanhazip.com" "https://ifconfig.me/ip"; do
        candidate="$(curl -4fsS --connect-timeout 8 --max-time 15 "${endpoint}" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

get_latest_version() {
    local response version
    response="$(curl -fsSL --retry 3 --connect-timeout 15 --max-time 45 \
        "https://api.hy2.io/v1/update?cver=installer&plat=linux&arch=${ARCH}&chan=release&side=server")" \
        || fail "Could not obtain the latest Hysteria 2 version."
    version="$(printf '%s' "${response}" | sed -n 's/.*"lver"[[:space:]]*:[[:space:]]*"\(v[0-9.]*\)".*/\1/p' | head -n 1)"
    [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "The Hysteria update response did not contain a valid version."
    printf '%s\n' "${version}"
}

install_hysteria() {
    local version download_url temporary_binary
    version="${HY2_VERSION:-$(get_latest_version)}"
    [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "HY2_VERSION must look like v2.11.0."
    download_url="https://github.com/apernet/hysteria/releases/download/app/${version}/hysteria-linux-${ARCH}"
    temporary_binary="$(mktemp)"
    trap 'rm -f "${temporary_binary}"' RETURN
    echo "Downloading Hysteria 2 ${version} for ${ARCH}..."
    curl -fL --retry 3 --connect-timeout 20 --max-time 180 \
        --proto '=https' --tlsv1.2 -o "${temporary_binary}" "${download_url}" \
        || fail "Hysteria 2 download failed."
    install -Dm755 "${temporary_binary}" "${BIN_FILE}"
    rm -f "${temporary_binary}"
    trap - RETURN
    "${BIN_FILE}" version >/dev/null 2>&1 || fail "The downloaded Hysteria binary did not run correctly."
}

write_certificate() {
    if [[ ! -f "${CERT_FILE}" || ! -f "${KEY_FILE}" ]]; then
        echo "Generating a self-signed TLS certificate..."
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -sha256 -days 3650 -keyout "${KEY_FILE}" -out "${CERT_FILE}" \
            -subj "/CN=${SNI_NAME}" \
            -addext "subjectAltName=DNS:${SNI_NAME},IP:${PUBLIC_IP}"
        chmod 600 "${KEY_FILE}"
        chmod 644 "${CERT_FILE}"
    fi
}

write_files() {
    install -d -m 700 "${INSTALL_DIR}"
    write_certificate

    cat > "${CONFIG_FILE}" <<EOF
listen: :${PORT}
tls:
  cert: ${CERT_FILE}
  key: ${KEY_FILE}
auth:
  type: password
  password: ${PASSWORD}
EOF
    chmod 600 "${CONFIG_FILE}"

    cat > "${STATE_FILE}" <<EOF
SAVED_PORT=${PORT}
SAVED_PASSWORD=${PASSWORD}
EOF
    chmod 600 "${STATE_FILE}"

    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Hysteria 2 Server (IP Direct)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_FILE} server -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

open_ufw_port_if_needed() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw allow "${PORT}/udp" || warn "Could not add the UFW rule for UDP ${PORT}."
    fi
}

start_service() {
    systemctl daemon-reload
    systemctl enable --now hysteria-server.service
    sleep 2
    if ! systemctl is-active --quiet hysteria-server.service; then
        journalctl -u hysteria-server.service --no-pager -n 30 >&2 || true
        fail "Hysteria service did not start."
    fi
}

print_result() {
    local node_uri
    node_uri="hysteria2://${PASSWORD}@${PUBLIC_IP}:${PORT}/?sni=${SNI_NAME}&insecure=1#HY2-IP-Direct"

    echo
    echo "Hysteria 2 installation completed."
    echo "Server IPv4: ${PUBLIC_IP}"
    echo "UDP port: ${PORT}"
    echo "Password: ${PASSWORD}"
    echo
    echo "Copy this node URI:"
    echo "${node_uri}"
    echo
    echo "Service check: systemctl status hysteria-server --no-pager"
    echo "IMPORTANT: Allow UDP ${PORT} in your VPS provider security group/firewall."
    echo "This uses a self-signed certificate, so insecure=1 is required in the client."
}

main() {
    require_root
    require_supported_os
    install_dependencies
    ARCH="$(detect_arch)"
    choose_settings
    PUBLIC_IP="$(get_public_ipv4)" || fail "Could not determine the public IPv4 address. Check VPS network access and run again."
    install -d -m 700 "${INSTALL_DIR}"
    install_hysteria
    write_files
    open_ufw_port_if_needed
    start_service
    print_result
}

main "$@"

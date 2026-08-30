#!/usr/bin/env bash
# Hysteria 2 one-click installer for Debian/Ubuntu VPS.
# Direct public-IP deployment: no domain, Cloudflare, Argo, or tunnel required.
# Usage: bash hy2.sh [UDP_PORT]
# Uninstall: bash hy2.sh -u | bash hy2.sh u | bash hy2.sh uninstall

set -Eeuo pipefail
umask 077

SERVICE_NAME="hysteria2-qwenpaw"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
INSTALL_DIR="/etc/hysteria2-qwenpaw"
CONFIG_FILE="${INSTALL_DIR}/config.yaml"
CERT_FILE="${INSTALL_DIR}/cert.pem"
KEY_FILE="${INSTALL_DIR}/key.pem"
BIN_FILE="/usr/local/bin/hysteria2-qwenpaw"
DEFAULT_PORT="443"
SNI="hy2.local"
ALPN="h3"
INSTALLING=0

say() { printf '%s\n' "$*"; }
die() { say "错误：$*" >&2; exit 1; }

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "请使用 root 权限运行此脚本。"
}

is_valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

check_platform() {
    [[ -r /etc/os-release ]] || die "无法识别操作系统。"
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu) ;;
        *) die "此脚本仅支持 Debian 或 Ubuntu。当前系统：${PRETTY_NAME:-未知}" ;;
    esac
    command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get。"
    command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl；此脚本需要 systemd。"
    [[ "$(ps -p 1 -o comm= 2>/dev/null | tr -d '[:space:]')" == "systemd" ]] || \
        die "当前环境没有以 systemd 运行，不能安全创建后台服务。"
}

install_dependencies() {
    say "正在检查并安装必要依赖..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl openssl
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) die "不支持的 CPU 架构：$(uname -m)。仅支持 amd64 和 arm64。" ;;
    esac
}

cleanup_failed_install() {
    local code=$?
    trap - ERR
    if (( INSTALLING == 1 )); then
        say "安装失败，正在清理本脚本本次创建的文件..." >&2
        systemctl disable --now "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        rm -f -- "$SERVICE_FILE" "$BIN_FILE"
        rm -rf -- "$INSTALL_DIR"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    exit "$code"
}

download_binary() {
    local url tmp_file
    url="https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${ARCH}"
    tmp_file="$(mktemp)"
    trap 'rm -f -- "$tmp_file"' RETURN
    say "正在下载 Hysteria 2（${ARCH}）..."
    curl --fail --location --show-error --silent --retry 3 --connect-timeout 20 \
        --output "$tmp_file" "$url"
    [[ -s "$tmp_file" ]] || die "下载的 Hysteria 2 文件为空。"
    install -m 0755 "$tmp_file" "$BIN_FILE"
    "$BIN_FILE" version >/dev/null 2>&1 || die "下载的 Hysteria 2 二进制无法运行。"
}

create_configuration() {
    AUTH_PASSWORD="$(openssl rand -hex 16)"
    install -d -m 0700 "$INSTALL_DIR"
    say "正在生成自签名 TLS 证书..."
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -days 3650 -keyout "$KEY_FILE" -out "$CERT_FILE" -subj "/CN=${SNI}"
    chmod 0600 "$KEY_FILE"
    cat > "$CONFIG_FILE" <<EOF
listen: ":${SERVER_PORT}"
tls:
  cert: "${CERT_FILE}"
  key: "${KEY_FILE}"
  alpn:
    - "${ALPN}"
auth:
  type: password
  password: "${AUTH_PASSWORD}"
bandwidth:
  up: "200 mbps"
  down: "200 mbps"
EOF
    chmod 0600 "$CONFIG_FILE"
}

create_service() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Hysteria 2 (QwenPaw direct-IP deployment)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_FILE} server -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$SERVICE_FILE"
    systemctl daemon-reload
    systemctl enable --now "${SERVICE_NAME}.service"
    sleep 2
    systemctl is-active --quiet "${SERVICE_NAME}.service" || \
        die "服务未能启动。可用以下命令查看原因：journalctl -u ${SERVICE_NAME}.service -n 100 --no-pager"
}

open_ufw_port_if_needed() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        if ufw allow "${SERVER_PORT}/udp"; then
            say "已尝试通过 UFW 放行 UDP ${SERVER_PORT}。"
        else
            say "警告：无法自动修改 UFW，请手动放行 UDP ${SERVER_PORT}。" >&2
        fi
    fi
}

get_public_ip() {
    curl --fail --silent --show-error --max-time 10 https://api.ipify.org 2>/dev/null || true
}

print_connection_info() {
    local public_ip
    public_ip="$(get_public_ip)"
    [[ -n "$public_ip" ]] || public_ip="你的VPS公网IP"
    say
    say "================================================================"
    say "Hysteria 2 安装成功（公网 IP 直连 / 自签名证书）"
    say "服务：${SERVICE_NAME}.service（已设置开机自启）"
    say "地址：${public_ip}"
    say "UDP 端口：${SERVER_PORT}"
    say "密码：${AUTH_PASSWORD}"
    say
    say "节点链接："
    say "hysteria2://${AUTH_PASSWORD}@${public_ip}:${SERVER_PORT}/?sni=${SNI}&alpn=${ALPN}&insecure=1#HY2-IP-Direct"
    say
    say "请同时在 VPS 服务商的安全组/防火墙中放行 UDP ${SERVER_PORT}。"
    say "卸载命令：bash hy2.sh -u"
    say "================================================================"
}

uninstall() {
    require_root
    say "正在停止并卸载本脚本创建的 Hysteria 2 服务..."
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    fi
    rm -f -- "$SERVICE_FILE" "$BIN_FILE"
    rm -rf -- "$INSTALL_DIR"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload
        systemctl reset-failed "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    fi
    say "卸载完成：仅删除了 ${SERVICE_NAME} 服务及本脚本固定创建的二进制、配置和证书文件。"
    say "未删除 curl、openssl 等系统依赖，也未改动其他 Hysteria 2 服务或防火墙规则。"
}

main() {
    case "${1:-}" in
        -u|u|uninstall)
            uninstall
            return
            ;;
    esac

    require_root
    check_platform
    SERVER_PORT="${1:-${HY2_PORT:-$DEFAULT_PORT}}"
    is_valid_port "$SERVER_PORT" || die "端口必须是 1 到 65535 之间的整数。"
    [[ $# -le 1 ]] || die "用法：bash hy2.sh [UDP_PORT]，或 bash hy2.sh -u"

    if [[ -e "$SERVICE_FILE" || -e "$INSTALL_DIR" || -e "$BIN_FILE" ]]; then
        die "检测到本脚本此前的部署。为避免覆盖现有配置，请先执行：bash hy2.sh -u"
    fi

    trap cleanup_failed_install ERR
    install_dependencies
    detect_arch
    INSTALLING=1
    download_binary
    create_configuration
    create_service
    INSTALLING=0
    trap - ERR
    open_ufw_port_if_needed
    print_connection_info
}

main "$@"

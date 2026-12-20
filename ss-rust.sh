#!/usr/bin/env bash
# ==============================================================================
# shadowsocks-rust 一键安装与管理脚本
# 适用系统: Debian 12/13、Ubuntu 22.04+（systemd，x86_64 / aarch64）
# 用法:
#   bash ss-rust.sh                                     交互式菜单
#   bash ss-rust.sh --port 12345 --method METHOD        非交互式安装/重装
#   bash ss-rust.sh --help                              查看帮助
# ==============================================================================

set -Eeuo pipefail
export LC_ALL=C
umask 077

# ------------------------------ 全局常量 ------------------------------
readonly SCRIPT_VERSION="1.1.0"
readonly REPO="shadowsocks/shadowsocks-rust"
readonly API_URL="https://api.github.com/repos/${REPO}/releases/latest"

readonly BIN_PATH="/usr/local/bin/ssserver"
readonly CONFIG_DIR="/etc/shadowsocks-rust"
readonly CONFIG_FILE="${CONFIG_DIR}/config.json"
readonly SERVICE_NAME="ss-rust.service"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}"
readonly SERVICE_USER="ss-rust"
readonly SERVICE_GROUP="ss-rust"

readonly DEFAULT_METHOD="2022-blake3-aes-256-gcm"
readonly DEFAULT_SERVER="::"
readonly DEFAULT_MODE="tcp_and_udp"
readonly PORT_MIN=10000
readonly PORT_MAX=60000
readonly SUPPORTED_METHODS=("2022-blake3-aes-128-gcm" "2022-blake3-aes-256-gcm" "2022-blake3-chacha20-poly1305" "aes-256-gcm")

# ------------------------------ 全局变量 ------------------------------
TMP_DIR=""
ARCH=""
INTERACTIVE=1
CLI_PORT=""
CLI_METHOD=""
LATEST_TAG=""
ASSET_NAME=""
ASSET_URL=""
BIN_ROLLBACK_SRC=""
CFG_SERVER=""
CFG_PORT=""
CFG_METHOD=""
CFG_PASSWORD=""
CFG_MODE=""

# ------------------------------ 颜色与输出 ------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[0;33m'
    BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m'
    NC=$'\033[0m'
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    NC=''
fi

info() { printf '%s[信息]%s %s\n' "$BLUE" "$NC" "$*"; }
ok()   { printf '%s[成功]%s %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%s[警告]%s %s\n' "$YELLOW" "$NC" "$*" >&2; }
err()  { printf '%s[错误]%s %s\n' "$RED" "$NC" "$*" >&2; }
die()  { err "$*"; exit 1; }

# ------------------------------ 退出清理与错误捕获 ------------------------------
cleanup() {
    # 仅清理脚本自己创建的 /tmp 临时目录
    if [[ -n "${TMP_DIR:-}" && "$TMP_DIR" == /tmp/ss-rust-install.* && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR" 2>/dev/null || true
    fi
}

on_err() {
    local rc=$?
    local line="$1"
    local cmd="$2"
    err "脚本第 ${line} 行执行失败（退出码 ${rc}）: ${cmd}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

init_tmp_dir() {
    if [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]]; then
        TMP_DIR="$(mktemp -d /tmp/ss-rust-install.XXXXXX)" || die "创建临时目录失败（/tmp 是否可写？）。"
    fi
}

# ------------------------------ 帮助与参数解析 ------------------------------
usage() {
    cat <<EOF
shadowsocks-rust 一键安装与管理脚本 v${SCRIPT_VERSION}

用法:
  bash $0                                   交互式管理菜单
  bash $0 --port 12345 --method METHOD      非交互式安装/重装
  bash $0 --help                            显示帮助

安装选项:
  -p, --port PORT      监听端口（1-65535），不指定时随机生成 10000-60000
  -m, --method METHOD  加密方式，默认: ${DEFAULT_METHOD}
                       可选: 2022-blake3-aes-128-gcm | 2022-blake3-aes-256-gcm
                             | 2022-blake3-chacha20-poly1305 | aes-256-gcm
  -h, --help           显示帮助

说明:
  - 不传参数进入交互菜单；传入 --port 或 --method 即进入非交互安装。
  - 非交互安装/重装会生成新密钥并覆盖现有配置；仅更新二进制请在菜单选择 4) 更新二进制。
  - 二进制: ${BIN_PATH}
  - 配置:   ${CONFIG_FILE}
  - 服务:   ${SERVICE_FILE}
  - 环境变量 PUBLIC_IP 可手动指定分享链接中的公网 IP（自动获取失败或 NAT 场景）。
  - 环境变量 GITHUB_TOKEN 可在 GitHub API 限流时提供只读 Token。

示例:
  sudo bash $0
  sudo bash $0 --port 12345 --method 2022-blake3-aes-256-gcm
  sudo bash $0 -p 23456 -m 2022-blake3-chacha20-poly1305
  sudo bash $0 -p 23456 -m aes-256-gcm
EOF
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -p|--port)
                (( $# >= 2 )) || die "选项 $1 需要一个端口参数。"
                CLI_PORT="$2"
                [[ -n "$CLI_PORT" ]] || die "端口参数不能为空。"
                shift 2
                ;;
            --port=*)
                CLI_PORT="${1#*=}"
                [[ -n "$CLI_PORT" ]] || die "端口参数不能为空。"
                shift
                ;;
            -m|--method)
                (( $# >= 2 )) || die "选项 $1 需要一个加密方式参数。"
                CLI_METHOD="$2"
                [[ -n "$CLI_METHOD" ]] || die "加密方式参数不能为空。"
                shift 2
                ;;
            --method=*)
                CLI_METHOD="${1#*=}"
                [[ -n "$CLI_METHOD" ]] || die "加密方式参数不能为空。"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                (( $# == 0 )) || die "不支持位置参数: $*"
                ;;
            -*)
                die "未知选项: $1（使用 --help 查看帮助）"
                ;;
            *)
                die "未知参数: $1（非交互安装示例: bash $0 --port 12345 --method ${DEFAULT_METHOD}）"
                ;;
        esac
    done

    # 只要传入了安装参数，就进入非交互安装模式
    if [[ -n "$CLI_PORT" || -n "$CLI_METHOD" ]]; then
        INTERACTIVE=0
        if [[ -n "$CLI_PORT" ]]; then
            is_valid_port "$CLI_PORT" || die "无效端口: ${CLI_PORT}（应为 1-65535 的整数）。"
            CLI_PORT="$((10#$CLI_PORT))"
        fi
        if [[ -n "$CLI_METHOD" ]]; then
            is_supported_method "$CLI_METHOD" || die "不支持的加密方式: ${CLI_METHOD}。可选: ${SUPPORTED_METHODS[*]}"
        fi
    fi
}

# ------------------------------ 环境检查 ------------------------------
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "请以 root 身份运行本脚本（例如: sudo bash $0）。"
    fi
}

preflight() {
    require_root

    if [[ ! -d /run/systemd/system ]]; then
        die "未检测到正在运行的 systemd，本脚本仅支持使用 systemd 的 Debian 12/13 与 Ubuntu 22.04+。"
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        die "未找到 systemctl 命令。"
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
        die "未找到 apt-get 命令，仅支持 Debian/Ubuntu 系统。"
    fi
    if [[ ! -r /etc/os-release ]]; then
        die "无法读取 /etc/os-release，无法识别系统版本。"
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    local os_id="${ID:-}"
    local ver_id="${VERSION_ID:-}"
    local pretty="${PRETTY_NAME:-${os_id:-未知系统}}"
    local major=""
    local minor=""

    case "$os_id" in
        debian)
            case "${ver_id%%.*}" in
                12|13) ;;
                *) die "仅支持 Debian 12/13，当前系统: ${pretty}（VERSION_ID=${ver_id:-未知}）。" ;;
            esac
            ;;
        ubuntu)
            major="${ver_id%%.*}"
            if [[ "$ver_id" == *.* ]]; then
                minor="${ver_id#*.}"
                minor="${minor%%.*}"
            else
                minor="0"
            fi
            if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]]; then
                die "无法识别 Ubuntu 版本: ${pretty}（VERSION_ID=${ver_id:-未知}）。"
            fi
            if (( 10#$major < 22 || (10#$major == 22 && 10#$minor < 4) )); then
                die "仅支持 Ubuntu 22.04 及以上版本，当前系统: ${pretty}。"
            fi
            ;;
        *)
            die "仅支持 Debian 12/13 与 Ubuntu 22.04+，当前系统: ${pretty}。"
            ;;
    esac

    case "$(uname -m)" in
        x86_64|amd64)  ARCH="x86_64" ;;
        aarch64|arm64) ARCH="aarch64" ;;
        *) die "不支持的 CPU 架构: $(uname -m)，仅支持 x86_64 与 aarch64。" ;;
    esac

    ok "环境检查通过: ${pretty} / ${ARCH} / systemd"
}

ensure_dependencies() {
    local -a missing=()
    local spec pkg bin
    local need_ca=0

    # 检查所需命令是否存在，缺失时映射到对应的 apt 软件包
    for spec in "curl:curl" "tar:tar" "xz-utils:xz" "openssl:openssl"; do
        pkg="${spec%%:*}"
        bin="${spec#*:}"
        if ! command -v "$bin" >/dev/null 2>&1; then
            missing+=("$pkg")
        fi
    done

    # 使用 --no-install-recommends 安装 curl 时不会自动带上 CA 证书包，这里单独检查
    if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
        need_ca=1
    fi

    if (( ${#missing[@]} > 0 || need_ca )); then
        local -a packages=()
        if (( ${#missing[@]} > 0 )); then
            packages+=("${missing[@]}")
        fi
        if (( need_ca )); then
            packages+=("ca-certificates")
        fi
        info "检测到缺失依赖: ${packages[*]}，正在通过 apt 安装..."
        local DEBIAN_FRONTEND=noninteractive
        export DEBIAN_FRONTEND
        if ! apt-get update -qq; then
            die "apt-get update 失败，请检查网络或软件源。"
        fi
        if ! apt-get install -y -qq --no-install-recommends "${packages[@]}"; then
            die "依赖安装失败: ${packages[*]}"
        fi
    fi

    for spec in "curl:curl" "tar:tar" "xz-utils:xz" "openssl:openssl"; do
        pkg="${spec%%:*}"
        bin="${spec#*:}"
        if ! command -v "$bin" >/dev/null 2>&1; then
            die "依赖命令仍不可用: ${bin}（软件包 ${pkg}）"
        fi
    done
    if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
        warn "未找到 CA 证书包 /etc/ssl/certs/ca-certificates.crt，HTTPS 请求可能失败。"
    fi

    ok "依赖检查通过 (curl / tar / xz / openssl)"
}

# ------------------------------ 基础校验与通用工具 ------------------------------
is_supported_method() {
    case "$1" in
        2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305|aes-256-gcm) return 0 ;;
        *) return 1 ;;
    esac
}

method_key_bytes() {
    case "$1" in
        2022-blake3-aes-128-gcm) printf '16' ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305|aes-256-gcm) printf '32' ;;
        *) return 1 ;;
    esac
}

is_valid_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 ))
}

random_port() {
    local span=$(( PORT_MAX - PORT_MIN + 1 ))
    local r=$(( (RANDOM * 32768 + RANDOM) % span ))
    printf '%s' "$(( PORT_MIN + r ))"
}

is_ipv4() {
    local ip="$1" octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    # 按点分割并检查每段范围
    for octet in $ip; do
        (( 10#$octet <= 255 )) || return 1
    done
    return 0
}

is_ipv6() {
    local ip="$1" rest count=0
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    (( ${#ip} >= 2 && ${#ip} <= 45 )) || return 1
    [[ "$ip" != *":::"* ]] || return 1
    if [[ "$ip" == :* && "$ip" != ::* ]]; then
        return 1
    fi
    if [[ "$ip" == *: && "$ip" != *:: ]]; then
        return 1
    fi
    # 最多允许出现一次 "::"
    rest="$ip"
    while [[ "$rest" == *::* ]]; do
        count=$(( count + 1 ))
        (( count <= 1 )) || return 1
        rest="${rest#*::}"
    done
    return 0
}

is_ip() {
    is_ipv4 "$1" || is_ipv6 "$1"
}

# 生成与算法匹配的随机密钥
key_matches_method() {
    local method="$1" key="$2" expected="" decoded=""
    [[ -n "$key" ]] || return 1
    if [[ "$method" == 2022-* ]]; then
        expected="$(method_key_bytes "$method")" || return 1
        decoded="$(printf '%s' "$key" | openssl base64 -d -A 2>/dev/null | wc -c)" || return 1
        decoded="${decoded//[[:space:]]/}"
        [[ "$decoded" == "$expected" ]]
    else
        return 0
    fi
}

generate_key() {
    local method="$1" bytes="" key=""
    bytes="$(method_key_bytes "$method")" || die "不支持的加密方式: ${method}"
    key="$(openssl rand -base64 "$bytes" 2>/dev/null | tr -d '\r\n')" || die "生成随机密钥失败。"
    [[ -n "$key" ]] || die "生成随机密钥失败。"
    if ! key_matches_method "$method" "$key"; then
        die "生成的密钥未通过校验。"
    fi
    printf '%s' "$key"
}

# RFC 3986 百分号编码（保留非保留字符 A-Z a-z 0-9 - . _ ~）
percent_encode() {
    local input="$1" output="" char="" hex="" i
    for (( i = 0; i < ${#input}; i++ )); do
        char="${input:i:1}"
        case "$char" in
            [a-zA-Z0-9._~-])
                output+="$char"
                ;;
            *)
                printf -v hex '%%%02X' "'$char"
                output+="$hex"
                ;;
        esac
    done
    printf '%s' "$output"
}

# 生成标准 ss:// 链接：AEAD-2022 按 SIP022，旧版 AEAD 按 SIP002
build_ss_uri() {
    local method="$1" password="$2" host="$3" port="$4" tag="$5"
    local hostport="" userinfo="" enc_method="" enc_password="" enc_tag=""

    if is_ipv6 "$host"; then
        hostport="[${host}]:${port}"
    else
        hostport="${host}:${port}"
    fi

    if [[ "$method" == 2022-* ]]; then
        # SIP022: AEAD-2022 的 userinfo 不做 Base64URL，method 与 password 做百分号编码
        enc_method="$(percent_encode "$method")"
        enc_password="$(percent_encode "$password")"
        userinfo="${enc_method}:${enc_password}"
    else
        # SIP002: 旧版 AEAD 使用无填充的 URL-safe Base64 编码 method:password
        userinfo="$(printf '%s:%s' "$method" "$password" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
    fi

    enc_tag="$(percent_encode "$tag")"
    printf 'ss://%s@%s#%s' "$userinfo" "$hostport" "$enc_tag"
}

# ------------------------------ 配置读取与公网 IP ------------------------------
extract_release_json_value() {
    local json="$1" key="$2"
    grep -m1 -oE "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" "$json" \
        | awk -F'"' '{print $4; exit}'
}

config_get_string() {
    local key="$1" file="${2:-$CONFIG_FILE}" value=""
    [[ -r "$file" ]] || return 1
    value="$(grep -m1 -oE "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$file" 2>/dev/null | awk -F'"' '{print $4; exit}' || true)"
    [[ -n "$value" ]] || return 1
    printf '%s' "$value"
}

config_get_number() {
    local key="$1" file="${2:-$CONFIG_FILE}" value=""
    [[ -r "$file" ]] || return 1
    value="$(grep -m1 -oE "\"${key}\"[[:space:]]*:[[:space:]]*[0-9]+" "$file" 2>/dev/null | grep -m1 -oE '[0-9]+$' || true)"
    [[ -n "$value" ]] || return 1
    printf '%s' "$value"
}

load_config() {
    [[ -r "$CONFIG_FILE" ]] || return 1
    CFG_SERVER="$(config_get_string server || true)"
    CFG_PORT="$(config_get_number server_port || true)"
    CFG_METHOD="$(config_get_string method || true)"
    CFG_PASSWORD="$(config_get_string password || true)"
    CFG_MODE="$(config_get_string mode || true)"
    CFG_SERVER="${CFG_SERVER:-::}"
    CFG_MODE="${CFG_MODE:-tcp_and_udp}"
    [[ -n "$CFG_PORT" && -n "$CFG_METHOD" && -n "$CFG_PASSWORD" ]]
}

get_public_ip() {
    # 允许通过环境变量 PUBLIC_IP 覆盖，便于 NAT 或自动探测失败的场景
    if [[ -n "${PUBLIC_IP:-}" ]]; then
        local override="${PUBLIC_IP}"
        override="${override//[[:space:]]/}"
        override="${override#[}"
        override="${override%]}"
        if is_ip "$override"; then
            printf '%s' "$override"
            return 0
        fi
        warn "环境变量 PUBLIC_IP 不是有效的 IP 地址，已忽略并改为自动检测。" >&2
    fi

    local -a endpoints=(
        "4|https://api.ipify.org"
        "4|https://ipv4.icanhazip.com"
        "4|https://ifconfig.me/ip"
        "6|https://api64.ipify.org"
        "6|https://ipv6.icanhazip.com"
    )
    local entry="" family="" url="" ip=""
    for entry in "${endpoints[@]}"; do
        family="${entry%%|*}"
        url="${entry#*|}"
        ip="$(curl "-${family}" -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if is_ip "$ip"; then
            printf '%s' "$ip"
            return 0
        fi
    done
    return 1
}

installed_version() {
    if [[ -x "$BIN_PATH" ]]; then
        "$BIN_PATH" --version 2>/dev/null | sed -n '1p' || true
    fi
}

service_state_zh() {
    local state=""
    if [[ ! -f "$SERVICE_FILE" ]]; then
        printf '未安装'
        return 0
    fi
    state="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
    case "$state" in
        active)       printf '运行中 (active)' ;;
        inactive)     printf '已停止 (inactive)' ;;
        failed)       printf '异常 (failed)' ;;
        activating)   printf '启动中 (activating)' ;;
        deactivating) printf '停止中 (deactivating)' ;;
        *)            printf '%s' "${state:-未知}" ;;
    esac
}

show_recent_logs() {
    if command -v journalctl >/dev/null 2>&1; then
        err "最近的服务日志："
        journalctl -u "$SERVICE_NAME" -n 30 --no-pager -o cat >&2 || true
    fi
}

# ------------------------------ 交互输入 ------------------------------
prompt_method() {
    local default_method="$1" input=""
    printf '\n请选择加密方式（前 3 项为 SS-2022）:\n' >&2
    printf '  1) 2022-blake3-aes-128-gcm       (密钥 16 字节)\n' >&2
    printf '  2) 2022-blake3-aes-256-gcm       (推荐，密钥 32 字节)\n' >&2
    printf '  3) 2022-blake3-chacha20-poly1305 (密钥 32 字节)\n' >&2
    printf '  4) aes-256-gcm                   (旧版 AEAD，兼容旧客户端)\n' >&2
    while true; do
        printf '请输入 1-4 或完整算法名 [直接回车使用 %s]: ' "$default_method" >&2
        read -r input || die "输入已取消。"
        input="${input//[[:space:]]/}"
        if [[ -z "$input" ]]; then
            printf '%s' "$default_method"
            return 0
        fi
        case "$input" in
            1|2022-blake3-aes-128-gcm) printf '%s' "2022-blake3-aes-128-gcm"; return 0 ;;
            2|2022-blake3-aes-256-gcm) printf '%s' "2022-blake3-aes-256-gcm"; return 0 ;;
            3|2022-blake3-chacha20-poly1305) printf '%s' "2022-blake3-chacha20-poly1305"; return 0 ;;
            4|aes-256-gcm)             printf '%s' "aes-256-gcm"; return 0 ;;
            *) warn "无效选择，请输入 1-4 或完整算法名。" >&2 ;;
        esac
    done
}

prompt_port() {
    local default_port="$1" input=""
    while true; do
        printf '请输入监听端口 (1-65535，回车保持 %s): ' "$default_port" >&2
        read -r input || die "输入已取消。"
        input="${input//[[:space:]]/}"
        if [[ -z "$input" ]]; then
            printf '%s' "$default_port"
            return 0
        fi
        if is_valid_port "$input"; then
            printf '%s' "$((10#$input))"
            return 0
        fi
        warn "端口无效，请输入 1-65535 之间的整数。" >&2
    done
}

prompt_install_port() {
    local input=""
    while true; do
        printf '请输入监听端口 (1-65535，直接回车随机生成 10000-60000): ' >&2
        read -r input || die "输入已取消。"
        input="${input//[[:space:]]/}"
        if [[ -z "$input" ]]; then
            random_port
            return 0
        fi
        if is_valid_port "$input"; then
            printf '%s' "$((10#$input))"
            return 0
        fi
        warn "端口无效，请输入 1-65535 之间的整数。" >&2
    done
}

confirm() {
    local prompt_text="$1" default_answer="${2:-n}" answer=""
    printf '%s ' "$prompt_text" >&2
    read -r answer || return 1
    answer="${answer//[[:space:]]/}"
    answer="${answer,,}"
    [[ -n "$answer" ]] || answer="$default_answer"
    [[ "$answer" == "y" || "$answer" == "yes" ]]
}

# ------------------------------ 用户、配置与 systemd 文件 ------------------------------
ensure_service_user() {
    local nologin_shell=""
    if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        groupadd --system "$SERVICE_GROUP" || die "创建用户组 ${SERVICE_GROUP} 失败。"
    fi
    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
        nologin_shell="$(command -v nologin || true)"
        [[ -n "$nologin_shell" ]] || nologin_shell="/bin/false"
        useradd --system --gid "$SERVICE_GROUP" --home-dir /nonexistent --no-create-home --shell "$nologin_shell" "$SERVICE_USER" \
            || die "创建运行用户 ${SERVICE_USER} 失败。"
    fi
}

write_config() {
    local port="$1" method="$2" password="$3"
    init_tmp_dir
    local tmp="${TMP_DIR}/config.json.new"
    cat > "$tmp" <<EOF
{
  "server": "${DEFAULT_SERVER}",
  "server_port": ${port},
  "password": "${password}",
  "method": "${method}",
  "mode": "${DEFAULT_MODE}",
  "timeout": 300,
  "no_delay": true
}
EOF
    install -d -m 0750 -o root -g "$SERVICE_GROUP" "$CONFIG_DIR" || die "创建配置目录失败: ${CONFIG_DIR}"
    install -m 0640 -o root -g "$SERVICE_GROUP" "$tmp" "$CONFIG_FILE" || die "写入配置文件失败: ${CONFIG_FILE}"
    rm -f -- "$tmp" || true
}

write_service_file() {
    init_tmp_dir
    local tmp="${TMP_DIR}/ss-rust.service"
    cat > "$tmp" <<EOF
[Unit]
Description=shadowsocks-rust Server
Documentation=https://github.com/shadowsocks/shadowsocks-rust
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
ExecStart=${BIN_PATH} -c ${CONFIG_FILE}
Restart=always
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ss-rust

[Install]
WantedBy=multi-user.target
EOF
    install -d -m 0755 -o root -g root /etc/systemd/system || die "创建 systemd 配置目录失败。"
    install -m 0644 -o root -g root "$tmp" "$SERVICE_FILE" || die "写入 systemd 服务文件失败: ${SERVICE_FILE}"
}

install_binary_file() {
    local src="$1"
    # GNU install 会先 unlink 目标再写入，可安全替换正在运行的旧二进制
    install -d -m 0755 -o root -g root /usr/local/bin || die "创建 /usr/local/bin 目录失败。"
    install -m 0755 -o root -g root "$src" "$BIN_PATH" || die "安装 ssserver 到 ${BIN_PATH} 失败。"
}

# ------------------------------ GitHub Release 获取与安装 ------------------------------
fetch_latest_release() {
    init_tmp_dir
    local json="${TMP_DIR}/release.json"
    local -a curl_args=()

    curl_args=(
        -fsSL
        --connect-timeout 15
        --max-time 60
        -H "Accept: application/vnd.github+json"
        -H "X-GitHub-Api-Version: 2022-11-28"
        -H "User-Agent: ss-rust-installer/${SCRIPT_VERSION}"
    )
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi

    info "正在查询 shadowsocks-rust 最新 Release..."
    if ! curl "${curl_args[@]}" "$API_URL" -o "$json"; then
        die "获取 GitHub Release 信息失败（可能触发 API 限流）。可设置 GITHUB_TOKEN 环境变量后重试。"
    fi

    LATEST_TAG="$(extract_release_json_value "$json" "tag_name" || true)"
    [[ -n "$LATEST_TAG" ]] || die "解析 GitHub Release 信息失败（未找到 tag_name）。"
    [[ "$LATEST_TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "解析到异常的 Release 标签: ${LATEST_TAG}"

    ASSET_NAME="shadowsocks-${LATEST_TAG}.${ARCH}-unknown-linux-musl.tar.xz"
    # 从 API 返回的 browser_download_url 中精确匹配当前架构的 musl 包
    ASSET_URL="$(grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+"' "$json" \
        | awk -F'"' -v suffix="/${ASSET_NAME}" 'length($4) >= length(suffix) && substr($4, length($4) - length(suffix) + 1) == suffix { print $4; exit }' \
        || true)"
    [[ -n "$ASSET_URL" ]] || die "最新 Release ${LATEST_TAG} 中未找到 ${ARCH} 的 musl 静态包: ${ASSET_NAME}"
    info "最新版本: ${LATEST_TAG}，目标文件: ${ASSET_NAME}"
}

download_and_install_latest() {
    init_tmp_dir
    fetch_latest_release

    local tarball="${TMP_DIR}/${ASSET_NAME}"
    local sha_file="${TMP_DIR}/${ASSET_NAME}.sha256"
    local sha_url="${ASSET_URL}.sha256"
    local extract_dir="${TMP_DIR}/extract"
    local expected_sha="" actual_sha=""
    local extracted_bin="" ver=""

    # 尝试下载官方 .sha256 校验文件；不可用时跳过并给出警告
    if curl -fsSL --connect-timeout 10 --max-time 30 -sS -o "$sha_file" "$sha_url" 2>/dev/null; then
        expected_sha="$(grep -m1 -oE '[0-9a-fA-F]{64}' "$sha_file" || true)"
    fi

    info "正在下载 ${ASSET_NAME} ..."
    if ! curl -fL --retry 3 --retry-delay 2 --retry-connrefused --connect-timeout 15 --max-time 300 -sS -o "$tarball" "$ASSET_URL"; then
        die "下载失败: ${ASSET_URL}"
    fi

    if [[ -n "$expected_sha" ]]; then
        actual_sha="$(sha256sum "$tarball" | awk '{print $1}')"
        if [[ "${actual_sha,,}" != "${expected_sha,,}" ]]; then
            die "SHA256 校验失败（期望 ${expected_sha}，实际 ${actual_sha}），已中止安装。"
        fi
        ok "SHA256 校验通过"
    else
        warn "未获取到 SHA256 校验文件，跳过校验。"
    fi

    rm -rf -- "$extract_dir"
    mkdir -p -- "$extract_dir" || die "创建解压目录失败。"
    if ! tar --no-same-owner --no-same-permissions -xJf "$tarball" -C "$extract_dir"; then
        die "解压失败: ${ASSET_NAME}"
    fi

    extracted_bin="$(find "$extract_dir" -type f -name ssserver -print -quit || true)"
    [[ -n "$extracted_bin" ]] || die "压缩包中未找到 ssserver 可执行文件。"
    chmod 0755 "$extracted_bin" || die "设置 ssserver 执行权限失败。"

    # 只安装 ssserver，压缩包内其余文件随临时目录一起清理
    install_binary_file "$extracted_bin"
    # 安装后再验证可执行性，避免 /tmp 挂载 noexec 时误判
    if ! "$BIN_PATH" --version >/dev/null 2>&1; then
        if [[ -n "${BIN_ROLLBACK_SRC:-}" && -f "$BIN_ROLLBACK_SRC" ]]; then
            warn "新版本 ssserver 无法运行，正在回滚到旧版本..."
            install_binary_file "$BIN_ROLLBACK_SRC"
        fi
        die "已安装的 ssserver 无法在当前系统运行，请检查系统架构与依赖。"
    fi
    ver="$(installed_version || true)"
    ok "已安装 ssserver: ${ver:-$LATEST_TAG}"
}

# ------------------------------ 服务控制与展示 ------------------------------
wait_service_active() {
    local i=""
    sleep 2
    for i in 1 2 3; do
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

restart_service() {
    systemctl restart "$SERVICE_NAME" || return 1
    wait_service_active
}

print_node_info() {
    load_config || die "读取配置失败: ${CONFIG_FILE}"

    local server_ip="" tag="" uri=""
    info "正在获取公网 IP..."
    if server_ip="$(get_public_ip)"; then
        :
    else
        server_ip="YOUR_SERVER_IP"
        warn "自动获取公网 IP 失败，分享链接中已使用占位符 YOUR_SERVER_IP。"
        warn "可手动指定后重试: PUBLIC_IP=你的公网IP bash $0"
    fi

    tag="SS-Rust-${CFG_PORT}"
    if ! uri="$(build_ss_uri "$CFG_METHOD" "$CFG_PASSWORD" "$server_ip" "$CFG_PORT" "$tag")"; then
        die "生成 ss:// 分享链接失败。"
    fi

    printf '\n%s──────────────── 节点信息 ────────────────%s\n' "$CYAN" "$NC"
    printf ' 服务器地址 : %s\n' "$server_ip"
    printf ' 端口       : %s\n' "$CFG_PORT"
    printf ' 加密方式   : %s\n' "$CFG_METHOD"
    printf ' 密钥/密码  : %s\n' "$CFG_PASSWORD"
    printf ' 传输模式   : %s\n' "$CFG_MODE"
    printf ' 监听地址   : %s\n' "$CFG_SERVER"

    printf '\n%s──────────────── ss:// 分享链接 ────────────────%s\n' "$CYAN" "$NC"
    printf '%s\n' "$uri"

    printf '\n%s──────────────── Clash / Mihomo 配置片段 ────────────────%s\n' "$CYAN" "$NC"
    cat <<EOF
proxies:
  - name: "${tag}"
    type: ss
    server: "${server_ip}"
    port: ${CFG_PORT}
    cipher: ${CFG_METHOD}
    password: "${CFG_PASSWORD}"
    udp: true
EOF

    printf '\n%s──────────────── Sing-box 出站配置片段 ────────────────%s\n' "$CYAN" "$NC"
    cat <<EOF
{
  "type": "shadowsocks",
  "tag": "${tag}",
  "server": "${server_ip}",
  "server_port": ${CFG_PORT},
  "method": "${CFG_METHOD}",
  "password": "${CFG_PASSWORD}"
}
EOF
    printf '\n'
}

print_config_and_links() {
    local ver="" state=""
    ver="$(installed_version || true)"
    state="$(service_state_zh || true)"

    printf '\n%s──────────────── 安装结果 ────────────────%s\n' "$GREEN" "$NC"
    printf ' 二进制       : %s (%s)\n' "$BIN_PATH" "${ver:-未知}"
    printf ' 配置文件     : %s\n' "$CONFIG_FILE"
    printf ' systemd 服务 : %s (%s)\n' "$SERVICE_FILE" "$state"

    print_node_info

    printf '%s提示：%s请在防火墙/云安全组放行 %s/tcp 与 %s/udp；SS-2022 要求客户端与服务端时间差不超过 30 秒。\n' \
        "$YELLOW" "$NC" "$CFG_PORT" "$CFG_PORT"
}

# ------------------------------ 安装 / 修改 / 查看 / 更新 ------------------------------
do_install() {
    local port="$1" method="$2" password="${3:-}"
    init_tmp_dir

    if [[ -z "$port" ]]; then
        port="$(random_port)"
    fi
    if [[ -z "$method" ]]; then
        method="$DEFAULT_METHOD"
    fi
    if ! is_valid_port "$port"; then
        die "无效端口: ${port}（应为 1-65535 的整数）。"
    fi
    port="$((10#$port))"
    if ! is_supported_method "$method"; then
        die "不支持的加密方式: ${method}。可选: ${SUPPORTED_METHODS[*]}"
    fi
    if [[ -z "$password" ]]; then
        password="$(generate_key "$method")"
    fi
    if ! key_matches_method "$method" "$password"; then
        die "密钥与加密方式 ${method} 不匹配。"
    fi

    info "开始安装 shadowsocks-rust（端口 ${port}，加密方式 ${method}）..."
    download_and_install_latest
    ensure_service_user

    # 如果已有配置，先备份，服务启动失败时用于回滚
    local backup_config="" had_config=0
    if [[ -f "$CONFIG_FILE" ]]; then
        backup_config="${TMP_DIR}/config.before-install.json"
        if cp -p -- "$CONFIG_FILE" "$backup_config"; then
            had_config=1
        else
            warn "备份现有配置失败，将继续安装。"
        fi
    fi

    info "写入配置文件 ${CONFIG_FILE}..."
    write_config "$port" "$method" "$password"
    write_service_file

    info "配置 systemd 服务（开机自启、异常自动重启）..."
    if ! systemctl daemon-reload; then
        die "systemctl daemon-reload 失败。"
    fi
    if ! systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
        die "设置开机自启失败: systemctl enable ${SERVICE_NAME}"
    fi
    if ! restart_service; then
        show_recent_logs
        if (( had_config )); then
            warn "新配置启动失败，正在尝试恢复原配置..."
            if install -m 0640 -o root -g "$SERVICE_GROUP" "$backup_config" "$CONFIG_FILE"; then
                if restart_service; then
                    warn "已恢复原配置并重新启动服务。"
                else
                    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
                    warn "原配置恢复后服务仍未能启动，已停止服务，请查看日志。"
                fi
            else
                systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
                warn "恢复原配置失败，已停止服务，请手动检查 ${CONFIG_FILE}。"
            fi
        else
            systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        die "shadowsocks-rust 服务启动失败，请根据以上日志排查（例如端口 ${port} 是否被占用）。"
    fi

    ok "shadowsocks-rust 安装完成，服务已启动并设置开机自启。"
    print_config_and_links
}

install_interactive() {
    if [[ -e "$BIN_PATH" || -d "$CONFIG_DIR" || -e "$SERVICE_FILE" ]]; then
        warn "检测到已有安装：继续将重新下载最新二进制并重置配置（生成新密钥）。"
        if ! confirm "确认重新安装？[y/N]:" n; then
            info "已取消安装。"
            return 0
        fi
    fi

    local method="" port=""
    method="$(prompt_method "$DEFAULT_METHOD")"
    port="$(prompt_install_port)"
    do_install "$port" "$method" ""
}

modify_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        warn "未找到配置文件 ${CONFIG_FILE}，请先执行安装。"
        return 0
    fi
    load_config || die "读取配置失败: ${CONFIG_FILE}"
    ensure_service_user
    init_tmp_dir

    local current_method="$CFG_METHOD"
    local current_port="$CFG_PORT"
    local default_method="$current_method"
    if ! is_supported_method "$default_method"; then
        warn "当前加密方式 ${current_method} 不在支持列表，将默认使用 ${DEFAULT_METHOD}。"
        default_method="$DEFAULT_METHOD"
    fi

    printf '\n当前配置: 端口 %s | 加密方式 %s\n' "$current_port" "$current_method"
    local new_method="" new_port="" new_password="$CFG_PASSWORD"
    new_method="$(prompt_method "$default_method")"
    new_port="$(prompt_port "$current_port")"

    if [[ "$new_method" != "$current_method" ]]; then
        warn "加密方式已变更，将自动重新生成匹配的新密钥。"
        new_password="$(generate_key "$new_method")"
    elif ! key_matches_method "$new_method" "$new_password"; then
        warn "当前密钥与加密方式不匹配或为空，将自动重新生成密钥。"
        new_password="$(generate_key "$new_method")"
    elif confirm "是否重新生成密钥？[y/N]:" n; then
        new_password="$(generate_key "$new_method")"
    fi

    # 备份旧配置，重启失败时自动回滚
    local backup="${TMP_DIR}/config.rollback.json"
    local was_active=0
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        was_active=1
    fi
    cp -p -- "$CONFIG_FILE" "$backup" || die "备份当前配置失败。"

    info "正在应用新配置并重启服务..."
    write_config "$new_port" "$new_method" "$new_password"
    if ! restart_service; then
        show_recent_logs
        warn "新配置启动失败，正在恢复原配置..."
        if install -m 0640 -o root -g "$SERVICE_GROUP" "$backup" "$CONFIG_FILE"; then
            if (( was_active )); then
                if restart_service; then
                    warn "已恢复原配置并重新启动服务。"
                else
                    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
                    warn "原配置恢复后服务仍未能启动，已停止服务，请查看日志。"
                fi
            else
                systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
                warn "服务原本未运行，已恢复原配置并保持停止状态。"
            fi
        else
            systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "恢复原配置失败，已停止服务，请手动检查 ${CONFIG_FILE}。"
        fi
        die "修改配置失败，未应用新配置。"
    fi

    ok "配置已更新，服务已重启。"
    print_node_info
}

view_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        warn "未找到配置文件 ${CONFIG_FILE}，请先执行安装。"
        return 0
    fi

    local ver="" state=""
    ver="$(installed_version || true)"
    state="$(service_state_zh || true)"

    printf '\n%s──────────────── 服务状态 ────────────────%s\n' "$CYAN" "$NC"
    printf ' 二进制       : %s (%s)\n' "$BIN_PATH" "${ver:-未安装}"
    printf ' 配置文件     : %s\n' "$CONFIG_FILE"
    printf ' systemd 服务 : %s (%s)\n' "$SERVICE_FILE" "$state"

    printf '\n%s──────────────── 当前配置内容 ────────────────%s\n' "$CYAN" "$NC"
    sed 's/^/  /' "$CONFIG_FILE"

    print_node_info
}

update_binary() {
    if [[ ! -x "$BIN_PATH" && ! -f "$SERVICE_FILE" ]]; then
        warn "尚未安装 shadowsocks-rust，请先执行安装。"
        return 0
    fi
    init_tmp_dir

    local old_version="" new_version="" backup_bin=""
    old_version="$(installed_version || true)"

    # 备份旧二进制，便于新版本启动失败时回滚
    if [[ -x "$BIN_PATH" ]]; then
        backup_bin="${TMP_DIR}/ssserver.rollback"
        if ! cp -p -- "$BIN_PATH" "$backup_bin"; then
            backup_bin=""
            warn "备份旧版 ssserver 失败，更新失败时将无法自动回滚。"
        fi
    fi

    BIN_ROLLBACK_SRC="$backup_bin"
    info "正在更新 ssserver 二进制（保留现有配置）..."
    download_and_install_latest
    BIN_ROLLBACK_SRC=""

    if [[ -f "$SERVICE_FILE" ]]; then
        if ! restart_service; then
            show_recent_logs
            if [[ -n "$backup_bin" && -f "$backup_bin" ]]; then
                warn "新版本启动失败，正在回滚到旧版本..."
                install_binary_file "$backup_bin"
                if restart_service; then
                    warn "已回滚到旧版本并恢复服务。"
                else
                    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
                    warn "旧版本已恢复，但服务仍未能启动，已停止服务，请查看日志。"
                fi
            else
                systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
            fi
            die "更新二进制失败。"
        fi
    fi

    new_version="$(installed_version || true)"
    ok "二进制更新完成：${old_version:-未知} -> ${new_version:-$LATEST_TAG}"
}

# ------------------------------ 启动 / 停止 / 重启 / 卸载 ------------------------------
start_service_action() {
    if [[ ! -f "$SERVICE_FILE" ]]; then
        warn "systemd 服务未安装，请先执行安装。"
        return 0
    fi
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        info "服务已在运行。"
        return 0
    fi
    if ! systemctl start "$SERVICE_NAME" || ! wait_service_active; then
        show_recent_logs
        die "服务启动失败。"
    fi
    ok "服务已启动。"
}

stop_service_action() {
    if [[ ! -f "$SERVICE_FILE" ]]; then
        warn "systemd 服务未安装，请先执行安装。"
        return 0
    fi
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        info "服务当前未运行。"
        return 0
    fi
    if ! systemctl stop "$SERVICE_NAME"; then
        die "停止服务失败。"
    fi
    ok "服务已停止。"
}

restart_service_action() {
    if [[ ! -f "$SERVICE_FILE" ]]; then
        warn "systemd 服务未安装，请先执行安装。"
        return 0
    fi
    info "正在重启服务..."
    if ! restart_service; then
        show_recent_logs
        die "服务重启失败。"
    fi
    ok "服务已重启。"
}

uninstall_all() {
    if [[ ! -e "$BIN_PATH" && ! -d "$CONFIG_DIR" && ! -e "$SERVICE_FILE" ]] \
        && ! id -u "$SERVICE_USER" >/dev/null 2>&1 \
        && ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        warn "未检测到 shadowsocks-rust 安装。"
        return 0
    fi

    if ! confirm "确认彻底卸载 shadowsocks-rust？将删除二进制、配置、systemd 服务及运行用户 [y/N]:" n; then
        info "已取消卸载。"
        return 0
    fi

    info "正在停止并禁用服务..."
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true

    # 清理 systemd 服务文件并刷新 unit 缓存
    rm -f -- "$SERVICE_FILE"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true

    # 清理二进制与配置目录
    rm -f -- "$BIN_PATH"
    rm -rf -- "$CONFIG_DIR"

    # 清理专用运行用户与用户组
    if id -u "$SERVICE_USER" >/dev/null 2>&1; then
        if ! userdel "$SERVICE_USER" >/dev/null 2>&1; then
            warn "删除运行用户 ${SERVICE_USER} 失败，请手动处理。"
        fi
    fi
    if getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        if ! groupdel "$SERVICE_GROUP" >/dev/null 2>&1; then
            warn "删除运行用户组 ${SERVICE_GROUP} 失败，请手动处理。"
        fi
    fi

    ok "卸载完成：二进制、配置、systemd 服务及运行用户均已清理。"
}

# ------------------------------ 交互菜单 ------------------------------
run_menu_action() {
    local rc=0
    # 在子 shell 中执行菜单动作，单个动作失败时返回主菜单而不是退出脚本
    set +e
    ( trap - EXIT INT TERM HUP; set -Eeuo pipefail; "$@" )
    rc=$?
    set -e
    if (( rc != 0 )); then
        warn "操作未完成（退出码 ${rc}），已返回主菜单。"
    fi
    return 0
}

main_menu() {
    local choice="" cfg_port="" cfg_method="" svc_state=""

    while true; do
        cfg_port=""
        cfg_method=""
        svc_state="未安装"
        if [[ -f "$CONFIG_FILE" ]]; then
            cfg_port="$(config_get_number server_port || true)"
            cfg_method="$(config_get_string method || true)"
            svc_state="$(service_state_zh || true)"
        fi

        printf '\n%s==================== shadowsocks-rust 管理菜单 ====================%s\n' "$CYAN" "$NC"
        if [[ -f "$CONFIG_FILE" ]]; then
            printf ' 当前状态: 已安装 | 端口 %s | 加密 %s | 服务 %s\n' \
                "${cfg_port:-?}" "${cfg_method:-?}" "${svc_state:-未知}"
        else
            printf ' 当前状态: 未安装\n'
        fi
        printf '%s------------------------------------------------------------------%s\n' "$CYAN" "$NC"
        cat <<'EOF'
  1) 安装 shadowsocks-rust
  2) 修改配置（端口 / 加密方式 / 密钥）
  3) 查看当前配置与节点链接
  4) 更新二进制到最新版本
  5) 启动服务
  6) 停止服务
  7) 重启服务
  8) 彻底卸载
  0) 退出
EOF
        printf '请选择操作 [0-8]: '
        if ! read -r choice; then
            printf '\n'
            break
        fi
        choice="${choice//[[:space:]]/}"

        case "$choice" in
            1) run_menu_action install_interactive ;;
            2) run_menu_action modify_config ;;
            3) run_menu_action view_config ;;
            4) run_menu_action update_binary ;;
            5) run_menu_action start_service_action ;;
            6) run_menu_action stop_service_action ;;
            7) run_menu_action restart_service_action ;;
            8) run_menu_action uninstall_all ;;
            0|q|Q|quit|exit) break ;;
            *) warn "无效输入，请输入 0-8 之间的数字。" ;;
        esac
    done

    info "已退出。"
}

# ------------------------------ 主入口 ------------------------------
main() {
    parse_args "$@"
    preflight
    init_tmp_dir
    ensure_dependencies

    if (( INTERACTIVE )); then
        main_menu
    else
        local method="" port=""
        method="${CLI_METHOD:-$DEFAULT_METHOD}"
        port="${CLI_PORT:-}"
        if [[ -z "$port" ]]; then
            port="$(random_port)"
        fi
        do_install "$port" "$method" ""
    fi
}

main "$@"

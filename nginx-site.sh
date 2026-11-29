#!/usr/bin/env bash
set -euo pipefail

readonly VERSION="1.7.0"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[0;33m'
    BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m'
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' NC=''
fi

log_info()  { printf '%s\n' "${BLUE}[INFO]${NC} $*"; }
log_ok()    { printf '%s\n' "${GREEN}[OK]${NC} $*"; }
log_warn()  { printf '%s\n' "${YELLOW}[WARN]${NC} $*"; }
log_error() { printf '%s\n' "${RED}[ERROR]${NC} $*" >&2; }
log_step()  { printf '%s\n' "${BOLD}${CYAN}$*${NC}"; }
log_clean() { printf '%s\n' "${YELLOW}[CLEAN]${NC} $*"; }

REPO_OWNER="${VPSTOOLS_REPO_OWNER:-Gladtbam}"
REPO_NAME="${VPSTOOLS_REPO_NAME:-vpstools}"
REPO_REF="${VPSTOOLS_REPO_REF:-main}"
RAW_BASE_URL="${VPSTOOLS_RAW_BASE_URL:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}}"
CF_API_BASE_URL="${VPSTOOLS_CF_API_BASE_URL:-https://api.cloudflare.com/client/v4}"
UPDATE_CACHE_FILE="/tmp/.nginx-site-update-cache-${EUID}"
UPDATE_CACHE_TTL=86400
AVAILABLE_UPDATE_VER=""

SSL_BASE_DIR="/etc/nginx/ssl"
CF_AOP_DIR="${SSL_BASE_DIR}/cf-aop"
ACME_ENV_FILE="${SSL_BASE_DIR}/.acme.env"
CF_CRED_FILE="${SSL_BASE_DIR}/.cloudflare.ini"
SITES_AVAIL="/etc/nginx/sites-available"
SITES_ENAB="/etc/nginx/sites-enabled"
LOG_DIR="${VPSTOOLS_LOG_DIR:-/var/log/nginx}"

compare_versions() {
    local v1="$1"
    local v2="$2"
    if [[ "$v1" == "$v2" ]]; then
        echo "eq"
        return 0
    fi
    local highest
    highest=$(printf '%s\n%s\n' "$v1" "$v2" | sort -V | tail -n1)
    if [[ "$highest" == "$v1" ]]; then
        echo "gt"
    else
        echo "lt"
    fi
}

fetch_remote_version() {
    local script_name="${1:-nginx-site.sh}"
    local connect_timeout="${2:-4}"
    local max_time="${3:-8}"
    command -v curl >/dev/null 2>&1 || return 1
    local content=""
    content=$(curl -fsSL --connect-timeout "$connect_timeout" --max-time "$max_time" "${RAW_BASE_URL}/${script_name}" 2>/dev/null) || return 1
    sed -nE 's/^[[:space:]]*(readonly[[:space:]]+)?VERSION="([^"]+)"/\2/p' <<< "$content" | head -n1
}

write_update_cache() {
    local ver="$1"
    local now_ts
    now_ts=$(date +%s)
    printf '%s %s\n' "$now_ts" "$ver" > "$UPDATE_CACHE_FILE" 2>/dev/null || true
}

check_update_cached_hint() {
    AVAILABLE_UPDATE_VER=""
    [[ "${VPSTOOLS_NO_UPDATE_CHECK:-0}" == "1" ]] && return 0

    local now_ts cached_ts="" cached_ver="" remote_ver=""
    now_ts=$(date +%s)

    if [[ -f "$UPDATE_CACHE_FILE" ]]; then
        read -r cached_ts cached_ver < "$UPDATE_CACHE_FILE" 2>/dev/null || true
        if [[ "$cached_ts" =~ ^[0-9]+$ && -n "$cached_ver" ]] && (( now_ts - cached_ts < UPDATE_CACHE_TTL )); then
            remote_ver="$cached_ver"
        fi
    fi

    if [[ -z "$remote_ver" ]]; then
        remote_ver=$(fetch_remote_version "nginx-site.sh" 2 4 || true)
        if [[ -n "$remote_ver" ]]; then
            write_update_cache "$remote_ver"
        fi
    fi

    if [[ -n "$remote_ver" && "$(compare_versions "$VERSION" "$remote_ver")" == "lt" ]]; then
        AVAILABLE_UPDATE_VER="$remote_ver"
    fi
}

cmd_check_update() {
    if ! command -v curl >/dev/null 2>&1; then
        log_error "未检测到 curl，无法检查更新"
        return 1
    fi

    log_info "正在检查远程仓库最新版本 (${RAW_BASE_URL}) ..."
    local remote_ver
    remote_ver=$(fetch_remote_version "nginx-site.sh" 5 10 || true)
    if [[ -z "$remote_ver" ]]; then
        log_error "获取远程版本信息失败，请检查网络连接或仓库地址"
        return 1
    fi

    write_update_cache "$remote_ver"
    local cmp
    cmp=$(compare_versions "$VERSION" "$remote_ver")
    case "$cmp" in
        lt)
            AVAILABLE_UPDATE_VER="$remote_ver"
            printf '%s\n' "${GREEN}[UPDATE]${NC} 发现新版本: ${YELLOW}v${VERSION}${NC} -> ${GREEN}${BOLD}v${remote_ver}${NC}"
            printf '%s\n' "  快速升级 : ${CYAN}sudo nginx-site update${NC}"
            printf '%s\n' "  一键命令 : ${CYAN}curl -fsSL ${RAW_BASE_URL}/install.sh | sudo bash -s -- --skip-init${NC}"
            ;;
        eq)
            AVAILABLE_UPDATE_VER=""
            log_ok "当前已是最新版本 (v${VERSION})。"
            ;;
        gt)
            AVAILABLE_UPDATE_VER=""
            log_info "当前版本 (v${VERSION}) 高于远程版本 (v${remote_ver})。"
            ;;
    esac
}

usage() {
    local exit_code="${1:-1}"
    cat << EOF
nginx-site.sh v${VERSION} - Nginx 站点与 SSL 证书管理工具

用法: $0 [命令] [参数]
  (不带任何参数直接运行 $0 将进入交互式管理菜单)

管理命令:
  add                         交互式或命令行生成新站点并自动签发/复用证书
  edit    [主域名]            修改已有站点的后端地址、CF防护、缓冲模式或限流策略
  enable  [主域名]            启用站点 (不传域名则弹出交互列表选择)
  disable [主域名]            禁用站点 (不传域名则弹出交互列表选择)
  remove  [主域名]            删除站点 (不传域名则弹出交互列表选择)
  list                        列出当前所有站点状态、代理模式、防护、限流、证书有效期与路径
  logs    [主域名] [类型]     实时查看站点独立日志 (类型: all|access|error，默认 all，支持 -n <行数>)
  renew                       手动触发所有证书续期检测并同步至 ${SSL_BASE_DIR}
  config                      查看/修改 ACME 邮箱与 Cloudflare Token 并在线检测有效性
  check-update                检测远程是否有新版本 (无需 root)
  update                      检测并交互式升级脚本至最新版本
  version, -v, --version      显示脚本版本号
  help, -h, --help            显示此帮助信息

add / edit / config 可选非交互参数:
  $0 add    -d <主域名> [-s <附加域名>] [-b <后端地址|端口>] [-m <dns-cf|http>] [-c <0|1|2>] [-a <global|zone|hostname>] [-p <std|stream>] [-r <0|1|2>]
  $0 edit   -d <主域名> [-b <新后端地址|端口>] [-c <0|1|2>] [-a <global|zone|hostname>] [-p <std|stream>] [-r <0|1|2>]
  $0 config [-e <新邮箱>] [-t <新CF_Token|clear>]
    -b <地址|端口>: 后端地址，支持完整URL、host:port 或纯端口号 (如 8080 -> http://127.0.0.1:8080)
    -c 0|1|2      : CF 回源防护 (0=关闭, 1=仅CF IP, 2=CF IP + mTLS)
    -a global|zone|hostname : mTLS 作用域 (仅 -c 2 生效，默认 global 全局默认证书)
    -p std|stream : 反代缓冲模式 (std=标准Web缓冲, stream=流媒体/SSE无缓冲)
    -r 0|1|2      : 请求频率限制 (0=不限流, 1=宽松20r/s+50突发, 2=严格5r/s+15突发)
EOF
    exit "$exit_code"
}

if [[ $# -gt 0 ]]; then
    case "$1" in
        -v|--version|version)
            echo "nginx-site.sh v${VERSION}"
            exit 0
            ;;
        -h|--help|help)
            usage 0
            ;;
        check-update)
            cmd_check_update
            exit $?
            ;;
    esac
fi

if [[ $EUID -ne 0 ]]; then
    log_error "请使用 root 权限运行此脚本"
    exit 1
fi

for bin in nginx certbot; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        log_error "未检测到 ${bin}，请先运行 nginx-init.sh 完成安装与初始化"
        exit 1
    fi
done

if [[ ! -d "$SSL_BASE_DIR" || ! -f "$ACME_ENV_FILE" ]]; then
    log_error "未检测到初始化配置 ${ACME_ENV_FILE}，请先运行 nginx-init.sh"
    exit 1
fi

for dir in "$SITES_AVAIL" "$SITES_ENAB" "/etc/nginx/snippets" "$LOG_DIR"; do
    [[ ! -d "$dir" ]] && mkdir -p "$dir"
done

# shellcheck source=/dev/null
source "$ACME_ENV_FILE"

select_site_interactive() {
    local filter="${1:-all}"
    local prompt_title="${2:-请选择要操作的站点}"
    SELECTED_DOMAIN=""

    shopt -s nullglob
    local all_files=("${SITES_AVAIL}"/*.conf)
    local candidates=()

    for f in "${all_files[@]}"; do
        local d
        d=$(basename "$f" .conf)
        local is_enab=0
        [[ -L "${SITES_ENAB}/${d}.conf" ]] && is_enab=1

        if [[ "$filter" == "enabled" && $is_enab -eq 1 ]]; then
            candidates+=("$d")
        elif [[ "$filter" == "disabled" && $is_enab -eq 0 ]]; then
            candidates+=("$d")
        elif [[ "$filter" == "all" ]]; then
            candidates+=("$d")
        fi
    done

    if [[ ${#candidates[@]} -eq 0 ]]; then
        log_info "当前没有符合条件 (${filter}) 的站点。"
        return 1
    fi

    printf '%s\n' "${DIM}----------------------------------------------------------------------------------------${NC}"
    printf '%s\n' "${BOLD}${CYAN}${prompt_title}:${NC}"
    local i=1
    for d in "${candidates[@]}"; do
        local st="DISABLED"
        local st_color="$YELLOW"
        if [[ -L "${SITES_ENAB}/${d}.conf" ]]; then
            st="ENABLED"
            st_color="$GREEN"
        fi
        local f="${SITES_AVAIL}/${d}.conf"
        local backend
        backend=$(grep -oE 'Backend: [^ ]+' "$f" | cut -d' ' -f2 || echo "custom")
        local profile
        profile=$(grep -oE 'Profile: [^ ]+' "$f" | cut -d' ' -f2 || echo "std")
        local cf_mode
        cf_mode=$(grep -oE 'CF-Mode: [0-9]+' "$f" | cut -d' ' -f2 || echo "0")
        local rl_mode
        rl_mode=$(grep -oE 'RateLimit: [0-9]+' "$f" | cut -d' ' -f2 || echo "0")
        printf "  %s[%d]%s %-22s (%s%-8s%s | %s | Prof:%-6s | CF:%s | RL:%s)\n" \
            "$CYAN" "$i" "$NC" "$d" "$st_color" "$st" "$NC" "$backend" "$profile" "$cf_mode" "$rl_mode"
        ((i++))
    done
    printf '%s\n' "  ${DIM}[0] 取消并返回${NC}"
    printf '%s\n' "${DIM}----------------------------------------------------------------------------------------${NC}"

    while true; do
        read -rp "请输入编号 [0-$((i-1))，留空取消]: " idx
        idx="${idx:-0}"
        if [[ "$idx" == "0" ]]; then
            log_info "已取消操作。"
            return 1
        elif [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx < i )); then
            SELECTED_DOMAIN="${candidates[$((idx-1))]}"
            return 0
        else
            log_warn "输入无效，请输入 0 到 $((i-1)) 之间的数字。"
        fi
    done
}

reload_nginx() {
    if ! nginx -t; then
        log_error "Nginx 配置语法测试失败"
        return 1
    fi
    if systemctl is-active --quiet nginx; then
        systemctl reload nginx
        log_ok "Nginx 配置校验通过并已重载。"
    else
        log_warn "检测到 Nginx 当前未运行，正在启动 Nginx ..."
        systemctl start nginx
        log_ok "Nginx 配置校验通过并已启动。"
    fi
}

sync_cert_to_nginx_ssl() {
    local cert_name="$1"
    local src_dir="/etc/letsencrypt/live/${cert_name}"
    local target_dir="${SSL_BASE_DIR}/${cert_name}"

    if [[ ! -f "${src_dir}/fullchain.pem" || ! -f "${src_dir}/privkey.pem" ]]; then
        log_error "源证书文件不存在: ${src_dir}"
        return 1
    fi

    if [[ ! -d "$target_dir" ]]; then
        mkdir -p "$target_dir"
        chmod 700 "$target_dir"
    fi

    cp -Lf "${src_dir}/fullchain.pem" "${target_dir}/fullchain.pem"
    cp -Lf "${src_dir}/privkey.pem" "${target_dir}/privkey.pem"
    chmod 644 "${target_dir}/fullchain.pem"
    chmod 600 "${target_dir}/privkey.pem"
}

# ==============================================================================
# 统一配置渲染函数 (供 add 和 edit 共同调用)
# ==============================================================================
render_vhost_conf() {
    local domain="$1"
    local nginx_server_names="$2"
    local backend="$3"
    local cf_only="$4"
    local proxy_profile="$5"
    local rate_limit="$6"
    local cert_dir_name="$7"
    local aop_mode="${8:-global}"
    local aop_ca_file="${9:-}"

    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    local proxy_snippet="/etc/nginx/snippets/modern-proxy.conf"
    if [[ "$proxy_profile" == "stream" ]]; then
        proxy_snippet="/etc/nginx/snippets/stream-proxy.conf"
    elif [[ "$proxy_profile" != "std" ]]; then
        log_error "不支持的代理模式: ${proxy_profile} (仅支持 std 或 stream)"
        return 1
    fi

    local rl_block=""
    if [[ "$rate_limit" == "1" ]]; then
        if [[ ! -f "/etc/nginx/snippets/ratelimit-normal.conf" ]]; then
            log_error "缺少 /etc/nginx/snippets/ratelimit-normal.conf，请先运行 nginx-init.sh 更新全局配置"
            return 1
        fi
        rl_block=$'        include /etc/nginx/snippets/ratelimit-normal.conf;'
    elif [[ "$rate_limit" == "2" ]]; then
        if [[ ! -f "/etc/nginx/snippets/ratelimit-strict.conf" ]]; then
            log_error "缺少 /etc/nginx/snippets/ratelimit-strict.conf，请先运行 nginx-init.sh 更新全局配置"
            return 1
        fi
        rl_block=$'        include /etc/nginx/snippets/ratelimit-strict.conf;'
    elif [[ "$rate_limit" != "0" ]]; then
        log_error "不支持的限流等级: ${rate_limit} (仅支持 0, 1, 2)"
        return 1
    fi

    for snippet in "/etc/nginx/snippets/modern-ssl.conf" "$proxy_snippet"; do
        if [[ ! -f "$snippet" ]]; then
            log_error "缺少基础模板文件 ${snippet}，请先运行 nginx-init.sh"
            return 1
        fi
    done

    local nginx_ver
    nginx_ver=$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
    if dpkg --compare-versions "$nginx_ver" ge "1.25.1"; then
        local listen_v4="listen 443 ssl;"
        local listen_v6="listen [::]:443 ssl;"
        local http2_dir="http2 on;"
    else
        local listen_v4="listen 443 ssl http2;"
        local listen_v6="listen [::]:443 ssl http2;"
        local http2_dir="# http2 enabled in listen"
    fi

    local cf_protection_block=""
    if [[ "$cf_only" == "1" || "$cf_only" == "2" ]]; then
        if [[ ! -s "/etc/nginx/conf.d/01-cloudflare-realip.conf" ]] || ! grep -q 'is_cloudflare_node' "/etc/nginx/conf.d/01-cloudflare-realip.conf"; then
            if [[ -x "/usr/local/bin/update-cf-ips.sh" ]]; then
                log_warn "未检测到有效的 Cloudflare IP 库，正在自动执行 /usr/local/bin/update-cf-ips.sh ..."
                if ! /usr/local/bin/update-cf-ips.sh || [[ ! -s "/etc/nginx/conf.d/01-cloudflare-realip.conf" ]] || ! grep -q 'is_cloudflare_node' "/etc/nginx/conf.d/01-cloudflare-realip.conf"; then
                    log_error "更新 Cloudflare IP 库失败，无法启用 CF-Mode ${cf_only}"
                    return 1
                fi
            else
                log_error "缺少 /etc/nginx/conf.d/01-cloudflare-realip.conf，请先运行 nginx-init.sh"
                return 1
            fi
        fi
    fi
    local aop_mode_meta="none"
    if [[ "$cf_only" == "1" ]]; then
        cf_protection_block=$'    # 仅允许 Cloudflare 回源 IP 访问\n    if ($is_cloudflare_node = 0) {\n        return 444;\n    }'
    elif [[ "$cf_only" == "2" ]]; then
        aop_mode_meta="$aop_mode"
        if [[ "$aop_mode" == "global" ]]; then
            if [[ ! -f "/etc/nginx/snippets/cloudflare-mtls.conf" ]]; then
                log_error "缺少 /etc/nginx/snippets/cloudflare-mtls.conf，请先运行 nginx-init.sh"
                return 1
            fi
            cf_protection_block=$'    # 仅允许 Cloudflare 回源 IP 访问 + mTLS (Global 默认证书)\n    include /etc/nginx/snippets/cloudflare-mtls.conf;\n    if ($is_cloudflare_node = 0) {\n        return 444;\n    }'
        elif [[ "$aop_mode" == "zone" || "$aop_mode" == "hostname" ]]; then
            if [[ -z "$aop_ca_file" || ! -f "$aop_ca_file" ]]; then
                log_error "缺少自定义 mTLS CA 证书文件: ${aop_ca_file:-未指定}"
                return 1
            fi
            cf_protection_block="    # 仅允许 Cloudflare 回源 IP 访问 + mTLS (${aop_mode} 自定义证书)"$'\n'"    ssl_client_certificate ${aop_ca_file};"$'\n'"    ssl_verify_client      on;"$'\n'"    if (\$is_cloudflare_node = 0) {"$'\n'"        return 444;"$'\n'"    }"
        else
            log_error "不支持的 mTLS 作用域: ${aop_mode} (仅支持 global, zone, hostname)"
            return 1
        fi
    elif [[ "$cf_only" != "0" ]]; then
        log_error "不支持的 CF 防护等级: ${cf_only} (仅支持 0, 1, 2)"
        return 1
    fi

    local upstream_name
    upstream_name="backend_$(echo "$domain" | tr '.-' '__')"
    local backend_host_port="${backend#http://}"
    backend_host_port="${backend_host_port#https://}"
    local backend_proto="http"
    [[ "$backend" =~ ^https:// ]] && backend_proto="https"

    local access_log_file="${LOG_DIR}/${domain}.access.log"
    local error_log_file="${LOG_DIR}/${domain}.error.log"
    [[ ! -d "$LOG_DIR" ]] && mkdir -p "$LOG_DIR"

    cat << EOF > "$vhost_avail"
# Managed by nginx-site.sh v${VERSION} | Backend: ${backend} | CF-Mode: ${cf_only} | AOP-Mode: ${aop_mode_meta} | Profile: ${proxy_profile} | RateLimit: ${rate_limit}
server {
    listen 80;
    listen [::]:80;
    server_name ${nginx_server_names};

    access_log ${access_log_file};
    error_log  ${error_log_file} warn;

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type "text/plain";
        allow all;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

upstream ${upstream_name} {
    server ${backend_host_port};
    keepalive 32;
}

server {
    ${listen_v4}
    ${listen_v6}
    ${http2_dir}

    server_name ${nginx_server_names};

    access_log ${access_log_file};
    error_log  ${error_log_file} warn;

    ssl_certificate     ${SSL_BASE_DIR}/${cert_dir_name}/fullchain.pem;
    ssl_certificate_key ${SSL_BASE_DIR}/${cert_dir_name}/privkey.pem;

    include /etc/nginx/snippets/modern-ssl.conf;
${cf_protection_block}

    location / {
${rl_block:+${rl_block}$'\n'}        proxy_pass ${backend_proto}://${upstream_name};
        include ${proxy_snippet};
    }
}
EOF
}

normalize_aop_mode() {
    local raw="$1"
    local out_var="$2"
    case "${raw,,}" in
        1|global)
            printf -v "$out_var" '%s' "global"
            ;;
        2|zone)
            printf -v "$out_var" '%s' "zone"
            ;;
        3|hostname|host)
            printf -v "$out_var" '%s' "hostname"
            ;;
        *)
            log_error "不支持的 mTLS 作用域: ${raw} (仅支持 global, zone, hostname)"
            return 1
            ;;
    esac
}

cf_find_zone() {
    local domain="$1"
    CF_ZONE_ID=""
    CF_ZONE_NAME=""
    CF_ZONE_ERR=""

    if [[ -z "${CF_API_TOKEN:-}" ]]; then
        CF_ZONE_ERR="no_token"
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        CF_ZONE_ERR="missing_deps"
        return 1
    fi

    local candidate="$domain"
    while [[ "$candidate" == *.* ]]; do
        local zresp=""
        if ! zresp=$(curl -sS --connect-timeout 5 --max-time 10 \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "${CF_API_BASE_URL}/zones?name=${candidate}&status=active" 2>/dev/null); then
            CF_ZONE_ERR="network"
            return 1
        fi
        local parsed=""
        parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if not d.get("success"):
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
    sys.exit(0)
res = d.get("result") or []
if res:
    print("OK\t{}\t{}".format(res[0].get("id", ""), res[0].get("name", "")))
else:
    print("EMPTY")
' <<< "$zresp" || true)

        if [[ "$parsed" == OK$'\t'* ]]; then
            IFS=$'\t' read -r _ CF_ZONE_ID CF_ZONE_NAME <<< "$parsed"
            return 0
        elif [[ "$parsed" == ERR$'\t'* ]]; then
            CF_ZONE_ERR="${parsed#ERR$'\t'}"
            return 1
        fi
        candidate="${candidate#*.}"
    done

    CF_ZONE_ERR="not_found"
    return 1
}

generate_cf_aop_cert_pair() {
    local target_dir="$1"
    local cn_label="$2"

    if ! command -v openssl >/dev/null 2>&1; then
        log_error "未检测到 openssl，无法生成自定义 mTLS 证书"
        return 1
    fi

    mkdir -p "$CF_AOP_DIR" "$target_dir"
    chmod 700 "$CF_AOP_DIR" "$target_dir"

    if [[ -s "${target_dir}/ca.crt" && -s "${target_dir}/client.crt" && -s "${target_dir}/client.key" ]]; then
        log_ok "复用已有自定义 mTLS 证书: ${target_dir}/"
        return 0
    fi

    log_info "正在生成自定义 mTLS CA 与客户端证书 (${target_dir}) ..."
    local tmp_dir
    tmp_dir=$(mktemp -d)
    local safe_cn="${cn_label:0:40}"
    local ca_cnf="${tmp_dir}/ca.cnf"
    local client_ext="${tmp_dir}/client.ext"

    cat << EOF > "$ca_cnf"
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = vpstools-aop-ca-${safe_cn}

[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

    cat << 'EOF' > "$client_ext"
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
EOF

    if ! openssl genrsa -out "${tmp_dir}/ca.key" 2048 >/dev/null 2>&1 || \
       ! openssl req -x509 -new -nodes -key "${tmp_dir}/ca.key" -sha256 -days 3650 \
            -config "$ca_cnf" \
            -out "${tmp_dir}/ca.crt" >/dev/null 2>&1 || \
       ! openssl genrsa -out "${tmp_dir}/client.key" 2048 >/dev/null 2>&1 || \
       ! openssl req -new -key "${tmp_dir}/client.key" \
            -subj "/CN=vpstools-aop-cli-${safe_cn}" \
            -out "${tmp_dir}/client.csr" >/dev/null 2>&1 || \
       ! openssl x509 -req -in "${tmp_dir}/client.csr" \
            -CA "${tmp_dir}/ca.crt" -CAkey "${tmp_dir}/ca.key" -CAcreateserial \
            -days 3650 -sha256 -extfile "$client_ext" \
            -out "${tmp_dir}/client.crt" >/dev/null 2>&1; then
        rm -rf "$tmp_dir"
        log_error "生成自定义 mTLS 证书失败"
        return 1
    fi

    mv -f "${tmp_dir}/ca.crt" "${target_dir}/ca.crt"
    mv -f "${tmp_dir}/ca.key" "${target_dir}/ca.key"
    mv -f "${tmp_dir}/client.crt" "${target_dir}/client.crt"
    mv -f "${tmp_dir}/client.key" "${target_dir}/client.key"
    chmod 644 "${target_dir}/ca.crt" "${target_dir}/client.crt"
    chmod 600 "${target_dir}/ca.key" "${target_dir}/client.key"
    rm -f "${target_dir}/cert_id"
    rm -rf "$tmp_dir"
    log_ok "自定义 mTLS 证书已生成 (有效期 10 年): ${target_dir}/"
}

prepare_cloudflare_aop() {
    local domain="$1"
    local aop_mode="${2:-global}"
    AOP_CA_FILE=""
    AOP_CERT_DIR=""
    CF_ZONE_ID=""
    CF_ZONE_NAME=""
    CF_ZONE_ERR=""

    if [[ "$aop_mode" == "global" ]]; then
        return 0
    elif [[ "$aop_mode" == "zone" ]]; then
        local zone_key=""
        if cf_find_zone "$domain"; then
            zone_key="$CF_ZONE_NAME"
        else
            # 无法查询 Zone 时回退取根域名 (末两段)
            zone_key=$(awk -F. '{if (NF>=2) print $(NF-1)"."$NF; else print $0}' <<< "$domain")
        fi
        AOP_CERT_DIR="${CF_AOP_DIR}/zone-${zone_key}"
        generate_cf_aop_cert_pair "$AOP_CERT_DIR" "zone-${zone_key}" || return 1
        AOP_CA_FILE="${AOP_CERT_DIR}/ca.crt"
    elif [[ "$aop_mode" == "hostname" ]]; then
        AOP_CERT_DIR="${CF_AOP_DIR}/host-${domain}"
        generate_cf_aop_cert_pair "$AOP_CERT_DIR" "host-${domain}" || return 1
        AOP_CA_FILE="${AOP_CERT_DIR}/ca.crt"
    else
        log_error "不支持的 mTLS 作用域: ${aop_mode}"
        return 1
    fi
}

print_cloudflare_aop_manual_hint() {
    local domain="$1"
    local aop_mode="${2:-global}"
    local aop_dir="${3:-}"
    printf '%s\n' "${YELLOW}  请手动确认 Cloudflare 配置 (否则访问将返回 400 No required SSL certificate was sent):${NC}"
    printf '%s\n' "    1) DNS 中 ${CYAN}${domain}${NC} 已开启代理 (橙色小黄云)"
    printf '%s\n' "    2) SSL/TLS → 概述 → 加密模式设为 ${BOLD}完全(严格) / Full (Strict)${NC}"
    if [[ "$aop_mode" == "global" ]]; then
        printf '%s\n' "    3) SSL/TLS → 源服务器 → 开启 ${BOLD}已验证的源服务器拉取 (Authenticated Origin Pulls)${NC}"
    elif [[ "$aop_mode" == "zone" ]]; then
        printf '%s\n' "    3) 通过 Cloudflare API 上传区域级客户端证书并开启 /origin_tls_client_auth/settings"
        if [[ -n "$aop_dir" ]]; then
            printf '%s\n' "       证书文件: ${CYAN}${aop_dir}/client.crt${NC} | 私钥: ${CYAN}${aop_dir}/client.key${NC}"
        fi
    elif [[ "$aop_mode" == "hostname" ]]; then
        printf '%s\n' "    3) 通过 Cloudflare API 上传主机名级客户端证书并绑定至 ${CYAN}${domain}${NC}"
        if [[ -n "$aop_dir" ]]; then
            printf '%s\n' "       证书文件: ${CYAN}${aop_dir}/client.crt${NC} | 私钥: ${CYAN}${aop_dir}/client.key${NC}"
        fi
    fi
}

ensure_cloudflare_aop() {
    local domain="$1"
    local aop_mode="${2:-global}"
    local aop_dir="${3:-}"
    local server_names="${4:-$domain}"

    log_step ">>> 同步 Cloudflare 侧 Authenticated Origin Pulls (mTLS: ${aop_mode})..."

    if [[ -z "${CF_API_TOKEN:-}" ]]; then
        log_warn "未配置 CF_API_TOKEN，无法通过 API 自动配置 Cloudflare 侧 mTLS。"
        print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
        return 0
    fi

    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        log_warn "缺少 curl 或 python3，跳过 Cloudflare API 自动配置。"
        print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
        return 0
    fi

    if [[ -z "${CF_ZONE_ID:-}" ]]; then
        cf_find_zone "$domain" || true
    fi

    if [[ -z "${CF_ZONE_ID:-}" ]]; then
        if [[ "$CF_ZONE_ERR" == "network" ]]; then
            log_warn "连接 Cloudflare API 失败，无法自动配置 Authenticated Origin Pulls。"
        elif [[ "$CF_ZONE_ERR" == "not_found" ]]; then
            log_warn "未在当前 CF_API_TOKEN 权限范围内找到域名 [${domain}] 对应的 Cloudflare Zone。"
        else
            log_warn "查询 Cloudflare Zone 失败 (${CF_ZONE_ERR})，请检查 CF_API_TOKEN 权限 (需 DNS & Zones → Zone: Read)。"
        fi
        print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
        return 0
    fi

    local zone_id="$CF_ZONE_ID"
    local zone_name="$CF_ZONE_NAME"

    if [[ "$aop_mode" == "global" ]]; then
        local sresp=""
        if ! sresp=$(curl -sS --connect-timeout 5 --max-time 10 \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "${CF_API_BASE_URL}/zones/${zone_id}/settings/tls_client_auth" 2>/dev/null); then
            log_warn "查询 Zone [${zone_name}] 的 Authenticated Origin Pulls 状态失败。"
            print_cloudflare_aop_manual_hint "$domain" "global"
            return 0
        fi

        local state_parsed=""
        state_parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if not d.get("success"):
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
    sys.exit(0)
val = (d.get("result") or {}).get("value", "")
print("OK\t" + str(val))
' <<< "$sresp" || true)

        if [[ "$state_parsed" == "OK"$'\t'"on" ]]; then
            log_ok "Cloudflare Zone [${zone_name}] 已开启 Global Authenticated Origin Pulls (mTLS)。"
            printf '%s\n' "${DIM}  (请同时确认 DNS 已开启小黄云，且 SSL/TLS 加密模式为 Full (Strict))${NC}"
            return 0
        elif [[ "$state_parsed" == ERR$'\t'* ]]; then
            local get_err="${state_parsed#ERR$'\t'}"
            log_warn "无法读取 Zone [${zone_name}] 的 Authenticated Origin Pulls 状态 (${get_err})。"
            log_info "若需自动开启，请为 CF_API_TOKEN 勾选权限: DNS & Zones → Zone Settings (Read + Edit)。"
            print_cloudflare_aop_manual_hint "$domain" "global"
            return 0
        fi

        log_info "检测到 Zone [${zone_name}] 未开启 Global Authenticated Origin Pulls，正在通过 API 自动开启..."
        local presp=""
        if ! presp=$(curl -sS --connect-timeout 5 --max-time 10 \
            -X PATCH \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            --data '{"value":"on"}' \
            "${CF_API_BASE_URL}/zones/${zone_id}/settings/tls_client_auth" 2>/dev/null); then
            log_warn "请求 Cloudflare API 开启 Global Authenticated Origin Pulls 失败。"
            print_cloudflare_aop_manual_hint "$domain" "global"
            return 0
        fi

        local patch_parsed=""
        patch_parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success") and (d.get("result") or {}).get("value") == "on":
    print("OK")
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
' <<< "$presp" || true)

        if [[ "$patch_parsed" == "OK" ]]; then
            log_ok "已通过 Cloudflare API 自动为 Zone [${zone_name}] 开启 Global Authenticated Origin Pulls (mTLS)！"
            log_info "Cloudflare 边缘配置通常需 1~2 分钟生效；请同时确认 DNS 已开启小黄云且 SSL 模式为 Full (Strict)。"
        else
            local patch_err="${patch_parsed#ERR$'\t'}"
            log_warn "自动开启 Global Authenticated Origin Pulls 失败 (${patch_err})。"
            log_info "若需自动开启，请为 CF_API_TOKEN 勾选权限: DNS & Zones → Zone Settings (Read + Edit)。"
            print_cloudflare_aop_manual_hint "$domain" "global"
        fi
        return 0
    fi

    # 区域级 (zone) 或 按主机名 (hostname) 自定义证书上传与启用
    if [[ -z "$aop_dir" || ! -s "${aop_dir}/client.crt" || ! -s "${aop_dir}/client.key" ]]; then
        log_warn "未找到自定义 mTLS 客户端证书文件: ${aop_dir}"
        print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
        return 0
    fi

    local cert_id=""
    if [[ -s "${aop_dir}/cert_id" ]]; then
        cert_id=$(tr -d '[:space:]' < "${aop_dir}/cert_id")
    fi

    local upload_endpoint=""
    if [[ "$aop_mode" == "zone" ]]; then
        upload_endpoint="${CF_API_BASE_URL}/zones/${zone_id}/origin_tls_client_auth"
    else
        upload_endpoint="${CF_API_BASE_URL}/zones/${zone_id}/origin_tls_client_auth/hostnames/certificates"
    fi

    if [[ -z "$cert_id" ]]; then
        log_info "正在上传 ${aop_mode} 自定义客户端证书至 Cloudflare Zone [${zone_name}] ..."
        local payload=""
        payload=$(python3 -c '
import json, sys
cert = open(sys.argv[1], "r", encoding="utf-8").read()
key = open(sys.argv[2], "r", encoding="utf-8").read()
print(json.dumps({"certificate": cert, "private_key": key}))
' "${aop_dir}/client.crt" "${aop_dir}/client.key")

        local uresp=""
        if ! uresp=$(curl -sS --connect-timeout 5 --max-time 15 \
            -X POST \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            --data "$payload" \
            "$upload_endpoint" 2>/dev/null); then
            log_warn "上传自定义客户端证书至 Cloudflare 失败 (网络异常)。"
            print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
            return 0
        fi

        local up_parsed=""
        up_parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success") and (d.get("result") or {}).get("id"):
    print("OK\t" + str(d["result"]["id"]))
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
' <<< "$uresp" || true)

        if [[ "$up_parsed" == OK$'\t'* ]]; then
            cert_id="${up_parsed#OK$'\t'}"
            printf '%s\n' "$cert_id" > "${aop_dir}/cert_id"
            chmod 600 "${aop_dir}/cert_id"
            log_ok "客户端证书上传成功 (cert_id: ${cert_id})。"
        else
            local up_err="${up_parsed#ERR$'\t'}"
            log_warn "上传自定义客户端证书失败 (${up_err})。"
            log_info "请确认 CF_API_TOKEN 已勾选权限: Cache & Performance → Zone SSL & Certificates (Read + Edit)。"
            print_cloudflare_aop_manual_hint "$domain" "$aop_mode" "$aop_dir"
            return 0
        fi
    else
        log_ok "复用已上传的 Cloudflare 客户端证书 (cert_id: ${cert_id})。"
    fi

    if [[ "$aop_mode" == "zone" ]]; then
        local eresp=""
        if ! eresp=$(curl -sS --connect-timeout 5 --max-time 10 \
            -X PUT \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            --data '{"enabled":true}' \
            "${CF_API_BASE_URL}/zones/${zone_id}/origin_tls_client_auth/settings" 2>/dev/null); then
            log_warn "启用区域级 Authenticated Origin Pulls 失败 (网络异常)。"
            print_cloudflare_aop_manual_hint "$domain" "zone" "$aop_dir"
            return 0
        fi

        local en_parsed=""
        en_parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success") and (d.get("result") or {}).get("enabled") is True:
    print("OK")
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
' <<< "$eresp" || true)

        if [[ "$en_parsed" == "OK" ]]; then
            log_ok "已通过 Cloudflare API 为 Zone [${zone_name}] 启用区域级自定义 mTLS！"
            log_info "Cloudflare 边缘配置通常需 1~2 分钟生效；请同时确认 DNS 已开启小黄云且 SSL 模式为 Full (Strict)。"
        else
            local en_err="${en_parsed#ERR$'\t'}"
            log_warn "启用区域级自定义 mTLS 失败 (${en_err})。"
            log_info "请确认 CF_API_TOKEN 已勾选权限: Cache & Performance → Zone SSL & Certificates (Read + Edit)。"
            print_cloudflare_aop_manual_hint "$domain" "zone" "$aop_dir"
        fi
    else
        # hostname 级绑定 (跳过泛域名通配符，仅绑定具体 FQDN)
        local bind_payload=""
        bind_payload=$(python3 -c '
import json, sys
cert_id = sys.argv[1]
names = sys.argv[2].split()
hosts = [h for h in names if h and "*" not in h]
if not hosts:
    sys.exit(1)
print(json.dumps({"config": [{"enabled": True, "hostname": h, "cert_id": cert_id} for h in hosts]}))
' "$cert_id" "$server_names" || true)

        if [[ "$server_names" == *"*"* ]]; then
            log_info "提示: 按主机名 mTLS 仅支持绑定具体 FQDN，已跳过通配符域名。"
        fi

        if [[ -z "$bind_payload" ]]; then
            log_warn "未找到可绑定的具体主机名，无法自动启用主机名级 mTLS。"
            print_cloudflare_aop_manual_hint "$domain" "hostname" "$aop_dir"
            return 0
        fi

        local bresp=""
        if ! bresp=$(curl -sS --connect-timeout 5 --max-time 10 \
            -X PUT \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            --data "$bind_payload" \
            "${CF_API_BASE_URL}/zones/${zone_id}/origin_tls_client_auth/hostnames" 2>/dev/null); then
            log_warn "绑定主机名级 mTLS 失败 (网络异常)。"
            print_cloudflare_aop_manual_hint "$domain" "hostname" "$aop_dir"
            return 0
        fi

        local bind_parsed=""
        bind_parsed=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success"):
    print("OK")
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
' <<< "$bresp" || true)

        if [[ "$bind_parsed" == "OK" ]]; then
            log_ok "已通过 Cloudflare API 为主机名 [${domain}] 绑定并启用按主机名自定义 mTLS！"
            log_info "Cloudflare 边缘配置通常需 1~2 分钟生效；请同时确认 DNS 已开启小黄云且 SSL 模式为 Full (Strict)。"
        else
            local bind_err="${bind_parsed#ERR$'\t'}"
            log_warn "绑定主机名级 mTLS 失败 (${bind_err})。"
            log_info "请确认 CF_API_TOKEN 已勾选权限: Cache & Performance → Zone SSL & Certificates (Read + Edit)。"
            print_cloudflare_aop_manual_hint "$domain" "hostname" "$aop_dir"
        fi
    fi
}

normalize_backend() {
    local raw="$1"
    local out_var="$2"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"

    if [[ -z "$raw" ]]; then
        log_error "后端地址不能为空"
        return 1
    fi

    if [[ "$raw" =~ ^:?([0-9]+)$ ]]; then
        local port=$((10#${BASH_REMATCH[1]}))
        if (( port < 1 || port > 65535 )); then
            log_error "端口号无效: ${BASH_REMATCH[1]} (有效范围 1-65535)"
            return 1
        fi
        printf -v "$out_var" 'http://127.0.0.1:%d' "$port"
        return 0
    fi

    if [[ ! "$raw" =~ ^https?:// ]]; then
        raw="http://${raw}"
    fi
    raw="${raw%/}"

    printf -v "$out_var" '%s' "$raw"
}

# ==============================================================================
# 核心功能：新增站点与证书签发/复用
# ==============================================================================
cmd_add() {
    local domain=""
    local extra_domains=""
    local backend=""
    local mode=""
    local cf_only=""
    local aop_mode=""
    local proxy_profile=""
    local rate_limit=""
    local OPTIND=1

    while getopts "d:s:b:m:c:a:p:r:" opt; do
        case "$opt" in
            d) domain="$OPTARG" ;;
            s) extra_domains="$OPTARG" ;;
            b) backend="$OPTARG" ;;
            m) mode="$OPTARG" ;;
            c) cf_only="$OPTARG" ;;
            a) aop_mode="$OPTARG" ;;
            p) proxy_profile="$OPTARG" ;;
            r) rate_limit="$OPTARG" ;;
            *) usage ;;
        esac
    done

    local is_interactive=0
    [[ -z "$domain" ]] && is_interactive=1

    if [[ -z "$domain" ]]; then
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"
        read -rp "1. 请输入站点主域名 (例如 example.com 或 sub.example.com): " domain
        [[ -z "$domain" ]] && { log_error "主域名不能为空"; return 1; }
    fi

    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    local vhost_enab="${SITES_ENAB}/${domain}.conf"

    if [[ -f "$vhost_avail" ]]; then
        read -rp "${YELLOW}[WARN]${NC} 站点配置文件 ${vhost_avail} 已存在，是否覆盖 (若仅需调整参数建议使用 edit) [留空默认取消] [y/N]: " overwrite_vhost
        if [[ ! "${overwrite_vhost:-N}" =~ ^[Yy]$ ]]; then
            log_info "已取消操作。"
            return 0
        fi
    fi

    if [[ $is_interactive -eq 1 ]]; then
        read -rp "2. 附加域名/泛域名 (多个用逗号分隔，如 *.${domain}，留空跳过): " extra_domains
    fi

    if [[ -z "$backend" ]]; then
        read -rp "3. 反向代理后端地址 (支持直接填端口号，如 8080) [留空默认 http://127.0.0.1:8080]: " backend
        backend="${backend:-http://127.0.0.1:8080}"
    fi
    normalize_backend "$backend" backend || return 1

    local cert_dir_name="$domain"
    local need_issue="Y"
    local parent_domain="${domain#*.}"

    if [[ -f "${SSL_BASE_DIR}/${domain}/fullchain.pem" && -f "${SSL_BASE_DIR}/${domain}/privkey.pem" ]]; then
        read -rp "4. ${GREEN}[检测]${NC} 发现已存在 ${SSL_BASE_DIR}/${domain}/ 证书，是否直接复用 [留空默认复用] [Y/n]: " reuse_self
        if [[ "${reuse_self:-Y}" =~ ^[Yy]$ ]]; then
            need_issue="N"
        fi
    elif [[ "$parent_domain" != "$domain" && -f "${SSL_BASE_DIR}/${parent_domain}/fullchain.pem" ]]; then
        read -rp "4. ${GREEN}[检测]${NC} 发现父域名证书 ${SSL_BASE_DIR}/${parent_domain}/，是否直接复用该泛域名证书 [留空默认复用] [Y/n]: " reuse_parent
        if [[ "${reuse_parent:-Y}" =~ ^[Yy]$ ]]; then
            cert_dir_name="$parent_domain"
            need_issue="N"
        fi
    fi

    if [[ "$need_issue" == "Y" && -z "$mode" ]]; then
        printf '%s\n' "${BOLD}4. 请选择证书签发验证方式:${NC}"
        printf '%s\n' "   ${CYAN}[1]${NC} dns-cf : 使用已保存的 Cloudflare Token 验证 (支持泛域名/无需开放80端口)"
        printf '%s\n' "   ${CYAN}[2]${NC} http   : 使用 Webroot HTTP-01 验证 (需域名已解析到本机且开放80端口)"
        local def_m="1"
        [[ -z "${CF_API_TOKEN:-}" ]] && def_m="2"
        read -rp "   请选择 [1-2，留空默认 ${def_m}]: " m_choice
        m_choice="${m_choice:-$def_m}"
        [[ "$m_choice" == "1" ]] && mode="dns-cf" || mode="http"
    fi

    if [[ -z "$cf_only" ]]; then
        if [[ -n "$aop_mode" ]]; then
            cf_only="2"
        else
            printf '%s\n' "${BOLD}5. 请选择源站访问防护策略:${NC}"
            printf '%s\n' "   ${CYAN}[0]${NC} 不限制，允许任何客户端直连 (默认)"
            printf '%s\n' "   ${CYAN}[1]${NC} 仅允许 Cloudflare 节点 IP 回源访问"
            printf '%s\n' "   ${CYAN}[2]${NC} 仅允许 Cloudflare 节点 IP 回源 + 开启 mTLS (Authenticated Origin Pulls)"
            read -rp "   请选择 [0-2，留空默认 0]: " cf_only
            cf_only="${cf_only:-0}"
        fi
    fi

    if [[ "$cf_only" == "2" ]]; then
        if [[ -z "$aop_mode" ]]; then
            if [[ $is_interactive -eq 1 ]]; then
                printf '%s\n' "${BOLD}   请选择 Cloudflare mTLS 作用域:${NC}"
                printf '%s\n' "   ${CYAN}[1]${NC} global   : 全局默认证书 (免上传证书，按 Zone 开启，默认)"
                printf '%s\n' "   ${CYAN}[2]${NC} zone     : 区域级自定义证书 (自动生成私有 CA 并上传至当前 Zone)"
                printf '%s\n' "   ${CYAN}[3]${NC} hostname : 按主机名自定义证书 (自动生成私有 CA 并仅绑定当前域名)"
                local aop_choice=""
                read -rp "   请选择 [1-3 或 global/zone/hostname，留空默认 global]: " aop_choice
                aop_mode="${aop_choice:-global}"
            else
                aop_mode="global"
            fi
        fi
        normalize_aop_mode "$aop_mode" aop_mode || return 1
    else
        aop_mode="none"
    fi

    if [[ -z "$proxy_profile" ]]; then
        printf '%s\n' "${BOLD}6. 请选择反向代理工作模式:${NC}"
        printf '%s\n' "   ${CYAN}[1]${NC} std    : 标准 Web / API 模式 (开启缓冲池、100M 请求体限制，默认)"
        printf '%s\n' "   ${CYAN}[2]${NC} stream : 流媒体 / SSE 无缓冲模式 (适合音视频/大文件/AI流，关闭缓冲与体积限制)"
        read -rp "   请选择 [1-2，留空默认 1]: " p_choice
        p_choice="${p_choice:-1}"
        [[ "$p_choice" == "2" ]] && proxy_profile="stream" || proxy_profile="std"
    fi

    if [[ -z "$rate_limit" ]]; then
        printf '%s\n' "${BOLD}7. 请选择单 IP 请求速率限制策略 (防御 CC 与恶意爬虫):${NC}"
        printf '%s\n' "   ${CYAN}[0]${NC} 不限制 (默认)"
        printf '%s\n' "   ${CYAN}[1]${NC} 宽松防刷 (normal: 平均 20r/s, 允许突发 50, 最大 60 并发连接)"
        printf '%s\n' "   ${CYAN}[2]${NC} 严格保护 (strict: 平均 5r/s,  允许突发 15, 最大 20 并发连接)"
        read -rp "   请选择 [0-2，留空默认 0]: " rate_limit
        rate_limit="${rate_limit:-0}"
    fi

    local certbot_domains=("-d" "$domain")
    local nginx_server_names="$domain"
    if [[ -n "$extra_domains" ]]; then
        IFS=',' read -ra ADDR <<< "$extra_domains"
        for d in "${ADDR[@]}"; do
            local d_trimmed
            d_trimmed=$(echo "$d" | xargs)
            [[ -z "$d_trimmed" ]] && continue
            certbot_domains+=("-d" "$d_trimmed")
            nginx_server_names+=" $d_trimmed"
        done
    fi

    local had_avail=0
    local had_enab=0
    local backup_file=""
    if [[ -f "$vhost_avail" ]]; then
        had_avail=1
        backup_file="${vhost_avail}.bak"
        cp -f "$vhost_avail" "$backup_file"
    fi
    [[ -L "$vhost_enab" ]] && had_enab=1

    rollback_add_vhost() {
        if [[ $had_avail -eq 1 && -n "$backup_file" && -f "$backup_file" ]]; then
            mv -f "$backup_file" "$vhost_avail"
            [[ $had_enab -eq 0 ]] && rm -f "$vhost_enab"
            log_warn "已回滚并恢复站点 [${domain}] 覆盖前的原配置。"
        else
            rm -f "$vhost_enab" "$vhost_avail" "${vhost_avail}.bak"
            log_clean "已回滚并删除新建失败的站点 [${domain}] 配置 (${vhost_avail})。"
        fi
        nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
    }

    if [[ "$need_issue" == "Y" ]]; then
        log_step ">>> [1/3] 正在通过 Certbot 申请证书 (${mode} 模式)..."
        if [[ "$mode" == "http" ]]; then
            if [[ ! -d "$WEBROOT" ]]; then
                mkdir -p "$WEBROOT"
                chown www-data:www-data "$WEBROOT"
            fi

            if [[ ! -f "${SSL_BASE_DIR}/${domain}/fullchain.pem" ]]; then
                cat << EOF > "$vhost_avail"
server {
    listen 80;
    listen [::]:80;
    server_name ${nginx_server_names};
    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type "text/plain";
        allow all;
    }
}
EOF
                [[ ! -L "$vhost_enab" ]] && ln -sf "$vhost_avail" "$vhost_enab"
                if ! reload_nginx; then
                    log_error "临时 HTTP 验证站点重载失败，正在回滚站点 [${domain}] 配置..."
                    rollback_add_vhost
                    return 1
                fi
            fi

            if ! certbot certonly --webroot -w "$WEBROOT" \
                --cert-name "$domain" \
                "${certbot_domains[@]}" \
                --email "$ACME_EMAIL" \
                --key-type ecdsa \
                --non-interactive --agree-tos --keep-until-expiring --expand; then
                log_error "Certbot HTTP-01 证书申请失败，正在回滚站点 [${domain}] 临时配置..."
                rollback_add_vhost
                return 1
            fi

        elif [[ "$mode" == "dns-cf" ]]; then
            if [[ ! -f "$CF_CRED_FILE" ]]; then
                log_error "未找到 Cloudflare Token 配置文件 ${CF_CRED_FILE}，请先运行 nginx-init.sh"
                [[ -n "$backup_file" ]] && rm -f "$backup_file"
                return 1
            fi
            if ! dpkg-query -W -f='${Status}' python3-certbot-dns-cloudflare 2>/dev/null | grep -q "install ok installed"; then
                log_error "未安装 python3-certbot-dns-cloudflare 插件，请先运行 nginx-init.sh"
                [[ -n "$backup_file" ]] && rm -f "$backup_file"
                return 1
            fi

            if ! certbot certonly --dns-cloudflare \
                --dns-cloudflare-credentials "$CF_CRED_FILE" \
                --dns-cloudflare-propagation-seconds 20 \
                --cert-name "$domain" \
                "${certbot_domains[@]}" \
                --email "$ACME_EMAIL" \
                --key-type ecdsa \
                --non-interactive --agree-tos --keep-until-expiring --expand; then
                log_error "Certbot DNS-01 证书申请失败"
                [[ -n "$backup_file" ]] && rm -f "$backup_file"
                return 1
            fi
        else
            log_error "不支持的验证模式: $mode"
            [[ -n "$backup_file" ]] && rm -f "$backup_file"
            return 1
        fi

        log_step ">>> [2/3] 同步证书至 ${SSL_BASE_DIR}/${domain}/ ..."
        if ! sync_cert_to_nginx_ssl "$domain"; then
            rollback_add_vhost
            return 1
        fi
    else
        log_step ">>> [1/3] 复用已有证书: ${SSL_BASE_DIR}/${cert_dir_name}/"
        log_step ">>> [2/3] 跳过证书签发与同步步骤。"
    fi

    log_step ">>> [3/3] 生成并启用 Nginx 站点配置..."
    AOP_CA_FILE=""
    AOP_CERT_DIR=""
    if [[ "$cf_only" == "2" ]]; then
        if ! prepare_cloudflare_aop "$domain" "$aop_mode"; then
            rollback_add_vhost
            return 1
        fi
    fi

    if ! render_vhost_conf "$domain" "$nginx_server_names" "$backend" "$cf_only" "$proxy_profile" "$rate_limit" "$cert_dir_name" "$aop_mode" "$AOP_CA_FILE"; then
        rollback_add_vhost
        return 1
    fi

    if [[ ! -L "$vhost_enab" ]]; then
        ln -sf "$vhost_avail" "$vhost_enab"
    fi
    if ! reload_nginx; then
        log_error "Nginx 重载失败，正在回滚站点 [${domain}] 配置..."
        rollback_add_vhost
        return 1
    fi
    [[ -n "$backup_file" ]] && rm -f "$backup_file"

    local cf_summary="Mode ${cf_only}"
    [[ "$cf_only" == "2" ]] && cf_summary="Mode 2 (${aop_mode})"

    printf '%s\n' "${GREEN}========================================================${NC}"
    printf '%s\n' "${BOLD}${GREEN}站点 [${domain}] 配置并启用成功！${NC}"
    printf '%s\n' "配置文件 : ${CYAN}${vhost_avail}${NC}"
    printf '%s\n' "后端地址 : ${backend}"
    printf '%s\n' "代理模式 : ${proxy_profile}"
    printf '%s\n' "CF 防护  : ${cf_summary}"
    printf '%s\n' "限流等级 : Level ${rate_limit}"
    printf '%s\n' "证书路径 : ${SSL_BASE_DIR}/${cert_dir_name}/fullchain.pem"
    printf '%s\n' "独立日志 : ${LOG_DIR}/${domain}.access.log | ${LOG_DIR}/${domain}.error.log"
    printf '%s\n' "${GREEN}========================================================${NC}"

    if [[ "$cf_only" == "2" ]]; then
        ensure_cloudflare_aop "$domain" "$aop_mode" "$AOP_CERT_DIR" "$nginx_server_names"
    fi
}

# ==============================================================================
# 核心功能：修改已有站点配置 (edit)
# ==============================================================================
cmd_edit() {
    local domain=""
    local new_backend=""
    local new_cf_only=""
    local new_aop_mode=""
    local new_profile=""
    local new_ratelimit=""
    local OPTIND=1

    if [[ $# -gt 0 && ! "$1" =~ ^- ]]; then
        domain="$1"
        shift
    fi

    while getopts "d:b:c:a:p:r:" opt; do
        case "$opt" in
            d) domain="$OPTARG" ;;
            b) new_backend="$OPTARG" ;;
            c) new_cf_only="$OPTARG" ;;
            a) new_aop_mode="$OPTARG" ;;
            p) new_profile="$OPTARG" ;;
            r) new_ratelimit="$OPTARG" ;;
            *) usage ;;
        esac
    done

    local is_interactive=0
    if [[ -z "$new_backend" && -z "$new_cf_only" && -z "$new_aop_mode" && -z "$new_profile" && -z "$new_ratelimit" ]]; then
        is_interactive=1
    fi

    if [[ -z "$domain" ]]; then
        select_site_interactive "all" "请选择要【修改配置】的站点" || return 0
        domain="$SELECTED_DOMAIN"
    fi

    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    if [[ ! -f "$vhost_avail" ]]; then
        log_error "站点配置文件不存在: ${vhost_avail}"
        return 1
    fi

    local cur_backend
    cur_backend=$(grep -oE 'Backend: [^ ]+' "$vhost_avail" | head -n1 | cut -d' ' -f2 || echo "http://127.0.0.1:8080")
    local cur_cf_mode
    cur_cf_mode=$(grep -oE 'CF-Mode: [0-9]+' "$vhost_avail" | head -n1 | cut -d' ' -f2 || echo "0")
    local cur_aop_mode
    cur_aop_mode=$(grep -oE 'AOP-Mode: [^ ]+' "$vhost_avail" | head -n1 | cut -d' ' -f2 || true)
    if [[ -z "$cur_aop_mode" ]]; then
        [[ "$cur_cf_mode" == "2" ]] && cur_aop_mode="global" || cur_aop_mode="none"
    fi
    local cur_profile
    cur_profile=$(grep -oE 'Profile: [^ ]+' "$vhost_avail" | head -n1 | cut -d' ' -f2 || echo "std")
    local cur_ratelimit
    cur_ratelimit=$(grep -oE 'RateLimit: [0-9]+' "$vhost_avail" | head -n1 | cut -d' ' -f2 || echo "0")

    local cur_server_names
    cur_server_names=$(sed -n 's/^[[:space:]]*server_name[[:space:]]\+\([^;]*\);.*/\1/p' "$vhost_avail" | head -n1 | xargs)
    [[ -z "$cur_server_names" ]] && cur_server_names="$domain"

    local cur_cert_line
    cur_cert_line=$(sed -n 's/^[[:space:]]*ssl_certificate[[:space:]]\+\([^;]*\);.*/\1/p' "$vhost_avail" | head -n1 | xargs)
    local cur_cert_dir_name="$domain"
    if [[ -n "$cur_cert_line" ]]; then
        cur_cert_dir_name=$(basename "$(dirname "$cur_cert_line")")
    fi

    if [[ $is_interactive -eq 1 ]]; then
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"
        printf '%s\n' "${BOLD}正在修改站点:${NC} ${CYAN}[${domain}]${NC}"
        printf '%s\n' "关联域名列表: ${cur_server_names}"
        printf '%s\n' "当前证书目录: ${SSL_BASE_DIR}/${cur_cert_dir_name}/"
        printf '%s\n' "${DIM}(提示: 直接按回车键将保持对应项的当前值不变)${NC}"
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"

        read -rp "1. 反向代理后端地址 (支持直接填端口号，如 8080) [当前: ${cur_backend}，留空保持不变]: " input_backend
        new_backend="${input_backend:-$cur_backend}"

        echo ""
        printf '%s\n' "${BOLD}2. 源站访问防护策略 (当前: ${cur_cf_mode}):${NC}"
        printf '%s\n' "   ${CYAN}[0]${NC} 不限制，允许任何客户端直连"
        printf '%s\n' "   ${CYAN}[1]${NC} 仅允许 Cloudflare 节点 IP 回源访问"
        printf '%s\n' "   ${CYAN}[2]${NC} 仅允许 Cloudflare 节点 IP 回源 + 开启 mTLS (Authenticated Origin Pulls)"
        read -rp "   请选择 [0-2，留空保持 ${cur_cf_mode}]: " input_cf
        new_cf_only="${input_cf:-$cur_cf_mode}"

        if [[ "$new_cf_only" == "2" ]]; then
            local def_aop="global"
            [[ "$cur_aop_mode" != "none" ]] && def_aop="$cur_aop_mode"
            echo ""
            printf '%s\n' "${BOLD}   Cloudflare mTLS 作用域 (当前: ${def_aop}):${NC}"
            printf '%s\n' "   ${CYAN}[1]${NC} global   : 全局默认证书 (免上传证书，按 Zone 开启，默认)"
            printf '%s\n' "   ${CYAN}[2]${NC} zone     : 区域级自定义证书 (自动生成私有 CA 并上传至当前 Zone)"
            printf '%s\n' "   ${CYAN}[3]${NC} hostname : 按主机名自定义证书 (自动生成私有 CA 并仅绑定当前域名)"
            local input_aop=""
            read -rp "   请选择 [1-3 或 global/zone/hostname，留空保持 ${def_aop}]: " input_aop
            new_aop_mode="${input_aop:-$def_aop}"
        else
            new_aop_mode="none"
        fi

        echo ""
        printf '%s\n' "${BOLD}3. 反向代理工作模式 (当前: ${cur_profile}):${NC}"
        printf '%s\n' "   ${CYAN}[1]${NC} std    : 标准 Web / API 缓冲模式 (8k 缓冲池 + 100M 请求体限制)"
        printf '%s\n' "   ${CYAN}[2]${NC} stream : 流媒体 / SSE 无缓冲模式 (关闭缓冲与体积限制 + 3600s 长连接)"
        read -rp "   请选择 [1-2 或 std/stream，留空保持 ${cur_profile}]: " input_prof
        if [[ -z "$input_prof" ]]; then
            new_profile="$cur_profile"
        elif [[ "$input_prof" == "1" || "$input_prof" == "std" ]]; then
            new_profile="std"
        elif [[ "$input_prof" == "2" || "$input_prof" == "stream" ]]; then
            new_profile="stream"
        else
            log_error "无效的代理模式输入: ${input_prof}"
            return 1
        fi

        echo ""
        printf '%s\n' "${BOLD}4. 单 IP 请求速率限制策略 (当前: ${cur_ratelimit}):${NC}"
        printf '%s\n' "   ${CYAN}[0]${NC} 不限制"
        printf '%s\n' "   ${CYAN}[1]${NC} 宽松防刷 (normal: 平均 20r/s, 允许突发 50, 最大 60 并发连接)"
        printf '%s\n' "   ${CYAN}[2]${NC} 严格保护 (strict: 平均 5r/s,  允许突发 15, 最大 20 并发连接)"
        read -rp "   请选择 [0-2，留空保持 ${cur_ratelimit}]: " input_rl
        new_ratelimit="${input_rl:-$cur_ratelimit}"
    else
        new_backend="${new_backend:-$cur_backend}"
        if [[ -z "$new_cf_only" && -n "$new_aop_mode" ]]; then
            new_cf_only="2"
        else
            new_cf_only="${new_cf_only:-$cur_cf_mode}"
        fi
        if [[ "$new_cf_only" == "2" ]]; then
            if [[ -z "$new_aop_mode" ]]; then
                [[ "$cur_aop_mode" != "none" ]] && new_aop_mode="$cur_aop_mode" || new_aop_mode="global"
            fi
        else
            new_aop_mode="none"
        fi
        new_profile="${new_profile:-$cur_profile}"
        new_ratelimit="${new_ratelimit:-$cur_ratelimit}"
    fi

    if [[ "$new_cf_only" == "2" ]]; then
        normalize_aop_mode "$new_aop_mode" new_aop_mode || return 1
    fi

    normalize_backend "$new_backend" new_backend || return 1

    if [[ "$new_backend" == "$cur_backend" && "$new_cf_only" == "$cur_cf_mode" && "$new_aop_mode" == "$cur_aop_mode" && "$new_profile" == "$cur_profile" && "$new_ratelimit" == "$cur_ratelimit" ]]; then
        if ! grep -Eq '^[[:space:]]*access_log[[:space:]]+' "$vhost_avail"; then
            local enable_logs=""
            if [[ $is_interactive -eq 1 ]]; then
                read -rp "检测到该站点尚未配置独立日志，是否按当前参数重新生成配置以启用独立日志 [留空默认启用] [Y/n]: " enable_logs
                if [[ ! "${enable_logs:-Y}" =~ ^[Yy]$ ]]; then
                    log_info "配置未发生任何改变，无需更新。"
                    return 0
                fi
            else
                log_info "配置未发生任何改变，无需更新。"
                return 0
            fi
        else
            log_info "配置未发生任何改变，无需更新。"
            return 0
        fi
    fi

    AOP_CA_FILE=""
    AOP_CERT_DIR=""
    if [[ "$new_cf_only" == "2" ]]; then
        prepare_cloudflare_aop "$domain" "$new_aop_mode" || return 1
    fi

    local backup_file="${vhost_avail}.bak"
    cp -f "$vhost_avail" "$backup_file"

    if render_vhost_conf "$domain" "$cur_server_names" "$new_backend" "$new_cf_only" "$new_profile" "$new_ratelimit" "$cur_cert_dir_name" "$new_aop_mode" "$AOP_CA_FILE"; then
        if reload_nginx; then
            rm -f "$backup_file"
            local cur_cf_disp="Mode ${cur_cf_mode}"
            [[ "$cur_cf_mode" == "2" ]] && cur_cf_disp="Mode 2 (${cur_aop_mode})"
            local new_cf_disp="Mode ${new_cf_only}"
            [[ "$new_cf_only" == "2" ]] && new_cf_disp="Mode 2 (${new_aop_mode})"
            printf '%s\n' "${GREEN}========================================================${NC}"
            printf '%s\n' "${BOLD}${GREEN}站点 [${domain}] 配置更新并重载成功！${NC}"
            printf '%s\n' "  后端地址 : ${DIM}${cur_backend}${NC}  ${CYAN}-->${NC}  ${BOLD}${new_backend}${NC}"
            printf '%s\n' "  CF 防护  : ${DIM}${cur_cf_disp}${NC}  ${CYAN}-->${NC}  ${BOLD}${new_cf_disp}${NC}"
            printf '%s\n' "  代理模式 : ${DIM}${cur_profile}${NC}           ${CYAN}-->${NC}  ${BOLD}${new_profile}${NC}"
            printf '%s\n' "  限流等级 : ${DIM}Level ${cur_ratelimit}${NC}        ${CYAN}-->${NC}  ${BOLD}Level ${new_ratelimit}${NC}"
            printf '%s\n' "${GREEN}========================================================${NC}"
            if [[ "$new_cf_only" == "2" ]]; then
                ensure_cloudflare_aop "$domain" "$new_aop_mode" "$AOP_CERT_DIR" "$cur_server_names"
            fi
        else
            log_error "Nginx 配置语法测试失败，正在回滚至修改前配置..."
            mv -f "$backup_file" "$vhost_avail"
            return 1
        fi
    else
        mv -f "$backup_file" "$vhost_avail"
        return 1
    fi
}

cmd_enable() {
    local domain="${1:-}"
    if [[ -z "$domain" ]]; then
        select_site_interactive "disabled" "请选择要【启用】的站点" || return 0
        domain="$SELECTED_DOMAIN"
    fi
    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    local vhost_enab="${SITES_ENAB}/${domain}.conf"
    [[ ! -f "$vhost_avail" ]] && { log_error "站点配置文件不存在: ${vhost_avail}"; return 1; }
    [[ -L "$vhost_enab" ]] && { log_ok "站点 [${domain}] 已处于启用状态。"; return 0; }
    ln -sf "$vhost_avail" "$vhost_enab"
    if ! reload_nginx; then
        rm -f "$vhost_enab"
        return 1
    fi
    log_ok "站点 [${domain}] 已成功启用。"
}

cmd_disable() {
    local domain="${1:-}"
    if [[ -z "$domain" ]]; then
        select_site_interactive "enabled" "请选择要【禁用】的站点" || return 0
        domain="$SELECTED_DOMAIN"
    fi
    local vhost_enab="${SITES_ENAB}/${domain}.conf"
    [[ ! -L "$vhost_enab" && ! -f "$vhost_enab" ]] && { log_ok "站点 [${domain}] 当前未启用。"; return 0; }
    rm -f "$vhost_enab"
    reload_nginx
    log_ok "站点 [${domain}] 已禁用 (配置文件与证书仍保留)。"
}

cmd_remove() {
    local domain="${1:-}"
    if [[ -z "$domain" ]]; then
        select_site_interactive "all" "请选择要【删除】的站点" || return 0
        domain="$SELECTED_DOMAIN"
    fi
    read -rp "${YELLOW}确认要删除站点 [${domain}] 的 Nginx 配置吗 [留空默认取消] [y/N]: ${NC}" confirm_del
    [[ ! "${confirm_del:-N}" =~ ^[Yy]$ ]] && { log_info "已取消删除。"; return 0; }

    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    local vhost_enab="${SITES_ENAB}/${domain}.conf"
    local removed_conf=0
    if [[ -L "$vhost_enab" || -f "$vhost_enab" ]]; then
        rm -f "$vhost_enab"
        removed_conf=1
    fi
    if [[ -f "$vhost_avail" ]]; then
        rm -f "$vhost_avail"
        removed_conf=1
    fi
    if [[ $removed_conf -eq 1 ]]; then
        reload_nginx
        log_clean "站点 [${domain}] 的 Nginx 配置已删除。"
    else
        log_warn "未找到站点 [${domain}] 的 Nginx 配置文件。"
    fi

    if [[ -d "${SSL_BASE_DIR}/${domain}" || -d "/etc/letsencrypt/live/${domain}" || -d "${CF_AOP_DIR}/host-${domain}" ]]; then
        read -rp "${YELLOW}是否同时删除该域名专属的 SSL/mTLS 证书目录 [留空默认保留] [y/N]: ${NC}" del_cert
        if [[ "${del_cert:-N}" =~ ^[Yy]$ ]]; then
            [[ -d "/etc/letsencrypt/live/${domain}" ]] && certbot delete --cert-name "$domain" --non-interactive || true
            [[ -d "${SSL_BASE_DIR}/${domain}" ]] && rm -rf "${SSL_BASE_DIR:?}/${domain}"
            [[ -d "${CF_AOP_DIR}/host-${domain}" ]] && rm -rf "${CF_AOP_DIR:?}/host-${domain}"
            log_clean "域名 [${domain}] 专属证书目录已清理。"
        fi
    fi

    shopt -s nullglob
    local site_logs=("${LOG_DIR}/${domain}.access.log"* "${LOG_DIR}/${domain}.error.log"*)
    shopt -u nullglob
    if [[ ${#site_logs[@]} -gt 0 ]]; then
        read -rp "${YELLOW}是否同时删除该站点的独立日志文件 (${#site_logs[@]} 个) [留空默认保留] [y/N]: ${NC}" del_logs
        if [[ "${del_logs:-N}" =~ ^[Yy]$ ]]; then
            rm -f "${site_logs[@]}"
            log_clean "站点 [${domain}] 独立日志文件已清理。"
        fi
    fi
}

get_cert_expiry_info() {
    local cert_file="$1"
    CERT_EXPIRE_TEXT="-"
    CERT_EXPIRE_COLOR="$DIM"

    if [[ ! -f "$cert_file" ]]; then
        return 0
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        CERT_EXPIRE_TEXT="N/A"
        CERT_EXPIRE_COLOR="$YELLOW"
        return 0
    fi

    local end_date_raw
    end_date_raw=$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | cut -d= -f2- || true)
    if [[ -z "$end_date_raw" ]]; then
        CERT_EXPIRE_TEXT="INVALID"
        CERT_EXPIRE_COLOR="$RED"
        return 0
    fi

    local end_ts end_ymd now_ts diff_sec
    end_ts=$(date -d "$end_date_raw" +%s 2>/dev/null || true)
    end_ymd=$(date -d "$end_date_raw" +%Y-%m-%d 2>/dev/null || true)
    if [[ -z "$end_ts" || -z "$end_ymd" ]]; then
        CERT_EXPIRE_TEXT="N/A"
        CERT_EXPIRE_COLOR="$YELLOW"
        return 0
    fi

    now_ts=$(date +%s)
    diff_sec=$((end_ts - now_ts))

    if (( diff_sec < 0 )); then
        CERT_EXPIRE_TEXT="${end_ymd} (EXP)"
        CERT_EXPIRE_COLOR="$RED"
    else
        local days_left=$((diff_sec / 86400))
        CERT_EXPIRE_TEXT="${end_ymd} (${days_left}d)"
        if (( days_left <= 15 )); then
            CERT_EXPIRE_COLOR="$RED"
        elif (( days_left <= 30 )); then
            CERT_EXPIRE_COLOR="$YELLOW"
        else
            CERT_EXPIRE_COLOR="$GREEN"
        fi
    fi
}

cmd_list() {
    printf "\n%s%-24s %-9s %-22s %-7s %-11s %-11s %-18s %-28s%s\n" \
        "${BOLD}${CYAN}" "DOMAIN" "STATUS" "BACKEND" "PROFILE" "CF-MODE" "RATELIMIT" "CERT_EXPIRE" "CERT_PATH" "$NC"
    printf '%s\n' "${DIM}-------------------------------------------------------------------------------------------------------------------------------------------${NC}"
    shopt -s nullglob
    local files=("${SITES_AVAIL}"/*.conf)
    if [[ ${#files[@]} -eq 0 ]]; then
        printf '%s\n\n' "${DIM}(当前暂无已配置的站点)${NC}"
        return 0
    fi
    for f in "${files[@]}"; do
        local domain
        domain=$(basename "$f" .conf)
        local status="DISABLED"
        local st_color="$YELLOW"
        if [[ -L "${SITES_ENAB}/${domain}.conf" ]]; then
            status="ENABLED"
            st_color="$GREEN"
        fi

        local backend
        backend=$(grep -oE 'Backend: [^ ]+' "$f" | cut -d' ' -f2 || echo "custom")
        local profile
        profile=$(grep -oE 'Profile: [^ ]+' "$f" | cut -d' ' -f2 || echo "std")
        local cf_mode
        cf_mode=$(grep -oE 'CF-Mode: [0-9]+' "$f" | cut -d' ' -f2 || echo "0")
        local aop_mode
        aop_mode=$(grep -oE 'AOP-Mode: [^ ]+' "$f" | cut -d' ' -f2 || true)
        local cf_label="Off"
        [[ "$cf_mode" == "1" ]] && cf_label="IP-Only"
        if [[ "$cf_mode" == "2" ]]; then
            case "${aop_mode:-global}" in
                zone)     cf_label="mTLS(zone)" ;;
                hostname) cf_label="mTLS(host)" ;;
                *)        cf_label="IP+mTLS" ;;
            esac
        fi

        local rl_mode
        rl_mode=$(grep -oE 'RateLimit: [0-9]+' "$f" | cut -d' ' -f2 || echo "0")
        local rl_label="Off"
        [[ "$rl_mode" == "1" ]] && rl_label="Normal(20r)"
        [[ "$rl_mode" == "2" ]] && rl_label="Strict(5r)"

        local cert_line
        cert_line=$(grep -oE 'ssl_certificate\s+[^;]+' "$f" | head -n1 | awk '{print $2}' || true)
        local cert_file="${cert_line:-${SSL_BASE_DIR}/${domain}/fullchain.pem}"
        local cert_dir
        cert_dir=$(dirname "$cert_file")
        local cert_status="${cert_dir}/ (缺失)"
        local cert_color="$RED"
        if [[ -f "$cert_file" ]]; then
            cert_status="${cert_dir}/"
            cert_color=""
        fi

        get_cert_expiry_info "$cert_file"

        printf "%-24s %s%-9s%s %-22s %-7s %-11s %-11s %s%-18s%s %s%-28s%s\n" \
            "$domain" "$st_color" "$status" "$NC" "$backend" "$profile" "$cf_label" "$rl_label" \
            "$CERT_EXPIRE_COLOR" "$CERT_EXPIRE_TEXT" "$NC" "$cert_color" "$cert_status" "$NC"
    done
    echo ""
}

cmd_logs() {
    local domain=""
    local log_type=""
    local lines="50"
    local is_interactive=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--type)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    log_error "-t 需要指定日志类型 (all|access|error)"
                    return 1
                fi
                log_type="$2"
                shift 2
                ;;
            -n|--lines)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    log_error "-n 需要指定显示行数"
                    return 1
                fi
                lines="$2"
                shift 2
                ;;
            -*)
                log_error "未知参数: $1"
                return 1
                ;;
            *)
                if [[ -z "$domain" ]]; then
                    domain="$1"
                elif [[ -z "$log_type" ]]; then
                    log_type="$1"
                else
                    log_error "多余参数: $1"
                    return 1
                fi
                shift
                ;;
        esac
    done

    if [[ ! "$lines" =~ ^[0-9]+$ ]] || (( lines < 1 )); then
        log_error "行数必须是正整数: ${lines}"
        return 1
    fi

    if [[ -z "$domain" ]]; then
        is_interactive=1
        select_site_interactive "all" "请选择要【查看实时日志】的站点" || return 0
        domain="$SELECTED_DOMAIN"
    fi

    local vhost_avail="${SITES_AVAIL}/${domain}.conf"
    if [[ ! -f "$vhost_avail" ]]; then
        log_error "站点配置文件不存在: ${vhost_avail}"
        return 1
    fi

    if [[ -z "$log_type" ]]; then
        if [[ $is_interactive -eq 1 ]]; then
            printf '%s\n' "${BOLD}请选择要查看的日志类型:${NC}"
            printf '%s\n' "  ${CYAN}[1]${NC} all    : 同时查看 access + error 实时日志 (默认)"
            printf '%s\n' "  ${CYAN}[2]${NC} access : 仅查看访问日志 (access.log)"
            printf '%s\n' "  ${CYAN}[3]${NC} error  : 仅查看错误日志 (error.log)"
            local lt_choice=""
            read -rp "请选择 [1-3 或 all/access/error，留空默认 all]: " lt_choice
            log_type="${lt_choice:-all}"
        else
            log_type="all"
        fi
    fi

    case "${log_type,,}" in
        1|all)    log_type="all" ;;
        2|access) log_type="access" ;;
        3|error)  log_type="error" ;;
        *)
            log_error "不支持的日志类型: ${log_type} (仅支持 all, access, error)"
            return 1
            ;;
    esac

    local access_log=""
    local error_log=""
    access_log=$(sed -nE 's/^[[:space:]]*access_log[[:space:]]+([^[:space:];]+).*/\1/p' "$vhost_avail" | head -n1 || true)
    error_log=$(sed -nE 's/^[[:space:]]*error_log[[:space:]]+([^[:space:];]+).*/\1/p' "$vhost_avail" | head -n1 || true)

    if [[ -z "$access_log" && -z "$error_log" ]]; then
        log_warn "站点 [${domain}] 尚未配置独立日志 (旧版配置)，将回退查看全局日志。"
        log_info "提示: 可运行 ${CYAN}sudo nginx-site edit ${domain}${NC} 重新生成配置以启用该站点独立日志。"
        access_log="${LOG_DIR}/access.log"
        error_log="${LOG_DIR}/error.log"
    else
        [[ -z "$access_log" || "$access_log" == "off" ]] && access_log="${LOG_DIR}/${domain}.access.log"
        [[ -z "$error_log" ]] && error_log="${LOG_DIR}/${domain}.error.log"
    fi

    local target_files=()
    case "$log_type" in
        all)    target_files=("$access_log" "$error_log") ;;
        access) target_files=("$access_log") ;;
        error)  target_files=("$error_log") ;;
    esac

    printf '%s\n' "${CYAN}========================================================${NC}"
    printf '%s\n' "${BOLD}${CYAN}站点 [${domain}] 实时日志 (${log_type}，最近 ${lines} 行)${NC}"
    for lf in "${target_files[@]}"; do
        if [[ -f "$lf" ]]; then
            printf '%s\n' "  日志路径: ${CYAN}${lf}${NC}"
        else
            printf '%s\n' "  日志路径: ${YELLOW}${lf} (等待创建/写入)${NC}"
        fi
    done
    printf '%s\n' "${DIM}  按 Ctrl+C 退出实时日志查看并返回${NC}"
    printf '%s\n' "${CYAN}========================================================${NC}"

    local old_int_trap=""
    old_int_trap=$(trap -p INT || true)
    trap 'echo ""' INT
    tail -n "$lines" -F "${target_files[@]}" 2>/dev/null || true
    if [[ -n "$old_int_trap" ]]; then
        eval "$old_int_trap"
    else
        trap - INT
    fi
    log_info "已退出实时日志查看。"
}

cmd_renew() {
    log_step ">>> 正在执行 Certbot 续期检测并同步至 ${SSL_BASE_DIR} ..."
    certbot renew
    shopt -s nullglob
    for live_dir in /etc/letsencrypt/live/*; do
        [[ ! -d "$live_dir" ]] && continue
        local cname
        cname=$(basename "$live_dir")
        [[ -f "${live_dir}/fullchain.pem" ]] && sync_cert_to_nginx_ssl "$cname"
    done
    reload_nginx
    log_ok "证书续期检测与同步完成。"
}

validate_email() {
    local email="$1"
    [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

mask_token() {
    local tok="$1"
    if [[ -z "$tok" ]]; then
        echo "未配置"
    elif (( ${#tok} <= 10 )); then
        echo "已配置 (****)"
    else
        echo "${tok:0:4}****${tok: -4}"
    fi
}

# 返回值: 0=有效且可访问Zone, 1=Token无效或权限不足, 2=缺少curl, 3=网络异常
verify_cf_token() {
    local token="$1"
    if [[ -z "$token" || "$token" =~ [[:space:]] ]]; then
        log_error "Cloudflare API Token 格式无效 (不能为空或包含空白字符)"
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        log_error "未检测到 curl，无法在线验证 Cloudflare API Token"
        return 2
    fi

    log_info "正在在线验证 Cloudflare API Token 有效性..."
    local vresp="" zresp=""
    local user_verify_ok=0
    local token_expires=""
    local v_err=""

    if vresp=$(curl -sS --connect-timeout 5 --max-time 10 \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        "${CF_API_BASE_URL}/user/tokens/verify" 2>/dev/null); then
        if command -v python3 >/dev/null 2>&1; then
            local vp=""
            vp=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success"):
    r = d.get("result") or {}
    print("OK\t{}\t{}".format(r.get("status", ""), r.get("expires_on", "")))
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "invalid_token"
    print("ERR\t" + msg)
' <<< "$vresp" || true)
            if [[ "$vp" == OK$'\t'* ]]; then
                local tstatus=""
                IFS=$'\t' read -r _ tstatus token_expires <<< "$vp"
                if [[ -n "$tstatus" && "$tstatus" != "active" ]]; then
                    log_error "Cloudflare API Token 状态不可用: ${tstatus}"
                    return 1
                fi
                user_verify_ok=1
            elif [[ "$vp" == ERR$'\t'* ]]; then
                v_err="${vp#ERR$'\t'}"
            fi
        elif grep -q '"success"[[:space:]]*:[[:space:]]*true' <<< "$vresp"; then
            user_verify_ok=1
        fi
    fi

    if ! zresp=$(curl -sS --connect-timeout 5 --max-time 10 \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        "${CF_API_BASE_URL}/zones?per_page=10&status=active" 2>/dev/null); then
        log_warn "连接 Cloudflare API 失败，无法在线校验 Token 有效性。"
        return 3
    fi

    if command -v python3 >/dev/null 2>&1; then
        local zp=""
        zp=$(python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR\tinvalid_json")
    sys.exit(0)
if d.get("success"):
    res = d.get("result") or []
    total = (d.get("result_info") or {}).get("total_count", len(res))
    names = ", ".join(z.get("name", "") for z in res[:5] if z.get("name"))
    print("OK\t{}\t{}".format(total, names))
else:
    errs = d.get("errors") or []
    msg = "; ".join("{}: {}".format(e.get("code"), e.get("message")) for e in errs) if errs else "api_error"
    print("ERR\t" + msg)
' <<< "$zresp" || true)
        if [[ "$zp" == OK$'\t'* ]]; then
            local zcount="" znames=""
            IFS=$'\t' read -r _ zcount znames <<< "$zp"
            local exp_hint=""
            [[ -n "$token_expires" ]] && exp_hint="，到期: ${token_expires%%T*}"
            if [[ "$zcount" =~ ^[0-9]+$ ]] && (( zcount > 0 )); then
                log_ok "Cloudflare API Token 验证有效 (可访问 ${zcount} 个区域: ${znames}${exp_hint})。"
                return 0
            else
                log_warn "Token 本身有效，但未关联任何活跃域名区域 (请检查域名范围与 DNS & Zones → Zone: Read)。"
                return 1
            fi
        else
            local z_err="${zp#ERR$'\t'}"
            if [[ $user_verify_ok -eq 1 ]]; then
                log_warn "Token 本身有效，但无法读取 Zone 列表 (${z_err})，请检查 DNS & Zones → Zone: Read 权限。"
            else
                log_error "Cloudflare API Token 验证失败 (${z_err:-$v_err})。"
            fi
            return 1
        fi
    else
        if grep -q '"success"[[:space:]]*:[[:space:]]*true' <<< "$zresp"; then
            log_ok "Cloudflare API Token 验证有效。"
            return 0
        else
            log_error "Cloudflare API Token 验证失败，请检查 Token 及 Zone: Read 权限。"
            return 1
        fi
    fi
}

cmd_config() {
    local new_email=""
    local new_token=""
    local token_specified=0
    local OPTIND=1

    while getopts "e:t:" opt; do
        case "$opt" in
            e) new_email="$OPTARG" ;;
            t) new_token="$OPTARG"; token_specified=1 ;;
            *) usage ;;
        esac
    done

    local cur_email="${ACME_EMAIL:-}"
    local cur_token="${CF_API_TOKEN:-}"
    local is_interactive=0
    if [[ -z "$new_email" && $token_specified -eq 0 ]]; then
        is_interactive=1
    fi

    if [[ $is_interactive -eq 1 ]]; then
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"
        printf '%s\n' "${BOLD}${CYAN}ACME 邮箱与 Cloudflare API Token 管理${NC}"
        printf '%s\n' "  当前 ACME 邮箱 : ${CYAN}${cur_email:-未配置}${NC}"
        printf '%s\n' "  当前 CF Token  : $(mask_token "$cur_token")"
        printf '%s\n' "${DIM}(提示: 直接回车留空将保持对应项不变，并检测当前 Token 有效性)${NC}"
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"

        while true; do
            local input_email=""
            read -rp "1. 新的 Let's Encrypt 通知邮箱 [当前: ${cur_email}，留空保持不变]: " input_email
            new_email="${input_email:-$cur_email}"
            if [[ -z "$new_email" ]] || ! validate_email "$new_email"; then
                log_error "邮箱格式无效: ${new_email}，请重新输入"
                continue
            fi
            break
        done

        while true; do
            local input_token=""
            if [[ -n "$cur_token" ]]; then
                read -rp "2. 新的 Cloudflare API Token [当前: 已配置，留空保持不变，输入 clear 清除]: " input_token
                if [[ "${input_token,,}" == "clear" ]]; then
                    new_token=""
                    token_specified=1
                elif [[ -n "$input_token" ]]; then
                    new_token="$input_token"
                    token_specified=1
                else
                    new_token="$cur_token"
                    token_specified=0
                fi
            else
                read -rp "2. 新的 Cloudflare API Token [当前: 未配置，留空跳过]: " input_token
                if [[ -n "$input_token" ]]; then
                    new_token="$input_token"
                    token_specified=1
                else
                    new_token=""
                    token_specified=0
                fi
            fi

            if [[ $token_specified -eq 1 && -n "$new_token" ]]; then
                local vrc=0
                verify_cf_token "$new_token" || vrc=$?
                if [[ $vrc -eq 0 ]]; then
                    break
                else
                    local retry_tok=""
                    read -rp "是否重新输入 Cloudflare API Token [留空重新输入，输入 n 放弃修改] [Y/n]: " retry_tok
                    if [[ "${retry_tok:-Y}" =~ ^[Nn]$ ]]; then
                        log_info "已取消 Token 修改，保持原配置不变。"
                        new_token="$cur_token"
                        token_specified=0
                        break
                    fi
                fi
            else
                break
            fi
        done
    else
        new_email="${new_email:-$cur_email}"
        if [[ -z "$new_email" ]] || ! validate_email "$new_email"; then
            log_error "邮箱格式无效: ${new_email}"
            return 1
        fi
        if [[ $token_specified -eq 1 ]]; then
            if [[ "${new_token,,}" == "clear" ]]; then
                new_token=""
            elif [[ -n "$new_token" ]]; then
                verify_cf_token "$new_token" || return 1
            fi
        else
            new_token="$cur_token"
        fi
    fi

    if [[ "$new_email" == "$cur_email" && "$new_token" == "$cur_token" ]]; then
        log_info "配置未发生变更。"
        if [[ -n "$cur_token" ]]; then
            verify_cf_token "$cur_token" || true
        fi
        return 0
    fi

    cat << EOF > "$ACME_ENV_FILE"
ACME_EMAIL="${new_email}"
CF_API_TOKEN="${new_token}"
WEBROOT="${WEBROOT:-/var/www/_letsencrypt}"
SSL_BASE_DIR="${SSL_BASE_DIR}"
EOF
    chmod 600 "$ACME_ENV_FILE"

    if [[ -n "$new_token" ]]; then
        echo "dns_cloudflare_api_token = ${new_token}" > "$CF_CRED_FILE"
        chmod 600 "$CF_CRED_FILE"
        if ! dpkg-query -W -f='${Status}' python3-certbot-dns-cloudflare 2>/dev/null | grep -q "install ok installed"; then
            log_warn "尚未安装 python3-certbot-dns-cloudflare，使用 DNS-01 签发证书前请运行 nginx-init.sh 或执行 apt-get install -y python3-certbot-dns-cloudflare"
        fi
    elif [[ -f "$CF_CRED_FILE" ]]; then
        rm -f "$CF_CRED_FILE"
        log_clean "已清除 Cloudflare Token 凭据文件: ${CF_CRED_FILE}"
    fi

    if [[ "$new_email" != "$cur_email" && -d "/etc/letsencrypt/accounts" ]]; then
        if certbot update_account --email "$new_email" --non-interactive >/dev/null 2>&1; then
            log_ok "已同步更新 Let's Encrypt 账户通知邮箱: ${new_email}"
        else
            log_warn "未能自动同步 Let's Encrypt 账户邮箱 (若尚未注册账户，将在下次签发证书时生效)。"
        fi
    fi

    ACME_EMAIL="$new_email"
    CF_API_TOKEN="$new_token"

    printf '%s\n' "${GREEN}========================================================${NC}"
    printf '%s\n' "${BOLD}${GREEN}全局凭据配置更新成功！${NC}"
    printf '%s\n' "  ACME 邮箱 : ${DIM}${cur_email:-未配置}${NC}  ${CYAN}-->${NC}  ${BOLD}${ACME_EMAIL}${NC}"
    printf '%s\n' "  CF Token  : ${DIM}$(mask_token "$cur_token")${NC}  ${CYAN}-->${NC}  ${BOLD}$(mask_token "$CF_API_TOKEN")${NC}"
    printf '%s\n' "${GREEN}========================================================${NC}"
}

cmd_update() {
    if ! command -v curl >/dev/null 2>&1; then
        log_error "未检测到 curl，无法检查或执行更新"
        return 1
    fi

    log_info "正在检查远程仓库最新版本 (${RAW_BASE_URL}) ..."
    local remote_ver
    remote_ver=$(fetch_remote_version "nginx-site.sh" 5 10 || true)
    if [[ -z "$remote_ver" ]]; then
        log_error "获取远程版本信息失败，请检查网络连接或仓库地址"
        return 1
    fi

    write_update_cache "$remote_ver"
    local cmp
    cmp=$(compare_versions "$VERSION" "$remote_ver")
    case "$cmp" in
        lt)
            printf '%s\n' "${GREEN}[UPDATE]${NC} 发现新版本: ${YELLOW}v${VERSION}${NC} -> ${GREEN}${BOLD}v${remote_ver}${NC}"
            ;;
        eq)
            log_ok "当前已是最新版本 (v${VERSION})。"
            local force_reinstall=""
            read -rp "是否仍要重新运行安装脚本以覆盖或检查全局配置 [留空默认取消] [y/N]: " force_reinstall
            if [[ ! "${force_reinstall:-N}" =~ ^[Yy]$ ]]; then
                return 0
            fi
            ;;
        gt)
            log_warn "当前版本 (v${VERSION}) 高于远程版本 (v${remote_ver})。"
            local confirm_down=""
            read -rp "是否仍要拉取远程安装脚本 [留空默认取消] [y/N]: " confirm_down
            if [[ ! "${confirm_down:-N}" =~ ^[Yy]$ ]]; then
                return 0
            fi
            ;;
    esac

    printf '%s\n' "${BOLD}请选择升级方式:${NC}"
    printf '%s\n' "  ${CYAN}[1]${NC} 仅升级 nginx-site ${DIM}(--skip-init，快速)${NC}"
    printf '%s\n' "  ${CYAN}[2]${NC} 完整升级 ${DIM}(调用 nginx-init.sh 检查全局模板 + 升级 nginx-site)${NC}"
    printf '%s\n' "  ${DIM}[0] 取消${NC}"
    local upd_choice=""
    read -rp "请选择 [0-2，留空默认 1]: " upd_choice
    upd_choice="${upd_choice:-1}"

    local install_args=("--remote")
    case "$upd_choice" in
        1) install_args+=("--skip-init") ;;
        2) ;;
        0) log_info "已取消升级。"; return 0 ;;
        *) log_warn "无效选项，已取消升级。"; return 1 ;;
    esac

    local tmp_install
    tmp_install=$(mktemp)
    if ! curl -fsSL --connect-timeout 5 --max-time 20 "${RAW_BASE_URL}/install.sh" -o "$tmp_install"; then
        rm -f "$tmp_install"
        log_error "下载安装脚本失败: ${RAW_BASE_URL}/install.sh"
        return 1
    fi

    if [[ ! -s "$tmp_install" ]] || ! bash -n "$tmp_install"; then
        rm -f "$tmp_install"
        log_error "安装脚本校验失败"
        return 1
    fi

    local rc=0
    bash "$tmp_install" "${install_args[@]}" || rc=$?
    rm -f "$tmp_install"

    if [[ $rc -eq 0 ]]; then
        AVAILABLE_UPDATE_VER=""
        log_ok "升级完成，重新运行 nginx-site 将使用最新版本。"
    fi
    return "$rc"
}

interactive_menu() {
    check_update_cached_hint
    while true; do
        echo ""
        printf '%s\n' "${CYAN}========================================================${NC}"
        printf '%s\n' "${BOLD}${CYAN}      Nginx 站点与 SSL 证书交互式管理面板 (v${VERSION})${NC}"
        if [[ -n "$AVAILABLE_UPDATE_VER" ]]; then
            printf '%s\n' "${YELLOW}      [发现新版本 v${AVAILABLE_UPDATE_VER}，选择 [9] 即可升级]${NC}"
        fi
        printf '%s\n' "${CYAN}========================================================${NC}"
        printf '%s\n' "  ${CYAN}[1]${NC}  查看所有站点状态列表 ${DIM}(list)${NC}"
        printf '%s\n' "  ${CYAN}[2]${NC}  新增站点并配置/签发证书 ${DIM}(add)${NC}"
        printf '%s\n' "  ${CYAN}[3]${NC}  修改已有站点配置参数 ${DIM}(edit)${NC}"
        printf '%s\n' "  ${CYAN}[4]${NC}  启用已禁用站点 ${DIM}(enable)${NC}"
        printf '%s\n' "  ${CYAN}[5]${NC}  禁用运行中站点 ${DIM}(disable)${NC}"
        printf '%s\n' "  ${CYAN}[6]${NC}  删除站点或清理证书 ${DIM}(remove)${NC}"
        printf '%s\n' "  ${CYAN}[7]${NC}  手动触发证书续期与同步 ${DIM}(renew)${NC}"
        printf '%s\n' "  ${CYAN}[8]${NC}  测试配置并重载 Nginx ${DIM}(nginx -t && reload)${NC}"
        printf '%s\n' "  ${CYAN}[9]${NC}  检查并升级脚本 ${DIM}(update)${NC}"
        printf '%s\n' "  ${CYAN}[10]${NC} 修改邮箱与 Cloudflare Token ${DIM}(config)${NC}"
        printf '%s\n' "  ${CYAN}[11]${NC} 查看站点实时日志 ${DIM}(logs)${NC}"
        printf '%s\n' "  ${DIM}[0]  退出面板${NC}"
        printf '%s\n' "${DIM}--------------------------------------------------------${NC}"
        read -rp "请选择操作编号 [0-11]: " action
        case "${action:-}" in
            1) cmd_list ;;
            2) cmd_add || true ;;
            3) cmd_edit || true ;;
            4) cmd_enable || true ;;
            5) cmd_disable || true ;;
            6) cmd_remove || true ;;
            7) cmd_renew || true ;;
            8) reload_nginx || true ;;
            9) cmd_update || true ;;
            10) cmd_config || true ;;
            11) cmd_logs || true ;;
            0|q|Q) log_info "已退出管理面板。"; exit 0 ;;
            *) log_warn "无效选项，请输入 0 到 11 之间的数字。" ;;
        esac
    done
}

if [[ $# -eq 0 ]]; then
    interactive_menu
else
    SUBCOMMAND="$1"
    shift || true
    case "$SUBCOMMAND" in
        add)     cmd_add "$@" ;;
        edit)    cmd_edit "$@" ;;
        enable)  cmd_enable "$@" ;;
        disable) cmd_disable "$@" ;;
        remove)  cmd_remove "$@" ;;
        list)    cmd_list ;;
        logs)    cmd_logs "$@" ;;
        renew)   cmd_renew ;;
        config)  cmd_config "$@" ;;
        update)  cmd_update ;;
        menu)    interactive_menu ;;
        *)       usage ;;
    esac
fi

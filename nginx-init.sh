#!/usr/bin/env bash
set -euo pipefail

readonly VERSION="1.3.0"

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
log_skip()  { printf '%s\n' "${DIM}[SKIP] $*${NC}"; }

usage() {
    cat << EOF
nginx-init.sh v${VERSION} - Nginx + Certbot 全局初始化与安全性能基线

用法: $0 [选项]

选项:
  -v, --version    显示脚本版本号
  -h, --help       显示此帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -v|--version)
            echo "nginx-init.sh v${VERSION}"
            exit 0
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "未知参数: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    log_error "请使用 root 权限运行此脚本"
    exit 1
fi

SSL_BASE_DIR="/etc/nginx/ssl"
ACME_ENV_FILE="${SSL_BASE_DIR}/.acme.env"
CF_CRED_FILE="${SSL_BASE_DIR}/.cloudflare.ini"
ANTI_SCAN_CONF="/etc/nginx/conf.d/00-default-reject.conf"
WEBROOT="/var/www/_letsencrypt"
CF_API_BASE_URL="${VPSTOOLS_CF_API_BASE_URL:-https://api.cloudflare.com/client/v4}"
OVERWRITE_EXISTING="N"

validate_email() {
    local email="$1"
    [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

# 返回值: 0=有效且可访问Zone, 1=Token无效或权限不足, 2=缺少curl, 3=网络异常
verify_cf_token() {
    local token="$1"
    if [[ -z "$token" || "$token" =~ [[:space:]] ]]; then
        log_error "Cloudflare API Token 格式无效 (不能为空或包含空白字符)"
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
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
                log_warn "Token 本身有效，但未关联任何活跃域名区域 (请检查权限范围与 DNS & Zones → Zone: Read)。"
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

is_pkg_installed() {
    local pkg="$1"
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"
}

in_main_nginx_conf() {
    local directive="$1"
    grep -Eq "^[[:space:]]*${directive}[[:space:]]+" /etc/nginx/nginx.conf 2>/dev/null
}

ensure_dir() {
    local dir="$1"
    local mode="${2:-755}"
    local owner="${3:-root:root}"

    if [[ ! -d "$dir" ]]; then
        printf '%s\n' "${GREEN}[CREATE]${NC} 创建目录: $dir"
        mkdir -p "$dir"
        chmod "$mode" "$dir"
        chown "$owner" "$dir"
    else
        log_ok "目录已存在: $dir"
    fi
}

ensure_file() {
    local filepath="$1"
    local mode="${2:-644}"
    local content="$3"

    if [[ -f "$filepath" && ! "$OVERWRITE_EXISTING" =~ ^[Yy]$ ]]; then
        log_skip "文件已存在，跳过写入: $filepath"
        return 0
    fi

    if [[ -f "$filepath" ]]; then
        printf '%s\n' "${YELLOW}[UPDATE]${NC} 覆盖更新文件: $filepath"
    else
        printf '%s\n' "${GREEN}[CREATE]${NC} 创建文件: $filepath"
    fi

    printf "%s\n" "$content" > "$filepath"
    chmod "$mode" "$filepath"
}

printf '%s\n' "${CYAN}========================================================${NC}"
printf '%s\n' "${BOLD}${CYAN}  Nginx + Certbot 全局初始化与安全性能基线 (v${VERSION})${NC}"
printf '%s\n' "${CYAN}========================================================${NC}"

OLD_EMAIL=""
OLD_CF_TOKEN=""
if [[ -f "$ACME_ENV_FILE" ]]; then
    log_info "检测到已存在凭据文件: $ACME_ENV_FILE"
    printf '%s\n' "${DIM}(提示: 直接回车留空将保持各选项的当前/默认值不变)${NC}"
    # shellcheck source=/dev/null
    source "$ACME_ENV_FILE"
    OLD_EMAIL="${ACME_EMAIL:-}"
    OLD_CF_TOKEN="${CF_API_TOKEN:-}"
fi

while true; do
    if [[ -n "$OLD_EMAIL" ]]; then
        read -rp "1. 请输入 Let's Encrypt 通知邮箱 [当前: ${OLD_EMAIL}，留空保持不变]: " INPUT_EMAIL
    else
        read -rp "1. 请输入 Let's Encrypt 通知邮箱: " INPUT_EMAIL
    fi
    ACME_EMAIL="${INPUT_EMAIL:-$OLD_EMAIL}"
    if [[ -z "$ACME_EMAIL" ]]; then
        log_error "邮箱不能为空，请重新输入"
        continue
    fi
    if ! validate_email "$ACME_EMAIL"; then
        log_error "邮箱格式无效: ${ACME_EMAIL}，请重新输入"
        continue
    fi
    break
done

DEFER_CF_VERIFY=0
while true; do
    if [[ -n "$OLD_CF_TOKEN" ]]; then
        read -rp "2. 请输入 Cloudflare API Token [当前: 已配置，留空保持不变，输入 clear 清除]: " INPUT_CF_TOKEN
        if [[ "${INPUT_CF_TOKEN,,}" == "clear" ]]; then
            CF_API_TOKEN=""
        else
            CF_API_TOKEN="${INPUT_CF_TOKEN:-$OLD_CF_TOKEN}"
        fi
    else
        read -rp "2. 请输入 Cloudflare API Token [留空则仅用 HTTP 验证]: " INPUT_CF_TOKEN
        CF_API_TOKEN="${INPUT_CF_TOKEN}"
    fi

    if [[ -z "$CF_API_TOKEN" ]]; then
        break
    fi

    vrc=0
    verify_cf_token "$CF_API_TOKEN" || vrc=$?
    if [[ $vrc -eq 0 ]]; then
        break
    elif [[ $vrc -eq 2 ]]; then
        DEFER_CF_VERIFY=1
        log_info "当前尚未安装 curl，将在安装依赖后自动验证 Token 有效性。"
        break
    else
        read -rp "是否重新输入 Cloudflare API Token [留空重新输入，输入 n 强制继续] [Y/n]: " retry_cf
        if [[ "${retry_cf:-Y}" =~ ^[Nn]$ ]]; then
            break
        fi
    fi
done

if [[ -f "$ANTI_SCAN_CONF" ]]; then
    read -rp "3. 是否开启防 IP 直接扫描 (阻断未知 SNI 与 80 直连) [当前: 已开启，留空保持开启] [Y/n]: " ENABLE_ANTI_SCAN
    ENABLE_ANTI_SCAN="${ENABLE_ANTI_SCAN:-Y}"
elif [[ -f "$ACME_ENV_FILE" || -f "/etc/nginx/conf.d/00-global-proxy-ssl.conf" ]]; then
    read -rp "3. 是否开启防 IP 直接扫描 (阻断未知 SNI 与 80 直连) [当前: 已关闭，留空保持关闭] [y/N]: " ENABLE_ANTI_SCAN
    ENABLE_ANTI_SCAN="${ENABLE_ANTI_SCAN:-N}"
else
    read -rp "3. 是否开启防 IP 直接扫描 (阻断未知 SNI 与 80 直连) [留空默认开启] [Y/n]: " ENABLE_ANTI_SCAN
    ENABLE_ANTI_SCAN="${ENABLE_ANTI_SCAN:-Y}"
fi

if [[ -f "/etc/nginx/conf.d/00-global-proxy-ssl.conf" || -f "/etc/nginx/snippets/modern-ssl.conf" ]]; then
    read -rp "4. 检测到部分 Nginx 全局配置或模板已存在，是否覆盖更新为最新配置模板 [留空默认覆盖] [Y/n]: " OVERWRITE_EXISTING
    OVERWRITE_EXISTING="${OVERWRITE_EXISTING:-Y}"
fi

log_step ">>> [1/5] 检测 Nginx 与 Certbot 安装状态..."
MISSING_PKGS=()
command -v nginx >/dev/null 2>&1   || MISSING_PKGS+=("nginx")
command -v certbot >/dev/null 2>&1 || MISSING_PKGS+=("certbot")
command -v curl >/dev/null 2>&1    || MISSING_PKGS+=("curl")
command -v openssl >/dev/null 2>&1 || MISSING_PKGS+=("openssl")

if [[ -n "$CF_API_TOKEN" ]] && ! is_pkg_installed "python3-certbot-dns-cloudflare"; then
    MISSING_PKGS+=("python3-certbot-dns-cloudflare")
fi

if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    printf '%s\n' "${GREEN}[INSTALL]${NC} 正在通过 APT 安装缺失组件: ${BOLD}${MISSING_PKGS[*]}${NC}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y --no-install-recommends "${MISSING_PKGS[@]}"
else
    log_ok "所有必需软件包均已就绪，跳过 apt 安装。"
fi

if [[ $DEFER_CF_VERIFY -eq 1 && -n "$CF_API_TOKEN" ]]; then
    verify_cf_token "$CF_API_TOKEN" || log_warn "请稍后通过 nginx-site config 修正或重新验证 Cloudflare API Token。"
fi

log_step ">>> [2/5] 初始化目录结构与全局性能/安全/限流模板..."
ensure_dir "/etc/nginx" "755"
ensure_dir "/etc/nginx/conf.d" "755"
ensure_dir "/etc/nginx/snippets" "755"
ensure_dir "/etc/nginx/sites-available" "755"
ensure_dir "/etc/nginx/sites-enabled" "755"
ensure_dir "$SSL_BASE_DIR" "700"
ensure_dir "$WEBROOT" "755" "www-data:www-data"

cat << EOF > "$ACME_ENV_FILE"
ACME_EMAIL="${ACME_EMAIL}"
CF_API_TOKEN="${CF_API_TOKEN}"
WEBROOT="${WEBROOT}"
SSL_BASE_DIR="${SSL_BASE_DIR}"
EOF
chmod 600 "$ACME_ENV_FILE"

if [[ -n "$CF_API_TOKEN" ]]; then
    echo "dns_cloudflare_api_token = ${CF_API_TOKEN}" > "$CF_CRED_FILE"
    chmod 600 "$CF_CRED_FILE"
elif [[ -f "$CF_CRED_FILE" ]]; then
    rm -f "$CF_CRED_FILE"
    printf '%s\n' "${YELLOW}[REMOVE]${NC} 已清除 Cloudflare Token 凭据文件: ${CF_CRED_FILE}"
fi

if [[ -n "$OLD_EMAIL" && "$ACME_EMAIL" != "$OLD_EMAIL" && -d "/etc/letsencrypt/accounts" ]]; then
    if certbot update_account --email "$ACME_EMAIL" --non-interactive >/dev/null 2>&1; then
        log_ok "已同步更新 Let's Encrypt 账户通知邮箱: ${ACME_EMAIL}"
    else
        log_warn "未能自动同步 Let's Encrypt 账户邮箱 (若尚未注册账户，将在下次签发证书时生效)。"
    fi
fi

if [[ -f /etc/nginx/nginx.conf ]]; then
    sed -i 's/#\s*server_tokens off;/server_tokens off;/' /etc/nginx/nginx.conf
    sed -i 's/#\s*server_names_hash_bucket_size.*/server_names_hash_bucket_size 128;/' /etc/nginx/nginx.conf
    if ! grep -q "sites-enabled" /etc/nginx/nginx.conf; then
        ensure_file "/etc/nginx/conf.d/99-sites-enabled.conf" "644" "include /etc/nginx/sites-enabled/*.conf;"
    fi
fi

if openssl list -tls-groups 2>/dev/null | grep -q "X25519MLKEM768"; then
    ECDH_CURVES="X25519MLKEM768:X25519:prime256v1:secp384r1"
    log_ok "检测到 OpenSSL 支持后量子密码学，已启用 X25519MLKEM768 混合密钥交换"
else
    ECDH_CURVES="X25519:prime256v1:secp384r1"
    log_info "当前 OpenSSL 不支持 X25519MLKEM768，已使用标准高性能椭圆曲线: ${ECDH_CURVES}"
fi

# 1. 全局 HTTP 块优化与限流共享内存池定义
GLOBAL_CONF_CONTENT="# 全局反向代理、SSL会话、压缩与限流内存池配置"$'\n'

if ! in_main_nginx_conf "map_hash_bucket_size"; then
    GLOBAL_CONF_CONTENT+="map_hash_bucket_size 128;"$'\n'
fi

if ! in_main_nginx_conf "server_names_hash_bucket_size"; then
    GLOBAL_CONF_CONTENT+="server_names_hash_bucket_size 128;"$'\n'
fi

GLOBAL_CONF_CONTENT+=$'\n''map $http_upgrade $connection_upgrade {
    default upgrade;
    '\'''\''      close;
}

# ==========================================================
# 全局请求频率与并发连接数限制共享内存池 (10m 约可跟踪 16 万个 IP)
# ==========================================================
limit_req_zone  $binary_remote_addr zone=req_normal:10m rate=20r/s;
limit_req_zone  $binary_remote_addr zone=req_strict:10m rate=5r/s;
limit_conn_zone $binary_remote_addr zone=conn_per_ip:10m;
limit_req_status  429;
limit_conn_status 429;
'

! in_main_nginx_conf "ssl_session_cache"   && GLOBAL_CONF_CONTENT+=$'\n'"ssl_session_cache   shared:SSL:10m;"
! in_main_nginx_conf "ssl_session_timeout" && GLOBAL_CONF_CONTENT+=$'\n'"ssl_session_timeout 1d;"
! in_main_nginx_conf "ssl_session_tickets" && GLOBAL_CONF_CONTENT+=$'\n'"ssl_session_tickets off;"

! in_main_nginx_conf "client_header_timeout" && GLOBAL_CONF_CONTENT+=$'\n'"client_header_timeout 15s;"
! in_main_nginx_conf "client_body_timeout"   && GLOBAL_CONF_CONTENT+=$'\n'"client_body_timeout   30s;"
! in_main_nginx_conf "send_timeout"          && GLOBAL_CONF_CONTENT+=$'\n'"send_timeout          30s;"

! in_main_nginx_conf "gzip_vary"       && GLOBAL_CONF_CONTENT+=$'\n'"gzip_vary       on;"
! in_main_nginx_conf "gzip_proxied"    && GLOBAL_CONF_CONTENT+=$'\n'"gzip_proxied    any;"
! in_main_nginx_conf "gzip_comp_level" && GLOBAL_CONF_CONTENT+=$'\n'"gzip_comp_level 5;"
! in_main_nginx_conf "gzip_min_length" && GLOBAL_CONF_CONTENT+=$'\n'"gzip_min_length 1024;"
! in_main_nginx_conf "gzip_types"      && GLOBAL_CONF_CONTENT+=$'\n'"gzip_types text/plain text/css text/xml text/javascript application/json application/javascript application/xml application/rss+xml image/svg+xml;"

ensure_file "/etc/nginx/conf.d/00-global-proxy-ssl.conf" "644" "$GLOBAL_CONF_CONTENT"

# 2. 生成两档可选限流规则 Snippets
ensure_file "/etc/nginx/snippets/ratelimit-normal.conf" "644" '# 宽松防刷模式: 平均 20r/s，允许瞬时突发 50 个请求立即处理，单 IP 最大 60 并发连接
limit_req  zone=req_normal burst=50 nodelay;
limit_conn conn_per_ip 60;'

ensure_file "/etc/nginx/snippets/ratelimit-strict.conf" "644" '# 严格防CC/爬虫模式: 平均 5r/s，允许瞬时突发 15 个请求立即处理，单 IP 最大 20 并发连接
limit_req  zone=req_strict burst=15 nodelay;
limit_conn conn_per_ip 20;'

# 3. 现代 SSL 模板
ensure_file "/etc/nginx/snippets/modern-ssl.conf" "644" "ssl_protocols             TLSv1.2 TLSv1.3;
ssl_ecdh_curve            ${ECDH_CURVES};
ssl_ciphers               ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
ssl_prefer_server_ciphers off;
ssl_buffer_size           4k;

add_header Strict-Transport-Security \"max-age=63072000; includeSubDomains\" always;
add_header X-Frame-Options           \"SAMEORIGIN\" always;
add_header X-Content-Type-Options    \"nosniff\" always;
add_header Referrer-Policy           \"strict-origin-when-cross-origin\" always;"

# 4. 标准与流媒体反代模板
ensure_file "/etc/nginx/snippets/modern-proxy.conf" "644" 'proxy_http_version 1.1;
proxy_set_header   Connection        "";
proxy_set_header   Host              $host;
proxy_set_header   X-Real-IP         $remote_addr;
proxy_set_header   X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header   X-Forwarded-Proto $scheme;
proxy_set_header   X-Forwarded-Host  $host;
proxy_set_header   X-Forwarded-Port  $server_port;
proxy_set_header   Upgrade           $http_upgrade;
proxy_set_header   Connection        $connection_upgrade;

client_max_body_size    100m;
client_body_buffer_size 128k;
proxy_connect_timeout   60s;
proxy_send_timeout      60s;
proxy_read_timeout      60s;
proxy_buffering         on;
proxy_buffer_size       8k;
proxy_buffers           8 8k;'

ensure_file "/etc/nginx/snippets/stream-proxy.conf" "644" 'proxy_http_version 1.1;
proxy_set_header   Connection        "";
proxy_set_header   Host              $host;
proxy_set_header   X-Real-IP         $remote_addr;
proxy_set_header   X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header   X-Forwarded-Proto $scheme;
proxy_set_header   X-Forwarded-Host  $host;
proxy_set_header   X-Forwarded-Port  $server_port;
proxy_set_header   Upgrade           $http_upgrade;
proxy_set_header   Connection        $connection_upgrade;

client_max_body_size     0;
proxy_buffering          off;
proxy_request_buffering  off;
proxy_max_temp_file_size 0;
proxy_connect_timeout    60s;
proxy_send_timeout       3600s;
proxy_read_timeout       3600s;'

log_step ">>> [3/5] 配置默认站点防扫描策略..."
if [[ "$ENABLE_ANTI_SCAN" =~ ^[Yy]$ ]]; then
    if [[ -e /etc/nginx/sites-enabled/default || -L /etc/nginx/sites-enabled/default ]]; then
        rm -f /etc/nginx/sites-enabled/default
        printf '%s\n' "${YELLOW}[REMOVE]${NC} 已移除默认站点软链: /etc/nginx/sites-enabled/default"
    fi
    ensure_file "$ANTI_SCAN_CONF" "644" 'server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 444;
}

server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}'
else
    if [[ -f "$ANTI_SCAN_CONF" ]]; then
        rm -f "$ANTI_SCAN_CONF"
        printf '%s\n' "${YELLOW}[REMOVE]${NC} 已关闭防 IP 直接扫描，删除: ${ANTI_SCAN_CONF}"
    else
        log_ok "防 IP 直接扫描当前为关闭状态，无需变更。"
    fi
fi

log_step ">>> [4/5] 检测并配置 Cloudflare Origin Pull CA 证书与回源 IP 库..."
CF_CA_FILE="${SSL_BASE_DIR}/cloudflare-origin-pull-ca.pem"
if [[ ! -f "$CF_CA_FILE" ]]; then
    curl -fsSL https://developers.cloudflare.com/ssl/static/authenticated_origin_pull_ca.pem -o "$CF_CA_FILE"
    chmod 644 "$CF_CA_FILE"
fi

ensure_file "/etc/nginx/snippets/cloudflare-mtls.conf" "644" "ssl_client_certificate ${CF_CA_FILE};
ssl_verify_client      on;"

ensure_file "/usr/local/bin/update-cf-ips.sh" "755" '#!/usr/bin/env bash
set -euo pipefail
CF_IPV4=$(curl -fsSL https://www.cloudflare.com/ips-v4)
CF_IPV6=$(curl -fsSL https://www.cloudflare.com/ips-v6)
[[ -z "$CF_IPV4" || -z "$CF_IPV6" ]] && exit 1
CONF_FILE="/etc/nginx/conf.d/01-cloudflare-realip.conf"
TMP_FILE="${CONF_FILE}.tmp"
{
    echo "# 自动生成 (更新时间: $(date -Is))"
    for ip in $CF_IPV4 $CF_IPV6; do echo "set_real_ip_from ${ip};"; done
    echo "real_ip_header CF-Connecting-IP;"
    echo "real_ip_recursive on;"
    echo ""
    echo "geo \$realip_remote_addr \$is_cloudflare_node {"
    echo "    default 0;"
    for ip in $CF_IPV4 $CF_IPV6; do echo "    ${ip} 1;"; done
    echo "}"
} > "$TMP_FILE"
mv "$TMP_FILE" "$CONF_FILE"
nginx -t >/dev/null 2>&1 && systemctl reload nginx || true'

ensure_dir "/etc/cron.weekly" "755"
[[ ! -L "/etc/cron.weekly/update-cf-ips" ]] && ln -sf /usr/local/bin/update-cf-ips.sh /etc/cron.weekly/update-cf-ips

log_step ">>> [5/5] 检测并配置证书自动同步钩子..."
ensure_dir "/etc/letsencrypt/renewal-hooks/deploy" "755"
ensure_file "/etc/letsencrypt/renewal-hooks/deploy/00-sync-nginx-ssl.sh" "755" '#!/usr/bin/env bash
set -euo pipefail
SSL_BASE_DIR="/etc/nginx/ssl"
if [[ -n "${RENEWED_LINEAGE:-}" && -d "${RENEWED_LINEAGE}" ]]; then
    CERT_NAME=$(basename "$RENEWED_LINEAGE")
    TARGET_DIR="${SSL_BASE_DIR}/${CERT_NAME}"
    [[ ! -d "$TARGET_DIR" ]] && mkdir -p "$TARGET_DIR"
    cp -Lf "${RENEWED_LINEAGE}/fullchain.pem" "${TARGET_DIR}/fullchain.pem"
    cp -Lf "${RENEWED_LINEAGE}/privkey.pem" "${TARGET_DIR}/privkey.pem"
    chmod 644 "${TARGET_DIR}/fullchain.pem"
    chmod 600 "${TARGET_DIR}/privkey.pem"
fi
nginx -t && systemctl reload nginx'

log_step ">>> 同步 Cloudflare 回源 IP 库并校验重载 Nginx..."
if /usr/local/bin/update-cf-ips.sh && [[ -s "/etc/nginx/conf.d/01-cloudflare-realip.conf" ]] && grep -q 'is_cloudflare_node' "/etc/nginx/conf.d/01-cloudflare-realip.conf"; then
    log_ok "Cloudflare 回源 IP 库已更新: /etc/nginx/conf.d/01-cloudflare-realip.conf"
else
    if [[ -s "/etc/nginx/conf.d/01-cloudflare-realip.conf" ]] && grep -q 'is_cloudflare_node' "/etc/nginx/conf.d/01-cloudflare-realip.conf"; then
        log_warn "本次拉取 Cloudflare IP 失败，将保留现有 /etc/nginx/conf.d/01-cloudflare-realip.conf"
    else
        log_error "更新 Cloudflare IP 库失败，且缺少有效的 /etc/nginx/conf.d/01-cloudflare-realip.conf"
        exit 1
    fi
fi

nginx -t
systemctl enable --now nginx
systemctl reload nginx
systemctl enable --now certbot.timer

ANTI_SCAN_STATUS="已关闭"
if [[ "$ENABLE_ANTI_SCAN" =~ ^[Yy]$ ]]; then
    ANTI_SCAN_STATUS="已开启 (80 返回 444 / 443 拒绝未知 SNI)"
fi
CF_DNS_STATUS="未配置 (仅 HTTP-01 验证)"
if [[ -n "$CF_API_TOKEN" ]]; then
    CF_DNS_STATUS="已配置 (支持 DNS-01 与泛域名证书)"
fi

printf '%s\n' "${GREEN}========================================================${NC}"
printf '%s\n' "${BOLD}${GREEN}Nginx + Certbot 全局初始化完成！${NC}"
printf '%s\n' "  ACME 邮箱  : ${CYAN}${ACME_EMAIL}${NC}"
printf '%s\n' "  CF DNS验证 : ${CF_DNS_STATUS}"
printf '%s\n' "  防扫描策略 : ${ANTI_SCAN_STATUS}"
printf '%s\n' "  SSL 曲线   : ${ECDH_CURVES}"
printf '%s\n' "  预置模板   : SSL / 反代 (std, stream) / 限流 (20r/s, 5r/s) / CF mTLS"
printf '%s\n' "  自动任务   : certbot.timer + 证书同步钩子 + 每周更新 CF IP"
printf '%s\n' "${GREEN}========================================================${NC}"

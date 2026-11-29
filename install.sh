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

REPO_OWNER="${VPSTOOLS_REPO_OWNER:-Gladtbam}"
REPO_NAME="${VPSTOOLS_REPO_NAME:-vpstools}"
REPO_REF="${VPSTOOLS_REPO_REF:-main}"
RAW_BASE_URL="${VPSTOOLS_RAW_BASE_URL:-}"

INSTALL_DIR="/usr/local/bin"
NGINX_DIR="${VPSTOOLS_NGINX_DIR:-/etc/nginx}"
LETSENCRYPT_DIR="${VPSTOOLS_LETSENCRYPT_DIR:-/etc/letsencrypt}"
WEBROOT_DIR="${VPSTOOLS_WEBROOT_DIR:-/var/www/_letsencrypt}"
CRON_WEEKLY_DIR="${VPSTOOLS_CRON_WEEKLY_DIR:-/etc/cron.weekly}"
ACME_ENV_FILE="${NGINX_DIR}/ssl/.acme.env"

SKIP_INIT=0
INIT_ONLY=0
FORCE_REMOTE=0
AUTO_YES=0
DO_UNINSTALL=0
DO_CHECK_UPDATE=0

TMP_DIR=""
cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat << EOF
install.sh v${VERSION} - vpstools (nginx-init + nginx-site) 安装与升级脚本

用法: $0 [选项]

选项:
  --check, --check-update 检测远程是否有新版本 (只读，无需 root)
  --skip-init            跳过 nginx-init.sh，仅安装或升级 nginx-site
  --init-only            仅调用 nginx-init.sh，不安装或升级 nginx-site
  --remote               忽略本地同目录脚本，强制从远程仓库下载
  --ref <branch|tag>     指定远程仓库分支或标签 (默认: ${REPO_REF})
  --install-dir <dir>    指定 nginx-site 安装目录 (默认: ${INSTALL_DIR})
  -y, --yes              自动确认覆盖/降级/重新运行提示
  --uninstall            逐级交互卸载 (第1级命令与缓存 -> 第2级辅助与凭据 -> 第3级配置与模板 -> 第4级证书目录)
  -v, --version          显示脚本版本号
  -h, --help             显示此帮助信息

环境变量:
  VPSTOOLS_REPO_OWNER    GitHub 仓库所有者 (默认: ${REPO_OWNER})
  VPSTOOLS_REPO_NAME     GitHub 仓库名称 (默认: ${REPO_NAME})
  VPSTOOLS_REPO_REF      GitHub 分支或标签 (默认: ${REPO_REF})
  VPSTOOLS_RAW_BASE_URL  自定义脚本下载基地址 (优先于上述仓库变量)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check|--check-update)
            DO_CHECK_UPDATE=1
            shift
            ;;
        --skip-init)
            SKIP_INIT=1
            shift
            ;;
        --init-only)
            INIT_ONLY=1
            shift
            ;;
        --remote)
            FORCE_REMOTE=1
            shift
            ;;
        --ref)
            if [[ $# -lt 2 || -z "$2" ]]; then
                log_error "--ref 需要提供分支或标签名称"
                exit 1
            fi
            REPO_REF="$2"
            RAW_BASE_URL=""
            shift 2
            ;;
        --install-dir)
            if [[ $# -lt 2 || -z "$2" ]]; then
                log_error "--install-dir 需要提供目录路径"
                exit 1
            fi
            INSTALL_DIR="$2"
            shift 2
            ;;
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        --uninstall)
            DO_UNINSTALL=1
            shift
            ;;
        -v|--version)
            echo "install.sh v${VERSION}"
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

if [[ $SKIP_INIT -eq 1 && $INIT_ONLY -eq 1 ]]; then
    log_error "--skip-init 与 --init-only 不能同时使用"
    exit 1
fi

if [[ -z "$RAW_BASE_URL" ]]; then
    RAW_BASE_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}"
fi

SCRIPT_DIR=""
SCRIPT_FROM_STDIN=0
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "bash" ]]; then
    SCRIPT_FROM_STDIN=1
elif [[ -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

extract_version() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    sed -nE 's/^[[:space:]]*(readonly[[:space:]]+)?VERSION="([^"]+)"/\2/p' "$file" | head -n1
}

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
    local script_name="$1"
    local content=""
    content=$(curl -fsSL --connect-timeout 5 --max-time 10 "${RAW_BASE_URL}/${script_name}" 2>/dev/null) || return 1
    sed -nE 's/^[[:space:]]*(readonly[[:space:]]+)?VERSION="([^"]+)"/\2/p' <<< "$content" | head -n1
}

do_check_update() {
    if ! command -v curl >/dev/null 2>&1; then
        log_error "未检测到 curl，无法检查远程更新"
        exit 1
    fi

    printf '%s\n' "${CYAN}========================================================${NC}"
    printf '%s\n' "${BOLD}${CYAN}           vpstools 远程更新检测 (v${VERSION})${NC}"
    printf '%s\n' "${CYAN}========================================================${NC}"
    log_info "远程源: ${RAW_BASE_URL}"

    local has_update=0
    local fetch_failed=0

    check_one() {
        local label="$1"
        local remote_name="$2"
        local local_ver="$3"
        local remote_ver=""
        remote_ver=$(fetch_remote_version "$remote_name" || true)

        if [[ -z "$remote_ver" ]]; then
            printf "  %-16s %-12s -> %s%-12s%s %s(%s)%s\n" \
                "$label" "${local_ver:-N/A}" "$RED" "获取失败" "$NC" "$RED" "请检查网络" "$NC"
            fetch_failed=1
            return 0
        fi

        if [[ -z "$local_ver" ]]; then
            printf "  %-16s %s%-12s%s -> %s%-12s%s %s(可安装)%s\n" \
                "$label" "$DIM" "-" "$NC" "$CYAN" "v${remote_ver}" "$NC" "$YELLOW" "$NC"
            return 0
        fi

        if [[ "$local_ver" == "unknown" ]]; then
            printf "  %-16s %s%-12s%s -> %s%-12s%s %s(可升级)%s\n" \
                "$label" "$YELLOW" "unknown" "$NC" "$GREEN" "v${remote_ver}" "$NC" "$GREEN" "$NC"
            has_update=1
            return 0
        fi

        local cmp
        cmp=$(compare_versions "$local_ver" "$remote_ver")
        case "$cmp" in
            lt)
                printf "  %-16s %s%-12s%s -> %s%-12s%s %s(有新版本)%s\n" \
                    "$label" "$YELLOW" "v${local_ver}" "$NC" "$GREEN" "v${remote_ver}" "$NC" "$GREEN" "$NC"
                has_update=1
                ;;
            eq)
                printf "  %-16s %-12s -> %-12s %s(已是最新)%s\n" \
                    "$label" "v${local_ver}" "v${remote_ver}" "$GREEN" "$NC"
                ;;
            gt)
                printf "  %-16s %s%-12s%s -> %-12s %s(高于远程)%s\n" \
                    "$label" "$CYAN" "v${local_ver}" "$NC" "v${remote_ver}" "$BLUE" "$NC"
                ;;
        esac
    }

    local installed_site_ver=""
    if [[ -f "${INSTALL_DIR}/nginx-site" ]]; then
        installed_site_ver=$(extract_version "${INSTALL_DIR}/nginx-site")
        installed_site_ver="${installed_site_ver:-unknown}"
    fi

    local local_init_ver=""
    if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/nginx-init.sh" ]]; then
        local_init_ver=$(extract_version "${SCRIPT_DIR}/nginx-init.sh")
        local_init_ver="${local_init_ver:-unknown}"
    fi

    echo ""
    check_one "install.sh"    "install.sh"    "$VERSION"
    check_one "nginx-site"    "nginx-site.sh" "$installed_site_ver"
    check_one "nginx-init.sh" "nginx-init.sh" "$local_init_ver"
    echo ""

    if [[ $fetch_failed -eq 1 ]]; then
        log_warn "部分脚本版本获取失败，请检查网络连接。"
        return 1
    elif [[ $has_update -eq 1 ]]; then
        log_info "运行以下命令升级至最新版本："
        printf '%s\n' "  ${CYAN}curl -fsSL ${RAW_BASE_URL}/install.sh | sudo bash${NC}"
        printf '%s\n' "  ${DIM}# 或仅升级 nginx-site: curl -fsSL ${RAW_BASE_URL}/install.sh | sudo bash -s -- --skip-init${NC}"
    else
        log_ok "已检测组件均为最新版本。"
    fi
}

if [[ $DO_CHECK_UPDATE -eq 1 ]]; then
    do_check_update
    exit $?
fi

if [[ $EUID -ne 0 ]]; then
    log_error "请使用 root 权限运行此安装脚本"
    exit 1
fi

prompt_read() {
    local prompt="$1"
    local var_name="$2"
    local input=""
    if [[ $SCRIPT_FROM_STDIN -eq 1 && ! -t 0 ]]; then
        if [[ -r /dev/tty ]]; then
            read -rp "$prompt" input </dev/tty || true
        fi
    else
        read -rp "$prompt" input || true
    fi
    printf -v "$var_name" '%s' "$input"
}

ensure_tmp_dir() {
    if [[ -z "$TMP_DIR" ]]; then
        TMP_DIR=$(mktemp -d)
    fi
}

resolve_script() {
    local name="$1"
    local out_var="$2"
    local local_path=""

    if [[ $FORCE_REMOTE -eq 0 && -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/${name}" ]]; then
        local_path="${SCRIPT_DIR}/${name}"
        printf '%s\n' "${BLUE}[LOCAL]${NC} 使用本地脚本: ${local_path}"
    else
        if ! command -v curl >/dev/null 2>&1; then
            log_error "未检测到 curl，无法从远程下载 ${name}。请先安装 curl 或在本地仓库目录运行。"
            exit 1
        fi
        ensure_tmp_dir
        local_path="${TMP_DIR}/${name}"
        local url="${RAW_BASE_URL}/${name}"
        printf '%s\n' "${BLUE}[FETCH]${NC} 正在下载 ${url} ..."
        if ! curl -fsSL "$url" -o "$local_path"; then
            log_error "下载失败: ${url}"
            exit 1
        fi
    fi

    if [[ ! -s "$local_path" ]]; then
        log_error "脚本文件为空: ${local_path}"
        exit 1
    fi

    if ! bash -n "$local_path"; then
        log_error "脚本语法校验失败: ${local_path}"
        exit 1
    fi

    printf -v "$out_var" '%s' "$local_path"
}

do_uninstall() {
    local target_bin="${INSTALL_DIR}/nginx-site"
    local ssl_dir="${NGINX_DIR}/ssl"
    local sites_avail="${NGINX_DIR}/sites-available"
    local sites_enab="${NGINX_DIR}/sites-enabled"
    local conf_d="${NGINX_DIR}/conf.d"
    local snippets_dir="${NGINX_DIR}/snippets"

    # ------------------------------------------------------------------
    # 第 1 级：卸载管理命令与临时更新缓存 (默认执行)
    # ------------------------------------------------------------------
    log_step ">>> [第 1 级] 清理 nginx-site 命令与临时缓存..."
    local l1_removed=0
    if [[ -f "$target_bin" || -L "$target_bin" ]]; then
        rm -f "$target_bin"
        printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除: ${target_bin}"
        l1_removed=1
    fi

    shopt -s nullglob
    local cache_files=(/tmp/.nginx-site-update-cache-*)
    shopt -u nullglob
    for cf in "${cache_files[@]}"; do
        rm -f "$cf"
        printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除缓存: ${cf}"
        l1_removed=1
    done

    if [[ $l1_removed -eq 0 ]]; then
        log_info "未在 ${INSTALL_DIR} 检测到已安装的 nginx-site 或缓存文件。"
    else
        log_ok "第 1 级清理完成。"
    fi

    if [[ $AUTO_YES -eq 1 ]]; then
        log_info "已指定 -y，仅执行第 1 级安全卸载，其余脚本、配置与证书均已保留。"
        return 0
    fi

    # ------------------------------------------------------------------
    # 第 2 级：辅助脚本、定时任务与初始化凭据 (不影响线上站点运行)
    # ------------------------------------------------------------------
    local l2_candidates=(
        "${INSTALL_DIR}/update-cf-ips.sh"
        "${CRON_WEEKLY_DIR}/update-cf-ips"
        "${LETSENCRYPT_DIR}/renewal-hooks/deploy/00-sync-nginx-ssl.sh"
        "${ssl_dir}/.acme.env"
        "${ssl_dir}/.cloudflare.ini"
    )
    local l2_existing=()
    for p in "${l2_candidates[@]}"; do
        if [[ -e "$p" || -L "$p" ]]; then
            l2_existing+=("$p")
        fi
    done

    if [[ ${#l2_existing[@]} -gt 0 ]]; then
        echo ""
        log_step ">>> [第 2 级] 检测到以下辅助脚本、定时任务与凭据文件:"
        for p in "${l2_existing[@]}"; do
            printf '%s\n' "  - ${p}"
        done
        local ans_l2=""
        prompt_read "是否继续第 2 级清理 (不影响当前已运行的站点) [留空停止并保留其余内容] [y/N]: " ans_l2
        if [[ ! "${ans_l2:-N}" =~ ^[Yy]$ ]]; then
            log_ok "卸载结束：已完成第 1 级清理，其余配置与证书均已保留。"
            return 0
        fi
        for p in "${l2_existing[@]}"; do
            rm -f "$p"
            printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除: ${p}"
        done
        log_ok "第 2 级清理完成。"
    fi

    # ------------------------------------------------------------------
    # 第 3 级：脚本托管的站点配置 + 全局 Nginx 基线配置与模板片段
    # ------------------------------------------------------------------
    local managed_sites=()
    if [[ -d "$sites_avail" ]]; then
        shopt -s nullglob
        local avail_files=("${sites_avail}"/*.conf)
        shopt -u nullglob
        for f in "${avail_files[@]}"; do
            if grep -q '^# Managed by nginx-site\.sh' "$f" 2>/dev/null; then
                managed_sites+=("$(basename "$f" .conf)")
            fi
        done
    fi

    local l3_global_candidates=(
        "${conf_d}/00-global-proxy-ssl.conf"
        "${conf_d}/00-default-reject.conf"
        "${conf_d}/01-cloudflare-realip.conf"
        "${conf_d}/99-sites-enabled.conf"
        "${snippets_dir}/modern-ssl.conf"
        "${snippets_dir}/modern-proxy.conf"
        "${snippets_dir}/stream-proxy.conf"
        "${snippets_dir}/ratelimit-normal.conf"
        "${snippets_dir}/ratelimit-strict.conf"
        "${snippets_dir}/cloudflare-mtls.conf"
    )
    local l3_global_existing=()
    for p in "${l3_global_candidates[@]}"; do
        if [[ -e "$p" || -L "$p" ]]; then
            l3_global_existing+=("$p")
        fi
    done

    if [[ ${#managed_sites[@]} -gt 0 || ${#l3_global_existing[@]} -gt 0 ]]; then
        echo ""
        log_step ">>> [第 3 级] 检测到以下托管站点配置与全局 Nginx 基线模板:"
        if [[ ${#managed_sites[@]} -gt 0 ]]; then
            printf '%s\n' "  ${BOLD}由 nginx-site.sh 托管的站点 (${#managed_sites[@]} 个，不会触碰手写站点):${NC}"
            for d in "${managed_sites[@]}"; do
                printf '%s\n' "    - ${d} (${sites_avail}/${d}.conf)"
            done
        fi
        if [[ ${#l3_global_existing[@]} -gt 0 ]]; then
            printf '%s\n' "  ${BOLD}全局基线配置与模板片段 (${#l3_global_existing[@]} 个):${NC}"
            for p in "${l3_global_existing[@]}"; do
                printf '%s\n' "    - ${p}"
            done
        fi

        local ans_l3=""
        prompt_read "${YELLOW}是否继续第 3 级清理 (将停止这些托管站点并移除全局模板) [留空停止并保留其余内容] [y/N]: ${NC}" ans_l3
        if [[ ! "${ans_l3:-N}" =~ ^[Yy]$ ]]; then
            log_ok "卸载结束：已保留 Nginx 站点配置、全局模板与 SSL 证书。"
            return 0
        fi

        for d in "${managed_sites[@]}"; do
            if [[ -L "${sites_enab}/${d}.conf" || -f "${sites_enab}/${d}.conf" ]]; then
                rm -f "${sites_enab}/${d}.conf"
                printf '%s\n' "${YELLOW}[REMOVE]${NC} 已禁用站点: ${sites_enab}/${d}.conf"
            fi
            rm -f "${sites_avail}/${d}.conf"
            printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除配置: ${sites_avail}/${d}.conf"
        done

        for p in "${l3_global_existing[@]}"; do
            rm -f "$p"
            printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除: ${p}"
        done

        if command -v nginx >/dev/null 2>&1; then
            if nginx -t >/dev/null 2>&1; then
                systemctl reload nginx >/dev/null 2>&1 || true
                log_ok "Nginx 配置校验通过并已重载。"
            else
                log_warn "Nginx 配置校验未通过 (可能有其他自定义站点引用了已删除的模板)，请运行 nginx -t 检查。"
            fi
        fi
        log_ok "第 3 级清理完成。"
    fi

    # ------------------------------------------------------------------
    # 第 4 级：清理 /etc/nginx/ssl (同步证书/CA/mTLS) 与 ACME Webroot
    # ------------------------------------------------------------------
    local l4_existing=()
    [[ -d "$ssl_dir" ]] && l4_existing+=("$ssl_dir")
    [[ -d "$WEBROOT_DIR" ]] && l4_existing+=("$WEBROOT_DIR")

    if [[ ${#l4_existing[@]} -gt 0 ]]; then
        echo ""
        log_step ">>> [第 4 级] 检测到以下证书同步目录与 ACME 验证目录:"
        for p in "${l4_existing[@]}"; do
            printf '%s\n' "  - ${p}"
        done
        printf '%s\n' "${DIM}  (注: Certbot 原始目录 ${LETSENCRYPT_DIR} 及系统软件包 nginx/certbot 不会被删除)${NC}"

        local ans_l4=""
        prompt_read "${RED}是否继续第 4 级清理 (删除上述证书与验证目录，不可恢复) [留空停止并保留] [y/N]: ${NC}" ans_l4
        if [[ ! "${ans_l4:-N}" =~ ^[Yy]$ ]]; then
            log_ok "卸载结束：已保留证书与验证目录。"
            return 0
        fi

        for p in "${l4_existing[@]}"; do
            rm -rf "${p:?}"
            printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除目录: ${p}"
        done
        log_ok "第 4 级清理完成。"
    fi

    echo ""
    log_ok "全部所选层级的卸载清理已完成 (Certbot 原始目录 ${LETSENCRYPT_DIR} 与系统软件包已保留)。"
}

run_nginx_init() {
    local init_script=""
    resolve_script "nginx-init.sh" init_script

    local init_ver
    init_ver=$(extract_version "$init_script")
    init_ver="${init_ver:-unknown}"

    log_step ">>> 调用 nginx-init.sh (v${init_ver}) 执行环境初始化/基线更新..."
    if [[ $SCRIPT_FROM_STDIN -eq 1 && ! -t 0 ]]; then
        if [[ -r /dev/tty ]]; then
            bash "$init_script" </dev/tty
        else
            log_error "检测到非交互终端，无法运行交互式初始化脚本 nginx-init.sh"
            printf '%s\n' "        请在交互式终端运行，或使用 ${CYAN}--skip-init${NC} 仅安装/升级 nginx-site" >&2
            exit 1
        fi
    else
        bash "$init_script"
    fi
}

install_or_upgrade_nginx_site() {
    local site_script=""
    resolve_script "nginx-site.sh" site_script

    local target_bin="${INSTALL_DIR}/nginx-site"

    local target_ver
    target_ver=$(extract_version "$site_script")
    target_ver="${target_ver:-unknown}"

    local action_label="安装"
    if [[ ! -f "$target_bin" ]]; then
        printf '%s\n' "${GREEN}[INSTALL]${NC} 全新安装 nginx-site (${BOLD}v${target_ver}${NC}) -> ${target_bin}"
        action_label="安装"
    else
        local installed_ver
        installed_ver=$(extract_version "$target_bin")
        if [[ -z "$installed_ver" ]]; then
            printf '%s\n' "${GREEN}[UPGRADE]${NC} 检测到旧版 nginx-site (无版本号) -> 升级至 ${BOLD}v${target_ver}${NC}"
            action_label="升级"
        elif [[ "$target_ver" == "unknown" ]]; then
            printf '%s\n' "${YELLOW}[UPDATE]${NC} 更新 nginx-site: v${installed_ver} -> unknown"
            action_label="更新"
        else
            local cmp
            cmp=$(compare_versions "$installed_ver" "$target_ver")
            case "$cmp" in
                lt)
                    printf '%s\n' "${GREEN}[UPGRADE]${NC} 检测到新版本，升级 nginx-site: ${YELLOW}v${installed_ver}${NC} -> ${GREEN}${BOLD}v${target_ver}${NC}"
                    action_label="升级"
                    ;;
                eq)
                    printf '%s\n' "${YELLOW}[REINSTALL]${NC} 当前已安装相同版本 nginx-site v${installed_ver}，将覆盖重装"
                    action_label="重装"
                    ;;
                gt)
                    log_warn "当前已安装版本 (v${installed_ver}) 高于目标版本 (v${target_ver})"
                    if [[ $AUTO_YES -eq 0 ]]; then
                        local confirm_downgrade=""
                        prompt_read "是否仍要降级覆盖安装 [留空默认取消] [y/N]: " confirm_downgrade
                        if [[ ! "${confirm_downgrade:-N}" =~ ^[Yy]$ ]]; then
                            log_skip "已取消降级安装。"
                            return 0
                        fi
                    fi
                    action_label="降级安装"
                    ;;
            esac
        fi
    fi

    mkdir -p "$INSTALL_DIR"
    local tmp_target="${INSTALL_DIR}/.nginx-site.tmp.$$"
    cp -f "$site_script" "$tmp_target"
    chmod 755 "$tmp_target"
    mv -f "$tmp_target" "$target_bin"

    local verified_ver=""
    verified_ver=$("$target_bin" --version 2>/dev/null || echo "nginx-site.sh v${target_ver}")
    log_ok "nginx-site ${action_label}完成: ${BOLD}${verified_ver}${NC}"
    printf '%s\n' "     命令路径: ${CYAN}${target_bin}${NC}"
}

printf '%s\n' "${CYAN}========================================================${NC}"
printf '%s\n' "${BOLD}${CYAN}         vpstools 安装与升级工具 (v${VERSION})${NC}"
printf '%s\n' "${CYAN}========================================================${NC}"

if [[ $DO_UNINSTALL -eq 1 ]]; then
    do_uninstall
    exit 0
fi

if [[ $SKIP_INIT -eq 0 ]]; then
    if [[ $INIT_ONLY -eq 1 || ! -f "$ACME_ENV_FILE" ]]; then
        run_nginx_init
    else
        log_info "检测到已完成初始化 (${ACME_ENV_FILE})"
        if [[ $AUTO_YES -eq 1 ]]; then
            run_nginx_init
        else
            run_init_ans=""
            prompt_read "是否重新运行 nginx-init.sh 检查/更新全局配置与模板 [留空默认运行] [Y/n]: " run_init_ans
            if [[ "${run_init_ans:-Y}" =~ ^[Yy]$ ]]; then
                run_nginx_init
            else
                log_skip "跳过 nginx-init.sh，继续安装/升级 nginx-site。"
            fi
        fi
    fi
else
    log_skip "已指定 --skip-init，跳过 nginx-init.sh。"
fi

if [[ $INIT_ONLY -eq 0 ]]; then
    install_or_upgrade_nginx_site
fi

printf '%s\n' "${GREEN}========================================================${NC}"
printf '%s\n' "${BOLD}${GREEN}全部操作完成！${NC}"
if [[ $INIT_ONLY -eq 0 ]]; then
    printf '%s\n' "直接运行以下命令进入站点管理面板或查看帮助："
    printf '%s\n' "  ${CYAN}nginx-site${NC}              ${DIM}# 交互式管理菜单${NC}"
    printf '%s\n' "  ${CYAN}nginx-site --version${NC}    ${DIM}# 查看当前版本${NC}"
    printf '%s\n' "  ${CYAN}nginx-site --help${NC}       ${DIM}# 查看命令行用法${NC}"
fi
printf '%s\n' "${GREEN}========================================================${NC}"

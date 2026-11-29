#!/usr/bin/env bash
set -euo pipefail

readonly VERSION="1.2.1"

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
ACME_ENV_FILE="/etc/nginx/ssl/.acme.env"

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
  --uninstall            卸载已安装的 nginx-site 命令 (保留 Nginx 配置与证书)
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

    if [[ -f "$target_bin" || -L "$target_bin" ]]; then
        rm -f "$target_bin"
        printf '%s\n' "${YELLOW}[REMOVE]${NC} 已删除: ${target_bin}"
        log_ok "nginx-site 卸载完成 (Nginx 站点配置与 SSL 证书已保留)。"
    else
        log_info "未在 ${INSTALL_DIR} 中检测到已安装的 nginx-site。"
    fi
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

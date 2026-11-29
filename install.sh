#!/usr/bin/env bash
set -euo pipefail

readonly VERSION="1.0.0"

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
                echo "[ERROR] --ref 需要提供分支或标签名称"
                exit 1
            fi
            REPO_REF="$2"
            RAW_BASE_URL=""
            shift 2
            ;;
        --install-dir)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "[ERROR] --install-dir 需要提供目录路径"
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
            echo "[ERROR] 未知参数: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ $SKIP_INIT -eq 1 && $INIT_ONLY -eq 1 ]]; then
    echo "[ERROR] --skip-init 与 --init-only 不能同时使用"
    exit 1
fi

if [[ -z "$RAW_BASE_URL" ]]; then
    RAW_BASE_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}"
fi

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] 请使用 root 权限运行此安装脚本"
    exit 1
fi

SCRIPT_DIR=""
SCRIPT_FROM_STDIN=0
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "bash" ]]; then
    SCRIPT_FROM_STDIN=1
elif [[ -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
        echo "[LOCAL] 使用本地脚本: ${local_path}"
    else
        if ! command -v curl >/dev/null 2>&1; then
            echo "[ERROR] 未检测到 curl，无法从远程下载 ${name}。请先安装 curl 或在本地仓库目录运行。"
            exit 1
        fi
        ensure_tmp_dir
        local_path="${TMP_DIR}/${name}"
        local url="${RAW_BASE_URL}/${name}"
        echo "[FETCH] 正在下载 ${url} ..."
        if ! curl -fsSL "$url" -o "$local_path"; then
            echo "[ERROR] 下载失败: ${url}"
            exit 1
        fi
    fi

    if [[ ! -s "$local_path" ]]; then
        echo "[ERROR] 脚本文件为空: ${local_path}"
        exit 1
    fi

    if ! bash -n "$local_path"; then
        echo "[ERROR] 脚本语法校验失败: ${local_path}"
        exit 1
    fi

    printf -v "$out_var" '%s' "$local_path"
}

do_uninstall() {
    local target_bin="${INSTALL_DIR}/nginx-site"
    local target_link="${INSTALL_DIR}/nginx-site.sh"
    local removed=0

    if [[ -f "$target_bin" || -L "$target_bin" ]]; then
        rm -f "$target_bin"
        echo "[REMOVE] 已删除: ${target_bin}"
        removed=1
    fi

    if [[ -L "$target_link" || -f "$target_link" ]]; then
        rm -f "$target_link"
        echo "[REMOVE] 已删除: ${target_link}"
        removed=1
    fi

    if [[ $removed -eq 0 ]]; then
        echo "[INFO] 未在 ${INSTALL_DIR} 中检测到已安装的 nginx-site。"
    else
        echo "[OK] nginx-site 卸载完成 (Nginx 站点配置与 SSL 证书已保留)。"
    fi
}

run_nginx_init() {
    local init_script=""
    resolve_script "nginx-init.sh" init_script

    local init_ver
    init_ver=$(extract_version "$init_script")
    init_ver="${init_ver:-unknown}"

    echo ">>> 调用 nginx-init.sh (v${init_ver}) 执行环境初始化/基线更新..."
    if [[ $SCRIPT_FROM_STDIN -eq 1 && ! -t 0 ]]; then
        if [[ -r /dev/tty ]]; then
            bash "$init_script" </dev/tty
        else
            echo "[ERROR] 检测到非交互终端，无法运行交互式初始化脚本 nginx-init.sh"
            echo "        请在交互式终端运行，或使用 --skip-init 仅安装/升级 nginx-site"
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
    local target_link="${INSTALL_DIR}/nginx-site.sh"

    local target_ver
    target_ver=$(extract_version "$site_script")
    target_ver="${target_ver:-unknown}"

    local existing_file=""
    if [[ -f "$target_bin" ]]; then
        existing_file="$target_bin"
    elif [[ -f "$target_link" ]]; then
        existing_file="$target_link"
    fi

    local action_label="安装"
    if [[ -z "$existing_file" ]]; then
        echo "[INSTALL] 全新安装 nginx-site (v${target_ver}) -> ${target_bin}"
        action_label="安装"
    else
        local installed_ver
        installed_ver=$(extract_version "$existing_file")
        if [[ -z "$installed_ver" ]]; then
            echo "[UPGRADE] 检测到旧版 nginx-site (无版本号) -> 升级至 v${target_ver}"
            action_label="升级"
        elif [[ "$target_ver" == "unknown" ]]; then
            echo "[UPDATE] 更新 nginx-site: v${installed_ver} -> unknown"
            action_label="更新"
        else
            local cmp
            cmp=$(compare_versions "$installed_ver" "$target_ver")
            case "$cmp" in
                lt)
                    echo "[UPGRADE] 检测到新版本，升级 nginx-site: v${installed_ver} -> v${target_ver}"
                    action_label="升级"
                    ;;
                eq)
                    echo "[REINSTALL] 当前已安装相同版本 nginx-site v${installed_ver}，将覆盖重装"
                    action_label="重装"
                    ;;
                gt)
                    echo "[WARN] 当前已安装版本 (v${installed_ver}) 高于目标版本 (v${target_ver})"
                    if [[ $AUTO_YES -eq 0 ]]; then
                        local confirm_downgrade=""
                        prompt_read "是否仍要降级覆盖安装? [y/N]: " confirm_downgrade
                        if [[ ! "${confirm_downgrade:-N}" =~ ^[Yy]$ ]]; then
                            echo "[SKIP] 已取消降级安装。"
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
    ln -sf "nginx-site" "$target_link"

    local verified_ver=""
    verified_ver=$("$target_bin" --version 2>/dev/null || echo "nginx-site.sh v${target_ver}")
    echo "[OK] nginx-site ${action_label}完成: ${verified_ver}"
    echo "     命令路径: ${target_bin} (兼容软链: ${target_link})"
}

echo "========================================================"
echo "         vpstools 安装与升级工具 (v${VERSION})"
echo "========================================================"

if [[ $DO_UNINSTALL -eq 1 ]]; then
    do_uninstall
    exit 0
fi

if [[ $SKIP_INIT -eq 0 ]]; then
    if [[ $INIT_ONLY -eq 1 || ! -f "$ACME_ENV_FILE" ]]; then
        run_nginx_init
    else
        echo "[INFO] 检测到已完成初始化 (${ACME_ENV_FILE})"
        if [[ $AUTO_YES -eq 1 ]]; then
            run_nginx_init
        else
            run_init_ans=""
            prompt_read "是否重新运行 nginx-init.sh 检查/更新全局配置与模板? [Y/n]: " run_init_ans
            if [[ "${run_init_ans:-Y}" =~ ^[Yy]$ ]]; then
                run_nginx_init
            else
                echo "[SKIP] 跳过 nginx-init.sh，继续安装/升级 nginx-site。"
            fi
        fi
    fi
else
    echo "[SKIP] 已指定 --skip-init，跳过 nginx-init.sh。"
fi

if [[ $INIT_ONLY -eq 0 ]]; then
    install_or_upgrade_nginx_site
fi

echo "========================================================"
echo "全部操作完成！"
if [[ $INIT_ONLY -eq 0 ]]; then
    echo "直接运行以下命令进入站点管理面板或查看帮助："
    echo "  nginx-site              # 交互式管理菜单"
    echo "  nginx-site --version    # 查看当前版本"
    echo "  nginx-site --help       # 查看命令行用法"
fi
echo "========================================================"

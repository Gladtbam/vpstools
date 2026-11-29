# vpstools

适用于 **Debian / Ubuntu** VPS 的 Nginx + Certbot + Cloudflare 自动化初始化与反代站点管理工具集。

## 脚本清单

| 脚本 | 作用 |
| --- | --- |
| `install.sh` | 一键安装 / 升级脚本：调用 `nginx-init.sh` 初始化或更新全局基线，并将 `nginx-site.sh` 安装 / 升级至 `/usr/local/bin/nginx-site` |
| `nginx-init.sh` | Nginx + Certbot 全局环境初始化与安全、性能、限流基线配置 |
| `nginx-site.sh` | 站点与 SSL 证书管理脚本（支持交互式菜单与 CLI 命令行操作） |

所有脚本均支持通过 `-v` / `--version` 查看当前版本号，通过 `-h` / `--help` 查看帮助信息。

---

## 核心特性

### 1. 一键安装与版本升级 (`install.sh`)
- 支持远程一键执行（自动从 GitHub 拉取脚本）与本地仓库直接执行（优先使用同目录脚本）。
- 自动检测已安装的 `nginx-site` 版本，清晰区分**全新安装 / 升级 / 重装 / 降级确认**。
- 安装前自动使用 `bash -n` 进行语法校验，采用临时文件原子替换写入 `/usr/local/bin/nginx-site`。
- 支持 `--skip-init`（仅升级 `nginx-site`）、`--init-only`、`--remote`、`--ref`、`--uninstall` 等选项。

### 2. 全局安全与性能基线 (`nginx-init.sh`)
- **自动依赖检测**：按需安装 `nginx`、`certbot`、`curl`、`openssl` 及 `python3-certbot-dns-cloudflare`。
- **现代 TLS 与后量子支持**：TLS 1.2 / 1.3，自动检测 OpenSSL 是否支持 `X25519MLKEM768` 混合后量子密钥交换，附带 HSTS 等安全响应头。
- **防 IP 直接扫描**：可选开启默认站点拦截（80 端口 `return 444`，443 端口 `ssl_reject_handshake on`）。
- **Cloudflare 回源集成**：自动下载 Origin Pull CA 证书用于 mTLS，生成 `update-cf-ips.sh` 与每周定时任务自动同步 Cloudflare IP 段并还原真实客户端 IP（`CF-Connecting-IP`）。
- **两档全局限流池**：预置 `req_normal`（20r/s + 50 突发 + 60 并发）与 `req_strict`（5r/s + 15 突发 + 20 并发），超限返回 `429`。
- **双模式反代模板**：预置标准 Web/API 缓冲模板（`modern-proxy.conf`）与流媒体/SSE 无缓冲长连接模板（`stream-proxy.conf`）。
- **证书自动同步**：配置 Certbot deploy hook，证书续期后自动同步至 `/etc/nginx/ssl/<域名>/` 并重载 Nginx。

### 3. 站点与证书全生命周期管理 (`nginx-site`)
- 支持**交互式管理面板**与**非交互 CLI 命令**（`add` / `edit` / `enable` / `disable` / `remove` / `list` / `renew`）。
- 支持 **Cloudflare DNS-01**（含泛域名）与 **HTTP-01 Webroot** 两种验证方式，并自动检测复用已有证书或父级泛域名证书。
- 修改站点配置（`edit`）时自动备份，若 `nginx -t` 测试失败自动回滚。
- 自动适配 Nginx >= 1.25.1 的 `http2 on;` 新语法。

---

## 环境要求

- 操作系统：Debian / Ubuntu（依赖 `apt-get`、`dpkg`、`systemd`）
- 权限：需要 `root` 或 `sudo` 权限运行

---

## 快速开始

### 方式一：远程一键安装（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/Gladtbam/vpstools/main/install.sh | sudo bash
```

或使用进程替换方式：

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/Gladtbam/vpstools/main/install.sh)
```

执行后将依次完成：
1. 调用 `nginx-init.sh` 引导配置 Let's Encrypt 邮箱、可选 Cloudflare API Token、防扫描策略与全局模板。
2. 将 `nginx-site.sh` 安装到 `/usr/local/bin/nginx-site`。

### 方式二：克隆仓库本地安装

```bash
git clone https://github.com/Gladtbam/vpstools.git
cd vpstools
sudo ./install.sh
```

---

## 升级与安装脚本选项

### 检查更新与升级

检测远程是否有新版本（无需 root）：

```bash
nginx-site check-update
# 或使用安装脚本检测全部脚本版本状态
./install.sh --check
```

使用 `nginx-site` 内置命令交互式升级（或在交互面板中选择 `[9]`）：

```bash
sudo nginx-site update
```

从远程拉取最新脚本，按提示更新全局模板并升级 `nginx-site`：

```bash
curl -fsSL https://raw.githubusercontent.com/Gladtbam/vpstools/main/install.sh | sudo bash
```

仅升级 `nginx-site` 命令（跳过 `nginx-init.sh`）：

```bash
curl -fsSL https://raw.githubusercontent.com/Gladtbam/vpstools/main/install.sh | sudo bash -s -- --skip-init
```

### `install.sh` 全部参数

| 参数 | 说明 |
| --- | --- |
| `--check`, `--check-update` | 检测远程是否有新版本（只读，无需 root） |
| `--skip-init` | 跳过 `nginx-init.sh`，仅安装或升级 `nginx-site` |
| `--init-only` | 仅调用 `nginx-init.sh`，不安装或升级 `nginx-site` |
| `--remote` | 忽略本地同目录脚本，强制从远程仓库下载 |
| `--ref <branch\|tag>` | 指定远程仓库分支或标签（默认 `main`） |
| `--install-dir <dir>` | 指定 `nginx-site` 安装目录（默认 `/usr/local/bin`） |
| `-y`, `--yes` | 自动确认覆盖 / 降级 / 重新运行提示 |
| `--uninstall` | 逐级交互卸载（第 1 级命令与缓存 → 第 2 级辅助与凭据 → 第 3 级配置与模板 → 第 4 级证书目录） |
| `-v`, `--version` | 显示 `install.sh` 版本号 |
| `-h`, `--help` | 显示帮助信息 |

### 逐级卸载说明

运行 `sudo ./install.sh --uninstall` 将按风险从低到高逐级列出本机存在的文件并询问确认（每级默认留空停止并保留后续内容；配合 `-y` 时仅安全执行第 1 级）：

1. **第 1 级（默认执行）**：卸载 `/usr/local/bin/nginx-site` 及 `/tmp/.nginx-site-update-cache-*`。
2. **第 2 级（可选）**：清理 `update-cf-ips.sh`、每周定时软链、Certbot 同步钩子以及 `.acme.env` / `.cloudflare.ini` 凭据（不影响线上运行站点）。
3. **第 3 级（可选）**：清理带有 `# Managed by nginx-site.sh` 标记的托管站点配置（不触碰手写站点）以及全局 Nginx 基线配置与模板，并校验重载 Nginx。
4. **第 4 级（可选）**：清理 `/etc/nginx/ssl`（同步证书、CF CA 与自定义 mTLS）及 `/var/www/_letsencrypt`（始终保留 `/etc/letsencrypt` 及系统软件 `nginx` / `certbot`）。

---

## 使用 `nginx-site` 管理站点

### 交互式管理面板

直接运行（不带任何参数）：

```bash
sudo nginx-site
```

### 常用命令

```bash
# 查看版本号、帮助与更新检测（无需 root）
nginx-site --version
nginx-site --help
nginx-site check-update

# 交互式检查并升级脚本
sudo nginx-site update

# 查看所有站点状态、代理模式、CF 防护、限流、证书有效期与路径
sudo nginx-site list

# 交互式新增站点
sudo nginx-site add

# 非交互新增站点（标准 Web 模式 + CF IP & mTLS 防护 + 宽松限流）
sudo nginx-site add -d app.example.com -b http://127.0.0.1:8080 -m dns-cf -c 2 -p std -r 1

# 非交互新增泛域名与流媒体/SSE 站点
sudo nginx-site add -d example.com -s "*.example.com" -b http://127.0.0.1:3000 -m dns-cf -c 1 -p stream -r 0

# 修改已有站点配置（不带参数进入交互式修改，或通过选项直接修改）
sudo nginx-site edit app.example.com
sudo nginx-site edit app.example.com -b http://127.0.0.1:9000 -p stream -r 2

# 启用 / 禁用 / 删除站点（省略域名将弹出交互列表选择）
sudo nginx-site enable  [主域名]
sudo nginx-site disable [主域名]
sudo nginx-site remove  [主域名]

# 实时查看站点独立日志（支持 all / access / error，默认 all，按 Ctrl+C 退出）
sudo nginx-site logs
sudo nginx-site logs app.example.com error -n 100

# 手动触发所有证书续期检测并同步至 /etc/nginx/ssl/
sudo nginx-site renew

# 查看/更换 ACME 邮箱与 Cloudflare Token 并在线检测有效性
sudo nginx-site config
sudo nginx-site config -e new@example.com -t <新CF_Token>
sudo nginx-site config -t clear
```

### `add` / `edit` 参数说明

| 参数 | 说明 | 可选值 |
| --- | --- | --- |
| `-d` | 站点主域名 | 如 `example.com`、`sub.example.com` |
| `-s` | 附加域名 / 泛域名（仅 `add`，多个用逗号分隔） | 如 `www.example.com,*.example.com` |
| `-b` | 反向代理后端地址 | 如 `8080`、`:8080`、`127.0.0.1:8080` 或 `http://127.0.0.1:8080`（纯端口自动补全为 `http://127.0.0.1:<端口>`） |
| `-m` | 证书验证方式（仅 `add`） | `dns-cf`（Cloudflare DNS-01）/ `http`（Webroot HTTP-01） |
| `-c` | Cloudflare 回源防护等级 | `0`=关闭，`1`=仅 CF IP，`2`=CF IP + mTLS |
| `-a` | Cloudflare mTLS 作用域（仅 `-c 2` 生效） | `global`（全局默认证书，默认）、`zone`（区域级自定义证书）、`hostname`（按主机名自定义证书） |
| `-p` | 反向代理工作模式 | `std`=标准 Web 缓冲，`stream`=流媒体/SSE 无缓冲 |
| `-r` | 单 IP 请求速率限制等级 | `0`=不限流，`1`=宽松（20r/s），`2`=严格（5r/s） |

### Cloudflare API Token 权限与 mTLS 说明

在 Cloudflare 控制台（**API 令牌 / API Tokens → 创建自定义令牌**）的**权限策略（编辑策略）**中，先选择目标范围（如 **指定域名**），再勾选对应权限项（也可直接在顶部「搜索权限组」输入名称查找）：

| 功能 | 权限分组 | 权限项 | 勾选级别 |
| --- | --- | --- | --- |
| Certbot DNS-01 签发 / 泛域名证书（基础必需） | `DNS & Zones` | `Zone`、`DNS` | `Zone`: `Read`；`DNS`: `Read` + `Edit` |
| 自动开启 `global` mTLS（默认，官方默认证书免上传） | `DNS & Zones` | `Zone Settings` | `Read` + `Edit` |
| 自动配置 `zone` / `hostname` 自定义 mTLS（私有 CA） | `Cache & Performance` | `Zone SSL & Certificates` | `Read` + `Edit` |

> 若未配置 Token 或权限不足，`nginx-site` 不会阻塞站点创建/修改，而是给出控制台手动配置指引。

---

## 生成文件与目录结构

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/nginx-site` | 已安装的站点管理命令 |
| `/usr/local/bin/update-cf-ips.sh` | Cloudflare IP 段同步脚本（由 `/etc/cron.weekly/update-cf-ips` 每周更新） |
| `/etc/nginx/ssl/.acme.env` | ACME 邮箱与 Cloudflare Token 配置（权限 `600`） |
| `/etc/nginx/ssl/.cloudflare.ini` | Certbot Cloudflare DNS 插件凭据文件（权限 `600`） |
| `/etc/nginx/ssl/<域名>/` | 同步后的 `fullchain.pem` 与 `privkey.pem` |
| `/etc/nginx/ssl/cf-aop/` | `zone` / `hostname` 模式自动生成的自定义 mTLS CA 与客户端证书 |
| `/etc/nginx/conf.d/00-global-proxy-ssl.conf` | 全局 WebSocket `map`、SSL 会话缓存、Gzip 与限流共享内存池 |
| `/etc/nginx/conf.d/00-default-reject.conf` | 防 IP 直接扫描默认站点配置（可选开启） |
| `/etc/nginx/conf.d/01-cloudflare-realip.conf` | Cloudflare 真实 IP 与 `$is_cloudflare_node` 映射 |
| `/etc/nginx/snippets/*.conf` | SSL、反代、限流、Cloudflare mTLS 配置片段 |
| `/var/log/nginx/<域名>.access.log` | 站点独立访问日志（自动兼容系统 logrotate 轮转） |
| `/var/log/nginx/<域名>.error.log` | 站点独立错误日志（`warn` 级别，自动兼容系统 logrotate 轮转） |
| `/etc/letsencrypt/renewal-hooks/deploy/00-sync-nginx-ssl.sh` | 证书续期自动同步与 Nginx 重载钩子 |

---

## License

本项目采用 [GNU General Public License v3.0](LICENSE) 开源许可。

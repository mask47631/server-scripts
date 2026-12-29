#!/usr/bin/env bash
#
# NAME:  node-init.sh — 节点服务器初始化（Hysteria2 + 伪装网页 + 自动 SSL）
# USAGE: ./node-init.sh [--dry-run] [--yes] [--check] [--help]
# NOTE:  目标系统：Debian / Ubuntu（需 root、需 systemd）。
#        交互式选择：Hysteria2 / 伪装网页（转发链接 或 自备文件）；
#        输入域名后自动签发并续期 Let's Encrypt 证书（HTTP-01）；
#        结束后输出 Hysteria2 服务端配置 + 客户端分享链接。
#        安全声明：不改防火墙、不动 SSH；覆盖前均备份为 *.bak.<时间戳>。
# VERSION: 0.6.1 · 作者：脚本编写1号
# 0.1.1 变更：修复 masquerade.file 键名（root→dir）；重跑沿用原 auth 密码；apt 失败给出 EOL 提示；Hysteria2 启动失败改为非零退出
# 0.2.0 变更：新增只读状态检查 --check（安装痕迹/组件/服务/端口/证书/配置摘要/上次执行；退出码 0=健康 1=未安装 2=异常）；执行前列出「已安装检测 + 将改动/保持不变」；新增状态文件 /var/lib/node-init/state.json（dry-run 与 --check 不写）；非 root/无 systemd/无 ss 自动降级
# 0.2.1 变更：执行结束后自动做一次状态检查并输出「当前状态」（服务/端口/证书/配置），异常则非零退出——即「跑脚本 → 检测现有服务 → 列出来」
# 0.2.2 变更：正式执行前若检测到本机已有部署，必须先确认「是否重新部署」（默认 N，拒绝则零改动退出）
# 0.2.3 变更：裸跑时先检测并打印现状，再问是否重新部署（默认保持现状退出）；空选择提示改用 --check
# 0.2.4 变更：状态输出压缩为 7 行摘要（服务/端口/证书/软件/上次/客户端链接），有 Hysteria2 时直接给出客户端连接链接
# 0.3.0 变更：新增网络优化选项 --optimize / --no-optimize（BBR + UDP 大缓冲 + 文件描述符），交互式默认询问；--check 增加「优化」状态行
# 0.4.0 变更：新增 --with-reality（VLESS+Vision+REALITY 占 TCP 443，Nginx 退到本机 8443 承接伪装页，certbot 改 webroot 续期）；--check/收尾输出增加 REALITY 状态与 vless:// 链接
# 0.4.1 变更：新增 Clash/Mihomo 客户端配置输出（/root/mihomo.yaml，含 hy2 + reality 两个节点）
# 0.4.2 变更：Clash 配置增加客户端兼容性提示（个别 mihomo 版本 REALITY 握手失败时改用 sing-box/Xray 内核）
# 0.4.3 变更：Xray 固定 v25.12.8（26.x 的 X25519MLKEM768 REALITY 与 mihomo 不兼容，实测 mihomo 握手失败）
# 0.4.4 变更：安全与健壮性修复——hy2 config 600 且属主改为服务用户；续期钩子补 nginx reload；REALITY 模式不再误报 443 占用；备份名加纳秒防同秒覆盖；nginx -t 失败给出明确错误
# 0.4.5 变更：新增节点名称输入（写入 state.json），客户端节点名改为 <名称>-HY2 / <名称>-REALITY，分享链接备注同步
# 0.5.0 变更（代码审查修复）：证书未到期时补同步到 hysteria；REALITY→非REALITY 时停用 xray 释放 443；dry-run 不创建目录；file 模式不覆盖用户首页；UDP 自占用不再误报；已部署判定要求 installed_at；Xray 按架构下载并校验 SHA256；Xray 配置/私钥改 600；--check 默认脱敏（--show-secret 显示完整）；nginx -t 失败回滚备份；转发 URL 严格校验；systemd 检测用 /run/systemd/system；失败时恢复被停的 Xray
# 0.5.1 变更：REALITY 并入组件菜单（3 选项 / all 全选），不再单独追问；计划与帮助同步
# 0.5.2 变更：网络优化并入组件菜单（4 号选项 / all 全选），不再单独追问；执行计划展示优化项
# 0.5.3 变更：REALITY 单独部署不再强制签证书；--no-optimize/--no-reality 优先于菜单；--show-secret 写入帮助；--check 不再对纯 REALITY 误报证书缺失
# 0.5.4 变更：--check 在 REALITY 模式下增加 8443 回落站点监听检查
# 0.5.5 变更：签发前增加本机 ACME 自检（80 是否真能返回挑战文件）；失败提示改为可执行的排查清单
# 0.5.6 变更：新增 --dns-cf（Cloudflare DNS-01 签发），80 端口不可用/域名托管在 Cloudflare 时可用；Token 存 /etc/letsencrypt/cloudflare.ini(600)
# 0.5.7 变更：修两处竞态——ACME 探针重试（nginx reload 异步）、Xray 启动检查等 systemd 自动重启（最多 16s），避免误判失败
# 0.5.8 变更：apt 增加 DPkg::Lock::Timeout=180（等 unattended-upgrades 释放锁），失败提示区分锁占用与 EOL
# 0.5.9 变更：装依赖前检测 unattended-upgrades 并等待/停止它，避免新装系统 dpkg 锁长时间占用导致 apt 失败
# 0.6.0 变更：--check 的伪装模式改按 nginx 站点（proxy_pass/本地目录）判断，修 REALITY 下改了转发仍显示 file 模式的问题
# 0.6.1 变更：修 REALITY 模式下 --check 误报「nginx 在跑但 443/tcp 无监听」（443 归 Xray），并在判定前重试一次端口探测
#
set -euo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
SCRIPT_VERSION="0.6.1"
readonly SCRIPT_VERSION
MASQ_DIR="/var/www/masq"
readonly MASQ_DIR

# ---------- 全局开关与输入 ----------
DRY_RUN=0
ASSUME_YES=0
INSTALL_HY2=0
INSTALL_WEB=0
NET_TUNE=0            # 网络优化（BBR/UDP 缓冲/文件描述符）
NET_TUNE_LOCK=0       # --no-optimize 显式关闭后，菜单里选 4 也不覆盖
REALITY_LOCK=0        # --no-reality 显式关闭后，菜单里选 3 也不覆盖
REALITY=0             # VLESS + Vision + REALITY（占用 TCP 443）
REALITY_PORT=443
REALITY_DEST="www.microsoft.com:443"   # 未装 nginx 时借用的真实站点
REALITY_SNI="www.microsoft.com"
NGX_TLS_PORT=8443     # REALITY 模式下 nginx 的本地 TLS 端口（REALITY 的回落目标）
XRAY_VERSION="25.12.8"   # 固定版本：Xray 26.x 的 REALITY 用 X25519MLKEM768(PQ)，mihomo 客户端不兼容
XRAY_CONF="/usr/local/etc/xray/config.json"
ACME_ROOT="/var/www/acme"
REALITY_UUID=""
REALITY_PRIV=""
REALITY_PUB=""
REALITY_SID=""
REALITY_FAIL=0
XRAY_WAS_STOPPED=0    # 迁移中先停了 Xray：失败退出时尝试恢复
MASK_MODE=""          # proxy=转发链接 / file=自备文件
MASK_URL=""
DOMAIN=""
NODE_NAME=""          # 客户端显示的节点名（用于 Clash 节点名与分享链接备注）
EMAIL=""
HY_PORT="443"
HY_PASSWORD=""
HY2_UNIT="hysteria-server.service"
CERT_OK=0
HY2_START_FAIL=0
CHECK_ONLY=0
SHOW_SECRET=0         # --check 默认对密码脱敏，加此开关才输出完整客户端链接
CERT_MODE="http"      # http=HTTP-01（webroot/nginx/standalone） / dns-cf=Cloudflare DNS-01
CF_CRED="/etc/letsencrypt/cloudflare.ini"
REDEPLOY_OK=0
STATE_FILE="/var/lib/node-init/state.json"
readonly STATE_FILE
STATE_ARMED=0

# ---------- 颜色与日志 ----------
if [[ -t 1 ]]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_BOLD=$'\033[1m'; C_END=$'\033[0m'
else
  C_OK=""; C_WARN=""; C_ERR=""; C_BOLD=""; C_END=""
fi

log()  { printf '%s[%s]%s %s\n' "$C_OK" "$(date '+%F %T')" "$C_END" "$*"; }
warn() { printf '%s[%s] WARN: %s%s\n' "$C_WARN" "$(date '+%F %T')" "$*" "$C_END" >&2; }
die()  { printf '%s[%s] ERROR: %s%s\n' "$C_ERR" "$(date '+%F %T')" "$*" "$C_END" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: node-init.sh [选项]

选项:
  --dry-run   演练模式：只打印将执行的操作，不做任何更改（无需 root 也可预览）
  --yes, -y   跳过执行前确认（用于自动化；建议先 --dry-run）
  --redeploy  已部署时允许非交互重新部署（与 --yes 同用时必须显式指定，防误覆盖）
  --optimize  应用网络优化：BBR 拥塞控制 + UDP 大缓冲（25MB）+ 文件描述符上限
  --no-optimize  跳过网络优化（交互式可在组件菜单里选 4 开启）
  --reality   同时启用 VLESS+Reality（占 TCP 443，Nginx 退到本机 8443 承接伪装页）
  --no-reality  不启用 Reality（默认）
  --show-secret  配合 --check 使用：输出含明文密码的完整客户端链接（默认脱敏）
  --dns-cf      用 Cloudflare DNS-01 签发证书（80 不通、或域名托管在 Cloudflare 时用；
                会提示输入 API Token，存 /etc/letsencrypt/cloudflare.ini 权限 600）
  --check     只读状态检查（别名 --status）：不写任何文件、无需 root，适合 cron/监控；
              报告安装痕迹、组件版本、服务状态、端口监听、证书有效期、配置摘要（密码脱敏）、
              上次执行结果。退出码：0=已安装且健康  1=未安装  2=已安装但存在异常
  --help, -h  显示本帮助

说明:
  在 Debian/Ubuntu 节点上交互式安装以下项目（可多选）:
    1) Hysteria2    — 节点代理服务（官方脚本安装，systemd 常驻，UDP 443）
    2) 伪装网页     — Nginx 站点（转发到现成网站 或 自备静态文件）
    3) VLESS+REALITY — TCP 443 兜底通道（Nginx 会退到本机 8443 承接伪装页）
    4) 网络优化     — BBR 拥塞控制 + UDP 大缓冲 + 文件描述符上限
  输入域名后，脚本通过 certbot 自动签发 Let's Encrypt 证书（HTTP-01），
  并配置自动续期；续期后证书自动同步给 Hysteria2 并重载服务。
  完成后输出 Hysteria2 服务端配置与客户端分享链接。

示例:
  ./node-init.sh              # 交互式安装
  ./node-init.sh --dry-run    # 先演练一遍看计划
  ./node-init.sh --check      # 只读查看当前节点状态（监控可用；退出码见上）
EOF
}

# ---------- 通用工具 ----------
run() { # 干跑感知的命令执行器
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: $*"
  else
    "$@"
  fi
}

apply_file() { # $1=目标路径 [$2=权限，默认644]；内容读自 stdin
  local dest="$1" mode="${2:-644}" tmp=""
  tmp="$(mktemp)"
  cat >"$tmp"
  if (( DRY_RUN )); then
    log "[dry-run] 将写入 $dest（权限 $mode，$(wc -c <"$tmp") 字节）"
    rm -f "$tmp"
    return 0
  fi
  if [[ -e "$dest" ]]; then
    local bak=""
    bak="${dest}.bak.$(date +%F-%H%M%S.%N)"
    cp -a -- "$dest" "$bak"
    log "已备份: $bak"
  fi
  install -m "$mode" -- "$tmp" "$dest"
  rm -f "$tmp"
  log "已写入: $dest"
}

confirm() { # $1=提示语  $2=默认值(y/n)
  local prompt="$1" def="${2:-y}" ans=""
  if (( ASSUME_YES )); then
    log "$prompt [--yes 自动确认]"
    return 0
  fi
  if [[ "$def" == "y" ]]; then
    read -r -p "$prompt [Y/n] " ans || die "输入被中断"
  else
    read -r -p "$prompt [y/N] " ans || die "输入被中断"
  fi
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy]$ ]]
}

# ---------- 预检 ----------
check_bash() {
  (( ${BASH_VERSINFO[0]:-0} >= 4 )) || die "需要 bash >= 4（当前: ${BASH_VERSION:-未知}）"
}

require_root() {
  if (( EUID != 0 )); then
    if (( DRY_RUN )); then
      warn "非 root 运行演练模式：只预览、不做更改（正式执行需要 root）"
    else
      die "请使用 root 运行：sudo ./$SCRIPT_NAME"
    fi
  fi
}

check_os() {
  [[ -r /etc/os-release ]] || die "无法识别系统（缺少 /etc/os-release）；仅支持 Debian/Ubuntu"
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) log "系统识别: ${PRETTY_NAME:-$ID}" ;;
    *) die "仅支持 Debian/Ubuntu（当前: ${ID:-未知}）" ;;
  esac
}

net_check() {
  if ! command -v curl >/dev/null 2>&1; then
    warn "尚未安装 curl（稍后 apt 会装上），跳过网络检查"
    return 0
  fi
  if curl -fsS --max-time 8 -o /dev/null https://get.hy2.sh/ 2>/dev/null; then
    log "网络连通性 OK"
  else
    warn "无法访问 get.hy2.sh，请检查节点网络（否则 Hysteria2 安装会失败）"
  fi
}

# ---------- 端口 / DNS 检查 ----------
tcp_in_use() {
  local out=""
  command -v ss >/dev/null 2>&1 || return 1
  out="$(ss -ltnH "sport = :$1" 2>/dev/null || true)"
  [[ -n "$out" ]]
}
udp_in_use() {
  local out=""
  command -v ss >/dev/null 2>&1 || return 1
  out="$(ss -lunH "sport = :$1" 2>/dev/null || true)"
  [[ -n "$out" ]]
}

public_ip()   { curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true; }
resolved_ip() { getent ahostsv4 "$1" 2>/dev/null | awk 'NR==1{print $1}' || true; }

dns_check() {
  local ip="" rip=""
  ip="$(public_ip)"; rip="$(resolved_ip "$DOMAIN")"
  if [[ -z "$rip" ]]; then
    warn "无法解析 $DOMAIN：请确认域名已解析到本节点，否则证书签发会失败"
  elif [[ -n "$ip" && "$rip" != "$ip" ]]; then
    warn "$DOMAIN 解析到 $rip，而本机公网 IP 为 $ip：若域名经过 CDN/代理可忽略，否则证书签发可能失败"
  else
    log "DNS 检查 OK：$DOMAIN -> ${rip:-未知}"
  fi
}

port_checks() {
  if ! command -v ss >/dev/null 2>&1; then
    warn "缺少 ss 命令，跳过端口占用检查"
    return 0
  fi
  if (( INSTALL_WEB )) && tcp_in_use 80 && ! systemctl is-active --quiet nginx 2>/dev/null; then
    warn "80/TCP 已被占用：若非 Nginx 在监听，证书签发可能失败"
  fi
  if (( INSTALL_WEB )) && (( REALITY == 0 )) && tcp_in_use 443 && ! systemctl is-active --quiet nginx 2>/dev/null; then
    warn "443/TCP 已被占用：若非 Nginx 在监听，请先处理"
  fi
  # REALITY 模式：443 本来就该由 Xray 占用，不再告警（仅当被非 xray 进程占用时提示）
  if (( REALITY )) && tcp_in_use 443 && ! systemctl is-active --quiet xray-reality 2>/dev/null; then
    warn "443/TCP 已被非 Xray 进程占用：REALITY 将无法监听 443，请先处理"
  fi
  if (( INSTALL_WEB == 0 )) && tcp_in_use 80; then
    warn "80/TCP 已被占用：standalone 模式证书签发可能失败"
  fi
  if (( INSTALL_HY2 )) && udp_in_use "$HY_PORT" && ! systemctl is-active --quiet "$HY2_UNIT" 2>/dev/null; then
    warn "$HY_PORT/UDP 已被占用：Hysteria2 可能无法启动（可换端口重跑）"
  fi
}

# ---------- 状态文件与只读状态检查（--check） ----------
state_get() { # 从状态文件读一个键（自产自用极简 JSON，值均为字符串；无 jq 依赖）
  local v=""
  [[ -f "$STATE_FILE" ]] || { printf '%s' ""; return 0; }
  v="$(awk -F'"' -v k="$1" '$2 == k { print $4; exit }' "$STATE_FILE" 2>/dev/null || true)"
  printf '%s' "$v"
}

state_write() { # $1=success|failed  $2=退出码；尽力而为，绝不因写状态失败而中断主流程
  local result="$1" code="$2" now="" old_installed="" old_ver=""
  local old_domain="" old_mode="" dom="" mode="" tmp=""
  mkdir -p "${STATE_FILE%/*}" 2>/dev/null || true
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  old_installed="$(state_get installed_at)"
  old_ver="$(state_get installed_version)"
  old_domain="$(state_get domain)"
  old_mode="$(state_get masq_mode)"
  dom="${DOMAIN:-$old_domain}"
  mode="${MASK_MODE:-$old_mode}"
  if [[ "$result" == "success" && -z "$old_installed" ]]; then
    old_installed="$now"
    old_ver="$SCRIPT_VERSION"
  fi
  tmp="$STATE_FILE.tmp.$$"
  {
    printf '{\n'
    printf '  "installed_at": "%s",\n' "$old_installed"
    printf '  "installed_version": "%s",\n' "$old_ver"
    printf '  "last_run_at": "%s",\n' "$now"
    printf '  "last_run_version": "%s",\n' "$SCRIPT_VERSION"
    printf '  "last_run_result": "%s",\n' "$result"
    printf '  "last_run_exit": "%s",\n' "$code"
    printf '  "domain": "%s",\n' "$dom"
    printf '  "node_name": "%s",\n' "${NODE_NAME:-$(state_get node_name)}"
    printf '  "masq_mode": "%s"\n' "$mode"
    printf '}\n'
  } >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  mv -f "$tmp" "$STATE_FILE" 2>/dev/null || true
  return 0
}

on_exit() { # 退出时记录执行结果（--check / --dry-run 不适用）
  local rc=$?
  if (( XRAY_WAS_STOPPED )) && (( rc != 0 )) && (( REALITY_FAIL == 0 )); then
    warn "本次执行失败，尝试恢复之前停掉的 xray-reality"
    systemctl start xray-reality >/dev/null 2>&1 || warn "Xray 恢复失败，请手动 systemctl start xray-reality"
  fi
  if (( STATE_ARMED )) && (( ! DRY_RUN )) && (( ! CHECK_ONLY )); then
    if (( rc == 0 )); then
      state_write success 0 || true
    else
      state_write failed "$rc" || true
    fi
  fi
  return 0
}

state_arm() { # 正式执行前启用退出记录（只记录真正进入执行阶段的运行）
  STATE_ARMED=1
  trap on_exit EXIT
}

detect_domain() { # 只读：探测已装域名（状态文件 → Hysteria 证书 SAN → 带标记站点 → 唯一 LE 目录）
  local d="" f="" b="" n=0 only="" san=""
  d="$(state_get domain)"
  if [[ -z "$d" && -f /etc/hysteria/certs/fullchain.pem ]] && command -v openssl >/dev/null 2>&1; then
    san="$(openssl x509 -in /etc/hysteria/certs/fullchain.pem -noout -text 2>/dev/null || true)"
    if [[ "$san" =~ DNS:([A-Za-z0-9._-]+) ]]; then d="${BASH_REMATCH[1]}"; fi
  fi
  if [[ -z "$d" && -d /etc/nginx/sites-available ]]; then
    for f in /etc/nginx/sites-available/*; do
      [[ -f "$f" ]] || continue
      if grep -qF "由 $SCRIPT_NAME 生成" "$f" 2>/dev/null; then
        b="${f##*/}"; d="$b"; break
      fi
    done
  fi
  if [[ -z "$d" && -d /etc/letsencrypt/live ]]; then
    for f in /etc/letsencrypt/live/*/; do
      [[ -d "$f" ]] || continue
      b="${f%/}"; b="${b##*/}"
      if [[ "$b" != "README" ]]; then n=$((n+1)); only="$b"; fi
    done
    if (( n == 1 )); then d="$only"; fi
  fi
  printf '%s' "$d"
}

config_password() { # 只读：读取现有 auth 密码（沿用 + 脱敏展示共用）
  local p=""
  [[ -f /etc/hysteria/config.yaml ]] || { printf '%s' ""; return 0; }
  p="$(awk 'match($0, /^[[:space:]]*password:[[:space:]]*/) {v = substr($0, RLENGTH + 1); sub(/[[:space:]]+$/, "", v); print v; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)"
  printf '%s' "$p"
}

config_masq_mode() { # 只读：伪装模式（proxy/file）
  local m=""
  [[ -f /etc/hysteria/config.yaml ]] || { printf '%s' ""; return 0; }
  m="$(awk '/^[[:space:]]*type:[[:space:]]*(proxy|file)[[:space:]]*$/{print $2; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)"
  printf '%s' "$m"
}

site_masq_mode() { # 只读：按 nginx 站点判断（proxy_pass vs 本地目录），无站点则返回空
  local f=""
  f="/etc/nginx/sites-available/$(detect_domain)"
  [[ -f "$f" ]] || { printf ''; return 0; }
  if grep -q 'proxy_pass' "$f" 2>/dev/null; then
    printf 'proxy'
  elif grep -q "root $MASQ_DIR" "$f" 2>/dev/null; then
    printf 'file'
  fi
}

site_masq_target() { # 只读：nginx 里的 proxy_pass 目标（没有则空）
  local f=""
  f="/etc/nginx/sites-available/$(detect_domain)"
  [[ -f "$f" ]] || { printf ''; return 0; }
  awk '/proxy_pass[[:space:]]/{sub(/^[[:space:]]*proxy_pass[[:space:]]*/,""); sub(/;[[:space:]]*$/,""); print; exit}' "$f" 2>/dev/null || true
}

config_masq_target() { # 只读：伪装目标（proxy→url / file→dir）
  local t="" m=""
  m="$(config_masq_mode)"
  [[ -n "$m" ]] || { printf '%s' ""; return 0; }
  case "$m" in
    proxy) t="$(awk '/^[[:space:]]*url:[[:space:]]*/{sub(/^[[:space:]]*url:[[:space:]]*/, "", $0); sub(/[[:space:]]+$/, "", $0); print; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)" ;;
    file)  t="$(awk '/^[[:space:]]*dir:[[:space:]]*/{sub(/^[[:space:]]*dir:[[:space:]]*/, "", $0); sub(/[[:space:]]+$/, "", $0); print; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)" ;;
  esac
  printf '%s' "$t"
}

config_port() { # 只读：Hysteria2 监听端口（listen: :443 → 443）
  local p=""
  [[ -f /etc/hysteria/config.yaml ]] || { printf '%s' ""; return 0; }
  p="$(awk '/^[[:space:]]*listen:/{gsub(/[^0-9]/, ""); print; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)"
  printf '%s' "$p"
}

port_show() { # $1=tcp|udp  $2=端口 → 监听状态文本（只读；无 ss 时降级）
  local proto="$1" port="$2" flag="" out="" hit="" who=""
  command -v ss >/dev/null 2>&1 || { printf '无法检测（缺 ss）'; return 0; }
  case "$proto" in
    tcp) flag="-ltnp" ;;
    udp) flag="-lunp" ;;
    *)   printf '无法检测'; return 0 ;;
  esac
  out="$(ss -H "$flag" 2>/dev/null || true)"
  # 选行：地址列常规在 $4；带 Netid 列（如多协议 -tulnp）时在 $5——双候选，兼容两种布局
  hit="$(printf '%s\n' "$out" | awk -v p=":$port" '$4 ~ p "$" {print; exit} $5 ~ p "$" {print; exit}' || true)"
  [[ -n "$hit" ]] || { printf '无'; return 0; }
  who="$(printf '%s\n' "$hit" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' || true)"
  if [[ -n "$who" ]]; then printf '监听中（%s）' "$who"; else printf '监听中（进程名需 root 权限显示）'; fi
}

port_brief() { # $1=tcp|udp $2=端口 → 紧凑监听描述（进程名 / 无 / ?）
  local s=""
  s="$(port_show "$1" "$2")"
  case "$s" in
    监听中（*）) s="$(printf '%s' "$s" | sed -n 's/^监听中（\(.*\)）$/\1/p')" ;;
  esac
  [[ "$s" == "进程名需 root 权限显示" ]] && s="?"
  printf '%s' "${s:-?}"
}

run_check() { # --check：紧凑只读状态报告；退出码 0=健康 1=未安装 2=异常
  local installed=0 issues=0 sysd=0
  local u="" st="" en="" hy2_st="" ngx_st="" cb_st="" svc=""
  local dom="" mode="" target="" pass="" masked="" hp="" hb=""
  local cc="" qd="" rmax=""
  local raw_u443="" raw_t443="" sw="" rtext=""
  local end="" end_ts="" now_ts="" days=""
  local res="" at="" ver="" iat="" ec="" line=""

  command -v systemctl >/dev/null 2>&1 && sysd=1
  dom="$(detect_domain)"

  [[ -f /etc/hysteria/config.yaml ]] && installed=1
  [[ -f /usr/local/bin/hysteria ]] && installed=1
  [[ -n "$(state_get installed_at)" ]] && installed=1
  if [[ -n "$dom" ]]; then
    [[ -e "/etc/letsencrypt/live/$dom" ]] && installed=1
    [[ -e "/etc/nginx/sites-available/$dom" ]] && installed=1
  fi

  echo "${C_BOLD}──── 节点状态（$SCRIPT_NAME v$SCRIPT_VERSION · 只读）────${C_END}"

  if (( ! installed )); then
    echo "未部署 · 未发现安装痕迹（配置/二进制/状态文件/证书/站点均无）"
    echo "提示: bash $SCRIPT_NAME 开始安装；--dry-run 先预览"
    exit 1
  fi

  iat="$(state_get installed_at)"
  [[ -z "$NODE_NAME" ]] && NODE_NAME="$(state_get node_name)"
  mode="$(site_masq_mode)"; target="$(site_masq_target)"
  [[ -z "$mode" ]] && mode="$(config_masq_mode)"
  [[ -z "$mode" ]] && mode="$(state_get masq_mode)"
  [[ -z "$target" ]] && target="$(config_masq_target)"
  line="已部署 · ${dom:-域名未知}"
  [[ -n "$mode" ]] && line+=" · $mode 模式"
  [[ -n "$target" ]] && line+=" → $target"
  [[ -n "$iat" ]] && line+=" · 首次安装 $iat"
  echo "$line"

  if (( sysd )); then
    for u in "$HY2_UNIT" nginx.service certbot.timer; do
      st=""; en=""
      if [[ "$(systemctl list-unit-files "$u" --no-legend 2>/dev/null || true)" == *"$u"* ]]; then
        st="$(systemctl is-active "$u" 2>/dev/null || true)"
        en="$(systemctl is-enabled "$u" 2>/dev/null || true)"
      fi
      case "$u" in
        "$HY2_UNIT") hy2_st="$st" ;;
        nginx.service) ngx_st="$st" ;;
        certbot.timer) cb_st="$st" ;;
      esac
      svc+="${svc:+  }${u%.service}=${st:-未注册}${en:+/$en}"
    done
    echo "服务   $svc"
    if [[ -f /etc/hysteria/config.yaml && -z "$hy2_st" ]]; then
      issues=$((issues+1)); echo "  ✗ $HY2_UNIT 未注册（有配置无 unit）"
    fi
    if [[ -n "$dom" && -e "/etc/nginx/sites-available/$dom" && -z "$ngx_st" ]]; then
      issues=$((issues+1)); echo "  ✗ nginx.service 未注册（有站点无 unit）"
    fi
    if [[ -n "$hy2_st" && "$hy2_st" != active ]]; then
      issues=$((issues+1)); echo "  ✗ $HY2_UNIT 未运行（$hy2_st）→ journalctl -u $HY2_UNIT -n 50"
    fi
    if [[ -n "$ngx_st" && "$ngx_st" != active ]]; then
      issues=$((issues+1)); echo "  ✗ nginx.service 未运行（$ngx_st）→ journalctl -u nginx -n 50"
    fi
    if [[ -n "$cb_st" && "$cb_st" != active ]]; then
      echo "  ⚠ certbot.timer 未运行：证书不会自动续期"
    fi
  else
    echo "服务   无 systemd，无法检测（降级）"
  fi

  hp="$(config_port)"; hp="${hp:-443}"
  raw_u443="$(port_show udp "$hp")"; raw_t443="$(port_show tcp 443)"
  # xray/nginx 重启瞬间可能查不到监听，重试一次再判定
  if [[ "$raw_t443" == "无" ]]; then
    sleep 2
    raw_t443="$(port_show tcp 443)"
  fi
  local p8443=""
  if [[ "$(systemctl is-enabled xray-reality 2>/dev/null || true)" == enabled ]]; then
    p8443="$(port_brief tcp "$NGX_TLS_PORT")"
    echo "端口   ${hp}/udp=$(port_brief udp "$hp")  443/tcp=$(port_brief tcp 443)  80/tcp=$(port_brief tcp 80)  ${NGX_TLS_PORT}/tcp=$p8443"
    if [[ "$p8443" == "无" ]]; then
      issues=$((issues+1)); echo "  ✗ REALITY 已启用但本机 $NGX_TLS_PORT 无监听（回落站点不可用）"
    fi
  else
    echo "端口   ${hp}/udp=$(port_brief udp "$hp")  443/tcp=$(port_brief tcp 443)  80/tcp=$(port_brief tcp 80)"
  fi
  if [[ "$hy2_st" == active && "$raw_u443" == "无" ]]; then
    issues=$((issues+1)); echo "  ✗ $HY2_UNIT 在跑但 $hp/udp 无监听"
  fi
  if [[ "$ngx_st" == active && "$raw_t443" == "无" ]]; then
    if [[ "$(systemctl is-enabled xray-reality 2>/dev/null || true)" == enabled ]]; then
      : # REALITY 模式下 443/TCP 由 Xray 接管，nginx 只负责 80 与 8443
    else
      issues=$((issues+1)); echo "  ✗ nginx 在跑但 443/tcp 无监听"
    fi
  fi
  # REALITY 已启用：443 必须有监听（Xray），否则备份通道不可用
  if [[ "$(systemctl is-enabled xray-reality 2>/dev/null || true)" == enabled && "$raw_t443" == "无" ]]; then
    issues=$((issues+1)); echo "  ✗ REALITY 已启用但 443/tcp 无监听（Xray 未绑定成功）"
  fi

  if [[ -n "$dom" && -f "/etc/letsencrypt/live/$dom/cert.pem" ]]; then
    if command -v openssl >/dev/null 2>&1; then
      end="$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$dom/cert.pem" 2>/dev/null || true)"
      end="${end#notAfter=}"
      end_ts=""; [[ -n "$end" ]] && end_ts="$(date -d "$end" +%s 2>/dev/null || true)"
      now_ts="$(date +%s)"
      if [[ "$end_ts" =~ ^[0-9]+$ ]]; then
        days=$(( (end_ts - now_ts) / 86400 ))
        echo "证书   $dom 剩余 ${days} 天（${end}）"
        if (( days < 0 )); then
          issues=$((issues+1)); echo "  ✗ 证书已过期"
        elif (( days < 7 )); then
          issues=$((issues+1)); echo "  ✗ 证书剩余不足 7 天且未见续期"
        fi
      else
        echo "证书   $dom 到期 $end（无法换算天数）"
      fi
    else
      echo "证书   $dom 无法检测（缺 openssl）"
    fi
  elif [[ -n "$dom" && ( -f /etc/hysteria/config.yaml || -e "/etc/nginx/sites-available/$dom" ) ]]; then
    issues=$((issues+1)); echo "  ✗ 证书缺失（/etc/letsencrypt/live/$dom/）"
  fi

  if command -v hysteria >/dev/null 2>&1 || [[ -x /usr/local/bin/hysteria ]]; then
    hb="hysteria"; [[ -x /usr/local/bin/hysteria ]] && hb="/usr/local/bin/hysteria"
    sw+="hysteria $("$hb" version 2>&1 | awk '/^[[:space:]]*[Vv]ersion:/{print $2; exit}')"
  fi
  if command -v nginx >/dev/null 2>&1; then
    sw+="${sw:+ · }nginx $(nginx -v 2>&1 | sed 's/^nginx version: nginx\///')"
  fi
  if command -v certbot >/dev/null 2>&1; then
    sw+="${sw:+ · }certbot $(certbot --version 2>&1 | awk '{print $2}')"
  fi
  [[ -n "$sw" ]] && echo "软件   $sw"

  if command -v sysctl >/dev/null 2>&1; then
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
    qd="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
    rmax="$(sysctl -n net.core.rmem_max 2>/dev/null || true)"
    if [[ -n "$cc" ]]; then
      echo "优化   ${cc}${qd:+/$qd}  rmem_max=${rmax:-?}"
      if [[ "$cc" != bbr ]]; then
        echo "  ⚠ 未启用 BBR：可用 --optimize 重跑，或手动 sysctl 开启"
      fi
    fi
  fi

  if [[ -f "$XRAY_CONF" ]]; then
    local rx_st="" rx_sni="" rx_port=""
    rx_st="$(systemctl is-active xray-reality 2>/dev/null || true)"
    rx_port="${REALITY_PORT}"
    rx_sni="$(sed -n 's/.*"serverNames"[[:space:]]*:[[:space:]]*\[ *"\([^"]*\)".*/\1/p' "$XRAY_CONF" | head -1)"
    local rx_en=""
    rx_en="$(systemctl is-enabled xray-reality 2>/dev/null || true)"
    if [[ "$rx_en" == enabled ]]; then
      echo "REALITY  xray-reality=${rx_st:-未注册}  tcp/$rx_port  sni=${rx_sni:-?}"
      [[ "$rx_st" == active ]] || { issues=$((issues+1)); echo "  ✗ Xray(REALITY) 未运行 → journalctl -u xray-reality -n 50"; }
    else
      echo "REALITY  已停用（未启用 xray-reality；如需恢复请选菜单 3 或 --reality）"
    fi
  fi

  if [[ -f "$STATE_FILE" ]]; then
    res="$(state_get last_run_result)"; at="$(state_get last_run_at)"
    ver="$(state_get last_run_version)"; ec="$(state_get last_run_exit)"
    rtext="未知"
    [[ "$res" == success ]] && rtext="成功"
    [[ "$res" == failed ]] && rtext="失败"
    echo "上次   ${rtext} exit ${ec:-?} · ${at:-未知}（v${ver:-?}）"
  else
    echo "上次   无执行记录（旧版本安装不会产生）"
  fi

  if [[ -f /etc/hysteria/config.yaml ]]; then
    pass="$(config_password)"
    if [[ -n "$pass" && -n "$dom" ]]; then
      masked="${pass:0:4}…"
      if (( SHOW_SECRET )); then
        echo "客户端 hysteria2://$pass@$dom:$hp/?sni=$dom#${NODE_NAME:-$dom}-HY2"
      else
        echo "客户端 hysteria2://***@$dom:$hp/?sni=$dom#${NODE_NAME:-$dom}-HY2"
        echo "       （密码已脱敏；需要完整链接请用 --check --show-secret，或看 /root/hysteria2-info.txt）"
      fi
      echo "       （链接含明文密码；脱敏 $masked，共 ${#pass} 位）"
    else
      echo "客户端 无法生成（缺密码或域名）"
    fi
  fi

  echo
  if (( issues > 0 )); then
    echo "${C_BOLD}结论   已安装，$issues 项异常${C_END}"
    exit 2
  fi
  echo "${C_BOLD}结论   已安装且健康${C_END}"
  exit 0
}

# ---------- 交互问答 ----------
ask_menu() {
  echo
  echo "${C_BOLD}请选择要安装的项目（可多选，空格分隔，如「1 2」或「1 2 3 4」；全选输 all）:${C_END}"
  echo "  1) Hysteria2（节点代理服务，UDP 443）"
  echo "  2) 伪装网页（Nginx + 自动 SSL）"
  echo "  3) VLESS + REALITY（TCP 443 兜底通道，专治封 UDP 的网络）"
  echo "  4) 网络优化（BBR 拥塞控制 + UDP 大缓冲 + 文件描述符上限，推荐）"
  local -a sel=()
  read -r -a sel -p "选择 [1 2 3 4]: " || die "输入被中断"
  ((${#sel[@]})) || die "未选择任何项目（已取消）。只想查看当前状态请用: bash $SCRIPT_NAME --check"
  local it=""
  for it in "${sel[@]}"; do
    case "$it" in
      1) INSTALL_HY2=1 ;;
      2) INSTALL_WEB=1 ;;
      3) (( REALITY_LOCK )) || REALITY=1 ;;
      4) (( NET_TUNE_LOCK )) || NET_TUNE=1 ;;
      all|a|ALL) INSTALL_HY2=1; INSTALL_WEB=1
                 (( REALITY_LOCK )) || REALITY=1
                 (( NET_TUNE_LOCK )) || NET_TUNE=1 ;;
      *) die "无效选择: $it" ;;
    esac
  done
}

ask_masq() {
  echo
  echo "${C_BOLD}伪装网页来源:${C_END}"
  echo "  1) 转发网页链接（反代到一个现成网站）"
  echo "  2) 自行放入（建好目录，你之后上传自己的网页）"
  local c=""
  read -r -p "选择 [1/2]: " c || die "输入被中断"
  case "$c" in
    1)
      MASK_MODE="proxy"
      read -r -p "请输入要转发的网页链接（含 http:// 或 https://）: " MASK_URL || die "输入被中断"
      if [[ ! "$MASK_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$ ]]; then
        die "链接格式不合法（只允许 http(s)://主机[:端口][/路径]，不能含空格、引号、#、;、{、} 等字符）"
      fi
      [[ "$MASK_URL" =~ ^https?://[^[:space:]]+$ ]] || die "链接格式不正确: $MASK_URL"
      ;;
    2) MASK_MODE="file" ;;
    *) die "无效选择: $c" ;;
  esac
}

ask_domain() {
  echo
  read -r -p "请输入你的域名（如 node.example.com）: " DOMAIN || die "输入被中断"
  [[ "$DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]] || die "域名格式不正确: $DOMAIN"
}

ask_node_name() { # 客户端显示名：默认用域名；节点名形如 <名称>-HY2 / <名称>-REALITY
  echo
  read -r -p "请输入节点名称（客户端里显示的名字，如 HK-1；留空则用域名）: " NODE_NAME || die "输入被中断"
  NODE_NAME="${NODE_NAME//\"/}"
  NODE_NAME="${NODE_NAME//\'/}"
  NODE_NAME="${NODE_NAME//#/}"
  NODE_NAME="${NODE_NAME//\\/}"
  NODE_NAME="$(printf '%s' "$NODE_NAME" | tr -d '[:cntrl:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | cut -c1-40)"
  [[ -n "$NODE_NAME" ]] || NODE_NAME="$DOMAIN"
  log "节点名称: $NODE_NAME（客户端显示为 ${NODE_NAME}-HY2 / ${NODE_NAME}-REALITY）"
}

ask_email() {
  read -r -p "Let's Encrypt 通知邮箱（可留空）: " EMAIL || die "输入被中断"
  if [[ -n "$EMAIL" && ! "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
    die "邮箱格式不正确: $EMAIL"
  fi
}

ask_port() {
  local p=""
  read -r -p "Hysteria2 监听端口 [${HY_PORT}]: " p || die "输入被中断"
  p="${p:-$HY_PORT}"
  [[ "$p" =~ ^[0-9]+$ ]] || die "端口不合法: $p"
  (( p >= 1 && p <= 65535 )) || die "端口超范围: $p"
  HY_PORT="$p"
}

show_current_state() { # 只读：打印一份 --check 状态报告（复用，不重复实现）
  local self="" rc=0
  self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
  if [[ -z "$self" || ! -f "$self" ]]; then
    log "（跳过状态检测：定位不到脚本自身路径，可手动执行 bash $SCRIPT_NAME --check）"
    return 0
  fi
  echo
  echo "${C_BOLD}========== 当前状态 ==========${C_END}"
  bash "$self" --check || rc=$?
  return "$rc"
}

is_deployed() { # 只读：本机是否已部署过（状态文件需 installed_at 非空才算痕迹）
  local d=""
  [[ -f /etc/hysteria/config.yaml ]] && return 0
  [[ -f /usr/local/bin/hysteria ]] && return 0
  [[ -n "$(state_get installed_at)" ]] && return 0
  d="$(detect_domain)"
  [[ -n "$d" && -e "/etc/nginx/sites-available/$d" ]] && return 0
  [[ -n "$d" && -d "/etc/letsencrypt/live/$d" ]] && return 0
  return 1
}

show_plan() {
  local mask_desc="（未安装）"
  if (( INSTALL_WEB )); then
    if [[ "$MASK_MODE" == "proxy" ]]; then mask_desc="转发 -> $MASK_URL"; else mask_desc="自备文件 -> $MASQ_DIR"; fi
  fi
  echo
  echo "${C_BOLD}=== 执行计划 ===${C_END}"

  # -- 只读：已安装检测（让执行者一眼看到不会误伤）--
  local det_dom="" det_mode="" det_res="" det_ver="" det_at=""
  det_dom="$(detect_domain)"
  if [[ -f /etc/hysteria/config.yaml || -n "$det_dom" ]]; then
    det_mode="$(config_masq_mode)"
    det_res="$(state_get last_run_result)"
    det_ver="$(state_get last_run_version)"
    det_at="$(state_get last_run_at)"
    if [[ -n "$det_res" ]]; then
      echo "  ${C_BOLD}检测到已安装（域名 ${det_dom:-未知} / 模式 ${det_mode:-未知} / 上次 ${det_res} v${det_ver:-?} @ ${det_at:-未知}），将执行增量修复。${C_END}"
    else
      echo "  ${C_BOLD}检测到已安装（域名 ${det_dom:-未知} / 模式 ${det_mode:-未知} / 无执行记录<可能为旧版安装>），将执行增量修复。${C_END}"
    fi
    echo "  ${C_BOLD}本次将改动:${C_END}"
    if (( INSTALL_HY2 )); then
      echo "    - 重写 Hysteria2 配置与续期钩子（先备份；auth 密码沿用现有，不失效已发链接）"
    fi
    if (( INSTALL_WEB )); then
      echo "    - 重写 Nginx 站点配置（先备份；file 模式补齐占位页）"
    fi
    echo "    - 证书: 未临期则不重签；缺失或临期才重新签发；自动续期保持启用"
    echo "  ${C_BOLD}保持不变:${C_END}"
    if (( INSTALL_HY2 )); then
      echo "    - auth 密码沿用现有（已发出的客户端链接不失效）"
    fi
    echo "    - $MASQ_DIR 内的自备页面文件"
    echo "    - 防火墙、SSH、其它已有站点（本脚本从不触碰）"
    echo "  （被覆盖的文件均先备份为 *.bak.<时间戳>，可随时回滚）"
  else
    echo "  未检测到已安装 —— 将执行首次完整安装。"
  fi

  if (( INSTALL_HY2 )); then
    echo "  - Hysteria2 : 官方安装脚本 + systemd 服务（$HY_PORT/UDP，TLS 用 $DOMAIN 证书）"
  fi
  if (( INSTALL_WEB )); then
    echo "  - 伪装网页  : Nginx 站点 $DOMAIN（$mask_desc）"
  fi
  if (( REALITY )); then
    if (( INSTALL_WEB )); then
      echo "  - REALITY   : VLESS+Vision 占 TCP $REALITY_PORT，Nginx 退到本机 $NGX_TLS_PORT 承接伪装页"
    else
      echo "  - REALITY   : VLESS+Vision 占 TCP $REALITY_PORT（回落借用 $REALITY_DEST）"
    fi
  fi
  echo "  - SSL 证书  : Let's Encrypt（certbot，HTTP-01），自动续期 + 续期后自动同步给 Hysteria2"
  if (( NET_TUNE )); then
    echo "  - 网络优化  : BBR + fq，UDP 缓冲 25MB，文件描述符上限 1048576"
  fi
  echo "  - 域名/邮箱 : $DOMAIN / ${EMAIL:-（无邮箱注册）}"
  echo "  - 不动的部分: 防火墙、SSH、其它已有站点；被覆盖文件均先备份 .bak.<时间戳>"
  echo
}

# ---------- 安装步骤 ----------
apply_net_tuning() { # 网络优化：BBR + UDP 大缓冲 + 文件描述符上限（可重复执行）
  local conf="/etc/sysctl.d/99-node-init-net.conf"
  local dropin="/etc/systemd/system/hysteria-server.service.d/limit.conf"
  local cc="" qd="" rmax=""
  log "应用网络优化（BBR + UDP 缓冲 + 文件描述符）……"
  cat <<EOF | apply_file "$conf" 644
# 由 node-init.sh 生成（$(date '+%F %T')）
# BBR 拥塞控制：高丢包链路吞吐明显优于 cubic
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# Hysteria2 需要的 UDP 收发大缓冲（官方建议 ≥ 16MB）
net.core.rmem_max = 26214400
net.core.wmem_max = 26214400
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
# 高并发排队与连接
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_fastopen = 3
fs.file-max = 1048576
EOF
  if (( DRY_RUN )); then
    log "[dry-run] 将写入 $dropin（hysteria-server 的 LimitNOFILE=1048576）"
    log "[dry-run] 将执行: modprobe tcp_bbr && sysctl --system"
    return 0
  fi
  mkdir -p "${dropin%/*}" 2>/dev/null || true
  printf '[Service]\nLimitNOFILE=1048576\n' | apply_file "$dropin" 644
  modprobe tcp_bbr 2>/dev/null || true
  sysctl --system >/dev/null 2>&1 || warn "sysctl --system 有报错（个别条目可能不被当前内核支持，其余仍生效）"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  qd="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  rmax="$(sysctl -n net.core.rmem_max 2>/dev/null || true)"
  log "网络优化结果: 拥塞控制=${cc:-未知} 队列=${qd:-未知} rmem_max=${rmax:-未知}"
  [[ "$cc" == bbr ]] || warn "BBR 未生效：内核可能未提供 tcp_bbr（不影响运行，仅少一项优化）"
  systemctl daemon-reload >/dev/null 2>&1 || true
  return 0
}


# ---------- REALITY（Hysteria2 的 TCP 兜底通道） ----------
reality_dest_and_sni() { # 输出 dest 与 SNI（无伪装站点时借用真实大站）
  if (( INSTALL_WEB )); then
    printf '%s\t%s\n' "127.0.0.1:$NGX_TLS_PORT" "$DOMAIN"
  else
    printf '%s\t%s\n' "$REALITY_DEST" "$REALITY_SNI"
  fi
}

install_xray() {
  local pkg=""
  case "$(uname -m)" in
    x86_64|amd64) XRAY_ARCH="64" ;;
    aarch64|arm64) XRAY_ARCH="arm64-v8a" ;;
    armv7l|armv7) XRAY_ARCH="arm32-v7a" ;;
    *) die "不支持的 CPU 架构: $(uname -m)（REALITY 需要 x86_64 / arm64 / armv7）" ;;
  esac
  local pkg="Xray-linux-$XRAY_ARCH.zip"
  local url="https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/$pkg"
  local want="" tmpd=""
  case "$XRAY_ARCH" in
    64) want="97f20fed49750c24fc389c2946549ba2a374907e07e9adb2ce75799dd80088d9" ;;
    *)  want="" ;;   # 非 x86_64 暂未内置哈希，仅做基础校验
  esac
  log "安装 Xray（REALITY）……"
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: curl -fsSL $url -o <mktemp>/xray.zip && 校验 SHA256 && unzip 并 install 到 /usr/local/bin/xray"
    return 0
  fi
  local xv=""
  xv="$(xray version 2>/dev/null | head -1 || true)"
  if [[ -n "$xv" && "$xv" == *"$XRAY_VERSION"* ]]; then
    log "Xray 已就位: $(xray version 2>/dev/null | head -1)"
    return 0
  fi
  if command -v xray >/dev/null 2>&1; then
    log "现有 Xray 版本与本脚本固定版本（$XRAY_VERSION）不一致，重新安装（兼容 mihomo 客户端）"
  fi
  tmpd="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpd'" RETURN
  curl -fsSL -o "$tmpd/xray.zip" "$url" || die "Xray 下载失败（检查到 GitHub 的网络）"
  if [[ -n "$want" ]]; then
    printf '%s  %s\n' "$want" "$tmpd/xray.zip" | sha256sum -c - >/dev/null 2>&1 \
      || die "Xray 压缩包哈希校验失败（期望 $want）——下载可能被篡改或版本不匹配"
    log "Xray 压缩包哈希校验通过"
  fi
  unzip -oq "$tmpd/xray.zip" -d "$tmpd" || die "解压 Xray 失败（缺少 unzip？）"
  [[ -x "$tmpd/xray" ]] || die "Xray 解压后未找到 xray 可执行文件"
  install -m 755 "$tmpd/xray" /usr/local/bin/xray
  log "Xray 已安装: $(/usr/local/bin/xray version 2>/dev/null | head -1)"
}

gen_reality_keys() { # 已有配置则沿用（幂等，避免已发出的客户端链接失效）
  local kp=""
  if (( DRY_RUN )); then
    REALITY_PRIV="(dry-run)"; REALITY_PUB="(dry-run)"; REALITY_UUID="(dry-run)"; REALITY_SID="(dry-run)"
    return 0
  fi
  if [[ -f "$XRAY_CONF" ]]; then
    REALITY_PRIV="$(sed -n 's/.*"privateKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" | head -1)"
    REALITY_UUID="$(sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" | head -1)"
    REALITY_SID="$(sed -n 's/.*"shortIds"[[:space:]]*:[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" | head -1)"
  fi
  if [[ -z "$REALITY_PRIV" ]]; then
    kp="$(/usr/local/bin/xray x25519 2>/dev/null || true)"
    REALITY_PRIV="$(printf '%s\n' "$kp" | awk -F': *' '/PrivateKey/{print $2; exit}')"
    REALITY_PUB="$(printf '%s\n' "$kp" | awk '/PublicKey|Password/{print $NF; exit}')"
  fi
  [[ -n "$REALITY_UUID" ]] || REALITY_UUID="$(/usr/local/bin/xray 2>/dev/null uuid || cat /proc/sys/kernel/random/uuid)"
  [[ -n "$REALITY_SID" ]] || REALITY_SID="$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  if [[ -z "$REALITY_PUB" && -n "$REALITY_PRIV" ]]; then
    REALITY_PUB="$(/usr/local/bin/xray x25519 -i "$REALITY_PRIV" 2>/dev/null | awk '/PublicKey|Password/{print $NF; exit}' || true)"
  fi
  if [[ -z "$REALITY_PRIV" || -z "$REALITY_UUID" || -z "$REALITY_SID" ]]; then
    die "REALITY 凭据生成失败（私钥/uuid/shortId 为空）——常见原因是 xray 二进制与当前架构不匹配，请检查 /usr/local/bin/xray version"
  fi
  log "REALITY 凭据就绪（uuid ${REALITY_UUID:0:8}…，shortId ${REALITY_SID:0:8}…）"
}

write_xray_config() {
  local dest="" sni=""
  IFS=$'\t' read -r dest sni < <(reality_dest_and_sni) || true
  log "写入 Xray 配置（REALITY dest=$dest / SNI=$sni）……"
  if (( ! DRY_RUN )); then mkdir -p "${XRAY_CONF%/*}" 2>/dev/null || true; fi
  apply_file "$XRAY_CONF" 600 <<JSON
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": $REALITY_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$REALITY_UUID", "flow": "xtls-rprx-vision", "email": "reality" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "dest": "$dest",
          "serverNames": [ "$sni" ],
          "privateKey": "$REALITY_PRIV",
          "shortIds": [ "$REALITY_SID" ]
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
    }
  ],
  "outbounds": [ { "protocol": "freedom" } ]
}
JSON
}

write_xray_unit() {
  log "写入 Xray 服务单元……"
  apply_file /etc/systemd/system/xray-reality.service 644 <<UNIT
[Unit]
Description=Xray VLESS+Vision+REALITY (TCP $REALITY_PORT)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/xray run -config $XRAY_CONF
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT
}

enable_xray() {
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: systemctl daemon-reload && systemctl enable --now xray-reality"
    return 0
  fi
  systemctl daemon-reload
  systemctl enable xray-reality >/dev/null 2>&1 || true
  systemctl restart xray-reality
  # 443 可能仍被 nginx 旧 worker 短暂占用，systemd 会自动重启（RestartSec=3），最多等 15 秒
  local xst="" _n=0
  for _n in 1 2 3 4 5 6 7 8; do
    sleep 2
    xst="$(systemctl is-active xray-reality 2>/dev/null || true)"
    [[ "$xst" == active ]] && break
  done
  if [[ "$xst" != active ]]; then
    REALITY_FAIL=1
    warn "Xray 未成功启动（已等待 16 秒）：journalctl -u xray-reality -n 50 查看"
  else
    log "Xray 已运行（REALITY 监听 TCP $REALITY_PORT）"
  fi
}

reality_link() { # 拼接客户端 vless:// 链接
  local dest="" sni="" host=""
  IFS=$'\t' read -r dest sni < <(reality_dest_and_sni) || true
  host="${DOMAIN:-$(public_ip)}"
  printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&flow=xtls-rprx-vision#%s-REALITY' \
    "$REALITY_UUID" "$host" "$REALITY_PORT" "$sni" "$REALITY_PUB" "$REALITY_SID" "${NODE_NAME:-$sni}"
}

wait_dpkg_lock() { # 新装系统常见：unattended-upgrades 长时间占着 dpkg 锁
  local n=0
  pgrep -f unattended-upgrade >/dev/null 2>&1 || return 0
  log "检测到 unattended-upgrades 正在后台更新，等它释放 dpkg 锁（最多 3 分钟）……"
  for n in $(seq 1 18); do
    sleep 10
    pgrep -f unattended-upgrade >/dev/null 2>&1 || { log "unattended-upgrades 已结束，继续"; return 0; }
  done
  warn "它跑了 3 分钟还没结束，先停掉（不影响系统，timer 之后还会再跑）"
  systemctl stop unattended-upgrades >/dev/null 2>&1 || true
  for n in $(seq 1 12); do
    sleep 5
    pgrep -f unattended-upgrade >/dev/null 2>&1 || { log "已停止，继续"; return 0; }
  done
  warn "仍未停止；apt 可能因锁失败，可手动 systemctl stop unattended-upgrades 后重跑"
}

install_pkgs() {
  log "安装依赖（apt-get）……"
  (( DRY_RUN )) || wait_dpkg_lock
  local pkgs=(curl ca-certificates openssl certbot)
  (( REALITY )) && pkgs+=(unzip)
  [[ "$CERT_MODE" == "dns-cf" ]] && pkgs+=(python3-certbot-dns-cloudflare)
  if (( INSTALL_WEB )); then
    pkgs+=(nginx python3-certbot-nginx)
  fi
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: apt-get update -qq"
    log "[dry-run] 将要执行: apt-get install -y -qq ${pkgs[*]}"
  elif ! env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 update -qq; then
    die "apt-get update 失败。若本机发行版较老（如 Debian 11 / Ubuntu 20.04 等已 EOL 版本），官方源可能已清理旧包——请将软件源切换到 archive.debian.org（Debian）或 old-releases.ubuntu.com（Ubuntu）后重跑本脚本"
  elif ! env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 install -y -qq "${pkgs[@]}"; then
    die "依赖安装失败（详见上方 apt 输出）。常见两种情况：① 报 dpkg 锁被占用（unattended-upgrades 正在后台更新）——等几分钟重跑即可；② 报 404/包已被移除——多半是系统版本已 EOL，请改用 archive.debian.org / old-releases.ubuntu.com 源后重跑"
  fi
  if (( INSTALL_WEB == 0 )); then
    log "（未选伪装网页：证书将使用 certbot standalone 模式签发）"
  fi
}

install_hy2() {
  log "安装 Hysteria2（官方脚本 https://get.hy2.sh）……"
  local tmp="" unit=""
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: curl -fsSL https://get.hy2.sh/ -o $tmp && bash $tmp"
  else
    tmp="$(mktemp /tmp/hy2-install.XXXXXX.sh)"
    # shellcheck disable=SC2064
    trap "rm -f '$tmp'" RETURN
    curl -fsSL --proto '=https' --tlsv1.2 https://get.hy2.sh/ -o "$tmp"
    [[ -s "$tmp" ]] || die "Hysteria2 安装脚本下载失败（内容为空）"
    bash "$tmp"
    rm -f "$tmp"
    unit="$(systemctl list-unit-files 'hysteria*' --no-legend 2>/dev/null | awk '{print $1}' | head -1 || true)"
    if [[ -n "$unit" ]]; then HY2_UNIT="$unit"; fi
  fi
  log "Hysteria2 服务单元: $HY2_UNIT"
}

write_cert_hook() {
  local hook="/usr/local/bin/hysteria2-cert-hook.sh"
  log "写入证书同步钩子（续期后自动同步给 Hysteria2 并重启服务）……"
  apply_file "$hook" 750 <<EOF
#!/usr/bin/env bash
# certbot deploy hook — 由 $SCRIPT_NAME 生成（域名: $DOMAIN）
set -euo pipefail
OWN="hysteria"; id -u hysteria >/dev/null 2>&1 || OWN="root"
DIR="/etc/hysteria/certs"
install -d -m 750 -o "\$OWN" -g "\$OWN" "\$DIR"
for f in fullchain.pem privkey.pem; do
  install -m 640 -o "\$OWN" -g "\$OWN" "/etc/letsencrypt/live/$DOMAIN/\$f" "\$DIR/\$f"
done
if systemctl list-unit-files "$HY2_UNIT" --no-legend 2>/dev/null | grep -q .; then
  systemctl restart $HY2_UNIT || true
fi
# REALITY 模式下 nginx(本机 8443) 也持有该证书，签发/续期后必须重载才会用新证书
if systemctl is-active --quiet nginx; then nginx -s reload || true; fi
EOF
}

write_placeholder_site() {
  log "创建自备网页目录: $MASQ_DIR（放入你的网页后无需改 Nginx）"
  run install -d -m 755 "$MASQ_DIR"
  if [[ -e "$MASQ_DIR/index.html" ]]; then
    log "已存在 $MASQ_DIR/index.html，保留不动（如需重置请先移走该文件）"
    return 0
  fi
  apply_file "$MASQ_DIR/index.html" 644 <<'EOF'
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Welcome</title>
  <style>
    body { margin: 0; display: grid; place-items: center; min-height: 100vh;
           font-family: system-ui, sans-serif; background: #f6f7f9; color: #333; }
    .card { text-align: center; padding: 2rem; }
    .dot { width: .6rem; height: .6rem; border-radius: 50%; background: #34c759;
           display: inline-block; margin-right: .5rem; }
  </style>
</head>
<body>
  <div class="card">
    <h1>站点已就绪</h1>
    <p><span class="dot"></span>The site is up.</p>
    <p>把 /var/www/masq/index.html 换成你自己的页面即可。</p>
  </div>
</body>
</html>
EOF
}


nginx_content_block() { # 输出站点内容片段（http/tls 两种 vhost 复用）
  # shellcheck disable=SC2016  # 这里的 $proxy_host/$remote_addr 是 nginx 变量，故意不展开
  if [[ "$MASK_MODE" == "proxy" ]]; then
    printf '    location / {\n        proxy_pass %s;\n        proxy_set_header Host $proxy_host;\n        proxy_set_header X-Real-IP $remote_addr;\n        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n' "$MASK_URL"
    [[ "$MASK_URL" == https://* ]] && printf '        proxy_ssl_server_name on;\n'
    printf '    }\n'
  else
    printf '    root %s;\n    index index.html;\n\n    location / {\n        try_files $uri $uri/ =404;\n    }\n' "$MASQ_DIR"
  fi
}

nginx_reload() {
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: nginx -t && systemctl reload/enable nginx"
    return 0
  fi
  if ! nginx -t >/dev/null 2>&1; then
    local bak=""
    local f=""
    for f in /etc/nginx/sites-available/"$DOMAIN".bak.*; do
      [[ -e "$f" ]] || continue
      if [[ -z "$bak" || "$f" -nt "$bak" ]]; then bak="$f"; fi
    done
    if [[ -n "$bak" ]]; then
      warn "Nginx 配置校验失败，回滚到 $bak"
      install -m 644 -- "$bak" "/etc/nginx/sites-available/$DOMAIN" 2>/dev/null || true
      nginx -t >/dev/null 2>&1 && nginx -s reload >/dev/null 2>&1 || true
    fi
    die "Nginx 配置校验失败（nginx -t）：已尝试回滚，请检查 nginx -t 输出后重跑"
  fi
  if systemctl is-active --quiet nginx; then
    systemctl reload nginx
    log "Nginx 已重载"
  else
    systemctl enable --now nginx
    log "Nginx 已启动并设为开机自启"
  fi
}

write_vhost_reality_bootstrap() { # REALITY 前置：80 只服务 ACME + 跳转
  log "配置 Nginx（REALITY 前置阶段：80 仅 ACME/跳转）……"
  (( DRY_RUN )) || mkdir -p "$ACME_ROOT" 2>/dev/null || true
  apply_file "/etc/nginx/sites-available/$DOMAIN" 644 <<EOF
# 由 $SCRIPT_NAME 生成（$DOMAIN）— REALITY 前置阶段
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location /.well-known/acme-challenge/ { root $ACME_ROOT; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
  run ln -sfn "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
  nginx_reload
}

write_vhost_reality_tls() { # REALITY 回落站点：nginx 只监听本机 8443
  local content=""
  content="$(nginx_content_block)"
  log "配置 Nginx（REALITY 回落站点：127.0.0.1:$NGX_TLS_PORT TLS）……"
  apply_file "/etc/nginx/sites-available/$DOMAIN" 644 <<EOF
# 由 $SCRIPT_NAME 生成（$DOMAIN）— REALITY 回落站点（Xray 443 → 本机 $NGX_TLS_PORT）
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location /.well-known/acme-challenge/ { root $ACME_ROOT; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 127.0.0.1:$NGX_TLS_PORT ssl;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

$content
}
EOF
  run ln -sfn "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
  nginx_reload
}

write_nginx_site() {
  log "配置 Nginx 站点（$DOMAIN）……"
  local ssl_directive=""
  if [[ "$MASK_MODE" == "proxy" ]]; then
    if [[ "$MASK_URL" == https://* ]]; then ssl_directive="proxy_ssl_server_name on;"; fi
    apply_file "/etc/nginx/sites-available/$DOMAIN" 644 <<EOF
# 由 $SCRIPT_NAME 生成（$DOMAIN）— 转发模式
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location / {
        proxy_pass $MASK_URL;
        proxy_set_header Host \$proxy_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        $ssl_directive
    }
}
EOF
  else
    apply_file "/etc/nginx/sites-available/$DOMAIN" 644 <<EOF
# 由 $SCRIPT_NAME 生成（$DOMAIN）— 自备文件模式
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    root $MASQ_DIR;
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  fi
  run ln -sfn "/etc/nginx/sites-available/$DOMAIN" "/etc/nginx/sites-enabled/$DOMAIN"
  run nginx -t
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: systemctl reload/enable nginx"
  elif systemctl is-active --quiet nginx; then
    systemctl reload nginx
    log "Nginx 已重载"
  else
    systemctl enable --now nginx
    log "Nginx 已启动并设为开机自启"
  fi
}

issue_cert() {
  log "签发 SSL 证书（Let's Encrypt / certbot）……"
  local args=(--non-interactive --agree-tos --no-eff-email)
  if [[ -n "$EMAIL" ]]; then args+=(--email "$EMAIL"); else args+=(--register-unsafely-without-email); fi
  if (( INSTALL_HY2 )); then args+=(--deploy-hook "/usr/local/bin/hysteria2-cert-hook.sh"); fi

  if [[ "$CERT_MODE" = "dns-cf" ]]; then
    if (( DRY_RUN )); then
      log "[dry-run] 将用 DNS-01（Cloudflare）签发 $DOMAIN（凭据 $CF_CRED，无需 80 端口）"
    else
      if [[ ! -s "$CF_CRED" ]]; then
        local tok="" oldmask=""
        echo
        echo "  需要一个 Cloudflare API Token：My Profile → API Tokens → Create Token"
        echo "  权限：Zone → DNS → Edit，Zone Resources 选择包含该域名的账户/区域"
        read -r -s -p "  粘贴 Token（输入不回显）: " tok || die "输入被中断"
        echo
        [[ -n "$tok" ]] || die "Token 为空，已取消"
        oldmask="$(umask)"; umask 077
        mkdir -p /etc/letsencrypt
        printf 'dns_cloudflare_api_token=%s\n' "$tok" > "$CF_CRED"
        umask "$oldmask"
        chmod 600 "$CF_CRED"
        unset tok
        log "已保存 Cloudflare 凭据: $CF_CRED（600）"
      fi
      run certbot certonly --dns-cloudflare --dns-cloudflare-credentials "$CF_CRED" \
        --dns-cloudflare-propagation-seconds 30 -d "$DOMAIN" "${args[@]}" \
        || die "DNS-01 签发失败：确认 Token 有该域名的 Zone.DNS:Edit 权限、该域名确实在同一 Cloudflare 账号下、且 NS 已托管到 Cloudflare"
    fi
  elif (( ! INSTALL_WEB && ! INSTALL_HY2 )); then
    log "仅部署 REALITY：它借用目标站点的证书，无需为本机域名签发证书，跳过 certbot"
    CERT_OK=0
    return 0
  elif (( INSTALL_WEB )); then
    if (( REALITY )); then
      (( DRY_RUN )) || mkdir -p "$ACME_ROOT" 2>/dev/null || true
      if (( ! DRY_RUN )) && command -v curl >/dev/null 2>&1; then
        # 本机自检：80 是否真能把挑战文件吐出来（监听地址/本地拦截能提前暴露）
        local probe=".ni-probe-$$" probe_ok=0
        mkdir -p "$ACME_ROOT/.well-known/acme-challenge" 2>/dev/null || true
        printf 'ok' > "$ACME_ROOT/.well-known/acme-challenge/$probe" 2>/dev/null || true
        local probe_body="" _t=0
        for _t in 1 2 3 4 5 6; do
          probe_body="$(curl -fsS --max-time 5 -H "Host: $DOMAIN" "http://127.0.0.1/.well-known/acme-challenge/$probe" 2>/dev/null || true)"
          [[ "$probe_body" == "ok" ]] && { probe_ok=1; break; }
          sleep 1
        done
        rm -f "$ACME_ROOT/.well-known/acme-challenge/$probe" 2>/dev/null || true
        if (( probe_ok )); then
          log "本机 ACME 自检通过：80 端口能返回挑战文件"
        else
          warn "本机 ACME 自检失败：127.0.0.1:80 没有返回挑战文件，签发大概率失败（检查 nginx 是否监听 0.0.0.0:80、是否有别的服务占用 80）"
        fi
      fi
      run certbot certonly --webroot -w "$ACME_ROOT" -d "$DOMAIN" "${args[@]}" \
        || die "证书签发失败（webroot）。按顺序排查：① 云厂商安全组/防火墙放行 80/tcp；② 服务器内 ufw/iptables 放行 80；③ DNS A 记录指向本机公网 IP；④ 域名前有 Cloudflare 等 CDN/隧道时 HTTP-01 必被挡（LE 只会看到 CDN 的 IP 或直接 403），需改用 DNS-01 或临时关闭代理。修好后重跑本脚本"
      if (( ! DRY_RUN )) && [[ -f "/etc/letsencrypt/renewal/$DOMAIN.conf" ]] \
         && grep -qE '^authenticator = nginx' "/etc/letsencrypt/renewal/$DOMAIN.conf"; then
        log "续期方式的 authenticator 仍是 nginx，改为 webroot（需重签一次以写入续期配置）……"
        run certbot certonly --webroot -w "$ACME_ROOT" -d "$DOMAIN" --force-renewal "${args[@]}" \
          || warn "webroot 重签失败：续期仍走 nginx，请手动执行 certbot renew --dry-run 检查"
      fi
    else
      run certbot --nginx -d "$DOMAIN" --redirect "${args[@]}" \
        || die "证书签发失败。按顺序排查：① 云安全组/防火墙是否放行 80/tcp；② 域名是否已解析到本机公网 IP；③ 域名前有 CDN/Cloudflare 时 LE 无法回源（HTTP-01 只能直连源站），请关掉代理或改用 DNS-01。已装好的部分保留，修好后重跑本脚本"
    fi
  else
    run certbot certonly --standalone -d "$DOMAIN" "${args[@]}" \
      || die "证书签发失败（常见原因：DNS 未解析到本机 / 80 端口不通）。修复后重跑本脚本即可"
  fi

  if (( DRY_RUN )); then
    log "[dry-run] 将要检查并启用自动续期（certbot.timer / cron）"
  elif [[ "$(systemctl list-unit-files certbot.timer --no-legend 2>/dev/null || true)" == *certbot.timer* ]]; then
    systemctl enable --now certbot.timer
    log "自动续期 OK: certbot.timer 已启用"
  elif [[ -f /etc/cron.d/certbot ]]; then
    log "自动续期 OK: /etc/cron.d/certbot（cron）"
  else
    warn "未发现自动续期机制；请自行添加 cron: certbot renew（建议先 --dry-run 试跑）"
  fi

  if (( DRY_RUN )); then
    CERT_OK=1
  elif [[ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]]; then
    CERT_OK=1
    log "证书就位: /etc/letsencrypt/live/$DOMAIN/"
    # 证书未临期时 certbot 不会触发 deploy-hook，这里补一次同步，避免 hy2 拿不到证书
    if (( INSTALL_HY2 )) && [[ ! -f /etc/hysteria/certs/fullchain.pem ]]; then
      log "同步证书到 /etc/hysteria/certs/（本次未触发 certbot hook）……"
      bash /usr/local/bin/hysteria2-cert-hook.sh || warn "证书同步钩子执行失败，Hysteria2 可能无法启动"
    fi
  else
    CERT_OK=0
    warn "证书未就位：先修复证书问题（多半是 DNS/80 端口），Hysteria2 暂不启动"
  fi
}

write_hy2_config() {
  log "生成 Hysteria2 服务端配置……"
  local masq_block=""
  if [[ "$MASK_MODE" == "proxy" ]]; then
    masq_block="masquerade:
  type: proxy
  proxy:
    url: $MASK_URL
    rewriteHost: true"
  else
    masq_block="masquerade:
  type: file
  file:
    dir: $MASQ_DIR"
  fi
  apply_file /etc/hysteria/config.yaml 600 <<EOF
# Hysteria2 服务端配置 — 由 $SCRIPT_NAME 生成（$(date '+%F %T')）
listen: :$HY_PORT

tls:
  cert: /etc/hysteria/certs/fullchain.pem
  key: /etc/hysteria/certs/privkey.pem

auth:
  type: password
  password: $HY_PASSWORD

$masq_block

# 以下为官方文档中的 QUIC 调优参数，如有兼容问题可整段删除
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 60s
  keepAlivePeriod: 10s
EOF
  if (( ! DRY_RUN )); then
    # 配置含明文密码：只让运行该服务的用户可读（服务非 root 时尤其重要）
    local svc_user="" svc_group=""
    svc_user="$(systemctl show "$HY2_UNIT" -p User --value 2>/dev/null || true)"
    [[ -z "$svc_user" ]] && svc_user="hysteria"
    if id -u "$svc_user" >/dev/null 2>&1; then
      svc_group="$(id -gn "$svc_user" 2>/dev/null || echo "$svc_user")"
      chown "$svc_user:$svc_group" /etc/hysteria/config.yaml 2>/dev/null || true
    fi
  fi
}

enable_hy2() {
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: systemctl enable/restart $HY2_UNIT"
    return 0
  fi
  systemctl enable "$HY2_UNIT" >/dev/null 2>&1 || true
  if [[ ! -f /etc/hysteria/certs/fullchain.pem || ! -f /etc/hysteria/certs/privkey.pem ]]; then
    HY2_START_FAIL=1
    warn "证书未同步到 /etc/hysteria/certs/：Hysteria2 不会启动。先执行 bash /usr/local/bin/hysteria2-cert-hook.sh 再 systemctl restart $HY2_UNIT"
    return 0
  fi
  if (( CERT_OK )); then
    if systemctl restart "$HY2_UNIT"; then
      sleep 2
      if systemctl is-active --quiet "$HY2_UNIT"; then
        log "Hysteria2 运行中 OK（日志: journalctl -u $HY2_UNIT）"
      else
        HY2_START_FAIL=1
        warn "Hysteria2 未处于运行状态，请查看: journalctl -u $HY2_UNIT -n 50"
      fi
    else
      HY2_START_FAIL=1
      warn "Hysteria2 启动失败，请查看: journalctl -u $HY2_UNIT -n 50"
    fi
  else
    warn "证书未就绪，已安装但暂不启动；修复后执行: systemctl start $HY2_UNIT"
  fi
}

# ---------- 输出汇总 ----------

write_clash_config() { # 生成 mihomo(Clash.Meta) 客户端配置
  local out="/root/mihomo.yaml"
  local server="$DOMAIN" hy_name="" rx_name="" dest="" sni=""
  local have_hy2=0 have_rx=0 pass="" priv=""
  IFS=$'\t' read -r dest sni < <(reality_dest_and_sni) || true
  [[ -f /etc/hysteria/config.yaml ]] && have_hy2=1
  [[ -f "$XRAY_CONF" ]] && have_rx=1
  (( INSTALL_HY2 )) && have_hy2=1
  (( REALITY )) && have_rx=1
  (( have_hy2 || have_rx )) || return 0
  # 未在本次安装的组件，从现有配置补齐凭据
  if (( have_hy2 )) && [[ -z "$HY_PASSWORD" ]]; then HY_PASSWORD="$(config_password)"; fi
  if (( have_rx )) && [[ -z "$REALITY_PUB" ]]; then
    priv="$(sed -n 's/.*"privateKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" 2>/dev/null | head -1)"
    [[ -n "$priv" ]] && REALITY_PUB="$(/usr/local/bin/xray x25519 -i "$priv" 2>/dev/null | awk '/PublicKey|Password/{print $NF; exit}' || true)"
    [[ -z "$REALITY_UUID" ]] && REALITY_UUID="$(sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" 2>/dev/null | head -1)"
    [[ -z "$REALITY_SID" ]] && REALITY_SID="$(sed -n 's/.*"shortIds"[[:space:]]*:[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" 2>/dev/null | head -1)"
    [[ -z "$sni" ]] && sni="$(sed -n 's/.*"serverNames"[[:space:]]*:[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' "$XRAY_CONF" 2>/dev/null | head -1)"
  fi
  hy_name="${NODE_NAME:-$DOMAIN}-HY2"
  rx_name="${NODE_NAME:-$DOMAIN}-REALITY"
  log "生成 Clash/Mihomo 客户端配置: $out ……"
  {
    printf '# 由 %s 生成（%s）— 适用于 Mihomo / Clash.Meta\n' "$SCRIPT_NAME" "$(date '+%F %T')"
    printf '# 需要 mihomo 内核（Clash 原版不支持 hysteria2/vless-reality）\n'
    if (( have_rx )); then
      printf '# 说明：服务端 Xray 固定 %s（26.x 的 PQ REALITY 与部分 mihomo 版本不兼容）\n' "$XRAY_VERSION"
      printf '#       本配置的 REALITY 节点已用 mihomo 1.19.36 / sing-box 1.14 / Xray 26 客户端实测可用。\n'
    fi
    printf 'mixed-port: 7890\nallow-lan: false\nmode: rule\nlog-level: info\nipv6: true\n\n'
    printf 'proxies:\n'
    if (( have_hy2 )); then
      printf '  - name: "%s"\n' "$hy_name"
      printf '    type: hysteria2\n'
      printf '    server: %s\n' "$server"
      printf '    port: %s\n' "$HY_PORT"
      printf '    password: "%s"\n' "$HY_PASSWORD"
      printf '    sni: %s\n' "$DOMAIN"
      printf '    skip-cert-verify: false\n'
      printf '    alpn: [h3]\n'
    fi
    if (( have_rx )); then
      printf '  - name: "%s"\n' "$rx_name"
      printf '    type: vless\n'
      printf '    server: %s\n' "$server"
      printf '    port: %s\n' "$REALITY_PORT"
      printf '    uuid: "%s"\n' "$REALITY_UUID"
      printf '    network: tcp\n'
      printf '    udp: true\n'
      printf '    tls: true\n'
      printf '    flow: xtls-rprx-vision\n'
      printf '    servername: %s\n' "$sni"
      printf '    client-fingerprint: chrome\n'
      printf '    reality-opts:\n'
      printf '      public-key: "%s"\n' "$REALITY_PUB"
      printf '      short-id: "%s"\n' "$REALITY_SID"
    fi
    printf '\nproxy-groups:\n  - name: "PROXY"\n    type: select\n    proxies:\n'
    (( have_hy2 )) && printf '      - "%s"\n' "$hy_name"
    (( have_rx )) && printf '      - "%s"\n' "$rx_name"
    printf '      - DIRECT\n\n'
    printf 'rules:\n'
    printf '  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve\n'
    printf '  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve\n'
    printf '  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve\n'
    printf '  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve\n'
    printf '  - MATCH,PROXY\n'
  } | apply_file "$out" 600
}

print_summary() {
  local link="" client=""
  link="hysteria2://$HY_PASSWORD@$DOMAIN:$HY_PORT/?sni=$DOMAIN#${NODE_NAME:-$DOMAIN}-HY2"
  client="server: $DOMAIN:$HY_PORT
auth: $HY_PASSWORD
tls:
  sni: $DOMAIN"

  if (( INSTALL_HY2 )); then
    echo
    echo "${C_BOLD}========== Hysteria2 配置（请妥善保存）==========${C_END}"
    echo
    echo "${C_BOLD}[服务端] /etc/hysteria/config.yaml${C_END}"
    if (( DRY_RUN )); then
      echo "（dry-run：未实际写入文件）"
    else
      awk '/^[[:space:]]*password:/{sub(/password:[^\n]*/, "password: ***（已脱敏）")}1' /etc/hysteria/config.yaml
    fi
    if (( DRY_RUN )); then
      echo
      echo "（dry-run：正式执行时会生成随机密码与客户端分享链接）"
    else
      echo
      echo "${C_BOLD}[客户端] 分享链接${C_END}"
      echo "  $link"
      echo
      echo "${C_BOLD}[客户端] YAML${C_END}"
      printf '%s\n' "$client" | sed 's/^/  /'
      echo
      printf '%s\n' "$client" | apply_file /root/hysteria2-client.yaml 600
      {
        echo "生成时间: $(date '+%F %T')"
        echo "域名: $DOMAIN    端口: $HY_PORT/UDP"
        echo "服务端配置: /etc/hysteria/config.yaml"
        echo "证书目录: /etc/hysteria/certs/（由 certbot 续期钩子自动同步）"
        echo "客户端链接: $link"
      } | apply_file /root/hysteria2-info.txt 600
    fi
  fi

  echo
  echo "${C_BOLD}========== 收尾与提醒 ==========${C_END}"
  if (( INSTALL_WEB )); then
    echo "  - 伪装网页: https://$DOMAIN（http 自动跳转 https）"
    if [[ "$MASK_MODE" == "file" ]]; then
      echo "    · 把你的网页放进 $MASQ_DIR（替换 index.html），无需改配置"
    else
      echo "    · 当前为转发模式: $MASK_URL"
    fi
  fi
  if (( INSTALL_HY2 )); then
    echo "  - 客户端: 用上面的 hysteria2:// 链接导入支持 Hysteria2 的客户端（SNI=$DOMAIN）"
    echo "  - 安全组: 记得在云厂商放行 $HY_PORT/UDP（TCP 80/443 供网页与证书）"
  fi
  echo "  - 证书续期已自动化；可随时演练: certbot renew --dry-run"
  echo "  - 本脚本可重复运行；被覆盖的配置都会先备份为 *.bak.<时间戳>"
  if (( REALITY )); then
    echo "  - REALITY(备用): VLESS+Vision 走 TCP $REALITY_PORT，nginx 在本机 $NGX_TLS_PORT 承接伪装"
    if (( DRY_RUN )); then
      echo "    （dry-run：正式执行时生成 vless:// 客户端链接）"
    elif [[ -n "$REALITY_PUB" ]]; then
      echo "    $(reality_link)"
    fi
  fi
  if (( INSTALL_HY2 || REALITY )); then
    echo "  - Clash/Mihomo 客户端: /root/mihomo.yaml（mixed-port 7890，需 mihomo 内核）"
  fi
  echo "  - 随时查看节点状态: bash $SCRIPT_NAME --check（只读；退出码 0=健康/1=未安装/2=异常）"
  echo
}

# ---------- 主流程 ----------
main() {
  while (($#)); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --yes|-y)  ASSUME_YES=1 ;;
      --redeploy) REDEPLOY_OK=1 ;;
      --optimize) NET_TUNE=1 ;;
      --no-optimize) NET_TUNE=0; NET_TUNE_LOCK=1 ;;
      --reality) REALITY=1 ;;
      --no-reality) REALITY=0; REALITY_LOCK=1 ;;
      --check|--status) CHECK_ONLY=1 ;;
      --show-secret) SHOW_SECRET=1 ;;
      --dns-cf) CERT_MODE="dns-cf" ;;
      --help|-h) usage; exit 0 ;;
      *) die "未知参数: $1（用 --help 查看用法）" ;;
    esac
    shift
  done

  if (( CHECK_ONLY )); then
    run_check
  fi

  echo "${C_BOLD}节点服务器初始化 — Hysteria2 + 伪装网页 + 自动 SSL${C_END}  (v$SCRIPT_VERSION)"
  echo "（--check 查看节点状态；--dry-run 预览改动；--help 查看帮助）"
  check_bash
  require_root
  check_os
  net_check

  # 已部署：先展示现状，再问是否重新部署（默认保持现状、直接退出）
  if (( DRY_RUN == 0 )) && is_deployed; then
    show_current_state || true
    if (( ASSUME_YES )) && (( REDEPLOY_OK == 0 )); then
      log "检测到本机已有部署：--yes 不会自动覆盖现有部署"
      log "确认要重新部署请显式加 --redeploy：bash $SCRIPT_NAME --redeploy --yes"
      exit 1
    fi
    if (( ASSUME_YES == 0 )); then
      echo
      if ! confirm "本机已部署。是否重新部署？（覆盖现有配置，旧文件均先备份为 *.bak）" n; then
        log "已保持现状，未做任何修改。"
        exit 0
      fi
    fi
  fi

  ask_menu
  if (( REALITY )) && (( INSTALL_WEB == 0 )) && (( INSTALL_HY2 == 0 )); then
    local ss443=""
    ss443="$(ss -ltnH 'sport = :443' 2>/dev/null || true)"
    if [[ -n "$ss443" && "$(systemctl is-active xray-reality 2>/dev/null || true)" != active ]]; then
      die "443/TCP 已被其它服务占用，REALITY 无法监听。请把「2) 伪装网页」一起选上（这样 nginx 会退到本机 $NGX_TLS_PORT，443 让给 REALITY）"
    fi
  fi
  if (( INSTALL_WEB )); then
    ask_masq
  elif (( INSTALL_HY2 )); then
    MASK_MODE="proxy"
    MASK_URL="https://www.bing.com/"
    log "未选伪装网页：Hysteria2 伪装回退暂指向 $MASK_URL（可稍后编辑 /etc/hysteria/config.yaml）"
  fi
  ask_domain
  ask_node_name
  ask_email
  if (( INSTALL_HY2 )); then ask_port; fi

  dns_check
  port_checks
  show_plan

  if ! confirm "是否按以上计划开始执行？" y; then
    die "已取消，未做任何更改"
  fi
  state_arm

  if (( INSTALL_HY2 )); then
    HY_PASSWORD="$(config_password)"
    if [[ -n "$HY_PASSWORD" ]]; then
      log "检测到已有 Hysteria2 配置：沿用原 auth 密码（重跑不会使你已发出的客户端链接失效）"
    else
      HY_PASSWORD="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-24)"
    fi
  fi

  install_pkgs
  if (( NET_TUNE )); then apply_net_tuning; fi
  if (( INSTALL_HY2 )); then
    install_hy2
  fi
  if (( INSTALL_HY2 || REALITY )); then
    write_cert_hook
  fi
  if (( REALITY == 0 )) && [[ "$(systemctl is-active xray-reality 2>/dev/null || true)" == active ]]; then
    if (( DRY_RUN )); then
      log "[dry-run] 将要执行: systemctl disable --now xray-reality（本次未启用 REALITY，释放 443 给 nginx）"
    else
      log "本次未启用 REALITY：停止并禁用 xray-reality，把 TCP 443 还给 nginx"
      systemctl disable --now xray-reality >/dev/null 2>&1 || true
    fi
  fi
  if (( REALITY )); then
    install_xray
    gen_reality_keys
    # 升级场景：旧 Xray 可能占着 nginx 要用的本地端口，先停掉，稍后按新拓扑重启
    if [[ "$(systemctl is-active xray-reality 2>/dev/null || true)" == active ]]; then
      if (( DRY_RUN )); then
        log "[dry-run] 将要执行: systemctl stop xray-reality（释放端口）"
      else
        log "停止现有 Xray 以释放端口（稍后按新拓扑重启）"
        systemctl stop xray-reality || true
        XRAY_WAS_STOPPED=1
      fi
    fi
  fi
  if (( INSTALL_WEB )); then
    if [[ "$MASK_MODE" == "file" ]]; then write_placeholder_site; fi
    if (( REALITY )); then write_vhost_reality_bootstrap; else write_nginx_site; fi
  fi
  issue_cert
  if (( REALITY )) && (( INSTALL_WEB )); then
    write_vhost_reality_tls
  fi
  if (( REALITY )); then
    write_xray_unit
    write_xray_config
    enable_xray
  fi
  if (( INSTALL_HY2 )); then
    write_hy2_config
    enable_hy2
  fi
  write_clash_config
  print_summary
  if (( REALITY_FAIL )); then
    die "Xray（REALITY）未成功运行：journalctl -u xray-reality -n 50 查看；修复后重跑本脚本"
  fi
  if (( HY2_START_FAIL )); then
    die "有需要人工处理的问题：Hysteria2 未成功运行（见上方 WARN 及 journalctl 输出）"
  fi
  log "全部完成"
  if (( DRY_RUN == 0 )); then
    local rc=0
    post_run_status || rc=$?
    if (( rc != 0 )); then
      log "ERROR: 收尾状态检测未通过（exit $rc），见上方 ✗ 项"
      exit "$rc"
    fi
  fi
}

post_run_status() { # 收尾后：检测现有服务并列出（复用 --check，不重复实现）
  local rc=0
  state_write success 0 || true   # 先落本次结果，使下方「上次执行」显示的就是本次
  show_current_state || rc=$?
  return "$rc"
}

main "$@"
#!/usr/bin/env bash
#
# NAME:  node-init.sh — 节点服务器初始化（Hysteria2 + 伪装网页 + 自动 SSL）
# USAGE: ./node-init.sh [--dry-run] [--yes] [--check] [--help]
# NOTE:  目标系统：Debian / Ubuntu（需 root、需 systemd）。
#        交互式选择：Hysteria2 / 伪装网页（转发链接 或 自备文件）；
#        输入域名后自动签发并续期 Let's Encrypt 证书（HTTP-01）；
#        结束后输出 Hysteria2 服务端配置 + 客户端分享链接。
#        安全声明：不改防火墙、不动 SSH；覆盖前均备份为 *.bak.<时间戳>。
# VERSION: 0.2.3 · 作者：脚本编写1号
# 0.1.1 变更：修复 masquerade.file 键名（root→dir）；重跑沿用原 auth 密码；apt 失败给出 EOL 提示；Hysteria2 启动失败改为非零退出
# 0.2.0 变更：新增只读状态检查 --check（安装痕迹/组件/服务/端口/证书/配置摘要/上次执行；退出码 0=健康 1=未安装 2=异常）；执行前列出「已安装检测 + 将改动/保持不变」；新增状态文件 /var/lib/node-init/state.json（dry-run 与 --check 不写）；非 root/无 systemd/无 ss 自动降级
# 0.2.1 变更：执行结束后自动做一次状态检查并输出「当前状态」（服务/端口/证书/配置），异常则非零退出——即「跑脚本 → 检测现有服务 → 列出来」
# 0.2.2 变更：正式执行前若检测到本机已有部署，必须先确认「是否重新部署」（默认 N，拒绝则零改动退出）
# 0.2.3 变更：裸跑时先检测并打印现状，再问是否重新部署（默认保持现状退出）；空选择提示改用 --check
#
set -euo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
SCRIPT_VERSION="0.2.3"
readonly SCRIPT_VERSION
MASQ_DIR="/var/www/masq"
readonly MASQ_DIR

# ---------- 全局开关与输入 ----------
DRY_RUN=0
ASSUME_YES=0
INSTALL_HY2=0
INSTALL_WEB=0
MASK_MODE=""          # proxy=转发链接 / file=自备文件
MASK_URL=""
DOMAIN=""
EMAIL=""
HY_PORT="443"
HY_PASSWORD=""
HY2_UNIT="hysteria-server.service"
CERT_OK=0
HY2_START_FAIL=0
CHECK_ONLY=0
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
  --check     只读状态检查（别名 --status）：不写任何文件、无需 root，适合 cron/监控；
              报告安装痕迹、组件版本、服务状态、端口监听、证书有效期、配置摘要（密码脱敏）、
              上次执行结果。退出码：0=已安装且健康  1=未安装  2=已安装但存在异常
  --help, -h  显示本帮助

说明:
  在 Debian/Ubuntu 节点上交互式安装以下项目（可多选）:
    1) Hysteria2    — 节点代理服务（官方脚本安装，systemd 常驻）
    2) 伪装网页     — Nginx 站点（转发到现成网站 或 自备静态文件）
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
    bak="${dest}.bak.$(date +%F-%H%M%S)"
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
  if (( INSTALL_WEB )) && tcp_in_use 80; then
    warn "80/TCP 已被占用：若非 Nginx 在监听，证书签发可能失败"
  fi
  if (( INSTALL_WEB )) && tcp_in_use 443; then
    warn "443/TCP 已被占用：若非 Nginx 在监听，请先处理"
  fi
  if (( INSTALL_WEB == 0 )) && tcp_in_use 80; then
    warn "80/TCP 已被占用：standalone 模式证书签发可能失败"
  fi
  if (( INSTALL_HY2 )) && udp_in_use "$HY_PORT"; then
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
    printf '  "masq_mode": "%s"\n' "$mode"
    printf '}\n'
  } >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
  mv -f "$tmp" "$STATE_FILE" 2>/dev/null || true
  return 0
}

on_exit() { # 退出时记录执行结果（--check / --dry-run 不适用）
  local rc=$?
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

run_check() { # --check：只读状态报告；退出码 0=健康 1=未安装 2=异常
  local installed=0 issues=0 sysd=0
  local u="" st="" en="" hy2_st="" ngx_st="" cb_st=""
  local dom="" mode="" target="" pass="" masked=""
  local hp="" u443="" t443="" t80=""
  local end="" end_ts="" now_ts="" days=""
  local res="" at="" ver="" iat="" ec=""

  if command -v systemctl >/dev/null 2>&1; then sysd=1; fi

  echo "════════════ $SCRIPT_NAME 状态检查（只读模式，不写任何文件）════════════"
  echo "脚本版本: $SCRIPT_VERSION    时间: $(date '+%F %T')"

  echo
  echo "[安装痕迹]"
  if [[ -f /etc/hysteria/config.yaml ]]; then
    echo "  ✓ /etc/hysteria/config.yaml（Hysteria2 配置）"; installed=1
  else
    echo "  ✗ /etc/hysteria/config.yaml 不存在"
  fi
  if [[ -f /usr/local/bin/hysteria ]]; then
    echo "  ✓ /usr/local/bin/hysteria（二进制）"; installed=1
  else
    echo "  ✗ /usr/local/bin/hysteria 不存在"
  fi
  if (( sysd )); then
    if [[ "$(systemctl list-unit-files 'hysteria*' --no-legend 2>/dev/null || true)" == *hysteria* ]]; then
      echo "  ✓ $HY2_UNIT（systemd unit）"; installed=1
    else
      echo "  ✗ $HY2_UNIT 未注册"
    fi
  else
    echo "  - systemd 不可用，跳过服务单元检测"
  fi
  if [[ -f "$STATE_FILE" ]]; then
    echo "  ✓ $STATE_FILE（上次执行记录）"; installed=1
  else
    echo "  ✗ $STATE_FILE（状态文件，尚未产生）"
  fi
  dom="$(detect_domain)"
  if [[ -n "$dom" ]]; then
    if [[ -e "/etc/letsencrypt/live/$dom" ]]; then
      echo "  ✓ /etc/letsencrypt/live/$dom（证书目录）"; installed=1
    else
      echo "  ✗ /etc/letsencrypt/live/$dom 不存在"
    fi
    if [[ -e "/etc/nginx/sites-available/$dom" ]]; then
      echo "  ✓ /etc/nginx/sites-available/$dom（Nginx 站点）"; installed=1
    else
      echo "  ✗ /etc/nginx/sites-available/$dom 不存在"
    fi
  else
    echo "  - 未发现域名痕迹（证书 / 站点 / 状态文件均无）"
  fi
  if [[ -d "$MASQ_DIR" ]]; then
    echo "  ✓ $MASQ_DIR（自备文件目录）"
  else
    echo "  - $MASQ_DIR 不存在（未使用 file 模式）"
  fi

  echo
  echo "[组件]"
  if command -v hysteria >/dev/null 2>&1; then
    u="$(hysteria version 2>&1 | awk '/^[[:space:]]*[Vv]ersion:/{print $2; exit}' || true)"
    echo "  hysteria: ${u:-已安装（版本行解析失败）}"
  elif [[ -x /usr/local/bin/hysteria ]]; then
    u="$(/usr/local/bin/hysteria version 2>&1 | awk '/^[[:space:]]*[Vv]ersion:/{print $2; exit}' || true)"
    echo "  hysteria: ${u:-已安装（版本行解析失败）}"
  else
    echo "  hysteria: 未安装"
  fi
  if command -v nginx >/dev/null 2>&1; then
    u="$(nginx -v 2>&1 || true)"
    echo "  nginx: ${u:-已安装（版本输出为空）}"
  else
    echo "  nginx: 未安装"
  fi
  if command -v certbot >/dev/null 2>&1; then
    u="$(certbot --version 2>&1 || true)"
    echo "  certbot: ${u:-已安装（版本输出为空）}"
  else
    echo "  certbot: 未安装"
  fi

  echo
  echo "[服务]"
  if (( sysd )); then
    for u in "$HY2_UNIT" nginx.service certbot.timer; do
      if [[ "$(systemctl list-unit-files "$u" --no-legend 2>/dev/null || true)" != *"$u"* ]]; then
        printf '  %-24s 未注册\n' "$u"
        st=""; en=""
      else
        st="$(systemctl is-active "$u" 2>/dev/null || true)"
        en="$(systemctl is-enabled "$u" 2>/dev/null || true)"
        printf '  %-24s active=%-9s enabled=%s\n' "$u" "${st:-未知}" "${en:-未知}"
      fi
      case "$u" in
        "$HY2_UNIT")    hy2_st="$st" ;;
        nginx.service)  ngx_st="$st" ;;
        certbot.timer)  cb_st="$st" ;;
      esac
    done
    if [[ -f /etc/hysteria/config.yaml && -z "$hy2_st" ]]; then
      issues=$((issues+1))
      echo "      ✗ 异常：$HY2_UNIT 未注册（配置存在但服务单元缺失）"
    fi
    if [[ -n "$dom" && -e "/etc/nginx/sites-available/$dom" && -z "$ngx_st" ]]; then
      issues=$((issues+1))
      echo "      ✗ 异常：nginx.service 未注册（站点存在但服务单元缺失）"
    fi
    if [[ -n "$hy2_st" && "$hy2_st" != "active" ]]; then
      issues=$((issues+1))
      echo "      ✗ 异常：$HY2_UNIT 未运行（is-active=$hy2_st）；journalctl -u $HY2_UNIT -n 50 查看"
    fi
    if [[ -n "$ngx_st" && "$ngx_st" != "active" ]]; then
      issues=$((issues+1))
      echo "      ✗ 异常：nginx.service 未运行（is-active=$ngx_st）"
    fi
    if [[ -n "$cb_st" && "$cb_st" != "active" ]]; then
      echo "      ⚠ 提示：certbot.timer 未运行（证书将不会自动续期，建议检查）"
    fi
  else
    echo "  - 无 systemd：无法检测服务状态（降级）"
  fi

  echo
  echo "[端口]"
  hp="$(config_port)"; hp="${hp:-443}"
  u443="$(port_show udp "$hp")"
  t443="$(port_show tcp 443)"
  t80="$(port_show tcp 80)"
  echo "  $hp/udp: $u443"
  echo "  443/tcp: $t443"
  echo "  80/tcp : $t80"
  if [[ "$hy2_st" == "active" && "$u443" == "无" ]]; then
    issues=$((issues+1)); echo "      ✗ 异常：Hysteria2 正在运行，但 $hp/udp 无监听"
  fi
  if [[ "$ngx_st" == "active" && "$t443" == "无" ]]; then
    issues=$((issues+1)); echo "      ✗ 异常：Nginx 正在运行，但 443/tcp 无监听"
  fi

  echo
  echo "[证书]"
  if [[ -n "$dom" && -f "/etc/letsencrypt/live/$dom/cert.pem" ]]; then
    if command -v openssl >/dev/null 2>&1; then
      end="$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$dom/cert.pem" 2>/dev/null || true)"
      end="${end#notAfter=}"
      end_ts=""
      if [[ -n "$end" ]]; then end_ts="$(date -d "$end" +%s 2>/dev/null || true)"; fi
      now_ts="$(date +%s)"
      if [[ "$end_ts" =~ ^[0-9]+$ ]]; then
        days=$(( (end_ts - now_ts) / 86400 ))
        echo "  域名: $dom"
        echo "  到期: $end（剩余 $days 天）"
        if (( days < 0 )); then
          issues=$((issues+1)); echo "      ✗ 异常：证书已过期"
        elif (( days < 7 )); then
          issues=$((issues+1)); echo "      ✗ 异常：证书即将过期（剩余 < 7 天），且未见自动续期"
        fi
      else
        echo "  域名: $dom    到期: $end（无法换算剩余天数）"
      fi
    else
      echo "  域名: $dom    到期: 无法检测（缺 openssl）"
    fi
  elif [[ -n "$dom" ]]; then
    issues=$((issues+1))
    echo "  ✗ 异常：证书不存在（/etc/letsencrypt/live/$dom/cert.pem）"
  else
    echo "  - 未发现证书（未安装）"
  fi

  echo
  echo "[配置摘要]"
  if [[ -f /etc/hysteria/config.yaml ]]; then
    mode="$(config_masq_mode)"
    target="$(config_masq_target)"
    pass="$(config_password)"
    echo "  域名: ${dom:-未知}"
    case "$mode" in
      proxy) echo "  伪装模式: proxy（转发 -> $target）" ;;
      file)  echo "  伪装模式: file（自备文件 -> $target）" ;;
      *)     echo "  伪装模式: 未知（解析失败，请检查配置文件）" ;;
    esac
    if [[ -n "$pass" ]]; then
      if (( ${#pass} > 4 )); then masked="${pass:0:4}…"; else masked="****"; fi
      echo "  auth 密码: $masked（已脱敏，共 ${#pass} 位）"
    else
      echo "  auth 密码: 无法读取（请检查配置文件）"
    fi
  else
    echo "  - 未安装，无配置可读"
  fi

  echo
  echo "[上次执行]"
  if [[ -f "$STATE_FILE" ]]; then
    res="$(state_get last_run_result)"
    at="$(state_get last_run_at)"
    ver="$(state_get last_run_version)"
    iat="$(state_get installed_at)"
    ec="$(state_get last_run_exit)"
    if [[ "$res" == "success" ]]; then
      echo "  结果: 成功（exit ${ec:-0}）"
    elif [[ -n "$res" ]]; then
      echo "  结果: 失败（exit ${ec:-?}）"
    else
      echo "  结果: 未知（状态文件缺字段）"
    fi
    echo "  最近执行: ${at:-未知}（脚本 v${ver:-未知}）"
    echo "  首次安装: ${iat:-未成功安装过}"
  else
    echo "  - 无状态文件（尚无 v0.2.0+ 的执行记录；旧版本安装不会有此文件）"
  fi

  echo
  if (( ! installed )); then
    echo "${C_BOLD}结论: 未检测到安装痕迹 —— 本机尚未执行过 $SCRIPT_NAME${C_END}"
    echo "提示: 执行 bash $SCRIPT_NAME 开始安装（--dry-run 可先预览，不改动任何文件）。"
    exit 1
  fi
  if (( issues > 0 )); then
    echo "${C_BOLD}结论: 已安装，但存在 ${issues} 项异常（见上方 ✗ 标记）${C_END}"
    exit 2
  fi
  echo "${C_BOLD}结论: 已安装且健康${C_END}"
  exit 0
}

# ---------- 交互问答 ----------
ask_menu() {
  echo
  echo "${C_BOLD}请选择要安装的项目（可多选，空格分隔，如「1 2」；全选输 all）:${C_END}"
  echo "  1) Hysteria2（节点代理服务）"
  echo "  2) 伪装网页（Nginx + 自动 SSL）"
  local -a sel=()
  read -r -a sel -p "选择 [1 2]: " || die "输入被中断"
  ((${#sel[@]})) || die "未选择任何项目（已取消）。只想查看当前状态请用: bash $SCRIPT_NAME --check"
  local it=""
  for it in "${sel[@]}"; do
    case "$it" in
      1) INSTALL_HY2=1 ;;
      2) INSTALL_WEB=1 ;;
      all|a|ALL) INSTALL_HY2=1; INSTALL_WEB=1 ;;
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

is_deployed() { # 只读：本机是否已部署过（任一痕迹即视为已部署）
  local d=""
  [[ -f /etc/hysteria/config.yaml ]] && return 0
  [[ -f /usr/local/bin/hysteria ]] && return 0
  [[ -f "$STATE_FILE" ]] && return 0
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
  echo "  - SSL 证书  : Let's Encrypt（certbot，HTTP-01），自动续期 + 续期后自动同步给 Hysteria2"
  echo "  - 域名/邮箱 : $DOMAIN / ${EMAIL:-（无邮箱注册）}"
  echo "  - 不动的部分: 防火墙、SSH、其它已有站点；被覆盖文件均先备份 .bak.<时间戳>"
  echo
}

# ---------- 安装步骤 ----------
install_pkgs() {
  log "安装依赖（apt-get）……"
  local pkgs=(curl ca-certificates openssl certbot)
  if (( INSTALL_WEB )); then
    pkgs+=(nginx python3-certbot-nginx)
  fi
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: apt-get update -qq"
    log "[dry-run] 将要执行: apt-get install -y -qq ${pkgs[*]}"
  elif ! env DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
    die "apt-get update 失败。若本机发行版较老（如 Debian 11 / Ubuntu 20.04 等已 EOL 版本），官方源可能已清理旧包——请将软件源切换到 archive.debian.org（Debian）或 old-releases.ubuntu.com（Ubuntu）后重跑本脚本"
  elif ! env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"; then
    die "依赖安装失败（详见上方 apt 输出）。若报 404 或包已被移除：多半是系统版本已 EOL，请改用 archive 源后重跑本脚本"
  fi
  if (( INSTALL_WEB == 0 )); then
    log "（未选伪装网页：证书将使用 certbot standalone 模式签发）"
  fi
}

install_hy2() {
  log "安装 Hysteria2（官方脚本 https://get.hy2.sh）……"
  local tmp="/tmp/hy2-install.$$.sh" unit=""
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: curl -fsSL https://get.hy2.sh/ -o $tmp && bash $tmp"
  else
    curl -fsSL https://get.hy2.sh/ -o "$tmp"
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
systemctl restart $HY2_UNIT || true
EOF
}

write_placeholder_site() {
  log "创建自备网页目录: $MASQ_DIR（放入你的网页后无需改 Nginx）"
  run install -d -m 755 "$MASQ_DIR"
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

  if (( INSTALL_WEB )); then
    run certbot --nginx -d "$DOMAIN" --redirect "${args[@]}" \
      || die "证书签发失败（常见原因：DNS 未解析到本机 / 80 端口不通）。已装好的部分保留；修复后重跑本脚本即可"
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
  apply_file /etc/hysteria/config.yaml 644 <<EOF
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
}

enable_hy2() {
  if (( DRY_RUN )); then
    log "[dry-run] 将要执行: systemctl enable/restart $HY2_UNIT"
    return 0
  fi
  systemctl enable "$HY2_UNIT" >/dev/null 2>&1 || true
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
print_summary() {
  local link="" client=""
  link="hysteria2://$HY_PASSWORD@$DOMAIN:$HY_PORT/?sni=$DOMAIN#$DOMAIN"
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
      cat /etc/hysteria/config.yaml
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
      --check|--status) CHECK_ONLY=1 ;;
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
  if (( INSTALL_WEB )); then
    ask_masq
  elif (( INSTALL_HY2 )); then
    MASK_MODE="proxy"
    MASK_URL="https://www.bing.com/"
    log "未选伪装网页：Hysteria2 伪装回退暂指向 $MASK_URL（可稍后编辑 /etc/hysteria/config.yaml）"
  fi
  ask_domain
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
      HY_PASSWORD="$(openssl rand -hex 12 2>/dev/null || date +%s%N | sha256sum | cut -c1-24)"
    fi
  fi

  install_pkgs
  if (( INSTALL_HY2 )); then
    install_hy2
    write_cert_hook
  fi
  if (( INSTALL_WEB )); then
    if [[ "$MASK_MODE" == "file" ]]; then write_placeholder_site; fi
    write_nginx_site
  fi
  issue_cert
  if (( INSTALL_HY2 )); then
    write_hy2_config
    enable_hy2
  fi
  print_summary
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

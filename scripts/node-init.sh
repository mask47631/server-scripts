#!/usr/bin/env bash
#
# NAME:  node-init.sh — 节点服务器初始化（Hysteria2 + 伪装网页 + 自动 SSL）
# USAGE: ./node-init.sh [--dry-run] [--yes] [--help]
# NOTE:  目标系统：Debian / Ubuntu（需 root、需 systemd）。
#        交互式选择：Hysteria2 / 伪装网页（转发链接 或 自备文件）；
#        输入域名后自动签发并续期 Let's Encrypt 证书（HTTP-01）；
#        结束后输出 Hysteria2 服务端配置 + 客户端分享链接。
#        安全声明：不改防火墙、不动 SSH；覆盖前均备份为 *.bak.<时间戳>。
# VERSION: 0.1.1 · 作者：脚本编写1号
# 0.1.1 变更：修复 masquerade.file 键名（root→dir）；重跑沿用原 auth 密码；apt 失败给出 EOL 提示；Hysteria2 启动失败改为非零退出
#
set -euo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
SCRIPT_VERSION="0.1.1"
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

# ---------- 交互问答 ----------
ask_menu() {
  echo
  echo "${C_BOLD}请选择要安装的项目（可多选，空格分隔，如「1 2」；全选输 all）:${C_END}"
  echo "  1) Hysteria2（节点代理服务）"
  echo "  2) 伪装网页（Nginx + 自动 SSL）"
  local -a sel=()
  read -r -a sel -p "选择 [1 2]: " || die "输入被中断"
  ((${#sel[@]})) || die "未选择任何项目"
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

show_plan() {
  local mask_desc="（未安装）"
  if (( INSTALL_WEB )); then
    if [[ "$MASK_MODE" == "proxy" ]]; then mask_desc="转发 -> $MASK_URL"; else mask_desc="自备文件 -> $MASQ_DIR"; fi
  fi
  echo
  echo "${C_BOLD}=== 执行计划 ===${C_END}"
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
  echo
}

# ---------- 主流程 ----------
main() {
  while (($#)); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --yes|-y)  ASSUME_YES=1 ;;
      --help|-h) usage; exit 0 ;;
      *) die "未知参数: $1（用 --help 查看用法）" ;;
    esac
    shift
  done

  echo "${C_BOLD}节点服务器初始化 — Hysteria2 + 伪装网页 + 自动 SSL${C_END}  (v$SCRIPT_VERSION)"
  echo "（加 --dry-run 可先预览不改动；--help 查看帮助）"
  check_bash
  require_root
  check_os
  net_check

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

  if (( INSTALL_HY2 )); then
    HY_PASSWORD=""
    if [[ -f /etc/hysteria/config.yaml ]]; then
      HY_PASSWORD="$(awk 'match($0, /^[[:space:]]*password:[[:space:]]*/) {v = substr($0, RLENGTH + 1); sub(/[[:space:]]+$/, "", v); print v; exit}' /etc/hysteria/config.yaml 2>/dev/null || true)"
    fi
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
}

main "$@"

#!/usr/bin/env bash
# ==============================================================================
#  Seoul Airport v1.0  —  Debian 13 一键部署 / 管理脚本
#
#  组件: Xray-core (VLESS + Reality) + Hysteria2 + Nginx 订阅分发
#  特性: 多用户 / 多协议订阅 / 流量统计 / 配额自动停用 / 单文件管理 CLI
#
#  用法:
#     bash install.sh                      # 一键安装（默认创建 mac 用户）
#     bash install.sh --client alice       # 指定首个用户名
#     bash install.sh --sni www.apple.com  # 指定 Reality 伪装的 SNI
#     bash install.sh --port 8443          # 指定 Reality 端口
#     bash install.sh --hy2-sni www.bing.com --hy2-port 8443
#     bash install.sh --name "Tokyo"       # 节点名称
#
#   安装后:
#     airport add <name> [配额GB]           # 添加用户
#     airport del <name>                    # 删除用户
#     airport ls                            # 用户列表 + 流量
#     airport sub <name>                    # 查看订阅链接 / 二维码
#     airport reset <name> [配额GB]         # 流量清零 + 恢复启用
#     airport traffic                       # 刷新流量
#     airport info                          # 节点信息
#     airport uninstall                     # 卸载
# ==============================================================================

set -euo pipefail

APP_HOME="/opt/airport"
DATA_DIR="$APP_HOME/data"
BIN_PATH="/usr/local/bin/airport"
USERS_FILE="$DATA_DIR/users.json"
SETTINGS_FILE="$DATA_DIR/settings.json"
TRAFFIC_FILE="$DATA_DIR/traffic.json"
PUBKEY_FILE="$DATA_DIR/reality.pub"
XRAY_DIR="/usr/local/etc/xray"
XRAY_CONF="$XRAY_DIR/config.json"
HY2_DIR="/etc/hysteria"
HY2_CONF="$HY2_DIR/config.yaml"
WEB_ROOT="/var/www/airport-sub"
NGINX_SITE="/etc/nginx/sites-available/airport"
NGINX_LINK="/etc/nginx/sites-enabled/airport"
CRON_FILE="/etc/cron.d/airport-traffic"
LOG_FILE="/var/log/airport-install.log"
GB=1073741824

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BLUE='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; DIM=''; NC=''
fi
info() { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[FAIL]${NC} $*" >&2; }
die()  { err "$*"; exit 1; }
hr()   { echo -e "${DIM}────────────────────────────────────────────────────────${NC}"; }

# ---------- 基础工具 ----------
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "需要 root 权限，请用 sudo 运行"
}

rand_hex() { openssl rand -hex "$1"; }

# 生成小写 UUID，不依赖 uuid-runtime
gen_uuid() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
  elif command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    local h
    h=$(rand_hex 16)
    printf '%s-%s-%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
  fi
}

# 字段分隔符：用不可见控制字符，避免空字段被 IFS 合并导致错位
SEP=$'\x1f'

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

get_setting() {
  [[ -f "$SETTINGS_FILE" ]] || { echo ""; return 0; }
  jq -r --arg k "$1" '.[$k] // empty' "$SETTINGS_FILE" 2>/dev/null || echo ""
}

get_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://ipinfo.io/ip" "https://ifconfig.me/ip"; do
    ip=$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]') || ip=""
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$ip"; return 0
    fi
  done
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1) || ip=""
  if [[ -n "$ip" ]]; then
    echo "$ip"; return 0
  fi
  echo "127.0.0.1"
}

# ==============================================================================
#  安装阶段
# ==============================================================================

check_os() {
  [[ -f /etc/os-release ]] || die "无法识别系统"
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    warn "当前系统为 ${PRETTY_NAME:-unknown}，本脚本针对 Debian 13 优化，继续执行但可能失败"
  fi
  local major="${VERSION_ID%%.*}"
  if [[ -n "${major:-}" && "$major" -lt 11 ]] 2>/dev/null; then
    die "需要 Debian 11 及以上，当前 ${VERSION_ID}"
  fi
  ok "系统检测: ${PRETTY_NAME:-Debian}"
}

prepare_dirs() {
  mkdir -p "$DATA_DIR" "$WEB_ROOT" "$XRAY_DIR"
  chmod 700 "$DATA_DIR"
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
}

install_deps() {
  info "安装依赖 (nginx jq curl openssl)..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >>"$LOG_FILE" 2>&1 || die "apt update 失败"
  apt-get install -y -qq curl jq openssl ca-certificates nginx >>"$LOG_FILE" 2>&1 \
    || die "依赖安装失败，详见 $LOG_FILE"
  apt-get install -y -qq qrencode >>"$LOG_FILE" 2>&1 || warn "qrencode 未安装，二维码功能跳过"
  ok "依赖就绪"
}

install_xray() {
  if command -v xray >/dev/null 2>&1; then
    ok "Xray 已安装: $(xray version 2>/dev/null | head -1)"
    return 0
  fi
  info "安装 Xray-core ..."
  curl -fsSL --max-time 120 -o /tmp/xray-install.sh \
    "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" \
    || die "下载 Xray 安装脚本失败（GitHub 不可达）"
  bash /tmp/xray-install.sh install >>"$LOG_FILE" 2>&1 || die "Xray 安装失败，详见 $LOG_FILE"
  command -v xray >/dev/null 2>&1 || die "Xray 安装后命令不存在"
  systemctl stop xray 2>/dev/null || true
  ok "Xray 安装完成: $(xray version 2>/dev/null | head -1)"
}

install_hysteria() {
  if command -v hysteria >/dev/null 2>&1; then
    ok "Hysteria2 已安装: $(hysteria version 2>/dev/null | head -1)"
    return 0
  fi
  info "安装 Hysteria2 ..."
  curl -fsSL --max-time 120 -o /tmp/hy2-install.sh "https://get.hy2.sh/" \
    || die "下载 Hysteria2 安装脚本失败"
  bash /tmp/hy2-install.sh >>"$LOG_FILE" 2>&1 || die "Hysteria2 安装失败，详见 $LOG_FILE"
  command -v hysteria >/dev/null 2>&1 || die "Hysteria2 安装后命令不存在"
  ok "Hysteria2 安装完成"
}

gen_keys() {
  # 重装时复用已有 Reality 密钥，避免打挂已分发的客户端
  if [[ -f "$SETTINGS_FILE" ]]; then
    local old_priv old_pub old_sid
    old_priv=$(get_setting reality_private)
    old_pub=$(get_setting reality_public)
    old_sid=$(get_setting short_id)
    if [[ -n "$old_priv" && -n "$old_pub" ]]; then
      REALITY_PRIV="$old_priv"
      REALITY_PUB="$old_pub"
      SHORT_ID="${old_sid:-$(rand_hex 8)}"
      info "复用已有 Reality 密钥（重装不影响已分发客户端）"
      ensure_hy2_cert
      return 0
    fi
  fi

  # Reality 密钥对
  local out priv pub
  out=$(xray x25519 2>/dev/null) || die "Reality 密钥生成失败"
  priv=$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')
  pub=$(printf '%s\n' "$out" | awk -F': *' 'tolower($1) ~ /public|password/ {print $2; exit}')
  [[ -n "$priv" && -n "$pub" ]] || die "Reality 密钥解析失败: $out"
  REALITY_PRIV="$priv"
  REALITY_PUB="$pub"

  ensure_hy2_cert
  ok "密钥 / 证书就绪"
}

ensure_hy2_cert() {
  # Hysteria2 自签证书（CN 与 SNI 一致）
  if [[ ! -s "$HY2_DIR/cert.pem" || ! -s "$HY2_DIR/key.pem" ]]; then
    mkdir -p "$HY2_DIR"
    openssl ecparam -genkey -name prime256v1 -out "$HY2_DIR/key.pem" 2>/dev/null \
      || die "生成 Hysteria2 私钥失败"
    openssl req -new -x509 -days 3650 -key "$HY2_DIR/key.pem" \
      -out "$HY2_DIR/cert.pem" -subj "/CN=${HY2_SNI}" 2>/dev/null \
      || die "生成 Hysteria2 证书失败"
  fi
  chmod 600 "$HY2_DIR/key.pem" "$HY2_DIR/cert.pem"
}

init_data() {
  if [[ -n "${FORCE_IP:-}" ]]; then
    SERVER_IP="$FORCE_IP"
  else
    SERVER_IP=$(get_public_ip)
  fi
  if [[ "$SERVER_IP" == "127.0.0.1" || -z "$SERVER_IP" ]]; then
    warn "未能自动获取公网 IP，订阅地址将不可用；请加 --ip <公网IP> 重新安装"
  fi
  if [[ -z "${SHORT_ID:-}" ]]; then SHORT_ID=$(rand_hex 8); fi

  cat > "$SETTINGS_FILE" <<JSON
{
  "server_ip": "${SERVER_IP}",
  "node_name": "${NODE_NAME}",
  "port_reality": ${PORT_REALITY},
  "sni": "${SNI}",
  "reality_private": "${REALITY_PRIV}",
  "reality_public": "${REALITY_PUB}",
  "short_id": "${SHORT_ID}",
  "hy2_port": ${HY2_PORT},
  "hy2_sni": "${HY2_SNI}",
  "sub_port": ${SUB_PORT},
  "installed_at": "$(date -Iseconds)"
}
JSON
  chmod 600 "$SETTINGS_FILE"

  [[ -f "$USERS_FILE" ]]  || echo '{"users":[]}' > "$USERS_FILE"
  [[ -f "$TRAFFIC_FILE" ]] || echo '{"users":{}}' > "$TRAFFIC_FILE"
  chmod 600 "$USERS_FILE" "$TRAFFIC_FILE"
  echo "$REALITY_PUB" > "$PUBKEY_FILE"

  ok "服务器 IP: ${SERVER_IP}"
}

load_settings() {
  [[ -f "$SETTINGS_FILE" ]] || die "未安装，请先执行: bash install.sh"
  SERVER_IP=$(get_setting server_ip);       SERVER_IP="${SERVER_IP:-$(get_public_ip)}"
  NODE_NAME=$(get_setting node_name);       NODE_NAME="${NODE_NAME:-Seoul}"
  PORT_REALITY=$(get_setting port_reality); PORT_REALITY="${PORT_REALITY:-443}"
  SNI=$(get_setting sni);                   SNI="${SNI:-www.microsoft.com}"
  REALITY_PUB=$(get_setting reality_public)
  SHORT_ID=$(get_setting short_id)
  HY2_PORT=$(get_setting hy2_port);         HY2_PORT="${HY2_PORT:-8443}"
  HY2_SNI=$(get_setting hy2_sni);           HY2_SNI="${HY2_SNI:-www.bing.com}"
  SUB_PORT=$(get_setting sub_port);         SUB_PORT="${SUB_PORT:-8080}"
}

# ---------- 配置渲染 ----------
build_clients_json() {
  jq -c '[.users[] | select(.disabled != true)
          | {id: .uuid, flow: "xtls-rprx-vision", email: (.name + "@airport")}]' "$USERS_FILE"
}

write_xray_config() {
  local clients
  clients=$(build_clients_json)
  [[ -n "$clients" ]] || clients='[]'

  cat > "$XRAY_CONF" <<JSON
{
  "log": { "loglevel": "warning", "access": "none" },
  "stats": {},
  "api": {
    "tag": "api",
    "listen": "127.0.0.1:10085",
    "services": ["StatsService", "HandlerService"]
  },
  "policy": {
    "levels": { "0": { "statsUserUplink": true, "statsUserDownlink": true } },
    "system": { "statsInboundUplink": true, "statsInboundDownlink": true }
  },
  "inbounds": [
    {
      "tag": "reality-in",
      "listen": "0.0.0.0",
      "port": ${PORT_REALITY},
      "protocol": "vless",
      "settings": {
        "clients": ${clients},
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "dest": "${SNI}:443",
          "serverNames": ["${SNI}"],
          "privateKey": "${REALITY_PRIV:-$(get_setting reality_private)}",
          "shortIds": ["${SHORT_ID}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "ip": ["geoip:private"], "outboundTag": "block" },
      { "type": "field", "protocol": ["bittorrent"], "outboundTag": "block" }
    ]
  }
}
JSON
  # 官方 systemd 单元可能以 nobody 运行，需让运行用户可读，否则服务起不来
  local run_user
  run_user=$(systemctl show -p User --value xray 2>/dev/null || echo "")
  run_user="${run_user//[[:space:]]/}"
  if [[ -n "$run_user" && "$run_user" != "root" ]]; then
    chown "root:${run_user}" "$XRAY_CONF" 2>/dev/null || true
    chmod 640 "$XRAY_CONF"
  else
    chmod 600 "$XRAY_CONF"
  fi
  xray run -test -c "$XRAY_CONF" >/dev/null 2>&1 || {
    err "Xray 配置校验失败，输出如下："
    xray run -test -c "$XRAY_CONF" 2>&1 | tail -20 >&2
    die "请检查 $XRAY_CONF"
  }
}

write_hysteria_config() {
  local userpass=""
  while IFS="$SEP" read -r uname upass disabled; do
    if [[ -z "${uname:-}" ]]; then continue; fi
    if [[ "${disabled:-false}" == "true" ]]; then continue; fi
    userpass+="    ${uname}: ${upass}"$'\n'
  done < <(jq -r '.users[] | "\(.name)\u001f\(.hy2_password)\u001f\(.disabled // false)"' "$USERS_FILE")

  [[ -n "$userpass" ]] || userpass="    __none__: __none__"$'\n'

  cat > "$HY2_CONF" <<YAML
listen: :${HY2_PORT}

tls:
  cert: ${HY2_DIR}/cert.pem
  key: ${HY2_DIR}/key.pem

auth:
  type: userpass
  userpass:
${userpass}
bandwidth:
  up: 200 mbps
  down: 500 mbps
ignoreClientBandwidth: false

masquerade:
  type: proxy
  proxy:
    url: https://${HY2_SNI}/
    rewriteHost: true
YAML
  chmod 600 "$HY2_CONF"
  chown -R hysteria:hysteria "$HY2_DIR" 2>/dev/null || true
}

setup_nginx() {
  # 端口占用自动避开（用 case 匹配，避免 pipefail 下 grep -q 的 SIGPIPE 误判）
  local port="$SUB_PORT" listeners
  listeners=$(ss -lnt 2>/dev/null || true)
  local busy=0
  case "$listeners" in *":${port} "*) busy=1 ;; esac
  if [[ $busy -eq 1 ]] && ! grep -q "listen ${port}" "$NGINX_SITE" 2>/dev/null; then
    port=$((port + 8))
    warn "端口 ${SUB_PORT} 已被占用，订阅服务改用 ${port}"
  fi
  SUB_PORT="$port"
  jq --argjson p "$SUB_PORT" '.sub_port = $p' "$SETTINGS_FILE" > "$SETTINGS_FILE.tmp" \
    && mv "$SETTINGS_FILE.tmp" "$SETTINGS_FILE"

  local cert_dir="/etc/letsencrypt/live/${SERVER_IP}.nip.io"
  if [[ -f "${cert_dir}/fullchain.pem" ]]; then
    cat > "$NGINX_SITE" <<NGINX
server {
    listen ${SUB_PORT} ssl default_server;
    listen [::]:${SUB_PORT} ssl default_server;
    server_name _;

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;

    root ${WEB_ROOT};
    autoindex off;
    server_tokens off;

    add_header X-Content-Type-Options "nosniff" always;
    add_header Cache-Control "no-store" always;

    location / {
        try_files \$uri =404;
    }
}
NGINX
  else
    cat > "$NGINX_SITE" <<NGINX
server {
    listen ${SUB_PORT} default_server;
    server_name _;
    root ${WEB_ROOT};
    autoindex off;
    server_tokens off;

    add_header X-Content-Type-Options "nosniff" always;
    add_header Cache-Control "no-store" always;

    location / {
        try_files \$uri =404;
    }
}
NGINX
  fi
  ln -sf "$NGINX_SITE" "$NGINX_LINK"
  nginx -t >/dev/null 2>&1 || { rm -f "$NGINX_LINK"; die "Nginx 配置校验失败"; }
}

setup_cron() {
  cat > "$CRON_FILE" <<CRON
# Seoul Airport 流量统计（每 5 分钟）
*/5 * * * * root ${BIN_PATH} _cron_traffic >/dev/null 2>&1
CRON
  chmod 644 "$CRON_FILE"
  ok "流量统计定时任务已注册"
}

start_services() {
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl restart xray || die "Xray 启动失败，查看: journalctl -u xray -n 50"

  # 注意：不要用 `systemctl ... | grep -q`，pipefail 下 SIGPIPE 会让判断反掉
  local units
  units=$(systemctl list-unit-files --no-pager --no-legend 2>/dev/null || true)
  case "$units" in
    *hysteria-server.service*)
      systemctl enable hysteria-server >/dev/null 2>&1 || true
      systemctl restart hysteria-server || warn "Hysteria2 启动失败，查看: journalctl -u hysteria-server -n 50"
      ;;
    *) warn "未找到 hysteria-server.service，Hysteria2 可能未正确安装" ;;
  esac

  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl reload nginx 2>/dev/null || systemctl restart nginx || warn "Nginx 启动失败"
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${PORT_REALITY}/tcp" >/dev/null 2>&1 || true
    ufw allow "${HY2_PORT}/udp" >/dev/null 2>&1 || true
    ufw allow "${SUB_PORT}/tcp" >/dev/null 2>&1 || true
    ok "已放行 UFW 端口: ${PORT_REALITY}/tcp ${HY2_PORT}/udp ${SUB_PORT}/tcp"
  fi
  # 云厂商安全组需手动放行，仅在摘要中提示
}

verify_install() {
  local fail=0
  systemctl is-active --quiet xray || { err "xray 服务未运行"; fail=1; }
  systemctl is-active --quiet nginx || { err "nginx 服务未运行"; fail=1; }
  if command -v ss >/dev/null 2>&1; then
    local listen_tcp listen_udp
    listen_tcp=$(ss -lnt 2>/dev/null || true)
    listen_udp=$(ss -lnu 2>/dev/null || true)
    case "$listen_tcp" in
      *":${PORT_REALITY} "*) : ;;
      *) err "端口 ${PORT_REALITY}/tcp 未监听"; fail=1 ;;
    esac
    case "$listen_udp" in
      *":${HY2_PORT} "*) : ;;
      *) warn "端口 ${HY2_PORT}/udp 未监听（Hysteria2 异常）" ;;
    esac
  fi
  if command -v xray >/dev/null 2>&1; then
    xray api statsquery --server=127.0.0.1:10085 -pattern "" >/dev/null 2>&1 \
      && ok "Xray API 正常（流量统计可用）" || warn "Xray API 无响应，流量统计将不可用"
  fi
  [[ $fail -eq 0 ]] && ok "服务检查通过" || die "服务检查未通过"
}

# ==============================================================================
#  用户管理
# ==============================================================================

validate_name() {
  local name="$1"
  [[ "$name" =~ ^[a-zA-Z0-9_-]{1,20}$ ]] \
    || die "用户名只能包含字母/数字/下划线/短横线，长度 1-20"
}

user_exists() {
  jq -e --arg n "$1" '.users[] | select(.name == $n)' "$USERS_FILE" >/dev/null 2>&1
}

add_user_internal() {
  local name="$1" quota="${2:-0}"
  validate_name "$name"
  user_exists "$name" && die "用户 ${name} 已存在"
  [[ "$quota" =~ ^[0-9]+$ ]] || die "配额必须是整数 GB（0 表示不限）"

  local uuid hy2pass subid tmp
  uuid=$(gen_uuid)
  hy2pass=$(rand_hex 16)
  subid=$(rand_hex 10)
  tmp=$(mktemp)

  [[ -n "$uuid" ]] || die "UUID 生成失败"

  jq --arg n "$name" --arg u "$uuid" --arg p "$hy2pass" --arg s "$subid" \
     --argjson q "$quota" --arg d "$(date +%F)" '
     .users += [{
       name: $n, uuid: $u, hy2_password: $p, sub_id: $s,
       quota_gb: $q, disabled: false, created: $d, note: ""
     }]' "$USERS_FILE" > "$tmp" && mv "$tmp" "$USERS_FILE"
  chmod 600 "$USERS_FILE"
}

remove_user_internal() {
  local name="$1" tmp
  user_exists "$name" || die "用户 ${name} 不存在"
  tmp=$(mktemp)
  jq --arg n "$name" '.users |= map(select(.name != $n))' "$USERS_FILE" > "$tmp" \
    && mv "$tmp" "$USERS_FILE"
  tmp=$(mktemp)
  jq --arg k "${name}@airport" 'del(.users[$k])' "$TRAFFIC_FILE" > "$tmp" \
    && mv "$tmp" "$TRAFFIC_FILE"
}

regenerate() {
  write_xray_config
  write_hysteria_config
  render_subs
  systemctl restart xray || die "Xray 重启失败"
  systemctl restart hysteria-server 2>/dev/null || true
  systemctl reload nginx 2>/dev/null || true
}

# ==============================================================================
#  订阅生成
# ==============================================================================

url_encode() { jq -rn --arg x "$1" '$x|@uri'; }

render_subs() {
  mkdir -p "$WEB_ROOT"
  local name uuid hy2pass subid dir
  local reality_link hy2_link b64 node_r node_h

  while IFS="$SEP" read -r name uuid hy2pass subid disabled; do
    if [[ -z "${name:-}" ]]; then continue; fi
    if [[ -z "${uuid:-}" || -z "${subid:-}" ]]; then
      warn "用户 ${name} 数据不完整，跳过订阅生成"
      continue
    fi
    dir="$WEB_ROOT/$subid"
    mkdir -p "$dir"

    node_r="$(url_encode "${NODE_NAME}-Reality")"
    node_h="$(url_encode "${NODE_NAME}-Hy2")"

    reality_link="vless://${uuid}@${SERVER_IP}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${SHORT_ID}&type=tcp&headerType=none#${node_r}"
    hy2_link="hysteria2://${name}:${hy2pass}@${SERVER_IP}:${HY2_PORT}/?sni=${HY2_SNI}&insecure=1&obfs=none#${node_h}"

    # ---------- Mihomo / Clash Meta ----------
    cat > "$dir/mihomo.yaml" <<YAML
# ${NODE_NAME} Airport — ${name}
# 生成时间: $(date -Iseconds)
mixed-port: 7890
allow-lan: false
bind-address: 127.0.0.1
mode: rule
log-level: warning
ipv6: false
unified-delay: true
tcp-concurrent: true

profile:
  store-selected: true
  store-fake-ip: true

# 国内 DoH 解析：海外域名在 fake-ip 模式下由服务端解析，本地 DNS 只做兜底
dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "*.localdomain"
    - "localhost.ptlogin2.qq.com"
  nameserver:
    - https://223.5.5.5/dns-query
    - https://1.12.12.12/dns-query
  proxy-server-nameserver:
    - https://223.5.5.5/dns-query

proxies:
  - name: "${NODE_NAME}-Reality"
    type: vless
    server: ${SERVER_IP}
    port: ${PORT_REALITY}
    uuid: ${uuid}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: ${SNI}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${REALITY_PUB}
      short-id: ${SHORT_ID}

  - name: "${NODE_NAME}-Hy2"
    type: hysteria2
    server: ${SERVER_IP}
    port: ${HY2_PORT}
    password: "${name}:${hy2pass}"
    sni: ${HY2_SNI}
    skip-cert-verify: true
    up: "80 Mbps"
    down: "500 Mbps"

proxy-groups:
  - name: "PROXY"
    type: select
    proxies:
      - "AUTO"
      - "${NODE_NAME}-Reality"
      - "${NODE_NAME}-Hy2"
      - "DIRECT"
  - name: "AUTO"
    type: url-test
    url: "https://www.gstatic.com/generate_204"
    interval: 300
    tolerance: 80
    proxies:
      - "${NODE_NAME}-Reality"
      - "${NODE_NAME}-Hy2"

# 全部流量走首尔；国内常见站点直连，避免无谓绕路（纯域名规则，不依赖 geodata）
rules:
  - DOMAIN-SUFFIX,local,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - DOMAIN-SUFFIX,cn,DIRECT
  - DOMAIN-SUFFIX,aliyun.com,DIRECT
  - DOMAIN-SUFFIX,aliyuncs.com,DIRECT
  - DOMAIN-SUFFIX,taobao.com,DIRECT
  - DOMAIN-SUFFIX,tmall.com,DIRECT
  - DOMAIN-SUFFIX,jd.com,DIRECT
  - DOMAIN-SUFFIX,qq.com,DIRECT
  - DOMAIN-SUFFIX,weixin.qq.com,DIRECT
  - DOMAIN-SUFFIX,baidu.com,DIRECT
  - DOMAIN-SUFFIX,bilibili.com,DIRECT
  - DOMAIN-SUFFIX,163.com,DIRECT
  - DOMAIN-SUFFIX,126.net,DIRECT
  - MATCH,PROXY
YAML

    # ---------- Sing-box ----------
    jq -n \
      --arg ip "$SERVER_IP" --argjson rport "$PORT_REALITY" \
      --arg uuid "$uuid" --arg sni "$SNI" --arg pbk "$REALITY_PUB" --arg sid "$SHORT_ID" \
      --argjson hport "$HY2_PORT" --arg hsni "$HY2_SNI" --arg hpass "${name}:${hy2pass}" \
      '{
        log: { level: "warn", timestamp: true },
        dns: {
          servers: [
            { type: "https", tag: "remote", server: "1.1.1.1", detour: "proxy" },
            { type: "udp", tag: "local", server: "223.5.5.5", detour: "direct" }
          ],
          final: "remote",
          strategy: "ipv4_only"
        },
        inbounds: [
          { type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 7890 },
          {
            type: "tun", tag: "tun-in",
            address: ["172.19.0.1/30"],
            auto_route: true, strict_route: true,
            stack: "system", mtu: 1500
          }
        ],
        outbounds: [
          {
            type: "vless", tag: "reality", server: $ip, server_port: $rport,
            uuid: $uuid, flow: "xtls-rprx-vision", packet_encoding: "xudp",
            tls: {
              enabled: true, server_name: $sni,
              utls: { enabled: true, fingerprint: "chrome" },
              reality: { enabled: true, public_key: $pbk, short_id: $sid }
            }
          },
          {
            type: "hysteria2", tag: "hy2", server: $ip, server_port: $hport,
            password: $hpass, tls: { enabled: true, server_name: $hsni, insecure: true }
          },
          { type: "selector", tag: "proxy", outbounds: ["reality", "hy2", "direct"], default: "reality" },
          { type: "direct", tag: "direct" }
        ],
        route: {
          rules: [{ ip_is_private: true, outbound: "direct" }],
          final: "proxy",
          auto_detect_interface: true
        }
      }' > "$dir/singbox.json"

    # ---------- Base64 通用订阅 ----------
    printf '%s\n%s\n' "$reality_link" "$hy2_link" | base64 | tr -d '\n' > "$dir/base64.txt"
    printf '%s\n%s\n' "$reality_link" "$hy2_link" > "$dir/links.txt"

    chmod -R 644 "$dir"/* 2>/dev/null || true
    chmod 755 "$dir"
  done < <(jq -r '.users[] | "\(.name)\u001f\(.uuid)\u001f\(.hy2_password)\u001f\(.sub_id)\u001f\(.disabled // false)"' "$USERS_FILE")

  chmod 755 "$WEB_ROOT"
  ok "订阅文件已生成"
}

# ==============================================================================
#  流量统计 / 配额
# ==============================================================================

update_traffic() {
  command -v xray >/dev/null 2>&1 || return 0
  local raw
  raw=$(xray api statsquery --server=127.0.0.1:10085 -pattern 'user>>>' -reset 2>/dev/null) || return 0
  [[ -n "$raw" ]] || return 0

  local entries
  entries=$(printf '%s' "$raw" | jq -r '.stat[]? | select(.name != null and .name != "") | "\(.name)\u001f\(.value)"' 2>/dev/null) || return 0
  [[ -n "$entries" ]] || return 0

  local tmp name value email dir key
  tmp=$(mktemp)
  cp "$TRAFFIC_FILE" "$tmp"
  while IFS="$SEP" read -r name value; do
    if [[ -z "${name:-}" || -z "${value:-}" ]]; then continue; fi
    email=$(printf '%s' "$name" | awk -F'>>>' '{print $2}')
    dir=$(printf '%s' "$name" | awk -F'>>>' '{print $4}')
    case "$dir" in
      uplink)   key="up" ;;
      downlink) key="down" ;;
      *)        continue ;;
    esac
    if [[ -z "$email" ]]; then continue; fi
    jq --arg e "$email" --arg k "$key" --argjson v "$value" \
      '.users[$e] = ((.users[$e] // {up:0,down:0}) | .[$k] = ((.[$k] // 0) + $v))' \
      "$tmp" > "$tmp.n" 2>/dev/null && mv "$tmp.n" "$tmp"
  done <<< "$entries"
  mv "$tmp" "$TRAFFIC_FILE"
  chmod 600 "$TRAFFIC_FILE"
}

enforce_quota() {
  local changed
  changed=$(jq --slurpfile t "$TRAFFIC_FILE" --argjson gb "$GB" '
    [.users[] | select(.disabled != true and (.quota_gb // 0) > 0) |
      (.name + "@airport") as $k |
      (($t[0].users[$k].up // 0) + ($t[0].users[$k].down // 0)) as $used |
      select($used >= (.quota_gb * $gb)) | .name] | length' "$USERS_FILE" 2>/dev/null || echo 0)

  if [[ "${changed:-0}" -gt 0 ]]; then
    local tmp
    tmp=$(mktemp)
    jq --slurpfile t "$TRAFFIC_FILE" --argjson gb "$GB" '
      .users |= map(
        if .disabled != true and (.quota_gb // 0) > 0 then
          (.name + "@airport") as $k |
          (($t[0].users[$k].up // 0) + ($t[0].users[$k].down // 0)) as $used |
          if $used >= (.quota_gb * $gb) then .disabled = true else . end
        else . end)' "$USERS_FILE" > "$tmp" && mv "$tmp" "$USERS_FILE"
    warn "有 ${changed} 个用户流量超限，已自动停用并重载配置"
    regenerate
  fi
}

user_used_bytes() {
  local name="$1"
  jq -r --arg k "${name}@airport" \
    '((.users[$k].up // 0) + (.users[$k].down // 0))' "$TRAFFIC_FILE" 2>/dev/null || echo 0
}

human_gb() {
  awk -v b="$1" 'BEGIN{ if (b<1024) printf "%.0f B", b; else if (b<1048576) printf "%.1f KB", b/1024; else if (b<1073741824) printf "%.1f MB", b/1048576; else printf "%.2f GB", b/1073741824 }'
}

# ==============================================================================
#  Mac 客户端脚本（发布到订阅站点）
# ==============================================================================

publish_mac_script() {
  cat > "${WEB_ROOT}/mac.sh" <<'MACEOF'
#!/usr/bin/env bash
# ============================================================================
#  Seoul Airport — Mac 一键客户端配置
#  用法: bash mac.sh <订阅URL>       安装并启动
#        bash mac.sh --off           关闭代理
# ============================================================================
set -euo pipefail

SUB_URL="${1:-}"
CFG_DIR="$HOME/.config/mihomo"
CFG_FILE="$CFG_DIR/config.yaml"
PLIST_LABEL="com.seoul.airport.mihomo"
ACCESS_LOG="$HOME/Library/Logs/mihomo-access.log"

c_g(){ printf '\033[0;32m%s\033[0m\n' "$*"; }
c_y(){ printf '\033[1;33m%s\033[0m\n' "$*"; }
c_r(){ printf '\033[0;31m%s\033[0m\n' "$*"; }
die(){ c_r "错误: $*"; exit 1; }

service_name() {
  networksetup -listallnetworkservices 2>/dev/null | sed -n '2p'
}

disable_proxy() {
  local svc; svc="$(service_name)"
  sudo networksetup -setwebproxystate "$svc" off 2>/dev/null || true
  sudo networksetup -setsecurewebproxystate "$svc" off 2>/dev/null || true
  sudo networksetup -setsocksfirewallproxystate "$svc" off 2>/dev/null || true
  launchctl bootout "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || true
  pkill -f "mihomo -d ${CFG_DIR}" 2>/dev/null || true
  c_g "代理已关闭"
  exit 0
}

if [[ "${SUB_URL}" == "--off" ]]; then disable_proxy; fi

# 只更新订阅并重载内核，不触碰系统代理（无需 sudo）
if [[ "${SUB_URL}" == "--refresh" ]]; then
  if ! command -v mihomo >/dev/null 2>&1; then
    [[ -x "${HOME}/.local/bin/mihomo" ]] && export PATH="${HOME}/.local/bin:${PATH}" \
      || die "内核未安装，请先执行: bash mac.sh <订阅URL>"
  fi
  [[ -f "${CFG_DIR}/.suburl" ]] || die "未记录订阅地址，请执行: bash mac.sh <订阅URL>"
  URL=$(cat "${CFG_DIR}/.suburl")
  c_y "更新订阅: ${URL}"

  cp "$CFG_FILE" "${CFG_FILE}.bak" 2>/dev/null || true
  if curl -fsSL --max-time 30 "$URL" -o "${CFG_FILE}.tmp" && grep -q "proxies:" "${CFG_FILE}.tmp"; then
    mv "${CFG_FILE}.tmp" "$CFG_FILE"
  else
    rm -f "${CFG_FILE}.tmp"
    die "订阅下载失败，配置保持不变"
  fi
  if ! mihomo -t -d "$CFG_DIR" >/dev/null 2>&1; then
    cp "${CFG_FILE}.bak" "$CFG_FILE" 2>/dev/null || true
    die "新配置校验失败，已回滚旧配置"
  fi

  launchctl kickstart -k "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || die "内核重载失败"
  sleep 2
  c_g "订阅已更新，内核已重载（系统代理保持不变）"
  curl -s -x http://127.0.0.1:7890 --max-time 10 https://api.ipify.org 2>/dev/null \
    | sed 's/^/当前出口 IP: /'
  exit 0
fi

[[ -n "$SUB_URL" ]] || die "请提供订阅地址: bash mac.sh <订阅URL>"

# ---------- 1. Mihomo 内核 ----------
install_mihomo() {
  if command -v mihomo >/dev/null 2>&1; then return 0; fi
  if [[ -x "${HOME}/.local/bin/mihomo" ]]; then
    export PATH="${HOME}/.local/bin:${PATH}"
    return 0
  fi

  local arch tag origin url tmp
  case "$(uname -m)" in
    arm64) arch="arm64" ;;
    *)     arch="amd64" ;;
  esac
  tmp=$(mktemp -d)

  # 优先从订阅站点同源下载：能连上订阅说明该站点必然可达，通常远快于 GitHub
  origin=$(printf '%s' "$SUB_URL" | sed -E 's#^(https?://[^/]+).*#\1#')
  c_y "下载 mihomo 内核 (darwin-${arch})..."
  if curl -fL --max-time 300 --progress-bar \
        "${origin}/dl/mihomo-darwin-${arch}.gz" -o "${tmp}/mihomo.gz" 2>/dev/null; then
    c_g "已从订阅站点获取内核"
  else
    tag=$(curl -fsSL --max-time 20 https://api.github.com/repos/MetaCubeX/mihomo/releases/latest 2>/dev/null \
          | grep -o '"tag_name":[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\(v[^"]*\)".*/\1/')
    [[ -n "${tag:-}" ]] || tag="v1.19.34"
    url="https://github.com/MetaCubeX/mihomo/releases/download/${tag}/mihomo-darwin-${arch}-${tag}.gz"
    c_y "订阅站点无镜像，回退 GitHub..."
    curl -fL --max-time 600 --progress-bar "$url" -o "${tmp}/mihomo.gz" || die "内核下载失败: $url"
  fi

  gunzip -f "${tmp}/mihomo.gz"
  mkdir -p "${HOME}/.local/bin"
  install -m 755 "${tmp}/mihomo" "${HOME}/.local/bin/mihomo"
  rm -rf "$tmp"
  export PATH="${HOME}/.local/bin:${PATH}"
  command -v mihomo >/dev/null 2>&1 || die "mihomo 已下载到 ~/.local/bin，但不在 PATH 中"
}

install_mihomo
c_g "mihomo: $(mihomo -v 2>/dev/null | head -1)"

# ---------- 3. 拉取订阅 ----------
mkdir -p "$CFG_DIR" "$(dirname "$ACCESS_LOG")"
c_y "拉取订阅配置..."
curl -fsSL --max-time 30 "$SUB_URL" -o "$CFG_FILE.tmp" || die "订阅下载失败，检查 URL 是否可访问"
mv "$CFG_FILE.tmp" "$CFG_FILE"
grep -q "proxies:" "$CFG_FILE" || die "订阅内容异常（不是有效的 mihomo 配置）"
printf '%s' "$SUB_URL" > "${CFG_DIR}/.suburl"
c_g "配置已写入 $CFG_FILE"

# ---------- 4. 启动内核 ----------
mihomo -t -d "$CFG_DIR" >/dev/null 2>&1 || die "配置校验失败，检查订阅内容"
launchctl bootout "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || true
pkill -f "mihomo -d ${CFG_DIR}" 2>/dev/null || true
sleep 1

PLIST="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(command -v mihomo)</string>
    <string>-d</string><string>${CFG_DIR}</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>${ACCESS_LOG}</string>
  <key>StandardErrorPath</key><string>${ACCESS_LOG}</string>
</dict>
</plist>
PLISTEOF

launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || launchctl load -w "$PLIST" 2>/dev/null || true
sleep 2

# ---------- 5. 系统代理 ----------
SVC="$(service_name)"
if [[ -n "$SVC" ]]; then
  sudo networksetup -setwebproxy "$SVC" 127.0.0.1 7890 >/dev/null
  sudo networksetup -setsecurewebproxy "$SVC" 127.0.0.1 7890 >/dev/null
  sudo networksetup -setsocksfirewallproxy "$SVC" 127.0.0.1 7890 >/dev/null
  c_g "系统代理已开启（$SVC → 127.0.0.1:7890）"
else
  c_y "未识别网络服务，请手动设置 HTTP 代理 127.0.0.1:7890"
fi

# ---------- 6. 连通性验证 ----------
c_y "验证出口 IP..."
sleep 1
for i in 1 2 3; do
  OUT=$(curl -s --max-time 8 -x http://127.0.0.1:7890 https://api.ipify.org 2>/dev/null || true)
  if [[ -n "$OUT" ]]; then break; fi
  sleep 2
done
if [[ -n "${OUT:-}" ]]; then
  c_g "代理可用，当前出口 IP: $OUT"
else
  c_r "代理连通性验证失败，检查日志: $ACCESS_LOG"
  exit 1
fi

cat <<TIP

  ────────────────────────────────────────────
   已就绪
   代理端口 : 127.0.0.1:7890 (HTTP/SOCKS5 混合)
   关闭代理 : bash mac.sh --off
   切换节点 : 打开 http://127.0.0.1:9090/ui 或修改 config.yaml 后重启
  ────────────────────────────────────────────

TIP
MACEOF
  chmod 644 "${WEB_ROOT}/mac.sh"
}

# ==============================================================================
#  输出
# ==============================================================================

print_summary() {
  load_settings
  local subid
  subid=$(jq -r --arg n "$FIRST_CLIENT" '.users[] | select(.name == $n) | .sub_id' "$USERS_FILE" 2>/dev/null || echo "")

  hr
  echo -e "${BOLD}  Seoul Airport 部署完成${NC}"
  hr
  echo -e "  ${BOLD}服务器${NC}       ${SERVER_IP}"
  echo -e "  ${BOLD}节点名称${NC}     ${NODE_NAME}"
  echo -e "  ${BOLD}Reality${NC}      ${PORT_REALITY}/tcp   SNI=${SNI}"
  echo -e "  ${BOLD}Hysteria2${NC}    ${HY2_PORT}/udp"
  echo -e "  ${BOLD}订阅服务${NC}     ${SUB_PORT}/tcp"
  hr
  local sub_base="http://${SERVER_IP}:${SUB_PORT}"
  if [[ -f "/etc/letsencrypt/live/${SERVER_IP}.nip.io/fullchain.pem" ]]; then
    sub_base="https://${SERVER_IP}.nip.io:${SUB_PORT}"
  fi
  echo -e "  ${BOLD}Mihomo 订阅${NC}"
  echo -e "  ${sub_base}/${subid}/mihomo.yaml"
  echo -e "  ${BOLD}Sing-box 订阅${NC}"
  echo -e "  ${sub_base}/${subid}/singbox.json"
  echo -e "  ${BOLD}通用 Base64${NC}"
  echo -e "  ${sub_base}/${subid}/base64.txt"
  hr
  echo -e "  ${BOLD}Mac 一键配置${NC}"
  echo -e "  curl -fsSL ${sub_base}/mac.sh -o mac.sh"
  echo -e "  bash mac.sh ${sub_base}/${subid}/mihomo.yaml"
  hr
  echo -e "  ${YELLOW}务必在云控制台安全组放行:${NC}"
  echo -e "    TCP ${PORT_REALITY}   TCP ${SUB_PORT}   UDP ${HY2_PORT}"
  hr
  echo -e "  ${BOLD}常用命令${NC}"
  echo -e "    airport ls               用户与流量"
  echo -e "    airport add alice 100    添加用户（100GB 配额）"
  echo -e "    airport sub mac          查看订阅链接与二维码"
  echo -e "    airport info             节点信息"
  hr
}

print_user_info() {
  local name="$1"
  local uuid subid passes
  load_settings
  uuid=$(jq -r --arg n "$name" '.users[] | select(.name == $n) | .uuid' "$USERS_FILE")
  subid=$(jq -r --arg n "$name" '.users[] | select(.name == $n) | .sub_id' "$USERS_FILE")
  passes=$(jq -r --arg n "$name" '.users[] | select(.name == $n) | .hy2_password' "$USERS_FILE")

  hr
  echo -e "  ${BOLD}用户: ${name}${NC}"
  hr
  local sub_base="http://${SERVER_IP}:${SUB_PORT}"
  if [[ -f "/etc/letsencrypt/live/${SERVER_IP}.nip.io/fullchain.pem" ]]; then
    sub_base="https://${SERVER_IP}.nip.io:${SUB_PORT}"
  fi
  echo -e "  ${BOLD}Mihomo${NC}    ${sub_base}/${subid}/mihomo.yaml"
  echo -e "  ${BOLD}Sing-box${NC}  ${sub_base}/${subid}/singbox.json"
  echo -e "  ${BOLD}Base64${NC}    ${sub_base}/${subid}/base64.txt"
  echo
  echo -e "  ${DIM}VLESS  : ${uuid}${NC}"
  echo -e "  ${DIM}Hy2    : ${name}:${passes}${NC}"
  echo -e "  ${DIM}客户端标记: 名称=${NODE_NAME} SNI=${SNI} PBK=${REALITY_PUB} SID=${SHORT_ID}${NC}"

  local link
  link="vless://${uuid}@${SERVER_IP}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${SHORT_ID}&type=tcp#${NODE_NAME}"
  if command -v qrencode >/dev/null 2>&1; then
    echo
    qrencode -t ANSIUTF8 "$link" 2>/dev/null || true
  fi
  hr
}

# ==============================================================================
#  命令
# ==============================================================================

cmd_add() {
  local name="${1:-}" quota="${2:-0}"
  [[ -n "$name" ]] || die "用法: airport add <用户名> [配额GB]"
  load_settings
  add_user_internal "$name" "$quota"
  write_xray_config
  write_hysteria_config
  render_subs
  systemctl restart xray || die "Xray 重启失败"
  systemctl restart hysteria-server 2>/dev/null || true
  ok "用户 ${name} 已添加并生效"
  print_user_info "$name"
}

cmd_del() {
  local name="${1:-}" subid
  [[ -n "$name" ]] || die "用法: airport del <用户名>"
  load_settings
  user_exists "$name" || die "用户 ${name} 不存在"
  # 先取 sub_id，删除后取不到会误删订阅根目录
  subid=$(jq -r --arg n "$name" '.users[] | select(.name==$n) | .sub_id' "$USERS_FILE")
  remove_user_internal "$name"
  if [[ -n "$subid" && "$subid" != "null" && "$subid" =~ ^[a-f0-9]+$ ]]; then
    rm -rf "${WEB_ROOT:?}/${subid}"
  fi
  write_xray_config
  write_hysteria_config
  render_subs
  systemctl restart xray || die "Xray 重启失败"
  systemctl restart hysteria-server 2>/dev/null || true
  ok "用户 ${name} 已删除"
}

cmd_ls() {
  load_settings
  update_traffic
  hr
  echo -e "  ${BOLD}用户${NC}            ${BOLD}流量 / 配额${NC}"
  hr
  local name used quota disabled created used_h quota_h state rows=0
  while IFS="$SEP" read -r name quota disabled created; do
    if [[ -z "${name:-}" ]]; then continue; fi
    rows=$((rows + 1))
    used=$(user_used_bytes "$name")
    used_h=$(human_gb "${used:-0}")
    if [[ "${quota:-0}" -gt 0 ]]; then
      quota_h="${quota} GB"
    else
      quota_h="不限"
    fi
    if [[ "${disabled:-false}" == "true" ]]; then
      state="${RED}已停用${NC}"
    else
      state="${GREEN}正常${NC}"
    fi
    printf "  %-14s %s / %s   [%b]   %s\n" "$name" "$used_h" "$quota_h" "$state" "${created:--}"
  done < <(jq -r '.users[] | "\(.name)\u001f\(.quota_gb // 0)\u001f\(.disabled // false)\u001f\(.created // "-")"' "$USERS_FILE")
  hr
  echo -e "  ${DIM}共 ${rows} 个用户${NC}"
  hr
}

cmd_sub() {
  local name="${1:-}"
  [[ -n "$name" ]] || die "用法: airport sub <用户名>"
  user_exists "$name" || die "用户 ${name} 不存在"
  print_user_info "$name"
}

cmd_reset() {
  local name="${1:-}" quota="${2:-}" tmp
  [[ -n "$name" ]] || die "用法: airport reset <用户名> [新配额GB]"
  load_settings
  user_exists "$name" || die "用户 ${name} 不存在"

  if [[ -n "$quota" ]]; then
    [[ "$quota" =~ ^[0-9]+$ ]] || die "配额必须是整数 GB（0 表示不限）"
    tmp=$(mktemp)
    jq --arg n "$name" --argjson q "$quota" \
      '(.users[] | select(.name==$n) | .quota_gb) = $q' "$USERS_FILE" > "$tmp" \
      && mv "$tmp" "$USERS_FILE"
  fi

  tmp=$(mktemp)
  jq --arg n "$name" '(.users[] | select(.name==$n) | .disabled) = false' "$USERS_FILE" > "$tmp" \
    && mv "$tmp" "$USERS_FILE"

  tmp=$(mktemp)
  jq --arg k "${name}@airport" 'del(.users[$k])' "$TRAFFIC_FILE" > "$tmp" \
    && mv "$tmp" "$TRAFFIC_FILE"

  regenerate
  ok "用户 ${name} 已重置（流量清零、恢复启用）"
  print_user_info "$name"
}

cmd_traffic() {
  load_settings
  update_traffic
  enforce_quota
  cmd_ls
}

cmd_info() {
  load_settings
  hr
  echo -e "  ${BOLD}Seoul Airport 节点信息${NC}"
  hr
  echo -e "  服务器 IP    ${SERVER_IP}"
  echo -e "  节点名称     ${NODE_NAME}"
  echo -e "  Reality      ${PORT_REALITY}/tcp"
  echo -e "  伪装备注     ${SNI}"
  echo -e "  PublicKey    ${REALITY_PUB}"
  echo -e "  ShortId      ${SHORT_ID}"
  echo -e "  Hysteria2    ${HY2_PORT}/udp"
  echo -e "  Hy2 SNI      ${HY2_SNI}"
  echo -e "  订阅端口     ${SUB_PORT}/tcp"
  hr
  echo -e "  ${BOLD}服务状态${NC}"
  for s in xray hysteria-server nginx; do
    if systemctl is-active --quiet "$s" 2>/dev/null; then
      echo -e "    ${GREEN}●${NC} $s"
    else
      echo -e "    ${RED}●${NC} $s (未运行)"
    fi
  done
  hr
  echo -e "  ${BOLD}端口监听${NC}"
  ss -lntup 2>/dev/null | grep -E ":(${PORT_REALITY}|${HY2_PORT}|${SUB_PORT})[[:space:]]" | awk '{print "    "$0}' || true
  hr
}

cmd_uninstall() {
  echo -e "${YELLOW}即将卸载 Seoul Airport（保留 Xray/Hysteria 二进制）${NC}"
  read -r -p "确认? [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]] || { info "已取消"; exit 0; }

  systemctl stop xray 2>/dev/null || true
  systemctl disable xray 2>/dev/null || true
  systemctl stop hysteria-server 2>/dev/null || true
  systemctl disable hysteria-server 2>/dev/null || true
  rm -f "$NGINX_LINK" "$CRON_FILE" "$BIN_PATH"
  rm -rf "$WEB_ROOT" "$APP_HOME"
  nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  ok "已卸载（配置 $XRAY_CONF 与 $HY2_CONF 保留，可手动清理）"
}

cmd_cron_traffic() {
  # 必须先加载设置：enforce_quota 超限时会触发 regenerate 重写配置
  load_settings
  update_traffic
  enforce_quota
}

# ==============================================================================
#  入口
# ==============================================================================

install_self() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -n "$src" && -f "$src" && "$src" != /dev/fd/* && "$src" != /proc/* && "$src" != /dev/stdin ]]; then
    install -m 755 "$src" "$BIN_PATH"
    ok "管理命令已安装: airport"
  else
    warn "当前通过管道执行，未能安装 airport 命令；请下载脚本后重跑一次"
  fi
}

parse_args() {
  PORT_REALITY=443
  HY2_PORT=8443
  SUB_PORT=8080
  SNI="www.tesla.com"
  HY2_SNI="www.bing.com"
  FIRST_CLIENT="mac"
  FORCE_IP=""
  NODE_NAME="Seoul"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)      PORT_REALITY="${2:?}"; shift 2 ;;
      --hy2-port)  HY2_PORT="${2:?}"; shift 2 ;;
      --sub-port)  SUB_PORT="${2:?}"; shift 2 ;;
      --sni)       SNI="${2:?}"; shift 2 ;;
      --hy2-sni)   HY2_SNI="${2:?}"; shift 2 ;;
      --client)    FIRST_CLIENT="${2:?}"; shift 2 ;;
      --name)      NODE_NAME="${2:?}"; shift 2 ;;
      --ip)        FORCE_IP="${2:?}"; shift 2 ;;
      -h|--help)   sed -n '2,30p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null || true; exit 0 ;;
      *)           die "未知参数: $1" ;;
    esac
  done
}

main_install() {
  parse_args "$@"
  require_root
  echo
  echo -e "${BOLD}  Seoul Airport 安装程序${NC}"
  echo -e "${DIM}  Xray(VLESS+Reality) + Hysteria2 + 订阅分发${NC}"
  echo

  check_os
  prepare_dirs
  install_deps
  install_xray
  install_hysteria
  gen_keys
  init_data
  install_self
  if user_exists "$FIRST_CLIENT"; then
    info "用户 ${FIRST_CLIENT} 已存在，保留原有节点信息"
  else
    add_user_internal "$FIRST_CLIENT" 0
  fi
  write_xray_config
  write_hysteria_config
  setup_nginx
  setup_cron
  load_settings      # 从 settings.json 回读，确保渲染订阅时参数齐全
  regenerate
  start_services
  open_firewall
  publish_mac_script
  verify_install
  print_summary
}

main() {
  local cmd="${1:-install}"

  # 以 - 开头视为 install 的选项：bash install.sh --client mac
  case "$cmd" in
    -h|--help|help)
      sed -n '2,32p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null \
        || echo "用法: airport {install|add|del|ls|sub|traffic|info|uninstall}"
      return 0 ;;
  esac
  if [[ "$cmd" == -* ]]; then
    main_install "$@"
    return 0
  fi

  case "$cmd" in
    install)        shift || true; main_install "$@" ;;
    add)            shift; cmd_add "$@" ;;
    del|remove|rm)  shift; cmd_del "$@" ;;
    ls|list)        cmd_ls ;;
    sub)            shift; cmd_sub "$@" ;;
    reset)          shift; cmd_reset "$@" ;;
    traffic)        cmd_traffic ;;
    info)           cmd_info ;;
    uninstall)      cmd_uninstall ;;
    _cron_traffic)  cmd_cron_traffic ;;
    *) die "未知命令: ${cmd}（可用: install add del ls sub reset traffic info uninstall）" ;;
  esac
}

main "$@"

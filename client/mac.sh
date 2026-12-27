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

# ---------- 局域网网关模式 ----------
# 把本机当 HTTP 代理给手机/其他设备用：bash mac.sh --lan-on
CFG_LAN_MARK="${CFG_DIR}/.lan"
patch_lan() {
  [[ -f "$CFG_FILE" ]] || die "配置文件不存在: $CFG_FILE"
  local tmp="${CFG_FILE}.lan.tmp"
  if [[ "$1" == "on" ]]; then
    awk '/^allow-lan:/{print "allow-lan: true"; next}
         /^bind-address:/{print "bind-address: \"*\""; next}
         {print}' "$CFG_FILE" > "$tmp"
  else
    awk '/^allow-lan:/{print "allow-lan: false"; next}
         /^bind-address:/{print "bind-address: 127.0.0.1"; next}
         {print}' "$CFG_FILE" > "$tmp"
  fi
  mv "$tmp" "$CFG_FILE"
}

if [[ "${SUB_URL}" == "--lan-on" || "${SUB_URL}" == "--lan-off" ]]; then
  [[ -x "${HOME}/.local/bin/mihomo" ]] && export PATH="${HOME}/.local/bin:${PATH}"
  [[ -f "$CFG_FILE" ]] || die "未找到配置，请先执行: bash mac.sh <订阅URL>"
  if [[ "${SUB_URL}" == "--lan-on" ]]; then
    patch_lan on; touch "$CFG_LAN_MARK"
  else
    patch_lan off; rm -f "$CFG_LAN_MARK"
  fi
  mihomo -t -d "$CFG_DIR" >/dev/null 2>&1 || die "配置校验失败"
  launchctl kickstart -k "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || pkill -f "mihomo -d ${CFG_DIR}" 2>/dev/null || true
  sleep 2
  if [[ "${SUB_URL}" == "--lan-on" ]]; then
    LAN_IP=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo "")
    LAN_IP="${LAN_IP:-<本机局域网IP>}"
    c_g "局域网网关已开启: ${LAN_IP}:7890"
    c_y "手机端: 设置 → 无线局域网 → 当前网络 → 配置代理 → 手动 → 服务器 ${LAN_IP}，端口 7890"
    OUT=$(curl -s -x "http://${LAN_IP}:7890" --max-time 10 https://api.ipify.org 2>/dev/null || true)
    [[ -n "${OUT:-}" ]] && c_g "经 ${LAN_IP}:7890 出口 IP: ${OUT}" || c_y "局域网访问验证失败，检查本机 IP 或防火墙"
  else
    c_g "局域网网关已关闭（恢复为仅本机 127.0.0.1）"
  fi
  exit 0
fi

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
  if [[ -f "$CFG_LAN_MARK" ]]; then patch_lan on; fi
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

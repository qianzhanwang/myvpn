#!/usr/bin/env bash
# NAS 网关配置生成：拉订阅 → 打开 allow-lan（监听所有网卡）→ 写入 ./config/config.yaml
#
# 用法:
#   bash nas/setup.sh <订阅URL>    首次配置
#   bash nas/setup.sh --refresh    重新拉取（读 ./config/.suburl）
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG_DIR="$HERE/config"
CFG="$CFG_DIR/config.yaml"
SUB_FILE="$CFG_DIR/.suburl"

die(){ echo "错误: $*" >&2; exit 1; }

ARG="${1:-}"
mkdir -p "$CFG_DIR"

if [[ "$ARG" == "--refresh" ]]; then
  [[ -f "$SUB_FILE" ]] || die "未记录订阅地址，请先执行: bash nas/setup.sh <订阅URL>"
  URL="$(cat "$SUB_FILE")"
elif [[ -n "$ARG" ]]; then
  URL="$ARG"
  printf '%s' "$URL" > "$SUB_FILE"
else
  echo "用法: bash nas/setup.sh <订阅URL> | --refresh" >&2
  exit 1
fi

echo "拉取订阅: $URL"
curl -fsSL --max-time 30 "$URL" -o "$CFG_DIR/config.raw" || die "订阅下载失败"
grep -q "proxies:" "$CFG_DIR/config.raw" || die "订阅内容不是 mihomo 配置"

# 网关模式：允许局域网设备连接，监听所有网卡
awk '/^allow-lan:/{print "allow-lan: true"; next}
     /^bind-address:/{print "bind-address: \"*\""; next}
     {print}' "$CFG_DIR/config.raw" > "$CFG"
rm -f "$CFG_DIR/config.raw"

echo "已写入: $CFG"
echo "下一步: cd $(cd "$HERE/.." && pwd) && docker compose -f nas/docker-compose.yml up -d"
echo "然后:   curl -x http://<NAS_IP>:7890 https://api.ipify.org"

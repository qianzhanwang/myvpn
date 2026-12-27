#!/usr/bin/env bash
# 从模板渲染 mihomo 客户端配置
#
# 用法:
#   bash client/config/render.sh --env client/config/.env --out ~/.config/mihomo/config.yaml
#   bash client/config/render.sh --env client/config/.env            # 输出到 stdout
#   SERVER_IP=... VLESS_UUID=... bash client/config/render.sh        # 纯环境变量
#
# 变量说明见 client/config/.env.example；.env 已在 .gitignore 中，不要提交。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TPL="$HERE/mihomo.tpl.yaml"
ENVFILE=""
OUT=""

die() { echo "错误: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENVFILE="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --tpl) TPL="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "未知参数: $1（支持 --env / --out / --tpl）" ;;
  esac
done

[[ -f "$TPL" ]] || die "模板不存在: $TPL"

if [[ -n "$ENVFILE" ]]; then
  [[ -f "$ENVFILE" ]] || die "env 文件不存在: $ENVFILE"
  set -a
  # shellcheck disable=SC1090
  . "$ENVFILE"
  set +a
fi

: "${REALITY_PORT:=443}"
: "${HY2_PORT:=8443}"
: "${REALITY_SNI:=www.tesla.com}"
: "${HY2_SNI:=www.bing.com}"
: "${CLIENT_NAME:=client}"

for k in SERVER_IP VLESS_UUID REALITY_PBK REALITY_SID HY2_PASSWORD; do
  [[ -n "${!k:-}" ]] || die "缺少变量 ${k}（参考 client/config/.env.example）"
done

out="$(cat "$TPL")"
out="${out//\{\{SERVER_IP\}\}/$SERVER_IP}"
out="${out//\{\{REALITY_PORT\}\}/$REALITY_PORT}"
out="${out//\{\{VLESS_UUID\}\}/$VLESS_UUID}"
out="${out//\{\{REALITY_SNI\}\}/$REALITY_SNI}"
out="${out//\{\{REALITY_PBK\}\}/$REALITY_PBK}"
out="${out//\{\{REALITY_SID\}\}/$REALITY_SID}"
out="${out//\{\{HY2_PORT\}\}/$HY2_PORT}"
out="${out//\{\{HY2_PASSWORD\}\}/$HY2_PASSWORD}"
out="${out//\{\{HY2_SNI\}\}/$HY2_SNI}"
out="${out//\{\{CLIENT_NAME\}\}/$CLIENT_NAME}"

leftover="$(grep -o '{{[A-Z_]*}}' <<<"$out" | sort -u | tr '\n' ' ' || true)"
[[ -z "$leftover" ]] || die "仍有未替换的占位符: ${leftover}"

if [[ -n "$OUT" ]]; then
  mkdir -p "$(dirname "$OUT")"
  printf '%s\n' "$out" > "$OUT"
  echo "已写入 ${OUT}" >&2
else
  printf '%s\n' "$out"
fi

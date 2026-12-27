#!/usr/bin/env bash
# enable-https.sh — 给订阅服务加 HTTPS（Let's Encrypt，HTTP-01 验证，webroot 方式）
#
# 为什么要它：iOS 的 ATS 默认禁止 App 访问明文 HTTP，订阅链接必须是 https。
# 在没有域名的情况下，用 <IP>.nip.io 这种把 IP 写进域名的免费解析来签发证书。
#
# 用法（在服务器上，root）:
#   bash enable-https.sh                     # 自动用 <server_ip>.nip.io
#   bash enable-https.sh vpn.example.com     # 有自己的域名
#
# 幂等：重复执行只会续签/重写配置，不会破坏已有配置。
set -euo pipefail

SETTINGS_FILE="${SETTINGS_FILE:-/opt/airport/data/settings.json}"
NGINX_SITE="${NGINX_SITE:-/etc/nginx/sites-available/airport}"
WEB_ROOT="${WEB_ROOT:-/var/www/airport-sub}"
ACME_ROOT="${ACME_ROOT:-/var/www/html}"

die() { echo "错误: $*" >&2; exit 1; }
ok()  { echo "  [OK] $*"; }

[[ $EUID -eq 0 ]] || die "需要 root"

SERVER_IP="${1:-}"
if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP=$(jq -r '.server_ip // empty' "$SETTINGS_FILE" 2>/dev/null || true)
fi
[[ -n "$SERVER_IP" ]] || die "拿不到服务器 IP，请显式传入域名/主机名: bash enable-https.sh <domain>"

DOMAIN="${2:-${SERVER_IP}.nip.io}"
SUB_PORT=$(jq -r '.sub_port // 8080' "$SETTINGS_FILE" 2>/dev/null || echo 8080)
CERT_DIR="/etc/letsencrypt/live/${DOMAIN}"

echo "域名: ${DOMAIN}  订阅端口: ${SUB_PORT}"

# 1. 证书
if [[ ! -f "${CERT_DIR}/fullchain.pem" ]]; then
  command -v certbot >/dev/null 2>&1 || {
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot
  }
  mkdir -p "${ACME_ROOT}/.well-known/acme-challenge"
  certbot certonly --webroot -w "$ACME_ROOT" -d "$DOMAIN" \
    --non-interactive --agree-tos --email "admin@${DOMAIN}" --no-eff-email >/dev/null
  ok "证书已签发: ${CERT_DIR}"
else
  ok "证书已存在: ${CERT_DIR}"
fi

# 2. 订阅站点改为 SSL
cat > "$NGINX_SITE" <<NGINX
server {
    listen ${SUB_PORT} ssl default_server;
    listen [::]:${SUB_PORT} ssl default_server;
    server_name _;

    ssl_certificate     ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;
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
ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/airport

# 3. 80 端口把 http://IP 的请求 301 到 HTTPS 订阅地址
cat > /etc/nginx/sites-available/airport-http <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name ${SERVER_IP};
    return 301 https://${DOMAIN}:${SUB_PORT}\$request_uri;
}
NGINX
ln -sf /etc/nginx/sites-available/airport-http /etc/nginx/sites-enabled/airport-http

# 4. 续期后自动 reload nginx
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

nginx -t >/dev/null 2>&1 || die "Nginx 配置校验失败"
systemctl reload nginx
ok "nginx 已重载，订阅地址: https://${DOMAIN}:${SUB_PORT}/<sub_id>/..."

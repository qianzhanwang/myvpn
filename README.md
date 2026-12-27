# MyVPN

自建跨境代理的工程化仓库：**服务端一键部署** + **多端客户端接入** + **客户端配置模板**。

当前实现为「Seoul Airport」——在海外 VPS 上自建一套**多用户、多协议、带订阅和流量控制**的跨境出口，Mac / Windows 一条命令接入。

不是传统 VPN。走的是代理模式（mihomo + 系统代理），不装虚拟网卡、不用重启，开关秒级生效 —— 对外贸/跨境办公这类用途，比 WireGuard 那种特征明显的隧道更耐封锁。

---

## 架构

```
Mac (mihomo)                    首尔 VPS (Debian 13)
  ├── VLESS + Reality ──443/tcp──►  Xray-core  ─┐
  └── Hysteria2 ───────8443/udp──►  Hysteria2  ─┼─► 出口
                                    Nginx :8080 ─┘  (订阅分发)
                                        │
                                    Xray Stats API (10085, 仅本机)
```

| 组件 | 作用 | 为什么选它 |
|---|---|---|
| **VLESS + Reality** | 主线路 | 不需要域名和证书；TLS 指纹与真实大站完全一致，主动探测也难识别 |
| **Hysteria2** | 备用线路 | QUIC/UDP，丢包率高时速度明显优于 TCP，适合跨境弱网 |
| **Nginx** | 订阅分发 | 每用户独立随机 token 路径，输出 Mihomo / Sing-box / Base64 三种格式 |
| **Xray Stats API** | 流量统计 | 按用户累计上下行，超配额自动停用 |

---

## 当前部署

| 项 | 值 |
|---|---|
| 服务器 | `<SERVER_IP>`（腾讯云 CVM / 首尔 / Debian 13 / x86_64） |
| Reality | `443/tcp`，伪装目标 `www.tesla.com` |
| Hysteria2 | `8443/udp`，自签证书 SNI `www.bing.com` |
| 订阅服务 | `8080/tcp`（HTTPS，Let's Encrypt 证书，主机名 `<SERVER_IP>.nip.io`） |
| SSH | `ssh seoul`（密钥登录，密码通道已关闭） |
| 配置目录 | 服务器 `/opt/airport/data/` |

完整的部署过程、参数与踩坑记录见 [docs/部署记录.md](docs/部署记录.md)。

---

## 快速开始（新机器部署）

```bash
# 1. 上传并执行（Debian 12/13，root）
scp server/install.sh root@<服务器IP>:/root/
ssh root@<服务器IP> 'bash /root/install.sh'
```

常用参数：

```bash
bash server/install.sh --client alice          # 首个用户名（默认 mac）
bash server/install.sh --port 8443             # Reality 端口（默认 443，被封时换）
bash server/install.sh --sni www.tesla.com     # Reality 伪装目标（默认）
bash server/install.sh --hy2-sni www.bing.com  # Hysteria2 自签证书 SNI
bash server/install.sh --hy2-port 8443         # Hysteria2 UDP 端口
bash server/install.sh --sub-port 8080         # 订阅服务端口
bash server/install.sh --name "Tokyo"          # 节点显示名称
bash server/install.sh --ip 1.2.3.4            # 自动取不到公网 IP 时手动指定
```

装完会打印订阅地址、Mac 一键命令、需要放行的端口。

> **重装是幂等的**：Reality 密钥、Hysteria2 证书、用户数据都会复用，已分发的订阅不会失效。

**别忘了云安全组**：`TCP 443`、`TCP 8080`、`UDP 8443`。这是最容易漏、也最容易被误判成"脚本有 bug"的一步。

### 给订阅加 HTTPS（iOS 必需）

iOS 的 ATS 默认禁止 App 访问明文 HTTP —— 很多 iOS 客户端会直接报「无法访问该订阅链接」，而且**请求根本不会发到服务器**（nginx 日志里没有记录）。解决办法：

```bash
ssh root@<服务器IP> 'bash enable-https.sh'
```

脚本用 HTTP-01 方式向 Let's Encrypt 申请 `<服务器IP>.nip.io` 的证书（IP 嵌在域名里的公共解析，不需要自己买域名），然后把 8080 站点切成 SSL，并为 `http://IP` 加 301 跳转。`install.sh` 之后重跑时若检测到证书，会自动保持 HTTPS 配置。

---

## 客户端接入（macOS）

```bash
git clone https://github.com/qianzhanwang/myvpn.git && cd myvpn
bash client/mac.sh https://<服务器IP>.nip.io:8080/<你的sub_id>/mihomo.yaml
```

脚本依次完成：下载内核 → 拉订阅 → 注册开机自启（launchd）→ 开系统代理 → 校验出口 IP。

```bash
bash client/mac.sh --refresh  # 仅更新订阅并重载内核（服务器改了配置后用，无需 sudo）
bash client/mac.sh --off      # 关闭代理并清理系统代理
bash client/mac.sh --lan-on   # 开启局域网网关：手机/其他设备可把本机当 HTTP 代理
bash client/mac.sh --lan-off  # 关闭局域网网关
```

**把 Mac 当网关（给 iPhone 等设备用）**：`--lan-on` 会打开 mihomo 的 `allow-lan`、把 `bind-address` 改成 `*`，并打印本机局域网 IP。手机连同一 WiFi 后在「设置 → 无线局域网 → 当前网络 → 配置代理 → 手动」里填 `<Mac 局域网 IP>:7890` 即可，不需要装任何 App。`--refresh` 会自动保留这个开关（订阅会把 `allow-lan` 冲回 false，脚本会重新打开）。限制：仅同一 WiFi 下有效；系统 HTTP 代理只接管 HTTP/HTTPS，不覆盖 UDP 流量。

**开机自动生效**：内核注册为 LaunchAgent（`RunAtLoad` + `KeepAlive`），系统代理写入网络设置持久保存。重启登录后代理自动就位，**不需要重新执行脚本**。只有服务器侧配置变更（加用户、换 SNI、换端口）时才需要 `--refresh`。

内核下载**优先走订阅站点同源**（`/dl/mihomo-darwin-<arch>.gz`），失败才回退 GitHub —— 因为国内直连 GitHub 实测 5 分钟只下了 888K，而走首尔中转是 11 秒。

订阅格式：

| 格式 | 路径后缀 | 适用客户端 |
|---|---|---|
| Mihomo | `/mihomo.yaml` | Clash Verge、Mihomo Party、Stash |
| Sing-box | `/singbox.json` | Sing-box、Karing（含 TUN 入站，可全局接管） |
| Base64 | `/base64.txt` | v2rayN、Shadowrocket、NekoBox |

---

## 客户端接入（Windows）

```powershell
powershell -ExecutionPolicy Bypass -File .\client\win.ps1 https://<服务器IP>.nip.io:8080/<你的sub_id>/mihomo.yaml

powershell -ExecutionPolicy Bypass -File .\client\win.ps1 -Refresh   # 重新拉订阅并重启
powershell -ExecutionPolicy Bypass -File .\client\win.ps1 -Off       # 关闭代理
```

脚本依次完成：下载 mihomo 内核 → 拉订阅 → 后台启动（127.0.0.1:7890）→ 写系统代理 → 注册开机自启（HKCU Run）→ 校验出口 IP。

- 不需要管理员权限：系统代理、开机自启都写在 `HKCU`
- 内核**优先从订阅站点镜像下载**（`/dl/mihomo-windows-amd64-compatible.zip`），失败才回退 GitHub —— Windows 机器首次接入时还没有代理，直连 GitHub 往往很慢
- 走系统代理模式，不装虚拟网卡。想要全局 TUN（覆盖 UDP、游戏、部分不遵循代理的 App），用 Clash Verge Rev 导入同一份订阅
- 关闭方式有两种：`-Off`（彻底停内核 + 清代理 + 取消自启），或只关代理保留内核

图形界面党可以直接用 **Clash Verge Rev** / **Mihomo Party** 导入 `mihomo.yaml`，内置 TUN 一键开启，比脚本更适合日常桌面使用。

---

## 客户端接入（NAS 网关）

Mac 会睡眠断网、手机装不了客户端时，用一台常开的 NAS 当局域网代理网关：

```bash
git clone https://github.com/qianzhanwang/myvpn.git && cd myvpn
bash nas/setup.sh "https://<服务器IP>.nip.io:8080/<你的sub_id>/mihomo.yaml"
cd nas && docker compose up -d
```

然后在局域网设备上把代理指向 `NAS_IP:7890`。详细步骤与各平台入口见 [nas/README.md](nas/README.md)。

---

## 客户端配置（模板与凭据）

服务端 `/sub` 接口下发的配置与 `client/config/mihomo.tpl.yaml` 等价。需要离线生成或手工微调时：

```bash
cp client/config/.env.example client/config/.env   # 填 SERVER_IP / VLESS_UUID / REALITY_PBK / REALITY_SID / HY2_PASSWORD
bash client/config/render.sh --env client/config/.env --out ~/.config/mihomo/config.yaml
```

`.env` 已在 `.gitignore` 中，真实凭据不会入库。取值来源：服务器上 `airport info`，或 `/opt/airport/data/{settings,users}.json`。

---

## 命令速查

服务器上（`ssh seoul` 之后）：

```bash
airport ls                 # 用户列表 + 实时流量
airport add alice          # 添加用户（不限流量）
airport add bob 100        # 添加用户（100GB 配额，超出自动停用）
airport sub alice          # 该用户订阅地址 + 终端二维码
airport del bob            # 删除用户
airport traffic            # 立即刷新流量并执行配额检查
airport info               # 节点参数、服务状态、端口监听
airport uninstall          # 卸载
```

本机（macOS）：

```bash
bash client/mac.sh <订阅URL>       # 安装/更新并开启
bash client/mac.sh --off          # 关闭
launchctl kickstart -k gui/$(id -u)/com.seoul.airport.mihomo   # 重启内核
tail -f ~/Library/Logs/mihomo-access.log                       # 实时日志
```

---

## 目录结构

```
myvpn/
├── README.md
├── .gitignore
├── server/
│   ├── install.sh              # 服务端单文件：一键安装 + airport 管理 CLI
│   └── enable-https.sh         # 给订阅服务签发 Let's Encrypt 证书并切 HTTPS
├── client/
│   ├── mac.sh                  # macOS 客户端（由 install.sh heredoc 生成）
│   ├── win.ps1                 # Windows 客户端（一键接入，无需管理员）
│   └── config/
│       ├── mihomo.tpl.yaml     # 客户端配置模板（占位符）
│       ├── render.sh           # 用 .env 渲染出 config.yaml
│       └── .env.example        # 凭据模板（真实 .env 不入库）
├── nas/
│   ├── docker-compose.yml      # NAS 常驻网关（mihomo 容器，host 网络）
│   ├── setup.sh                # 拉订阅并自动开启 allow-lan
│   └── README.md               # 群晖/飞牛/Unraid 接入步骤
└── docs/
    ├── 运维.md                  # 用户管理、流量、订阅、配置变更、备份
    ├── 排障.md                  # 分层排查法 + 现象对照表 + 实战案例
    └── 部署记录.md              # 本次部署的完整过程与踩坑
```

`server/install.sh` 是服务端的事实来源 —— `client/mac.sh` 内嵌在它的 heredoc 里，改动请改 `server/install.sh` 后重新提取：

```bash
awk '/<<.MACEOF.$/{f=1;next} /^MACEOF$/{f=0} f' server/install.sh > client/mac.sh && chmod +x client/mac.sh
```

---

## 安全与合规

- 用户凭据（UUID / 密码 / 订阅 token）全部随机生成，`/opt/airport/data` 权限 600
- 订阅路径是不可枚举的随机 token，不要公开传播
- 默认屏蔽 BT 协议与内网地址转发，避免服务器被投诉或当作跳板
- SSH 已强制密钥登录、禁用密码通道、限制 root 只能密钥登录
- 本仓库已脱敏：真实服务器 IP、UUID、密码、订阅 token、Reality 密钥均不在库中，模板只保留占位符
- 仅用于自身合法的跨境贸易与办公访问，请遵守服务器所在地法律、云服务商条款及你所在地区的规定

---

## 文档索引

| 文档 | 什么时候看 |
|---|---|
| [docs/运维.md](docs/运维.md) | 加人、改配额、换端口/SNI、看流量、备份迁移 |
| [docs/排障.md](docs/排障.md) | 连不上、很慢、突然不通 |
| [docs/部署记录.md](docs/部署记录.md) | 想知道这台机器到底装了什么、为什么这么配 |

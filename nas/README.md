# NAS 网关（Docker）

在常开的 NAS 上跑 mihomo，作为**局域网代理网关**：手机、电脑把系统代理或 Wi-Fi 代理指向 `NAS_IP:7890` 即可，不装任何客户端。

相比「Mac 当网关」：NAS 24 小时在线，不会因为它们睡眠而断网。

## 步骤

```bash
# 1. 在 NAS 上拿到本仓库
git clone https://github.com/qianzhanwang/myvpn.git && cd myvpn

# 2. 拉订阅并自动打开 allow-lan（网关模式）
bash nas/setup.sh "https://<SERVER_IP>.nip.io:8080/<sub_id>/mihomo.yaml"

# 3. 启动内核
cd nas && docker compose up -d

# 4. 验证（在局域网任意机器上）
curl -x http://<NAS_IP>:7890 https://api.ipify.org
# 期望输出: 43.155.178.65
```

## 各平台入口

| 平台 | 做法 |
|---|---|
| 群晖 DSM 7.2+ | Container Manager → 项目 → 新增 → 路径选 `myvpn/nas` → 使用已有 `docker-compose.yml` → 启动 |
| 飞牛 fnOS / Unraid / TrueNAS | SSH 进 NAS，`cd myvpn/nas && docker compose up -d` |
| 老版本 `docker-compose` | 把命令中的 `docker compose` 换成 `docker-compose` |

## 客户端指向

- **iPhone**：设置 → 无线局域网 → 当前网络 ⓘ → 配置代理 → 手动 → 服务器 `<NAS_IP>`，端口 `7890`
- **Windows**：设置 → 网络和 Internet → 代理 → 手动 → `<NAS_IP>:7890`
- **Mac**：系统设置 → 网络 → 详细信息 → 代理 → 网页代理 (HTTP) 填 `<NAS_IP>:7890`

## 注意事项

- `network_mode: host` 必须保留，否则局域网访问不到 7890
- **给 NAS 在路由器里绑固定 IP（DHCP 静态分配）**，否则 IP 变了所有客户端都要重配
- 镜像拉不动可以换 `ghcr.io/metacubex/mihomo:v1.19.34`，或把 `v1.19.36` 换成 `latest`
- 若容器反复重启：`docker logs mihomo-gateway` 看是不是配置路径问题；可尝试给 compose 的 service 加一行
  `command: ["-d", "/root/.config/mihomo"]`
- 服务器侧改过配置（加用户、换端口、换 SNI）后：
  ```bash
  bash nas/setup.sh --refresh && docker restart mihomo-gateway
  ```
- 安全：开了 `allow-lan` 后**同一局域网内任何设备都能用这个代理口**，家里没问题，别把 NAS 的 7890 暴露到公网（不要做端口映射）
- 限制：系统 HTTP 代理只接管 HTTP/HTTPS，UDP 类流量不覆盖；只适用于局域网内

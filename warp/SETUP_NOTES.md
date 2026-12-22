# FlClash WARP 自动优选版 — 配置与操作注意事项

本分支在原版 FlClash（Concord Rust 内核）基础上内置了 **`WarpSpeedOptimizer`**（移植自 Lumina Android 的亚太 WARP 优选策略），并配套了免编译自定义分流扩展脚本 [`warp-yt-tg-play.js`](./warp-yt-tg-play.js)。

---

## 一、推荐架构：远程订阅 + 扩展脚本（保留流量条，免重编改规则）

**不要把分流规则写死进 App 或改导入本地 YAML**（本地导入会丢失远程订阅的 `Subscription-Userinfo` 流量统计条，且无法一键同步订阅）。

正确用法（Android / Windows 通用）：
1. 正常通过订阅链接导入远程订阅（如 `GCP-US-200G`），即可完整保留「已用 / 总流量」与到期时间显示。
2. 进入 **配置 → 右上角「配置资源」→ 脚本 → 添加（从文件或 URL 导入）**，导入本仓库的 [`warp/warp-yt-tg-play.js`](./warp-yt-tg-play.js)。
3. 回到 **配置** 页，**长按远程订阅 → 扩展 → 扩展脚本**，选中刚导入的脚本，点右上角 **「立即应用」**。
4. 以后任何时候想增删分流域名，直接在 **脚本编辑器** 修改顶部 `EXTRA_WARP_DOMAINS` / `EXTRA_DIRECT_DOMAINS` 保存即可，或在 **扩展 → 附加规则** 可视化添加单条规则，**无需重新编译 App**。

---

## 二、防封号分流原则（哪些该走 WARP，哪些必须走 VPS）

| 分组 | 默认出口 | 适用场景 | 原因 |
| :--- | :--- | :--- | :--- |
| **`🎬 YouTube/TG/Play (WARP)`** | `WARP-1/2/3`（不足 2.0 MB/s 自动回退 VPS） | YouTube、Telegram（含官方 DC IP 段）、Google Play 商店下载、Cloudflare 测速（可选 GitHub 大文件） | 流量消耗最大，且对 Cloudflare WARP 数据中心 IP 容忍度高，可省下 90%+ VPS 流量 |
| **`🚀 海外默认 (VPS)`** | 干净 VPS（保留全部节点含 `NoSLA-VPNGate-443`） | Facebook、Meta/Instagram、Muse、ChatGPT / Claude / Gemini / Grok、Twitter(X)、Google 账号登录、金融/购物等 | 账号风控严格，使用 WARP 共享 IP 极易触发验证或封号 |

---

## 三、关键操作注意事项与避坑清单

### 1. Android 端建议关闭「VPN 系统代理」
* 路径：**工具 → 网络 → VPN → 关闭「系统代理」**。
* 原因：开启后 Android 会把 HTTP 流量绕回本机 `127.0.0.1:7890`，与 TUN 路径不一致且容易影响部分 App/下载器；关闭后全部 App 原生走 `tun0`（已自动对齐 **`MTU 1280 + BBR`**）。

### 2. Google Play 商店下载卡在 0% 的根因与规避
* **根因**：`GEOSITE,cn` 包含部分 Google 中国域名（如 `services.googleapis.cn`）。若未前置覆盖，Play 商店请求下载地址时走国内直连，Google 会下发国内运营商内网 GGC 缓存地址（`*.xn--ngstr-lra8j.com` → 国内 IP）；若后续 `GEOIP,CN` 带了 `no-resolve` 或命中代理，海外节点去连国内内网 GGC 会直接丢包超时（`CronetUrlRequest: net::ERR_TIMED_OUT`）。
* **正确配置**（`warp-yt-tg-play.js` 已内置）：
  1. 把 `services.googleapis.cn`、`googleapis.cn`、`dl.google.com`、`gvt1.com`、`play*.googleapis.com`、`xn--ngstr-lra8j.com` 等全部放在 `GEOSITE,cn` **之前**；
  2. `GEOIP,CN,DIRECT` **不要加 `no-resolve`**；
  3. 修改规则后如果 Play 商店仍卡住，**系统设置里「强行停止」一次 Google Play 商店**清掉旧 CDN 缓存链接，再重新点下载即可满速。

### 3. 切勿在代理组里给 WARP 配置后台 `url-test` / `fallback`
* 多个 `WARP-1/2/3` 共用同一份 WireGuard 私钥；如果同时有后台 `url-test`/`fallback` 组并发握手探测，Cloudflare 会把刚建好的会话互相踢掉，表现为「面板延迟低但看视频卡顿」。
* 本脚本已移除所有后台探测组，统一由内置 `WarpSpeedOptimizer` 串行按节点名先测延迟（绝不把线上流量切到超时节点），达标后再轻量测速。

### 4. 传输栈自动对齐说明
* 启动后 `WarpSpeedOptimizer` 会自动确保：
  * Android `tun0` / Desktop TUN：`MTU = 1280`、`congestion-controller = bbr`；
  * `WARP-*` 节点：`mtu: 1280`、`persistent-keepalive: 15`、`remote-dns-resolve: true`、`dns: [1.1.1.1, 8.8.8.8, 1.0.0.1]`、`ip-stack.congestion-controller: bbr` 及 AmneziaWG `i1` 伪装；
  * 当检测到订阅绑定了扩展脚本时，优选器仅维护 `WARP-*` 代理块，不会篡改脚本定义的分流规则与 DNS。
* **手动重测**：点击顶部弹出的优选结果 Banner，可随时手动触发一轮优选。

### 5. 移动网络（联通 4G/5G）实测与 IPv6 / MASQUE 说明
* **不同运营商对 Cloudflare WARP 路由差异很大**：
  * 上海电信宽带 Wi-Fi 下，AWG IPv4（`8.35.211.x:2408` / `8.39.125.x:2408`）直连新加坡 `SIN`，实测 **`83ms` / `13–17 MB/s`**；
  * 联通 4G（`3gnet`）下，Cloudflare 全部 IPv4 与 IPv6（`2606:4700:d0/d1` 及 `2606:4700:103/104`）均绕美西 `LAX`（`294–404ms`），实测 AWG IPv4 约 `0.41–0.55 MB/s`、MASQUE H3 IPv4 约 `0.19 MB/s`、MASQUE H3 IPv6 约 `0.30 MB/s`、MASQUE H2 TCP 约 `0.23 MB/s`，均低于 `2.0 MB/s` 流畅门槛。
* **自动兜底策略**：切到联通 4G 后优选器会自动实测并在 2 轮不达标时无感回退到 `NoSLA-HY2-443`（实测 `174ms` / `4.62 MB/s`），同时把 WARP 种子端点和 AWG 预设重置回 `dns`；当你切回 Wi-Fi 时自动清空冷却表并在数秒内恢复 `SIN` 高速 WARP。
* **IPv6 建议**：普通双栈网络无需手动打开 `VPN → IPv6`（实测联通 4G 下 IPv6 WARP 同样绕 `LAX` 且延迟更高）。

### 6. Android 覆盖安装与签名说明
* **GitHub Actions 发布的 APK**：若仓库未配置固定的 `KEYSTORE` Secret，每次 Actions 构建会生成临时签名，安装新版时若提示签名不一致（`INSTALL_FAILED_UPDATE_INCOMPATIBLE`），需先卸载旧版再装，或为仓库配置固定 `KEYSTORE` / `KEY_ALIAS` / `STORE_PASSWORD` / `KEY_PASSWORD` Secrets。
* **首次安装**：启动 VPN 弹出系统「网络连接请求」时点确定授权；首次若已弹出授权框但未点击，新版优选器会自动检测本地代理端口未就绪并跳过误判，授权后正常启动即可。
* **本地快速构建（Windows 改 Dart 调试）**：可复用同一版本预编译的 `arm64-v8a` 原生 `.so`（`libconcord.so`、`libconcord_tsnet.so`、`libcore_jni.so`、`libnative.so`）与本地固定 keystore，Windows 上加上 `-Dorg.gradle.project.kotlin.incremental=false` 避免 Kotlin 增量缓存文件锁报错，热缓存下约 1 分钟可出 APK 并 `adb install -r` 直接覆盖升级。

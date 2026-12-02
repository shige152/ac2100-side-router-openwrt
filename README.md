# Redmi AC2100 纯有线旁路由方案（ImmortalWrt 24.10 裁剪版 + Nikki 扩展）

针对 **中国移动千兆宽带（B8660L 主光猫路由 + B6730L 从机 AP）** 场景设计的零侵入透明旁路由工程：

*   **物理零侵入**：B8660L 与 B6730L 配置完全不动；AC2100 纯有线接入并彻底剥离 Wi-Fi 驱动与子系统，避免无线中断和 NAT 抢占导致断流。
*   **源码级深度减法**：基于 ImmortalWrt `openwrt-24.10` 云端源码裁剪，剥离 Wi-Fi（`kmod-mt7603`/`kmod-mt7615`/`wpad`）、USB、调试符号及 `mihomo` 无用 `with_gvisor` TUN 栈，保留 100MB+ 空闲内存余量 + 32MB `zram` 气囊，内核体积 `< 4MB`。
*   **自研 Nikki 伴侣插件（`luci-app-nikki-ac2100`）**：
    *   **三源配置合成器（`synth.uc`）**：统一合并 **机场订阅（`proxy-providers`）+ 自建节点（YAML）+ SOCKS5 节点 + 自定义规则**，始终保证策略组非空。
    *   **纯 IPv4 防漏防绕过 DNS**：默认 `Fake-IP` + 二进制 `.mrs` 规则集；智能把命中非直连自定义规则的域名优先置顶走 `fake-ip`，其余国内域名直连绕过 `nftables`。
    *   **原子校验重载（`apply.sh`）**：保存前强制运行 `mihomo -t`，校验不通过绝不覆盖线上生效配置。
    *   **128MB 内存看门狗（`watchdog.sh`）**：连续两次超出 RSS 或低于可用内存阈值时自动冷却保护并重启 Nikki。
    *   **GitHub 远端一键 OTA 热更新（`self-update.sh`）**：支持在 LuCI 网页直接检查并热更新插件，先校验 SHA256 与白名单路径，严格保留 `/etc/config/nikki_ac2100`，Mihomo 代理不断流。

---

## 目录结构

*   `firmware/`：ImmortalWrt 24.10 裁剪 diffconfig（`configs/ac2100-side-router.config`）、源码补丁脚本（`scripts/patch-immortalwrt.sh`）及产物校验脚本（`scripts/verify-build.sh`）。
*   `packages/luci-app-nikki-ac2100/`：AC2100 伴侣插件源码（LuCI 视图、RPCD ucode 后端、合成器、看门狗、旁路由首启调优）。
*   `.github/workflows/build-ac2100-immortalwrt.yml`：GitHub Actions 云端自动编译工作流。
*   `scripts/deploy-plugin.ps1`：Windows 本地一键 SSH 热部署插件脚本（改插件无需重编固件）。
*   `tests/test_phase1.py`：本地静态与模拟构建回归验证脚本。
*   `ac2100/`：本地私有闪存备份与官方降级包（已加入 `.gitignore`，**不会上传到 GitHub**）。

---

## 阶段二：推送 GitHub 云编译（不断网）

1. 在本地初始化并推送仓库到你的 GitHub 私有或公开仓库（确认 `ac2100/` 未被跟踪）：
   ```powershell
   git init
   git branch -M main
   git status   # 确认绝无 ac2100/ 下的 eeprom.bin / full.bin
   git add .
   git commit -m "feat: AC2100 ImmortalWrt 24.10 side-router build and nikki companion"
   git remote add origin https://github.com/<你的用户名>/<你的仓库名>.git
   git push -u origin main
   ```
2. 打开 GitHub 仓库的 **Actions** -> 选择 **Build AC2100 Side-Router ImmortalWrt** -> 点击 **Run workflow**。
3. 编译完成后，下载产物 `ac2100-immortalwrt-side-router`（包含 `kernel1.bin`、`rootfs0.bin`、`sysupgrade.bin`、`*.manifest` 及 `luci-app-nikki-ac2100*.ipk`）。

---

## 阶段三：空闲后刷机与接线指南

### 1. 探测当前 Bootloader
1. 将电脑网口设静态 IP `192.168.1.10` / 掩码 `255.255.255.0`，网线接 AC2100 的 LAN 口。
2. 断电按住 AC2100 背面 `Reset` 键通电约 10 秒后松开，浏览器访问 `http://192.168.1.1`：
   *   **情况 A：进入 Breed 控制台**
       确认内核大小 `< 4MB`（阶段二已自动校验），按 Breed 对小米 AC2100 双分区布局刷入 `kernel1.bin` 与 `rootfs0.bin`（注意保留当前环境变量/正常启动地址）。
   *   **情况 B：仍是小米官方系统（无 Breed）**
       刷入 `ac2100/降级包/miwifi_rm2100_firmware_d6234_2.0.7.bin` 后通过漏洞开启 SSH，上传 `kernel1.bin` 与 `rootfs0.bin` 到 `/tmp/`，使用 `mtd write` 分别写入 `kernel1` 与 `rootfs0` 分区（原生引导对 128MB SPI-NAND 坏块处理最稳）。

### 2. 旁路由正式接线与网络设置
1. **换线**：你的电脑网线直接插房间 **B6730L 从机 LAN 口**；AC2100 用一根网线插 **B8660L 主机** 或 **B6730L 从机** 任意空闲 LAN 口。
2. 若主光猫 B8660L 网段不是 `192.168.1.x`（例如是 `192.168.0.x` 或 `192.168.2.x`），用电脑临时直连 AC2100（默认管理 IP `192.168.1.2`）执行一键改网段命令：
   ```sh
   /usr/libexec/nikki-ac2100/net-setup.sh 192.168.0.2 192.168.0.1
   ```
3. 浏览器打开 `http://<AC2100_IP>` -> **服务 -> Nikki -> AC2100 旁路由**：
   *   填入机场订阅、自建节点 YAML、SOCKS5 节点和常用自定义规则。
   *   点击 **“保存并启用旁路由”**，确认 `mihomo -t` 校验通过。
4. **终端设备设置（仅需走代理的设备改一次）**：
   *   **Windows 电脑**：网卡属性 -> **取消勾选 Internet 协议版本 6 (TCP/IPv6)**（防移动 IPv6 绕路）-> IPv4 手动设置静态 IP（如 `192.168.1.50`）、子网掩码 `255.255.255.0`、**默认网关与首选 DNS 均填 AC2100 IP**。
   *   **手机**：Wi-Fi 详情 -> 改静态 IP，**路由器（网关）与 DNS 均填 AC2100 IP**（建议关闭私有地址外冲突或保持纯 IPv4 静态 DNS）。

---

## 日常热更新插件（推荐 GitHub 远端一键 OTA）

1. **云端 10 秒发版**：修改 `packages/luci-app-nikki-ac2100/**` 并推送到 `main` 后，GitHub Actions 的 `release-plugin.yml` 会在约 10 秒内自动打包 `luci-app-nikki-ac2100-latest.tar.gz` 与 `manifest.json`（含 SHA256），同步发布到：
   *   GitHub Release 标签 `plugin-latest`
   *   jsDelivr CDN 分支 `plugin-dist`（作为国内直连/兜底通道）
   *   注意：仅改插件代码**不会**再触发 1 小时的大固件编译，只有修改 `firmware/**` 或手动触发才会重编完整固件。
2. **路由器网页一键升级（无需开电脑或 SSH）**：
   打开路由器后台 **服务 -> Nikki -> AC2100 旁路由**，点击 **“检查并热更新插件”** 即可一键下载校验并热更新，**节点与分流配置完整保留、科学上网不断流**。
3. **本地 SSH 热部署备用通道**（写代码调试阶段未推 GitHub 前可用）：
   ```powershell
   .\scripts\deploy-plugin.ps1 -RouterIp 192.168.1.2
   ```

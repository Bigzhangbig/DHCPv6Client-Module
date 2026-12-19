# Android DHCPv6 客户端模块

## 简介

这是一个适用于 **Magisk / KernelSU / APatch** 的 Root 模块，专为 Android 设备（arm64）设计，用于启用完整的 **Stateful DHCPv6（有状态 DHCPv6）** 客户端功能。

Android 原生系统支持 SLAAC（无状态自动配置）及较新版本引入的 DHCPv6-PD（`/64` 前缀委派），但依然不支持有状态主机地址分配（Stateful DHCPv6 `IA_NA`，直接下发 `/128` 地址）。在许多未启用 SLAAC 且未提供 `/64` 前缀委派的高校校园网、企业内网或特定 ISP 环境下，系统仍无法原生获取 IPv6 地址。
本模块基于 OpenWrt 官方 **`odhcp6c`** 源码编译构建，集成事件驱动的自动启停脚本，并针对 Android 16/17 `NetworkStack` 因支持 DHCPv6-PD 占用 UDP `546` 端口的冲突问题内置了透明兼容层（`libdhcp6c_shim.so`）。

## 核心功能

- **源码构建的高质量上游**：基于 `openwrt/odhcp6c` 交叉编译，支持有状态 `IA_NA` 地址获取、T1/T2 续约与生命周期管理（同时支持通过配置开启 `IA_PD` 请求），不修改内核参数或 DNS；校园定制版可维护独立 Wi‑Fi 表的 IPv6 默认路由。
- **Android 16/17 兼容**：当系统 `NetworkStack`（`Dhcp6AddrRegTracker` / `Dhcp6PacketDispatcher`）占用 UDP `546` 端口导致原生 `bind()` 返回 `EADDRINUSE` 时，`libdhcp6c_shim.so` 自动透明回退至 `AF_PACKET` + `SOCK_RAW` 收发，无需关闭系统组件。
- **全自动事件驱动**：
  - **自动随连**：通过 `inotifyd` 监听 `/data/misc/net/rt_tables` 变化，WiFi 连接后自动启动 `odhcp6c`，并在仅 IPv4/VPN 变化时不误杀重启已有会话。
  - **自动释放**：WiFi 断开或模块停用时优雅发送 DHCPv6 `RELEASE` 释放租约并清理已下发地址。
  - **模块开关热响应**：监听模块目录 `disable` / `remove` 事件，在管理器中启用或禁用模块时即时生效。
- **持久化 DUID**：自动生成并保存 `dhcp6c-duid`（支持更新升级时保留），确保重连或重启后尽可能保持地址一致。
- **支持 Action 按钮**：支持在 APatch / KernelSU / Magisk v28+ 管理器中直接点击“操作（Action）”重启并查看当前 IPv6 地址。

## 目录结构

```text
.
├── META-INF/                   # Magisk/KSU/APatch 安装入口
├── src/                        # odhcp6c 源码、NDK 适配层、libdhcp6c_shim.so 源码与 Makefile
├── dhcpv6/
│   ├── bin/
│   │   ├── odhcp6c             # OpenWrt odhcp6c Android arm64 客户端
│   │   └── libdhcp6c_shim.so   # 端口 546 冲突兼容垫片
│   └── scripts/                # 运行时启停、状态回调与监听脚本
├── action.sh                   # 管理器 Action 操作脚本
├── customize.sh                # 模块安装与升级脚本
├── dhcpv6_service.sh           # 开机自启服务脚本（安装至 service.d）
├── uninstall.sh                # 卸载清理脚本
└── module.prop                 # 模块元数据
```

## 安装指南

1. **环境要求**：
   - 架构：`arm64`（aarch64）Android 设备（Android 7.0+ / API 24+）。
   - 已获取 Root 权限（**APatch**、**KernelSU** 或 **Magisk v20.4+**）。
   - 内核启用 IPv6 支持；需要 Android 系统或 BusyBox 提供支持文件描述符的 `flock`。缺少时不会无锁写入网络状态。
2. **编译、打包与刷入**：
   - 可直接下载 Release ZIP 包，或在仓库根目录执行以下命令从源码编译并打包：
     ```bash
     # 使用 Android NDK 编译 odhcp6c 与 libdhcp6c_shim.so
     make -C src clean && make -C src

     # 打包为可刷入的模块 ZIP
     zip -r9 dist/DHCPv6Client-Module.zip \
       META-INF dhcpv6 action.sh customize.sh dhcpv6_service.sh \
       module.prop uninstall.sh LICENSE README.md
     ```
   - 打开 **APatch / KernelSU / Magisk** 管理器 -> **模块** -> **从本地安装**，选择 ZIP 包刷入。
   - 重启手机生效（或刷入后在管理器点击模块 **Action** 按钮立即启动）。

## 配置与使用

安装后运行数据目录位于 `/data/adb/dhcpv6/`（模块升级时会自动保留原有 `dhcpv6.config` 和 `dhcp6c-duid`）：

- **脚本与客户端配置**：`/data/adb/dhcpv6/scripts/dhcpv6.config`（可配置 `wifi_interface`、`ia_na_mode`、`ia_pd_len`、`extra_args`、`debug_mode=1` 等）
- **状态回调脚本**：`/data/adb/dhcpv6/scripts/odhcp6c.script`（增删本客户端跟踪的 IA_NA 地址；可在 Wi‑Fi 的专属路由表中维护默认路由，不管理 SLAAC 地址）
- **运行日志**：`/data/adb/dhcpv6/run/dhcpv6.log`
- **手动控制模式**：创建 `/data/adb/dhcpv6/manual` 文件可禁止自动启动，改由手动脚本控制。

### 校园定制版

| 配置项 | 新安装默认值 | 说明 |
|---|---|---|
| `target_ssids` | `BIT-Mobile\|BIT-Web` | 多个 SSID 用 `\|` 隔开，区分大小写，保留空格，不支持把分隔符本身作为名单成员。未取得 SSID 时不在非空名单下启动；显式设为空串表示所有 Wi‑Fi。 |
| `ssid_wait_sec` | `5` | Wi‑Fi 链路已连接时每 0.5 秒重试读取 SSID。 |
| `ip_bin` | `/system/bin/ip` | 选用 Android 原生 iproute2。路径不可执行才按 PATH 寻找 ip；精简 BusyBox 可能不支持路由表与协议参数。 |
| `manage_default_route` | `1` | 为目标 Wi‑Fi 独立表维护无过期时间的 `proto ra` 默认路由。设 0 让系统管理路由；先停旧实例再改配置。 |
| `route_metric` | `1024` | 维护路由的 metric。接口只接受 `wlanN`，且必须有独立、非保留的路由表。 |
| `fallback_server_as_gw` | `1` | 网关选择顺序：有效 RA 默认项 → 内核 RA 默认路由 → 同次 Wi‑Fi 会话缓存 → DHCPv6 的首个链路本地 SERVER 地址。服务器不一定是路由器；不确定同机部署时设 0，尤其不要在陌生网络启用此回退。 |
| `extra_args` | `-f -m 0` | 关闭 RA 更新去抖，从而能及时修复被重挂倒计时的默认路由。升级不会覆盖旧配置；旧值若是 `-f`，请按需手工改为 `-f -m 0`。 |

只对当前会话（Wi‑Fi 接口 MAC、SSID、链路本地地址）保活；IPv4 或 VPN 状态变化不主动释放租约。收到生命周期为 0 的显式网关撤回时，本会话内不再复用该网关，直至收到新的有效通告。断线、切换网络、停止或卸载时，按记录清理客户端维护的地址与路由，不清空路由表。保活不会创造租约，手动配置 DHCPv6 SERVER 回退也不能证明该机器会转发流量。检查连通性不能只看“有地址”。

查看获取到的 IPv6 地址：

```bash
/system/bin/ip -6 addr show dev wlan0
/system/bin/ip -6 route show dev wlan0 table wlan0 default
```

启停和租约回调用同一把内核文件锁，不依赖 PID 文件破锁；重启或最后一个持锁进程退出后自动释放。启动时链路本地地址还未就绪的情况下，同 MAC、同 SSID 下地址就绪不会丢弃租约。获取默认路由失败也不会阻止 IA_NA 地址应用。

清理会复核网关、表、metric、协议及是否带有效期。若内核已重新学到同网关且带 expires 的原生路由，则保留；Linux 不提供按创建者原子比较并删除的接口，若内核在最后一次检查后、删除前用同一网关和 metric 重新加入路由，即使它带有效期，仍可能被同一删除条件匹配。

## 故障排查

1. **查看运行日志**（可在 `dhcpv6.config` 中将 `debug_mode=1` 后重试）：
   ```bash
   su -c 'cat /data/adb/dhcpv6/run/dhcpv6.log'
   ```
2. **手动启动测试**：
   ```bash
   su -c 'sh /data/adb/dhcpv6/scripts/start.sh'
   ```
3. **停止客户端**：
   ```bash
   su -c 'sh /data/adb/dhcpv6/scripts/stop.sh'
   ```
4. **确认连接网络是否下发 Stateful DHCPv6**：并非所有 WiFi 路由器都开启 DHCPv6（部分仅提供 IPv4 或 SLAAC）。

## 上游与许可

- **DHCPv6 客户端上游**：[openwrt/odhcp6c](https://github.com/openwrt/odhcp6c)（commit `10a52220aec9d45803518d8cc4d63e552484ed61`，[GPL-2.0](src/odhcp6c/COPYING)）
- **模块脚本与 `libdhcp6c_shim.so`**：[LICENSE](LICENSE)（BSD 风格许可证）

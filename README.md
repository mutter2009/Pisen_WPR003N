# WPR003N 极简 SMB 共享固件 · V16（默认 samba36 SMB1 + 可选 ksmbd SMB2/3 + UDPBD）

品胜云路由 **PISEN WPR003N**（AR9341 / ath79 / 16MB Flash / 64MB RAM）专用。
在 V15 基础上：**默认 SMB 后端 = samba36（SMB1，老 OPL 实测可连）**，同时保留 **ksmbd（SMB2/3）** 作为可选后端；
新增 **UDPBD 服务**（RiptOPL 整盘共享）；**WAN 口并入 LAN**，两个网口都能直接接 PS2 / 电脑（原 WAN 配置保留，可一键恢复）；
**TTYD 网页终端**菜单（系统 → TTYD 终端）已恢复可用。

---

## 一、为什么要默认 samba36？

V16 最初默认用 ksmbd（内核态，理论支持 NT1 ~ SMB3.1.1），但实测结论：

| 客户端 | samba36（SMB1） | ksmbd（开了 allow_legacy_protocols） |
|---|---|---|
| 老版本 OPL（只讲 SMB1） | **可连、可用**（V15 起一直用这套） | 连不上 |
| RiptOPL 选 SMBv2 / SMBv3 | 不行（仅 SMB1） | **可连** |
| Windows 10/11（SMB2/3） | 不行 | 可连 |

ksmbd 3.4.5 的 SMB1 兼容层对老 OPL 的 SMB1 报文处理不完整；两者都要占 445 端口，同一时间只能跑一个。
所以本版策略是：**默认 samba36 保证 OPL 能用，ksmbd 保留为一键切换的可选后端**（给 RiptOPL SMBv2/v3、Windows 用）。

---

## 二、本版改动总览

| 改动 | 说明 |
|---|---|
| **默认 SMB 后端 = samba36** | Samba 3.6.25，仅 SMB1；`/etc/config/wpr003n` 默认 `backend='samba36'`，实测 OPL 可连 |
| **启动加速** | SMB 不再等 rcS 跑到 S95：`/etc/init.d/wpr003n-smb`（S10）后台等 LAN 就绪即启动 samba36/ksmbd；U 盘尽早挂载、共享配置不变时不重启 SMB；跳过开机 `fstab` 同步等盘；禁用 `wsdd2`（启动里固定 sleep 5）；详见「六、启动加速」 |
| **ksmbd 保留为可选后端** | `kmod-fs-ksmbd` 3.4.5 + `CONFIG_SMB_INSECURE_SERVER=y`（NT1 ~ SMB3.1.1），在「SMB 服务」页一键切换；默认不启动、不占 445 |
| **SMB 菜单合并为一页** | 原「SMB 服务后端」与「网络共享 (KSMB)」合并为 **NAS → SMB 服务**：后端切换 + 描述/工作组 + 共享目录；原 ksmbd 独立菜单已停用（`controller/ksmbd.lua` 被空壳覆盖） |
| **菜单改名/文案精简** | 菜单只保留 **SMB 服务** 与 **UDPBD 服务**，页面说明文字精简 |
| **共享目录双后端同步** | 页面里编辑共享目录/工作组后，自动镜像到 `samba` 与 `ksmbd` 两套 uci，并重启当前后端；插拔 U 盘时仍自动增删 `ps2` 共享（`/mnt/sda1`） |
| **WAN 口 = LAN 口** | 首次开机把 `eth1`（原 WAN）并入 `br-lan`，仅给 `wan`/`wan6` 加 `option auto '0'`（不自动启动），**不删除**接口及 firewall/dhcp 的 wan 配置；**两个网口都可直接接 PS2 或电脑**，以后在「系统 → 双网口模式」可一键切回 LAN+WAN |
| **TTYD 网页终端** | 「系统 → TTYD 终端」自建 18.06 Lua 页面（终端 + 设置），不再使用不兼容的 19.07 `luci-app-ttyd` |
| **UDPBD 服务** | 预编译 `udpbd-server`（mips 大端 musl），UDP 48573，开机自启，RiptOPL 直接连 |
| **文件系统** | exFAT / ext4 / vfat 自动挂载（热插拔 + 开机兜底），不插 U 盘不出共享 |
| **其它** | 主机名 WPR003N、root 密码 password、LAN 192.168.1.1、关无线/关 IPv6/关 cron、Material 主题、WSD（wsdd2） |

---

## 三、「SMB 服务」页怎么用

**Web**：登录 LuCI（`http://192.168.1.1`，密码 `password`）→ **NAS → SMB 服务**：

- **SMB 后端**：
  - `samba36（SMB1，兼容老 OPL，默认）` —— 日常用 OPL 就选它；
  - `ksmbd（SMB2/SMB3，Windows、RiptOPL）` —— 需要 RiptOPL 的 SMBv2/v3 或 Windows 10/11 访问时选它。
  切换后保存并应用：自动停用另一个服务、重启所选服务（445 端口同一时间只有一个监听）。
- **描述 / 工作组**：同时写入 samba36 与 ksmbd。
- **共享目录**：默认由热插拔脚本自动维护 `ps2 → /mnt/sda1`；在本页增删改后会同步到两套后端配置。

**命令行（SSH）**：

```sh
/usr/sbin/wpr003n-smb-apply samba36      # 切到 samba36（SMB1，OPL）
/usr/sbin/wpr003n-smb-apply ksmbd        # 切到 ksmbd（SMB2/3）
uci get wpr003n.smb.backend              # 看当前后端
ps | grep -E 'ksmbd.mountd|smbd'         # 只能看到其中一个在跑
netstat -lntp | grep ':445'              # 445 监听者
```

---

## 四、刷机 & 验证（breed）

1. 断电 → 按住复位键通电进 breed → `192.168.1.1` → 固件更新 → 选 **`immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin`**。
2. 刷完断电、插好 U 盘（exFAT / ext4 均可）、再通电。
3. 进入管理页（**LAN 口或 WAN 口都能进**），密码 **`password`**，Material 主题。SMB 服务通常在 LAN 拿到 IP 后 1~2 秒内就绪（不用等管理页起来）；开机耗时可用 `cat /tmp/wpr003n-boot.log` 查看。
4. **NAS → SMB 服务**：后端默认 `samba36`；共享目录见 `ps2`（`/mnt/sda1`，允许匿名、可写、0777），拔掉 U 盘自动消失。
5. **NAS → UDPBD 服务**：默认启用 + 开机自启。
6. PS2：
   - 老 OPL：SMB 连 `192.168.1.1`，共享名 `ps2`，免密（SMB1，samba36）；
   - RiptOPL：Network → SMB Version 选 **SMBv2** 时需把后端切到 `ksmbd`；选 **UDPBD** 协议则无需切换。
7. 验证清单：老 OPL 能刷游戏列表 / 能进游戏 / 能保存设置 / 运行中拔插 U 盘自动挂载 / 两个网口都能连 / 切到 ksmbd 后 RiptOPL SMBv2 能连。

---

## 五、双网口（默认双 LAN，可切回 WAN）

WPR003N 的硬件网口：`eth0` 是交换机（switch0 端口 1 = 原来的 LAN 口），`eth1` 是独立 GMAC（原来的 WAN 口）。
首次开机 `uci-defaults` 会把 `eth1` 加进 `network.lan.ifname`（`eth0 eth1`），同时给 `wan` / `wan6` 写入
`option auto '0'`（netifd 的「不自动启动」开关；注意 netifd 并不识别 `disabled` 选项）。**`wan`/`wan6` 接口、防火墙 wan 区域/转发/规则、`dhcp.wan` 全部原样保留，没有删除。** 效果：

- 默认「双 LAN」：两个网口在同一个 `br-lan` 网桥里，行为完全一致，都能拿 192.168.1.x / 访问管理页 / 连 PS2；
- 需要外网时：**系统 → 双网口模式** 选「LAN + WAN」保存，或命令行执行
  `/usr/sbin/wpr003n-wan wan`。`eth1` 会从 `br-lan` 移出并恢复为 WAN（DHCP 客户端），`eth0` 仍是 LAN；
- 用完想回到双 LAN：同一页面选回「双 LAN」，或 `/usr/sbin/wpr003n-wan dual`；
- 查看当前模式：`/usr/sbin/wpr003n-wan status`（`dual` / `wan`）。

已在源码层面核对：`target/linux/ath79/base-files/etc/board.d/02_network` 中 `pisen,wpr003n` 是
`ucidef_set_interface_wan "eth1"` + `ucidef_add_switch "switch0" "0@eth0" "1:lan"`。

---

## 六、启动加速（SMB 更早可用）

V16 之前的问题：SMB 的兜底逻辑写在 `rc.local`（S95，rcS 最后一步），要等整套启动脚本（uhttpd、samba 自身、turboacc 等）全部跑完才真正可用；而且 U 盘热插拔时即使配置没变也会 `restart` samba，wsdd2 启动脚本里还有固定 `sleep 5`。现在改成：

| 改动 | 效果 |
|---|---|
| 新增 `/etc/init.d/wpr003n-smb`（**START=10**，在 boot 之后、fstab/network 之前） | 只把 `/usr/sbin/wpr003n-smb-boot` 丢到后台，立即返回，不阻塞 rcS |
| 后台助手 `/usr/sbin/wpr003n-smb-boot` | 并行等 LAN 和 U 盘：`br-lan` 一拿到 IP 就 `start` samba36（或 ksmbd），之后继续后台等 U 盘出现即挂载；**不再等 S95** |
| 共享脚本 `/usr/sbin/wpr003n-smb-share` 幂等化 | uci 里 `ps2` 共享已一致时**不写 flash、不重启 SMB**（开机时 U 盘到位但配置没变 → 0 次重启）；只有真变了才 `restart` |
| `/usr/sbin/wpr003n-usb`（占用锁） | 热插拔、开机助手、rc.local 都走同一个挂载/卸载函数，互斥锁防重复挂载；设备节点就绪轮询从 1 秒改为 0.2 秒 |
| 清掉 `samba` / `ksmbd` 自带 rc.d 启动链接 | 开机只由 `wpr003n-smb` 拉起一次，避免 S40/S98 再启动一次（procd 重复 start 会重启进程） |
| 禁用 `wsdd2` | 它的启动脚本里固定 `sleep 5`（且只在 Windows 网络发现时才用到），省 5 秒 + 内存；需要时装回：`/etc/init.d/wsdd2 enable` |
| 跳过开机 `fstab` 同步挂载（`/etc/init.d/fstab disable`） | 不再在 S11 同步跑 `/sbin/block mount` 等盘；`fstab` 配置保留，挂载由 hotplug(10-mount) / `wpr003n-usb` / 开机助手完成 |
| 诊断日志 `/tmp/wpr003n-boot.log` | 记录 uptime 秒数：`start` / `lan up` / `usb mounted` / `samba start issued` / `samba listening on 445`，一眼看出慢在哪一步；`logread -e wpr003n` 也有摘要 |

**升级后怎么看效果**（SSH / TTYD 终端）：

```sh
cat /tmp/wpr003n-boot.log      # 例：12.3 smb-boot: lan up ... 12.9 ... listening on 445
logread -e wpr003n | tail -10
```

---

## 七、TTYD 网页终端（系统 → TTYD 终端）

- **系统 → TTYD 终端 → 终端**：页面内嵌 `http://192.168.1.1:7681` 的命令行终端，用 `root` + 路由器密码登录（默认 `password`）；也提供新窗口打开链接。
- **系统 → TTYD 终端 → 设置**：启用开关、端口（默认 7681，别设 0）、监听接口（默认 `@lan` 仅局域网）、登录凭据（`用户:密码`，可空）、启动命令（默认 `/bin/login`）。
- 之前菜单丢失的原因：旧版从 19.07 导入的 `luci-app-ttyd` 是 JS 视图（18.06 Lua LuCI 无法渲染），且其 Makefile 写 `include ../../luci.mk`，复制进 `package/` 后路径失效，被 defconfig 直接丢弃（ttyd 本体能装、菜单没有）。
- 现在 `diy-part1.sh` 不再导入 19.07 的 `luci-app-ttyd`，改为在 `files/` 里自建 18.06 Lua CBI 页面（`controller/ttyd.lua`、`model/cbi/wpr003n_ttyd.lua`、`view/wpr003n_ttyd_term.htm`），`diy-part2.sh` 只保留 `CONFIG_PACKAGE_ttyd=y`。

---

## 八、源码说明

继续用 **`noame19/immortalwrt` 分支 `openwrt-18.06-k5.4`**（内核 5.4.203）。

- `kernel/ksmbd` → `kmod-fs-ksmbd`（ksmbd 3.4.5，来自 `immortalwrt/packages` `openwrt-18.06`）
- `net/ksmbd-tools` → `ksmbd-server`（`ksmbd.mountd` + `/etc/init.d/ksmbd` + `smb.conf.template`）
- `luci-app-ksmbd` → 只保留其 CBI 共享目录/中文词条能力，菜单入口由本固件接管

---

## 九、本目录包含的文件

```
wpr003n-overlay-V16/
├── .github/workflows/build-wpr003n.yml   ← GitHub Actions 工作流（手动触发）
├── wpr003n.config                        ← 极简目标配置
├── diy-part1.sh                          ← 引入 ttyd 本体 + rootfs 注入（SMB 合并页/后端切换/双写共享（幂等）/USB 助手/开机加速/热插拔/UDPBD/双网口/TTYD 页）
├── diy-part2.sh                          ← 追加软件包 + defconfig + 校验 ksmbd 配置 + 字体美化
├── udpbd-server                          ← UDPBD 服务端预编译二进制（mips 大端 musl，636KB，必须放在仓库根目录）
├── build-locally.sh                      ← WSL2 / Ubuntu 本地编译（含自动复制固件到 C 盘）
├── test-hotplug.sh                       ← 热插拔/共享同步逻辑回归测试（Linux 上 sudo 跑）
├── LOCAL-BUILD.md                        ← 编译手把手教程
└── README.md                             ← 本说明
```

---

## 十、怎么编译（GitHub Actions）

1. 仓库根目录需要 5 个文件（其余 md / 测试脚本不用传）：
   - `diy-part1.sh`
   - `diy-part2.sh`
   - `wpr003n.config`
   - `udpbd-server`
   - `.github/workflows/build-wpr003n.yml`
2. 仓库 → **Actions** → 选 **Build WPR003N V16** → **Run workflow**。
   > 工作流只有 `workflow_dispatch`（手动），传文件不会自动触发编译。
3. 等 40~60 分钟跑完 → 本次 run 页面底部 **Artifacts** 下载 `WPR003N-V16-sysupgrade` → 解压得到
   `immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin`。
4. ⚠️ 只刷 **`immortalwrt-…-sysupgrade.bin`**。

---

## 十一、UDPBD 服务（PS2 整盘共享，开机自启）

- `/etc/init.d/udpbd`，**START=20**（网络之后），procd 托管；实际启动 `/usr/sbin/udpbd-run`：
  每 2 秒找一次整盘（`/dev/sda` → `sdb` → `sdc` → `sdd`），找到后 `exec udpbd-server /dev/sda`。
- 共享**整盘**，不是分区；UDP 端口 **48573 (0xBDBD)**。
- **NAS → UDPBD 服务**：启用开关、开机自启、共享设备（auto 或指定 `/dev/sdb`）。
- 命令行核对：`/etc/init.d/udpbd running && echo running`、`ps | grep [u]dpbd-server`、`logread -e udpbd`。
- 与 SMB 并存：SMB 用 `/dev/sda1` 分区挂载，UDPBD 用 `/dev/sda` 整盘；UDPBD 使用中不要热插拔 U 盘。

---

## 十二、已知边界 / 排错

- **ksmbd 的 SMB1 对老 OPL 不兼容**（实测）：老 OPL 请保持默认 `samba36`；RiptOPL 选 SMBv2/v3 时再切 `ksmbd`。
- **Windows 11 匿名访问被拦**：Win11 默认禁止不安全的来宾登录，需在客户端开启
  `AllowInsecureGuestAuth=1` /「启用不安全的来宾登录」，与固件无关。
- **ps2 共享不出现**：只有 U 盘真正挂上才加共享。`df -h /mnt/sda1` 一锤定音（几十 MB = 没挂上，指向 flash）。
- **换 U 盘后 UDPBD 不生效**：UDPBD 是整盘读取、不支持热插拔，换盘后重启路由器或在页面点「保存并应用」。
- **想恢复 WAN 口**：无需重建配置——**系统 → 双网口模式** 选「LAN + WAN」保存，或执行 `/usr/sbin/wpr003n-wan wan`（原 wan/wan6 接口与防火墙 wan 规则都还在，只是被禁用）；想回到双 LAN 用 `/usr/sbin/wpr003n-wan dual`。
- **TTYD 终端页面空白**：先确认「TTYD 终端 → 设置」里已启用、端口是固定值（非 0）、监听接口为 `@lan`；浏览器若拦截混合内容可点页面上的「在新窗口打开终端」。

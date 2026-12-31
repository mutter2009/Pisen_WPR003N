# WPR003N 极简 SMB 共享固件 · V16（ksmbd SMB1/2/3 + samba36 兜底）

品胜云路由 **PISEN WPR003N**（AR9341 / ath79 / 16MB Flash / 64MB RAM）专用。
在 V15 基础上把默认 SMB 服务从 **Samba 3.6.25（仅 SMB1）** 换成 **ksmbd（内核态，SMB1 + SMB2 + SMB3）**，
其余（exFAT/ext4 自动挂载、Web 终端、动态 ps2 共享、Material 主题）全部保留。

---

## 一、V15 固件到底支持 SMB 哪个版本？（诊断结论）

**结论：V15 只支持 SMB1（NT1 / CIFS），不支持 SMB2、SMB3。**

证据（直接从你给的 `firmware/immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin` 里解出来的）：

| 检查项 | 实际值 |
|---|---|
| 固件里安装的 SMB 包 | `Package: samba36-server` / `Version: 3.6.25-15` / `Source: package/network/services/samba36` |
| 固件里是否有 ksmbd / samba4 | **没有**（只有 samba36 一套） |
| `/etc/samba/smb.conf.template` 写死的协议 | `server min protocol = NT1` |
| Samba 3.6.x 的能力上限 | 3.x 系列根本没有 SMB2 实现（SMB2/3 是 Samba 4.0 才有的）；3.6 最高就是 NT1 |

> 所以 V15 在 445 端口上只讲 SMB1 方言：老 OPL 能连，Windows 10/11 默认（禁用 SMB1 后）连不上，
> RiptOPL 切到 “SMBv2” 模式也会握手失败。

**关于 OPL 的一点实话**（改固件前先知道，避免白折腾）：

- 官方 **Open PS2 Loader**（ps2homebrew/Open-PS2-Loader，含最新 v1.2.0 Beta）的 SMB 实现**仍然只有 SMBv1**；
- 目前能走 SMB2 的是社区分支 **RiptOPL**（Network → SMB Version：SMBv1 / SMBv2，默认 SMBv1）；
- 所以 V16 的做法是 **SMB1 和 SMB2/3 同时保留**：
  - ksmbd 打开 `CONFIG_SMB_INSECURE_SERVER` + `allow_legacy_protocols` → 服务端方言范围 **NT1 ~ SMB3.1.1**；
  - 老 OPL 走 SMB1、RiptOPL 选 SMBv2 走 SMB2.1、Windows 10/11 走 SMB2/3，都能连；
  - 另外仍保留 V15 的 samba36 作为兜底后端（默认不启动、不占 445），万一 ksmbd 的 SMB1 跟你的 OPL 不合，一键切回去。

---

## 二、V16 改动总览

| 改动 | 说明 |
|---|---|
| **默认 SMB 后端换成 ksmbd 3.4.5** | 内核态 SMB 服务（`kmod-fs-ksmbd` + `ksmbd-server`），`CONFIG_SMB_INSECURE_SERVER=y` → 支持 NT1(SMB1)/SMB2.0/2.1/SMB3.0/3.02/3.1.1 |
| **SMB1 兼容保留** | uci `ksmbd.@globals[0].allow_legacy_protocols='1'` → init 生成 `server min protocol = NT1` + `server signing = disabled` |
| **samba36 兜底后端** | 包还在，但默认不启动；`/usr/sbin/wpr003n-smb-apply samba36` 一键切回 V15 同款（Samba 3.6.25，SMB1，oplocks 等实测参数原样保留） |
| **ps2 共享双写** | 插 U 盘时同时写 `ksmbd.ps2`（force_root/guest_ok/read_only=no/0777）与 `samba.ps2`，只重启当前后端 |
| **LuCI 页面** | ① NAS → **网络共享 (KSMBD)**：全局 + 共享目录（luci-app-ksmbd，中文）；② NAS → **SMB 服务后端**：ksmbd / samba36 下拉切换 |
| **主机名** | uci-defaults 写入 `system.@system[0].hostname='WPR003N'`（ksmbd 的 netbios name 取自内核 hostname） |
| **WSD 发现** | 自动选中 `wsdd2`，Windows 10/11 的“网络”里能看到路由器 |
| **体积/RAM** | ksmbd 在内核里跑，常驻用户态只有 `ksmbd.mountd`（几十 KB 级），比 samba4 方案（libs 6.6MB、几十 MB RAM）轻得多；镜像预计仍在 8MB 以内，16MB Flash / 64MB RAM 无压力 |
| **V15 全部能力保留** | exFAT/ext4/vfat 三层挂载回退、热插拔自动挂载、`/dev/usbdisk` 软链、不插 U 盘不出共享、ttyd、Material 主题、关无线/关 IPv6/关 cron |

---

## 三、切后端怎么用

**Web**：登录 LuCI → **NAS → SMB 服务后端** → 选 `ksmbd` 或 `samba36` → 保存并应用（自动停另一个、重启所选）。

**命令行 / Web 终端（系统 → 终端）**：

```sh
/usr/sbin/wpr003n-smb-apply ksmbd      # 切到 ksmbd（SMB1/2/3）
/usr/sbin/wpr003n-smb-apply samba36    # 切到 samba36（仅 SMB1，V15 同款）
```

**验证当前生效的是哪个、以及协议**：

```sh
uci get wpr003n.smb.backend                 # ksmbd 或 samba36
cat /var/etc/ksmbd/smb.conf                 # 看 [global] 里 server min protocol = NT1 / interfaces / 共享
ps | grep -E 'ksmbd.mountd|smbd'            # 只能看到其中一个在跑
netstat -lntp | grep ':445'                 # 445 只有监听者
```

Windows 侧验证协议版本（Win10/11 默认禁用 SMB1，能打开 `\\192.168.1.1\ps2` 就说明 SMB2/3 通了）：

```powershell
Get-SmbConnection -ServerName 192.168.1.1   # Dialect 列显示 3.1.1 / 3.0.2 / 2.1 等
```

---

## 四、刷机 & 验证（breed）

1. 断电 → 按住复位键通电进 breed → `192.168.1.1` → 固件更新 → 选 **`immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin`**。
2. 刷完断电、插好 U 盘（exFAT / ext4 均可）、再通电。
3. 约 1 分钟进管理页，密码 **`password`**，Material 主题。
4. **NAS → 网络共享 (KSMBD)**：插 U 盘见 `ps2` 共享（`/mnt/sda1`，允许匿名用户、可写、Force Root、0777），拔掉自动消失。
5. **NAS → SMB 服务后端**：默认 ksmbd。
6. PS2：
   - 老 OPL：SMB 连 `192.168.1.1`，共享名 `ps2`，免密（走 SMB1，ksmbd 的 NT1 兼容层）；
   - RiptOPL：Network → SMB Version 选 **SMBv2**，其余同上（走 SMB2.1）。
7. 验证清单：能刷游戏列表 / 能进游戏 / 能在 OPL 里保存设置 / 运行中拔插 U 盘自动挂载 / Win10/11 能直接打开 `\\192.168.1.1\ps2`。

---

## 五、源码说明

继续用 **`noame19/immortalwrt` 分支 `openwrt-18.06-k5.4`**（内核 5.4.203）。

ksmbd 不需要外挂仓库：**现有 feeds 里就有**（`immortalwrt/packages` 分支 `openwrt-18.06`）：

- `kernel/ksmbd` → `kmod-fs-ksmbd`（ksmbd 3.4.5，`KernelPackage/fs-ksmbd`，依赖 `kmod-fs-nfsd`/`kmod-nf-nathelper-extra`/`kmod-crypto-*`，18.06 底座里都有）
- `net/ksmbd-tools` → `ksmbd-server`（`ksmbd.mountd` + `/etc/init.d/ksmbd` + `smb.conf.template`）
- `immortalwrt/luci` 分支 `openwrt-18.06-k5.4` → `luci-app-ksmbd`（Lua CBI 页面，自带 zh-cn）

> ksmbd 的 init 脚本逻辑（读 `uci ksmbd` → 生成 `/var/etc/ksmbd/smb.conf`）：
> `allow_legacy_protocols=1` 时会追加 `server min protocol = NT1` + `server signing = disabled`；
> 共享段的 `force_root=1` 会生成 `force user = root` / `force group = root`（等价于 V15 samba 的 `force user = root`）。

---

## 六、本目录包含的文件

```
wpr003n-overlay-V16/
├── .github/workflows/build-wpr003n.yml   ← GitHub Actions 工作流（手动触发）
├── wpr003n.config                        ← 极简目标配置
├── diy-part1.sh                          ← 引入 ttyd + rootfs 注入（ksmbd 配置/后端切换/双写共享/热插拔/UDPBD 服务）
├── diy-part2.sh                          ← 追加软件包 + defconfig + 校验 ksmbd 配置 + 字体美化
├── udpbd-server                          ← UDPBD 服务端预编译二进制（mips 大端 musl，636KB，必须放在仓库根目录）
├── build-locally.sh                      ← WSL2 / Ubuntu 本地编译（含自动复制固件到 C 盘）
├── test-hotplug.sh                       ← 热插拔/共享同步逻辑回归测试（Linux 上 sudo 跑）
├── LOCAL-BUILD.md                        ← 编译手把手教程
└── README.md                             ← 本说明
```

---

## 七、怎么编译

**方式 A — 本地 Ubuntu / WSL2（推荐）**，详见 `LOCAL-BUILD.md`：

```bash
cd wpr003n-overlay-V16
sudo bash test-hotplug.sh      # 可选：先跑逻辑回归（Linux 机器）
sudo bash build-locally.sh
```

编译完固件自动出现在 `C:\wpr003n\firmware\`（`OUT_DIR` 可改）。

**方式 B — GitHub Actions（不想装 WSL 时用这个）**：

1. 新建一个 GitHub 仓库（public 免额度，private 每月 2000 分钟也够一次 40~60 分钟的编译）。
2. 仓库根目录需要 5 个文件（其余 md/测试脚本不用传）：
   - `diy-part1.sh`
   - `diy-part2.sh`
   - `wpr003n.config`
   - `udpbd-server`（UDPBD 服务端二进制，636KB，直接从 update zip 里拖上去）
   - `.github/workflows/build-wpr003n.yml`（网页上新建文件时直接输入带斜杠的完整路径即可建出目录）
   也可以直接解压 `wpr003n-overlay-V16.zip` 后整包上传（`Add file → Upload files` 支持拖整个文件夹）。
3. 仓库 → **Actions** → 选 **Build WPR003N V16 (18.06-k5.4 + ksmbd SMB1/2/3)** → **Run workflow**。
   > 工作流只有 `workflow_dispatch`（手动），不监听 push/pull_request：**往仓库传文件不会自动触发编译**。
   > 如果以前传过 V15 / P3TERX 模板的 workflow，请到仓库 `.github/workflows/` 里把其它 `.yml` 删掉，否则它们可能还带 `on: push`。
4. 等 40~60 分钟跑完 → 在本次 run 页面底部 **Artifacts** 下载 `WPR003N-V16-sysupgrade` → 解压得到 `immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin`。
5. 失败的话把失败步骤（Install feeds / diy-part2 / Compile firmware）最后 50 行日志发出来。

> 已修复的编译坑：**`package/feeds/packages/vim [host] failed to build` / `No rule to make target 'host-compile'`**。
> 原因：从 19.07 引入的 `ttyd 1.5.2` 写了 `PKG_BUILD_DEPENDS:=vim/host`（只为拿 `xxd` 生成 `html.h`），而 18.06 feed 的 vim 包 `include` 了 `host-build.mk` 却没写 `$(eval $(call HostBuild))`，host 构建没有目标可执行。
> 修复：`diy-part1.sh` 删掉 ttyd 的 `vim/host` 依赖；构建机 apt 装 `xxd`（`ttyd` 的 CMake 用 PATH 里的 `xxd`）；`diy-part2.sh` 再给 vim 补 `$(eval $(call HostBuild))` 兜底；工作流里加了防回归检查。

> 工作流已按 2026 年的 GitHub 环境修过：`checkout@v4` + `upload-artifact@v4`（v3 已停用）、去掉第三方 cache action 和外链依赖脚本、apt 包清单写死、`[ -e ] && mv` 改成 if 判断（原来在 `bash -e` 下会直接让步骤失败）。

> ⚠️ 只刷 **`immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin`**（前缀 `immortalwrt-`），别刷 factory 版。

---

## 七点五、UDPBD 服务（PS2 整盘共享，开机自启）

固件内置 `udpbd-server`（mips 大端 musl 预编译版，与 V15 上实测可用的同一文件），首次开机默认**启用 + 开机自启**：

- 服务脚本 `/etc/init.d/udpbd`，**START=20**（`S20network` 之后、`samba` S40 / `ksmbd` S98 之前），procd 托管、异常退出自动重启。
- 实际启动的是 `/usr/sbin/udpbd-run`：每 2 秒检查一次整盘设备（`/dev/sda` → `sdb` → `sdc` → `sdd`），发现后 `exec udpbd-server /dev/sda`。开机时 USB 枚举慢也不会漏，且不阻塞 rcS；拔盘后重新插上也能自动恢复。
- 共享的是**整盘**（`/dev/sda`），不是分区（`/dev/sda1`）；UDP 端口固定 **48573 (0xBDBD)**。
- LuCI 新增 **NAS → UDPBD 服务**：
  - **启用 UDPBD 服务**：关掉立即 `stop`，开机也不跑；
  - **开机自启动**：控制 `/etc/rc.d/S20udpbd`（不勾选则只手动启动）；
  - **共享设备**：`auto` 或手填 `/dev/sda`、`/dev/sdb`；
  - 点「保存并应用」后调用 `/usr/sbin/wpr003n-udpbd-apply` 立即生效。
- 命令行核对：`/etc/init.d/udpbd running && echo running`、`ps | grep [u]dpbd-server`、`logread -e udpbd`。
- 与 SMB 并存：SMB 用 `/dev/sda1` 分区挂载，UDPBD 用 `/dev/sda` 整盘，互不冲突；但 UDPBD 使用中**不要热插拔 U 盘**。

---

## 八、已知边界 / 排错

- **ksmbd 的 SMB1（NT1）属于“老协议兼容层”**：OpenWrt 官方也标注为 insecure/legacy。它按 SMB1 规范实现了完整命令集（`smb1pdu.c` 8千多行），但毕竟不如 samba36 被 OPL 验证得多。
  如果老 OPL 连 ksmbd 时出现“能列目录但进不去/连不上”，先切 `samba36` 确认 U 盘和游戏文件没问题，再决定用哪个后端长期跑。
- **Windows 11 匿名访问被拦**：Win11 默认禁止“不安全的来宾登录”（SMB2/3 未签名 guest）。
  现象是提示“你组织的安全策略阻止未经身份验证的来宾访问”。这是**客户端策略**，与固件无关：
  组策略 `计算机配置 → 管理模板 → 网络 → Lanman 工作站 → 启用不安全的来宾登录`，或注册表
  `HKLM\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters\AllowInsecureGuestAuth=1`。
- **Windows 10/11 默认禁用 SMB1**：所以 V15 在 Win10/11 上打不开共享是正常的，V16 用 SMB2/3 就没这个问题。
- **不想开放 SMB1**：`uci set ksmbd.@globals[0].allow_legacy_protocols='0' && uci commit ksmbd && /etc/init.d/ksmbd restart`（此时只服务 SMB2.0 及以上；RiptOPL 请选 SMBv2）。
- **ps2 共享不出现**：和 V15 一样，只有 U 盘真正挂上才加共享。`df -h /mnt/sda1` 一锤定音（几十 MB = 没挂上，指向 flash；~59G = 挂上了）。
- **U 盘文件损坏**（多次异常拔插）表现为“能列游戏但进不去”，插 PS2 用 OPL USB 模式可区分。
- **OPL 黑屏**：先查 OPL 自身分辨率设置（改回 480i），与固件无关。
- **`make defconfig` 把 ksmbd 关掉了**：`diy-part2.sh` 会直接报 `[MISS] CONFIG_PACKAGE_kmod-fs-ksmbd=y` 并退出，往上翻 `feeds update/install` 的输出，确认 `immortalwrt/packages` 的 `openwrt-18.06` 分支能拉到 `kernel/ksmbd` 与 `net/ksmbd-tools`。

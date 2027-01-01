# 本地编译（Win10/11 + WSL2 Ubuntu 22.04）—— 手把手（V16）

本方案在 Windows 里装一个“Linux 子系统（WSL2）”，然后在里面跑编译脚本。
编译产物是 `.bin` 固件，用 breed 刷。

**⚠️ 必须用 Ubuntu 22.04 LTS！** 新版的 `wsl --install` 默认装的是 Ubuntu 24.04，
而 24.04 的软件源已经把 `gcc-9`、`g++-9`、`python2` 移除，会导致脚本第一步就报错。

---

## 一、安装 Ubuntu 22.04 LTS（不要用默认的 24.04）

1. **以管理员身份**打开 PowerShell（开始菜单搜 `PowerShell`，右键 → 以管理员身份运行）。
2. 执行下面命令，**明确指定安装 Ubuntu 22.04**：
   ```powershell
   wsl --install -d Ubuntu-22.04
   ```
3. 装完**重启电脑**。
4. 开始菜单打开 **Ubuntu 22.04 LTS**。首次打开会让你设一个**用户名**和**密码**（输入密码时屏幕不显示，回车即可）。

> 如果已经装过 24.04：管理员 PowerShell 里执行
> ```powershell
> wsl --install -d Ubuntu-22.04
> wsl --set-default Ubuntu-22.04
> ```
> 然后从开始菜单打开“Ubuntu 22.04 LTS”。

---

## 二、把 V16 目录放进 Linux

推荐在 Windows 里把 `wpr003n-overlay-V16` 放到 `C:\wpr003n\`（或任意目录）。
Ubuntu 里 Windows 的 `C:\` 对应 `/mnt/c/`，所以：

```bash
cd /mnt/c/wpr003n/wpr003n-overlay-V16
ls build-locally.sh     # 确认文件存在
```

> 验证拿到的是 V16（两条都应有输出）：
> ```bash
> grep -n "kmod-fs-ksmbd" diy-part2.sh      # V16 默认后端 ksmbd
> grep -n "allow_legacy_protocols" diy-part1.sh   # SMB1(NT1) 兼容开关
> ```

---

## 三、配置网络（国内用户必看）

`build-locally.sh` 会**自动探测** Windows 代理（常见端口 7890 / 7897 / 10808 / 10809），探测到就自动设置并同步给 git。
**前提：Windows 代理软件要打开“允许局域网连接 / Allow LAN”。**

手动指定（端口按代理软件实际改）：

```bash
WIN_IP=$(awk '/nameserver/{print $2; exit}' /etc/resolv.conf)
export http_proxy=http://$WIN_IP:7890
export https_proxy=$http_proxy
```

如果“引入 ttyd”一步报 TLS / clone 失败，用镜像兜底：

```bash
export GH_PROXY=https://mirror.ghproxy.com/
sudo -E bash build-locally.sh
```

（`sudo` 会清掉环境变量，记得用 `sudo -E` 或 `sudo http_proxy=... https_proxy=... bash build-locally.sh`。）

---

## 四、开始编译

```bash
sudo apt update && sudo apt install -y git unzip

cd /mnt/c/wpr003n/wpr003n-overlay-V16

# 可选：先跑热插拔/共享同步逻辑回归（Linux 机器，需要 root；测试完自动还原）
sudo bash test-hotplug.sh

# 一键编译
sudo bash build-locally.sh
```

脚本运行顺序：
1. 检查 Ubuntu 版本（22.04 通过，24.04 提示换版本）
2. 装编译依赖（含适配 18.06 的 gcc-9、python2）
3. 浅克隆 `noame19/immortalwrt` 的 `openwrt-18.06-k5.4` 分支
4. 从 OpenWrt 19.07 引入 `ttyd` 本体（网页终端菜单由 `files/` 自建 Lua 页面提供）
5. 注入 rootfs（主机名/IP/ksmbd 配置/SMB 后端切换脚本/LuCI 切换页/双写 ps2 共享/热插拔/rc.local/Material/TTYD 与双网口页面）
6. 更新并安装 feeds（ksmbd 来自 `immortalwrt/packages` 的 `openwrt-18.06` 分支：`kernel/ksmbd` + `net/ksmbd-tools`）
7. 生成 `.config`（ksmbd + samba36 兜底 + exFAT/ext4 + ttyd + 主题），**并校验 ksmbd 关键项**（缺就报错退出）
8. 下载源码包并编译

首次编译约 **30~60 分钟**。中断后重跑没问题（源码已存在会跳过 clone，增量编译）。

---

## 五、取出固件

用 `sudo` 跑的脚本，源码在 **root** 家目录：

```
/root/wpr003n-build/openwrt/bin/targets/ath79/generic/immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin
```

脚本结束会自动复制到 `C:\wpr003n\firmware\`（`OUT_DIR` 可改）。手动复制：

```bash
mkdir -p /mnt/c/wpr003n/firmware
sudo cp /root/wpr003n-build/openwrt/bin/targets/ath79/generic/immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin /mnt/c/wpr003n/firmware/
```

---

## 六、刷机后确认（Web 终端：系统 → 终端）

```sh
uci get wpr003n.smb.backend          # 期望 ksmbd
cat /var/etc/ksmbd/smb.conf          # 期望有 server min protocol = NT1、[ps2]、path = /mnt/sda1
lsmod | grep ksmbd                   # ksmbd 模块已加载
ps | grep -E 'ksmbd.mountd|smbd'     # 只有 ksmbd.mountd（切到 samba36 时才是 smbd/nmbd）
```

---

## 常见问题

- **脚本提示“Ubuntu 版本过高” / 找不到 gcc-9 / python2** → 装 Ubuntu 22.04（见第一节）。
- **clone 失败 / TLS handshake / 超时** → 见第三节（代理 / `GH_PROXY`）。
- **`[MISS] CONFIG_PACKAGE_kmod-fs-ksmbd=y`**（diy-part2 校验失败）→ feeds 没拉到 ksmbd。检查 `feeds update -a` 输出里 `immortalwrt/packages` 是否成功；手动确认：
  ```bash
  ls /root/wpr003n-build/openwrt/package/feeds/packages/ksmbd-tools
  ls /root/wpr003n-build/openwrt/package/feeds/packages/ksmbd
  ```
  不存在就重跑 `./scripts/feeds update -a && ./scripts/feeds install -a` 再 `./diy-part2.sh`。
- **ksmbd.ko 编译报错**（内核 5.4.203 与 ksmbd 3.4.5 不兼容的极小概率）→ 把报错日志发出来；兜底方案是 `diy-part2.sh` 里只留 `samba36-server`（退化为 V15 的 SMB1 固件），或改用 `net/samba4`（SMB1/2/3 全支持但吃 RAM、镜像大，不推荐 64MB 机器）。
- **make 中途失败** → 把最后一段红色日志发出来，脚本已回退单线程便于排查。
- **磁盘空间不足** → 编译需要 ≥10GB 空闲。

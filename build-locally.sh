#!/bin/bash
#
# build-locally.sh —— 在本地 Ubuntu / WSL2 编译 WPR003N V16 固件（ksmbd SMB1/2/3 + samba36 兜底）
#
# 适用环境：Ubuntu 20.04 / 22.04，或 Windows 的 WSL2（装 Ubuntu 22.04）
# 需要：~10GB 磁盘、能联网、能 sudo
# 预计耗时：首次编译 30~60 分钟（取决于机器）
#
# 用法：
#   1) 把本目录解压 / 放到某目录，cd 进去
#   2) 装好 git（Ubuntu: sudo apt install -y git）
#   3) sudo bash build-locally.sh
#
# 结果：openwrt/bin/targets/ath79/generic/
#       immortalwrt-ath79-generic-pisen_wpr003n-squashfs-sysupgrade.bin
#

set -e

# OpenWrt 用 root 编译时，tar 等 host 工具会拒绝 configure，必须显式允许
export FORCE_UNSAFE_CONFIGURE=1

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKDIR="${WORKDIR:-$HOME/wpr003n-build}"
REPO_URL="https://github.com/noame19/immortalwrt.git"
REPO_BRANCH="openwrt-18.06-k5.4"

echo "=============================================="
echo " WPR003N V16 本地编译（18.06-k5.4 + ksmbd SMB1/2/3 + samba36 兜底）"
echo " 工作目录: $WORKDIR"
echo " 源码分支: $REPO_BRANCH"
echo "=============================================="

echo "== 0/8 环境检测 =="
if command -v lsb_release >/dev/null 2>&1; then
    UBUNTU_CODENAME=$(lsb_release -cs)
    UBUNTU_VER=$(lsb_release -rs)
    echo "  检测到 Ubuntu $UBUNTU_VER ($UBUNTU_CODENAME)"
    if [ "$UBUNTU_CODENAME" = "noble" ] || [ "$UBUNTU_CODENAME" = "oracular" ]; then
        cat <<'EOF'

  错误：当前 Ubuntu 版本过高（24.04+），默认软件源已移除 gcc-9 / g++-9 / python2。
  OpenWrt 18.06 必须用这些老工具链编译，否则第一步就报错。

  解决办法（推荐）：
  1) 关闭当前 Ubuntu 窗口。
  2) 在 Windows 管理员 PowerShell 里执行：
       wsl --install -d Ubuntu-22.04
       wsl --set-default Ubuntu-22.04
  3) 打开“Ubuntu 22.04 LTS”图标，设好用户名密码。
  4) 重新进入本目录跑 sudo bash build-locally.sh

EOF
        exit 1
    fi
else
    echo "  未检测到 lsb_release，跳过版本检查"
fi

# WSL2 下自动检测 Windows 宿主机代理（Clash/V2Ray/SS 常见端口）
if [ -f /etc/resolv.conf ] && [ -z "$http_proxy" ] && [ -z "$https_proxy" ]; then
    WIN_IP=$(awk '/nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)
    if [ -n "$WIN_IP" ]; then
        for PORT in 7890 10808 10809 7897 7898; do
            if timeout 2 bash -c ">/dev/tcp/$WIN_IP/$PORT" 2>/dev/null; then
                echo "  检测到 Windows 代理 $WIN_IP:$PORT，已自动设置 http(s)_proxy"
                export http_proxy=http://$WIN_IP:$PORT
                export https_proxy=$http_proxy
                break
            fi
        done
    fi
fi
if [ -n "$http_proxy" ]; then
    # 把环境代理同步给 git，避免 git 用 gnutls 自己握手失败
    git config --global http.proxy "$http_proxy" 2>/dev/null || true
    git config --global https.proxy "$https_proxy" 2>/dev/null || true
    echo "  当前代理: $http_proxy（已同步设置 git http(s).proxy）"
else
    echo "  未检测到代理，将直接连接 GitHub（若失败请开启 Windows 代理或手动设置 http_proxy）"
fi

echo "== 1/8 安装编译依赖 =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
    build-essential libncurses5-dev libncursesw5-dev gawk git subversion \
    libssl-dev gettext unzip xmlto zlib1g-dev gcc-multilib flex bc ccache \
    wget curl ca-certificates xxd \
    gcc-9 g++-9 python2
# 18.06 老内核/工具用 gcc-9 最稳
sudo update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-9 90
sudo update-alternatives --install /usr/bin/g++ g++ /usr/bin/g++-9 90
# 18.06 的 feeds 脚本需要 python2
sudo ln -sf /usr/bin/python2 /usr/bin/python || sudo ln -sf /usr/bin/python3 /usr/bin/python
echo "gcc:  $(gcc --version | head -1)"
echo "python: $(python --version 2>&1 || true)"

echo "== 2/8 克隆源码 ($REPO_BRANCH) =="
mkdir -p "$WORKDIR"
cd "$WORKDIR"
if [ ! -d openwrt ]; then
    if ! git clone --depth 1 -b "$REPO_BRANCH" "$REPO_URL" openwrt; then
        echo ""
        echo "== clone 源码失败，常见原因与解决办法 =="
        echo "  1) 你的网络无法直连 GitHub。请在 Windows 上开启代理（Clash/V2Ray），"
        echo "     并打开'允许局域网连接/Allow LAN'，脚本会自动检测并使用。"
        echo "  2) 手动设置代理后再运行本脚本："
        echo "       export https_proxy=http://<Windows_IP>:7890"
        echo "       sudo bash build-locally.sh"
        echo "  3) 使用国内镜像（把下面设置加到 export 后运行）："
        echo "       export REPO_URL=https://mirror.ghproxy.com/https://github.com/noame19/immortalwrt.git"
        exit 1
    fi
else
    echo "  源码已存在，跳过 clone"
fi
cd openwrt

echo "== 3/8 复制 DIY 脚本与配置 =="
cp "$SCRIPT_DIR/diy-part1.sh" "$SCRIPT_DIR/diy-part2.sh" "$SCRIPT_DIR/wpr003n.config" .
[ -f "$SCRIPT_DIR/udpbd-server" ] && cp "$SCRIPT_DIR/udpbd-server" .
chmod +x diy-part1.sh diy-part2.sh

echo "== 4/8 注入 rootfs（diy-part1：密码/主机名/IP/ksmbd+后端切换/热插拔/Material）=="
./diy-part1.sh

echo "== 5/8 更新并安装 feeds =="
./scripts/feeds update -a
./scripts/feeds install -a

# ksmbd 来自 immortalwrt/packages 的 openwrt-18.06 分支（kernel/ksmbd + net/ksmbd-tools）
if [ ! -d package/feeds/packages/ksmbd-tools ] && [ ! -d package/feeds/packages/ksmbd ]; then
    echo "  警告：feeds 里没找到 ksmbd/ksmbd-tools，检查 feeds update 输出是否成功"
fi

echo "== 6/8 生成 .config（diy-part2：ksmbd SMB1/2/3 + samba36 兜底 + exFAT/ext4 + 主题）=="
cp wpr003n.config .config
./diy-part2.sh

echo "== 7/8 下载源码包 =="
make download -j8

echo "== 8/8 编译 =="
make -j"$(nproc)" || make -j1 || make -j1 V=s

echo "=============================================="
echo " 编译完成！"
echo "=============================================="

BIN_DIR="$(pwd)/bin/targets/ath79/generic"
# 通配匹配，不论前缀是 immortalwrt- 还是 openwrt-
FIRMWARE="$(ls "$BIN_DIR"/*-sysupgrade.bin 2>/dev/null | head -n1)"

# 若在 WSL2（存在 /mnt/c），自动把固件复制到 Windows 的 C 盘，省得手动翻找
OUT_DIR="${OUT_DIR:-/mnt/c/wpr003n/firmware}"
if [ -d /mnt/c ] && [ -n "$FIRMWARE" ]; then
    mkdir -p "$OUT_DIR"
    if cp "$FIRMWARE" "$OUT_DIR/"; then
        echo " 固件已自动复制到 Windows 目录："
        echo "   $OUT_DIR/$(basename "$FIRMWARE")"
        echo ""
        echo " 在 Windows 资源管理器地址栏粘贴打开："
        echo '   C:\wpr003n\firmware\'
    else
        echo " 自动复制失败，手动执行："
        echo "   cp \"$FIRMWARE\" $OUT_DIR/"
    fi
elif [ -n "$FIRMWARE" ]; then
    echo " 未检测到 /mnt/c（非 WSL 环境），固件路径："
    echo "   $FIRMWARE"
else
    echo " 未找到 sysupgrade.bin，编译可能失败。请检查："
    echo "   ls $BIN_DIR"
fi
echo "=============================================="
echo " 下一步：用 breed 只刷 sysupgrade.bin（别刷 factory）。"
echo " 首次刷入后建议：Web 终端里执行 cat /var/etc/ksmbd/smb.conf 确认 server min protocol = NT1"

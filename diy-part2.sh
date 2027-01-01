#!/bin/bash
#
# diy-part2.sh —— WPR003N V16（在“安装 feeds 之后”运行）
#
# 作用：
#   1) 在已写入的目标设备 .config 基础上，追加所需包并 make defconfig 补齐依赖
#   2) 校验 ksmbd 关键配置真的进了 .config（缺一个就直接报错退出，避免编出“假 V16”）
#   3) 给 Material / Bootstrap 主题放大字体（非致命）
#
# 不修改内核/DTS/网络，绝不会触发 boot loop。
# 注意：本脚本不使用 set -e，只有第 2 步校验失败时才显式 exit 1。

echo "== diy-part2: 生成完整 .config（18.06-k5.4 + ksmbd SMB1/2/3 + samba36 兜底）=="

# ---------- 兜底修复 feeds/packages/utils/vim 的 host 构建 ----------
# 该 Makefile include 了 host-build.mk 但没有 $(eval $(call HostBuild))，
# 任何包若声明 PKG_BUILD_DEPENDS:=vim/host（如 19.07 的 ttyd），就会报
#   make[3]: *** No rule to make target 'host-compile'.  Stop.
# diy-part1 已把 ttyd 的 vim/host 依赖去掉；这里再给 vim 补上 HostBuild，
# 双保险（若 vim 未被触发 host 编译，这行不产生任何构建开销）。
VIM_MK="feeds/packages/utils/vim/Makefile"
if [ -f "$VIM_MK" ] && ! grep -q 'call HostBuild' "$VIM_MK"; then
    printf '\n$(eval $(call HostBuild))\n' >> "$VIM_MK"
    echo "  已为 $VIM_MK 补上 \$(eval \$(call HostBuild))"
fi

# 在已写入的目标设备基础上，追加所需包
cat >> .config <<'EOF'
# ---------- SMB 内核服务（默认后端）：SMB1(NT1) / SMB2.0 / SMB2.1 / SMB3.0 / SMB3.02 / SMB3.1.1 ----------
# ksmbd 来自 immortalwrt/packages openwrt-18.06 分支的 kernel/ksmbd + net/ksmbd-tools
CONFIG_PACKAGE_kmod-fs-ksmbd=y
# 关键：允许不安全的老协议方言（SMB1/CIFS + SMB2.0）。老 OPL 只会 SMB1，必须开！
CONFIG_KSMBD_SMB_INSECURE_SERVER=y
CONFIG_PACKAGE_ksmbd-server=y
CONFIG_PACKAGE_ksmbd-utils=n
CONFIG_PACKAGE_luci-app-ksmbd=y
# Windows 10/11 资源管理器“网络”里能发现路由器（WSD 广播）；ksmbd-server 也会自动选中它
CONFIG_PACKAGE_wsdd2=y
# ---------- SMB1 兜底后端（Samba 3.6.25，仅 SMB1；默认不启动，不占 445）----------
CONFIG_PACKAGE_samba36-server=y
CONFIG_PACKAGE_luci-app-samba=n
# ---------- USB 存储 ----------
CONFIG_PACKAGE_kmod-usb-storage=y
CONFIG_PACKAGE_kmod-usb-storage-uas=y
CONFIG_PACKAGE_block-mount=y
# ---------- exFAT（U盘格式，支持 >4GB 大文件）----------
CONFIG_PACKAGE_kmod-fs-exfat=y
# ---------- ext4（备用格式：比 exFAT 稳，但 Windows 不能直接读写）----------
# 注意：没有这个模块时 ext4 U 盘根本挂不上，会表现为“挂载点存在但共享看不到”
CONFIG_PACKAGE_kmod-fs-ext4=y
CONFIG_PACKAGE_kmod-nls-utf8=y
CONFIG_PACKAGE_kmod-nls-cp437=y
CONFIG_PACKAGE_kmod-nls-iso8859-1=y
# ---------- FAT32 兼容（仅作兼容，PS2 大镜像仍建议 exFAT）----------
CONFIG_PACKAGE_kmod-fs-vfat=y
# ---------- Web 管理 + 主题 ----------
CONFIG_PACKAGE_luci=y
CONFIG_PACKAGE_luci-theme-bootstrap=y
CONFIG_PACKAGE_luci-theme-material=y
CONFIG_PACKAGE_luci-i18n-base-zh-cn=y
# ---------- Web 终端 ----------
# 只装 ttyd 本体；LuCI 的「系统 -> TTYD 终端」菜单由 diy-part1 的 files/ 自建 Lua CBI 提供，
# 不再选 19.07 版 luci-app-ttyd（JS 视图不兼容 18.06，且旧导入的 Makefile 路径错误导致被丢弃）
CONFIG_PACKAGE_ttyd=y
# ---------- 关闭无线（PS2 专用，不需要 wifi）----------
# 设备默认会带 kmod-ath9k + wpad，这里显式剔除，缩小镜像、省启动与 RAM
CONFIG_PACKAGE_kmod-ath9k=n
CONFIG_PACKAGE_wpad-basic=n
CONFIG_PACKAGE_wpad-mini=n
CONFIG_PACKAGE_wpad=n
CONFIG_PACKAGE_hostapd=n
CONFIG_PACKAGE_hostapd-basic=n
CONFIG_PACKAGE_wpa-supplicant=n
EOF

make defconfig

# ---------- 校验：ksmbd 关键项必须全部进 .config，否则直接失败 ----------
echo "== diy-part2: 校验 ksmbd / samba36 配置 =="
MISSING=0
for k in \
    CONFIG_PACKAGE_kmod-fs-ksmbd=y \
    CONFIG_KSMBD_SMB_INSECURE_SERVER=y \
    CONFIG_PACKAGE_ksmbd-server=y \
    CONFIG_PACKAGE_luci-app-ksmbd=y \
    CONFIG_PACKAGE_samba36-server=y ; do
    if grep -qx "$k" .config; then
        echo "  [OK]   $k"
    else
        echo "  [MISS] $k"
        MISSING=1
    fi
done
if [ "$MISSING" = "1" ]; then
    echo ""
    echo "错误：.config 缺少 ksmbd 关键配置。常见原因："
    echo "  1) feeds 没更新/安装成功（./scripts/feeds update -a && ./scripts/feeds install -a）"
    echo "  2) immortalwrt/packages 的 openwrt-18.06 分支里 kernel/ksmbd 或 net/ksmbd-tools 没拉下来"
    echo "  3) make defconfig 因依赖不满足把 kmod-fs-ksmbd 关掉了（往上翻 make defconfig 的 warning）"
    exit 1
fi
echo "== diy-part2: 已生成 .config（ksmbd 校验通过）=="

# ---------- Bootstrap / Material 主题字体放大（非致命）----------
for CSS in $(find feeds/luci/themes -name 'cascade.css' 2>/dev/null); do
    if ! grep -q 'WPR003N-font-boost' "$CSS"; then
        cat >> "$CSS" <<'CSSEOF'

/* WPR003N-font-boost: 全局字体与按钮字号放大 */
html, body, .cbi-map, .cbi-section, .cbi-value, .cbi-value-title,
.cbi-value-field, .cbi-button, .cbi-input-text, .cbi-input-select,
.table, .td, .th, input, select, textarea { font-size: 14px !important; }
.cbi-button { padding: 6px 12px !important; }
h1, h2, h3, h4, h5, h6, .cbi-map-title { font-size: 16px !important; }
CSSEOF
        echo "  已放大字体: $CSS"
    fi
done

echo "== diy-part2: 完成 =="

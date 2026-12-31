#!/bin/bash
#
# diy-part1.sh —— WPR003N V16（noame19/immortalwrt openwrt-18.06-k5.4）
#
# 本脚本在「更新/安装 feeds 之前」运行：
#   1) 从 openwrt-19.07 引入 ttyd + luci-app-ttyd（18.06 feed 没有）
#   2) 注入 rootfs 文件：
#        - /usr/sbin/wpr003n-smb-apply    SMB 后端切换（ksmbd <-> samba36）
#        - /usr/sbin/wpr003n-smb-share    ps2 共享同步（同时写 ksmbd 与 samba 两套 uci）
#        - /etc/config/wpr003n            默认后端 ksmbd
#        - LuCI 页面：NAS -> SMB 服务后端
#        - uci-defaults / hotplug / rc.local
#
# V16 相对 V15 的核心变化：
#   - 默认 SMB 服务从 samba36（Samba 3.6.25，仅 SMB1/NT1）换成 ksmbd（内核态）
#       ksmbd 3.4.5 + CONFIG_SMB_INSECURE_SERVER=y：支持 NT1(SMB1) / SMB2.0 / SMB2.1 / SMB3.0 / SMB3.02 / SMB3.1.1
#   - 保留 samba36 作为 SMB1 兜底后端（默认不启动，不占 445），可用
#       /usr/sbin/wpr003n-smb-apply samba36
#     一键切回 V15 同款 SMB1 服务
#   - ps2 共享同时写入 ksmbd 与 samba 两套 uci 配置，热插拔/开机逻辑与 V15 一致
#

set -e

echo "== diy-part1: WPR003N V16 准备 =="

mkdir -p files/etc/uci-defaults files/etc/hotplug.d/block files/etc/config \
         files/usr/sbin files/usr/bin files/etc/init.d \
         files/usr/lib/lua/luci/controller files/usr/lib/lua/luci/model/cbi

# 脚本所在目录（= 仓库根目录 / GitHub workspace），用于查找随仓库上传的 udpbd-server 二进制
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ============================================================
# 0) 引入 udpbd-server（PS2 UDPBD 整盘共享服务端，预编译二进制）
#    - mips 大端 + musl 动态链接（解释器 /lib/ld-musl-mips-sf.so.1），
#      与 18.06 mips_24kc_musl 固件完全匹配，且已在 WPR003N 上实测可用，无需重编
#    - 二进制放在仓库根目录（文件名 udpbd-server），随 update zip 一起提供
# ============================================================
UDPBD_BIN=""
for cand in "$SCRIPT_DIR/udpbd-server" "$SCRIPT_DIR/udpbd-server_1.0-1_mips_24kc" "$GITHUB_WORKSPACE/udpbd-server" "./udpbd-server" "$SCRIPT_DIR/files/usr/bin/udpbd-server"; do
    if [ -f "$cand" ]; then UDPBD_BIN="$cand"; break; fi
done
if [ -z "$UDPBD_BIN" ]; then
    echo "错误：找不到 udpbd-server 二进制（mips 大端 musl 版）。"
    echo "  请把 udpbd-server 文件放到仓库根目录（与 diy-part1.sh 同级）后重新编译。"
    exit 1
fi
MAGIC=$(head -c 4 "$UDPBD_BIN" | od -An -tx1 | tr -d ' \n')
if [ "$MAGIC" != "7f454c46" ]; then
    echo "错误：$UDPBD_BIN 不是 ELF 二进制（magic=$MAGIC）"
    exit 1
fi
cp -f "$UDPBD_BIN" files/usr/bin/udpbd-server
chmod 0755 files/usr/bin/udpbd-server
echo "  已加入 udpbd-server: $UDPBD_BIN ($(wc -c < files/usr/bin/udpbd-server) bytes)"

# ============================================================
# 1) 引入 ttyd + luci-app-ttyd（18.06 feed 没有，从 19.07 取）
# ============================================================
echo "== 引入 ttyd / luci-app-ttyd（openwrt-19.07）=="

IMPORT_DIR="package/ttyd-import"
mkdir -p "$IMPORT_DIR"

#  shallow clone 两个 19.07 仓库到 /tmp，只复制需要的包
#  支持 GH_PROXY 镜像前缀，失败自动 fallback 到 ghproxy，/tmp 已有完整缓存则跳过 clone
PKG_DIR="/tmp/openwrt-pkg-1907"
LUCI_DIR="/tmp/openwrt-luci-1907"
PKG_URL="https://github.com/openwrt/packages.git"
LUCI_URL="https://github.com/openwrt/luci.git"
[ -n "$GH_PROXY" ] && { PKG_URL="${GH_PROXY}${PKG_URL}"; LUCI_URL="${GH_PROXY}${LUCI_URL}"; }

need_clone=0
[ -d "$PKG_DIR/utils/ttyd" ] || need_clone=1
[ -d "$PKG_DIR/libs/libwebsockets" ] || need_clone=1
[ -d "$PKG_DIR/libs/libuv" ] || need_clone=1
[ -d "$LUCI_DIR/applications/luci-app-ttyd" ] || need_clone=1

if [ "$need_clone" = "1" ]; then
    echo "  本地缓存不完整，重新 clone openwrt-19.07 packages / luci ..."
    rm -rf "$PKG_DIR" "$LUCI_DIR"

    clone_pkg() {
        git clone --depth 1 -b openwrt-19.07 "$PKG_URL" "$PKG_DIR"
    }
    clone_pkg_fallback() {
        echo "  GitHub 直连失败，尝试 ghproxy 镜像 ..."
        git clone --depth 1 -b openwrt-19.07 "https://mirror.ghproxy.com/https://github.com/openwrt/packages.git" "$PKG_DIR"
    }

    clone_luci() {
        git clone --depth 1 -b openwrt-19.07 "$LUCI_URL" "$LUCI_DIR"
    }
    clone_luci_fallback() {
        echo "  GitHub 直连失败，尝试 ghproxy 镜像 ..."
        git clone --depth 1 -b openwrt-19.07 "https://mirror.ghproxy.com/https://github.com/openwrt/luci.git" "$LUCI_DIR"
    }

    if ! clone_pkg; then
        if ! clone_pkg_fallback; then
            echo ""
            echo "  错误：无法 clone openwrt-19.07 packages。"
            echo "  当前网络无法稳定访问 GitHub，请尝试以下任一方法："
            echo "    1) Windows 开启代理并打开'允许局域网连接/Allow LAN'，然后重跑脚本。"
            echo "    2) 手动 clone 到 /tmp 后重跑："
            echo "         rm -rf /tmp/openwrt-pkg-1907 /tmp/openwrt-luci-1907"
            echo "         git clone --depth 1 -b openwrt-19.07 https://mirror.ghproxy.com/https://github.com/openwrt/packages.git /tmp/openwrt-pkg-1907"
            echo "         git clone --depth 1 -b openwrt-19.07 https://mirror.ghproxy.com/https://github.com/openwrt/luci.git /tmp/openwrt-luci-1907"
            echo "    3) 设置 GH_PROXY 环境变量："
            echo "         export GH_PROXY=https://mirror.ghproxy.com/"
            echo "         sudo bash build-locally.sh"
            exit 1
        fi
    fi

    if ! clone_luci; then
        if ! clone_luci_fallback; then
            echo ""
            echo "  错误：无法 clone openwrt-19.07 luci。"
            echo "  解决方法请参考上面 packages 的提示。"
            exit 1
        fi
    fi
else
    echo "  使用 /tmp 已有的 openwrt-19.07 缓存，跳过 clone"
fi

# 复制 ttyd 及其依赖到本地 package/，避免与 18.06 feed 冲突
cp -r "$PKG_DIR/utils/ttyd"        "$IMPORT_DIR/"
cp -r "$PKG_DIR/libs/libwebsockets" "$IMPORT_DIR/"
cp -r "$PKG_DIR/libs/libuv"         "$IMPORT_DIR/"
cp -r "$LUCI_DIR/applications/luci-app-ttyd" "$IMPORT_DIR/"

# ttyd 1.5.2 的 Makefile 里写着 PKG_BUILD_DEPENDS:=vim/host，只为了拿 host 版 xxd 生成 html.h。
# 但 18.06 feed 的 vim 包 include 了 host-build.mk 却没有 $(eval $(call HostBuild))，
# 一旦被这个依赖触发就会报：No rule to make target 'host-compile'。
# 直接去掉该依赖，改为在构建机上安装 xxd（Ubuntu: apt install xxd），ttyd 的 CMake 会用 PATH 里的 xxd。
sed -i '/^PKG_BUILD_DEPENDS:=vim\/host/d' "$IMPORT_DIR/ttyd/Makefile"
if grep -q 'vim/host' "$IMPORT_DIR/ttyd/Makefile"; then
    echo "  警告：未能从 ttyd/Makefile 移除 vim/host 依赖，请检查该文件"
fi

# 把 luci-app-ttyd 从【服务】改到【系统】菜单
sed -i 's/"admin", "services", "ttyd"/"admin", "system", "ttyd"/g' \
    "$IMPORT_DIR/luci-app-ttyd/luasrc/controller/ttyd.lua" 2>/dev/null || true

# 清理临时 clone（节省 /tmp 空间；若网络不稳，可注释掉这行保留缓存）
rm -rf "$PKG_DIR" "$LUCI_DIR"

echo "== diy-part1: 已引入 ttyd / luci-app-ttyd 到 $IMPORT_DIR =="

# ============================================================
# 2) SMB 后端切换脚本 /usr/sbin/wpr003n-smb-apply
#    445 端口同一时间只能有一个服务监听：ksmbd（默认）或 samba36（SMB1 兜底）
# ============================================================
cat > files/usr/sbin/wpr003n-smb-apply <<'APPLYEOF'
#!/bin/sh
# WPR003N V16: SMB 服务后端切换（445 端口同一时间只能由一个服务监听）
#   ksmbd   : 内核态 ksmbd，SMB1(NT1)/SMB2.0/SMB2.1/SMB3.0/SMB3.02/SMB3.1.1（默认，推荐）
#   samba36 : Samba 3.6.25，仅 SMB1（老 OPL 兼容兜底）
#
# 用法:
#   wpr003n-smb-apply                 # 读取 uci wpr003n.smb.backend 并切换
#   wpr003n-smb-apply samba36         # 切到 samba36（同时写入 uci）
#   wpr003n-smb-apply ksmbd           # 切到 ksmbd（同时写入 uci）
#   wpr003n-smb-apply --no-start      # 只设置开机项、不启动（首次开机 uci-defaults 用）

NO_START=0
[ "$1" = "--no-start" ] && { NO_START=1; shift; }

if [ -n "$1" ]; then
    case "$1" in
        ksmbd|samba36)
            uci -q set wpr003n.smb=smb
            uci -q set wpr003n.smb.backend="$1"
            uci -q commit wpr003n
            BACKEND="$1"
            ;;
        *)
            echo "用法: $0 [ksmbd|samba36] [--no-start]" >&2
            exit 1
            ;;
    esac
else
    BACKEND=$(uci -q get wpr003n.smb.backend)
fi
case "$BACKEND" in
    samba36) BACKEND=samba36 ;;
    *)       BACKEND=ksmbd ;;
esac

# 先停掉两个服务，把 445 端口让出来
[ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd stop >/dev/null 2>&1
[ -x /etc/init.d/samba ] && /etc/init.d/samba stop >/dev/null 2>&1

if [ "$BACKEND" = "samba36" ]; then
    # ksmbd 不随开机启动；samba 重新 enable（先清掉旧的 S??samba 链接，避免 START 改动后残留双链接）
    [ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd disable >/dev/null 2>&1
    rm -f /etc/rc.d/S??samba /etc/rc.d/K??samba
    [ -x /etc/init.d/samba ] && /etc/init.d/samba enable >/dev/null 2>&1
else
    [ -x /etc/init.d/samba ] && /etc/init.d/samba disable >/dev/null 2>&1
    [ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd disable >/dev/null 2>&1
    [ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd enable >/dev/null 2>&1
fi

if [ "$NO_START" = "1" ]; then
    logger -t wpr003n "SMB backend set to $BACKEND (no-start)"
    exit 0
fi

if [ "$BACKEND" = "samba36" ]; then
    [ -x /etc/init.d/samba ] && /etc/init.d/samba start >/dev/null 2>&1
else
    [ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd start >/dev/null 2>&1
fi

logger -t wpr003n "SMB backend -> $BACKEND"
exit 0
APPLYEOF

# ============================================================
# 3) ps2 共享同步脚本 /usr/sbin/wpr003n-smb-share
#    同时维护 ksmbd（默认后端）与 samba（SMB1 兜底后端）的 uci 共享配置
# ============================================================
cat > files/usr/sbin/wpr003n-smb-share <<'SHAREEOF'
#!/bin/sh
# WPR003N V16: 同步 ps2 共享到两套 SMB 后端的 uci 配置，并重启当前生效的后端
# 用法: wpr003n-smb-share add|remove
#   add    : 写 ps2 共享（只有 U 盘真正挂载成功才允许调用）
#   remove : 删除 ps2 共享（U 盘拔出 / 未挂载）

MNT=/mnt/sda1

write_share() {
    # --- samba36（SMB1 兜底后端）---
    uci -q delete samba.ps2
    uci set samba.ps2=sambashare
    uci set samba.ps2.name='ps2'
    uci set samba.ps2.path="$MNT"
    uci set samba.ps2.read_only='no'
    uci set samba.ps2.guest_ok='yes'
    uci set samba.ps2.create_mask='0777'
    uci set samba.ps2.dir_mask='0777'
    uci commit samba

    # --- ksmbd（默认后端，SMB1/2/3）---
    # force_root=1 -> init 脚本生成 "force user = root" / "force group = root"
    # 与 V15 的 samba "force user = root" 同理：匿名访客只改文件操作身份，OPL 才能保存设置
    uci -q delete ksmbd.ps2
    uci set ksmbd.ps2=share
    uci set ksmbd.ps2.name='ps2'
    uci set ksmbd.ps2.path="$MNT"
    uci set ksmbd.ps2.browseable='yes'
    uci set ksmbd.ps2.read_only='no'
    uci set ksmbd.ps2.guest_ok='yes'
    uci set ksmbd.ps2.force_root='1'
    uci set ksmbd.ps2.create_mask='0777'
    uci set ksmbd.ps2.dir_mask='0777'
    uci commit ksmbd
}

remove_share() {
    uci -q delete samba.ps2
    uci commit samba
    uci -q delete ksmbd.ps2
    uci commit ksmbd
}

restart_active() {
    backend=$(uci -q get wpr003n.smb.backend)
    case "$backend" in
        samba36) /etc/init.d/samba restart >/dev/null 2>&1 ;;
        *)       /etc/init.d/ksmbd restart >/dev/null 2>&1 ;;
    esac
}

case "$1" in
    add)
        write_share
        restart_active
        ;;
    remove)
        remove_share
        restart_active
        ;;
    *)
        echo "用法: $0 add|remove" >&2
        exit 1
        ;;
esac
exit 0
SHAREEOF

# ============================================================
# 4) 默认 uci 配置 + LuCI 后端切换页
# ============================================================
cat > files/etc/config/wpr003n <<'WPRCFG'
config smb 'smb'
	option backend 'ksmbd'

config udpbd 'udpbd'
	option enabled '1'
	option autostart '1'
	option device 'auto'
WPRCFG

cat > files/usr/lib/lua/luci/controller/wpr003n.lua <<'CTRLEOF'
module("luci.controller.wpr003n", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/wpr003n") then
		return
	end

	entry({"admin", "nas", "smb_backend"}, cbi("wpr003n_smb"), _("SMB 服务后端"), 60).dependent = false
	entry({"admin", "nas", "udpbd"}, cbi("wpr003n_udpbd"), _("UDPBD 服务"), 61).dependent = false
end
CTRLEOF

cat > files/usr/lib/lua/luci/model/cbi/wpr003n_smb.lua <<'CBIEOF'
local m = Map("wpr003n", translate("SMB 服务后端"),
	translate("445 端口同一时间只能由一个服务监听。切换后会自动停用另一个服务并重启所选服务。"))

local s = m:section(NamedSection, "smb", "smb", translate("当前生效的后端"))
s.addremove = false

local o = s:option(ListValue, "backend", translate("SMB 后端"))
o:value("ksmbd", "ksmbd  (SMB1 NT1 / SMB2.1 / SMB3.x，默认，推荐)")
o:value("samba36", "samba36  (Samba 3.6.25，仅 SMB1，老 OPL 兜底)")
o.default = "ksmbd"
o.rmempty = false

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>ksmbd 已开启 allow_legacy_protocols（NT1），同时支持 SMB1 与 SMB2/3；若老版本 OPL 走 SMB1 连不上 ksmbd，可切到 samba36 兜底。</em>"
end

function m.on_after_commit(self)
	luci.sys.call("/usr/sbin/wpr003n-smb-apply >/dev/null 2>&1")
end

return m
CBIEOF

# ---------- UDPBD 服务：LuCI 页面（NAS -> UDPBD 服务）----------
cat > files/usr/lib/lua/luci/model/cbi/wpr003n_udpbd.lua <<'CBIEOF'
local m = Map("wpr003n", translate("UDPBD 服务"),
	translate("PS2 UDPBD 整盘共享（UDP 端口 48573 / 0xBDBD）。RiptOPL / Neutrino 通过 UDPBD 直接读取整块 U 盘或硬盘，速度比 SMB 更快。"))

local s = m:section(NamedSection, "udpbd", "udpbd", translate("UDPBD 设置"))
s.addremove = false

local e = s:option(Flag, "enabled", translate("启用 UDPBD 服务"),
	translate("关闭后立即停止 udpbd-server，开机也不会运行"))
e.default = "1"
e.rmempty = false

local a = s:option(Flag, "autostart", translate("开机自启动"),
	translate("随系统启动自动运行（启动顺序 S20：网络之后、SMB 之前）"))
a.default = "1"
a.rmempty = false

local d = s:option(Value, "device", translate("共享设备"),
	translate("auto = 自动选第一块整盘（/dev/sda → /dev/sdb → ...）；也可手填 /dev/sdb。必须是整盘，不能写分区（不要写 sda1）"))
d.default = "auto"
d.rmempty = false
d:value("auto", translate("自动（/dev/sda 优先）"))
d:value("/dev/sda", "/dev/sda")
d:value("/dev/sdb", "/dev/sdb")

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>UDPBD 直接按整盘读取，使用中不支持热插拔：换盘后请重启路由器，或在本页点「保存并应用」重启服务。PS2 端 RiptOPL 选 UDPBD 协议、静态 IP 与路由器同网段即可。</em>"
end

function m.on_after_commit(self)
	luci.sys.call("/usr/sbin/wpr003n-udpbd-apply >/dev/null 2>&1")
end

return m
CBIEOF

# ============================================================
# 4.5) UDPBD 服务：开机自启脚本 + 设备等待包装器 + 开关应用脚本
# ============================================================
# /etc/init.d/udpbd —— START=20（网络 S20network 之后、samba S40 之前），
#   procd 托管；实际启动的是 /usr/sbin/udpbd-run（等整盘出现后再 exec udpbd-server）
cat > files/etc/init.d/udpbd <<'UDPBDINIT'
#!/bin/sh /etc/rc.common
# WPR003N V16: UDPBD 服务（PS2 UDPBD 整盘共享，UDP 48573 / 0xBDBD）
# 启动顺序 S20：紧跟网络(S20network)，早于 samba(S40) / ksmbd(S98)
START=20
STOP=10

USE_PROCD=1

start_service() {
	local enabled
	config_load wpr003n
	config_get_bool enabled udpbd enabled 1
	[ "$enabled" = "1" ] || return 0

	procd_open_instance udpbd
	procd_set_param command /usr/sbin/udpbd-run
	procd_set_param respawn
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}

service_triggers() {
	procd_add_reload_trigger "wpr003n"
}
UDPBDINIT

# /usr/sbin/udpbd-run —— 轮询等待整盘设备就绪，然后 exec udpbd-server（前台运行，procd 托管）
#   - 开机时 USB 枚举常比 S20 慢，这里不阻塞 rcS：procd 后台拉起本脚本，它自己每 2 秒看一次
#   - udpbd-server 退出（例如拔盘报错）后 procd 会自动重启本脚本，重新等待设备 → 重新插盘也能恢复
cat > files/usr/sbin/udpbd-run <<'UDPBDRUN'
#!/bin/sh
# WPR003N V16: 等待整盘设备就绪后前台运行 udpbd-server
. /lib/functions.sh

find_device() {
	local cfgdev
	config_load wpr003n
	config_get cfgdev udpbd device auto
	case "$cfgdev" in
		""|auto)
			for d in /dev/sda /dev/sdb /dev/sdc /dev/sdd; do
				[ -b "$d" ] && { echo "$d"; return 0; }
			done
			return 1
			;;
		*)
			[ -b "$cfgdev" ] && { echo "$cfgdev"; return 0; }
			return 1
			;;
	esac
}

LOGGED=0
while :; do
	DEV="$(find_device)"
	if [ -n "$DEV" ]; then
		logger -t udpbd "device $DEV ready, starting udpbd-server"
		exec /usr/bin/udpbd-server "$DEV"
	fi
	if [ "$LOGGED" != "1" ]; then
		logger -t udpbd "waiting for block device (auto: /dev/sda ...)"
		LOGGED=1
	fi
	sleep 2
done
UDPBDRUN

# /usr/sbin/wpr003n-udpbd-apply —— LuCI 保存后同步：开机自启(rc.d 符号链接) + 运行状态
cat > files/usr/sbin/wpr003n-udpbd-apply <<'UDPBDAPPLY'
#!/bin/sh
# WPR003N V16: 根据 uci 同步 UDPBD 的开机自启与运行状态
enabled=$(uci -q get wpr003n.udpbd.enabled);   [ -z "$enabled" ]   && enabled=1
autostart=$(uci -q get wpr003n.udpbd.autostart); [ -z "$autostart" ] && autostart=1

if [ "$autostart" = "1" ]; then
	/etc/init.d/udpbd enable  >/dev/null 2>&1
else
	/etc/init.d/udpbd disable >/dev/null 2>&1
fi

if [ "$enabled" = "1" ]; then
	/etc/init.d/udpbd restart >/dev/null 2>&1
else
	/etc/init.d/udpbd stop >/dev/null 2>&1
	killall udpbd-server 2>/dev/null
fi
exit 0
UDPBDAPPLY

chmod 0755 files/etc/init.d/udpbd files/usr/sbin/udpbd-run files/usr/sbin/wpr003n-udpbd-apply

# ============================================================
# 5) 首次开机配置脚本（uci-defaults）
# ============================================================
cat > files/etc/uci-defaults/99-wpr003n-smb <<'EOF'
#!/bin/sh
# WPR003N V16: 首次开机自动配置
#   root 密码 / 主机名 / LAN IP / 关 IPv6 / 关无线 / fstab 自动挂载
#   SMB 默认后端 ksmbd（SMB1/2.1/3.x），samba36 仅作 SMB1 兜底（默认不启动）
#   动态 ps2 共享由 hotplug + rc.local + /usr/sbin/wpr003n-smb-share 维护

# 0) 默认 root 密码 password
ROOT_PW=$(awk -F: '/^root:/ {print $2}' /etc/shadow 2>/dev/null)
if [ -z "$ROOT_PW" ] || [ "$ROOT_PW" = "*" ] || [ "$ROOT_PW" = "!" ]; then
    printf 'password\npassword\n' | passwd root >/dev/null 2>&1 || \
    echo 'root:password' | chpasswd >/dev/null 2>&1
    logger -t wpr003n "root default password applied"
fi

# 0b) 主机名（ksmbd 的 netbios name 取自内核 hostname）
uci -q set system.@system[0].hostname='WPR003N'
uci -q commit system

# 1) LAN IP = 192.168.1.1
uci -q set network.lan.ipaddr='192.168.1.1'
uci -q commit network

# 2) 禁用 IPv6（lan 口）
uci -q set dhcp.lan.ra='disabled'
uci -q set dhcp.lan.dhcpv6='disabled'
uci -q set dhcp.lan.ndp='disabled'
uci -q commit dhcp

# 2b) 禁用无线（PS2 专用，不需要 wifi：省启动时间 + 省 RAM + 缩小镜像）
uci -q set wireless.@wifi-device[0].disabled='1'
uci -q commit wireless
/etc/init.d/wifi disable 2>/dev/null || true

# 3) fstab 自动挂载：明确 sda1 -> /mnt/sda1，并开 anon_mount 兜底
uci -q set fstab.@global[0].anon_mount='1'
uci -q set fstab.@global[0].auto_mount='1'
while uci -q delete fstab.@mount[0] 2>/dev/null; do :; done
uci -q add fstab mount
uci -q set fstab.@mount[-1].device='/dev/sda1'
uci -q set fstab.@mount[-1].target='/mnt/sda1'
uci -q set fstab.@mount[-1].enabled='1'
uci -q set fstab.@mount[-1].options='rw'
uci -q commit fstab
/etc/init.d/fstab enable 2>/dev/null
mkdir -p /mnt/sda1
# 首次开机若已插 U 盘，立即挂载
if [ -b /dev/sda1 ] && ! grep -q '/mnt/sda1' /proc/mounts; then
    mount -o rw /dev/sda1 /mnt/sda1 2>/dev/null
fi

# 4) ksmbd 全局配置（默认 SMB 后端：SMB1/2/3）
#    allow_legacy_protocols=1 -> ksmbd init 在生成的 smb.conf 里追加：
#        server min protocol = NT1
#        server signing = disabled
#    即 NT1(SMB1) ~ SMB3.1.1 全开：老 OPL 走 SMB1，RiptOPL 的 SMBv2 模式 / Win10/11 走 SMB2/3
uci -q set ksmbd.@globals[0].workgroup='WORKGROUP'
uci -q set ksmbd.@globals[0].description='WPR003N'
uci -q set ksmbd.@globals[0].interface='lan'
uci -q set ksmbd.@globals[0].allow_legacy_protocols='1'
uci -q commit ksmbd

# 5) samba36 全局配置（仅 SMB1 兜底后端，默认不启动；格式与 V15 一致）
cat > /etc/config/samba <<'SAMBAEOF'
config samba
    option 'name' 'WPR003N'
    option 'workgroup' 'WORKGROUP'
    option 'description' 'WPR003N'
    option 'interface' 'lan'
SAMBAEOF

# 6) 默认后端 = ksmbd（/etc/config/wpr003n 随固件打包，这里再兜底写一次）
uci -q set wpr003n.smb=smb
uci -q set wpr003n.smb.backend='ksmbd'
uci -q commit wpr003n

# 6.1) UDPBD 服务：默认启用 + 开机自启（NAS -> UDPBD 服务 页面可关）
uci -q set wpr003n.udpbd=udpbd
uci -q set wpr003n.udpbd.enabled='1'
uci -q set wpr003n.udpbd.autostart='1'
uci -q set wpr003n.udpbd.device='auto'
uci -q commit wpr003n
# 写入 /etc/rc.d/S20udpbd 开机自启（S20：紧跟网络，早于 samba S40）
/etc/init.d/udpbd enable 2>/dev/null || true

# 7) 若开机已插 U 盘**且确实挂载成功**，才添加 ps2 共享
#     注意：绝不能只看 /dev/sda1 存在就加共享！否则挂载失败时共享会指向 flash 空目录
#     （ps2 共享的实际写入由 S95 的 rc.local 统一做：那时 lan 已起来，不会出现
#       ksmbd 在 S10boot 阶段拿不到接口的问题）

# 8) samba36 smb.conf 模板优化（仅 samba36 兜底后端生效；内容与 V15 实测定稿一致）
#    SMB1/NT1 + PS2 性能项 + 关打印机
if [ -f /etc/samba/smb.conf.template ]; then
    TPL=/etc/samba/smb.conf.template
    for kw in 'server min protocol' 'map to guest' 'guest account' 'force user' 'load printers' 'printing =' 'printcap name' 'disable spoolss' 'local master' 'preferred master' 'domain master' 'socket options' 'max log size' 'name resolve order' 'read raw' 'write raw' 'max xmit' 'min receivefile size' 'getwd cache' 'deadtime' 'strict allocate' 'oplocks' 'level2 oplocks' 'strict locking' 'large readwrite' 'kernel oplocks' 'ea support' 'store dos attributes' 'unix extensions'; do
        sed -i "\|$kw|d" "$TPL"
    done
    sed -i '/^\[global\]/a\    domain master = no' "$TPL"
    sed -i '/^\[global\]/a\    preferred master = no' "$TPL"
    sed -i '/^\[global\]/a\    local master = no' "$TPL"
    sed -i '/^\[global\]/a\    socket options = TCP_NODELAY IPTOS_LOWDELAY SO_RCVBUF=131072 SO_SNDBUF=131072' "$TPL"
    sed -i '/^\[global\]/a\    disable spoolss = yes' "$TPL"
    sed -i '/^\[global\]/a\    printcap name = /dev/null' "$TPL"
    sed -i '/^\[global\]/a\    printing = bsd' "$TPL"
    sed -i '/^\[global\]/a\    load printers = no' "$TPL"
    sed -i '/^\[global\]/a\    max log size = 0' "$TPL"
    sed -i '/^\[global\]/a\    name resolve order = bcast host' "$TPL"
    sed -i '/^\[global\]/a\    map to guest = Bad User' "$TPL"
    sed -i '/^\[global\]/a\    server min protocol = NT1' "$TPL"
    # 让文件操作强制以 root 身份执行，确保 OPL 能保存设置到 U 盘。
    # 注意：绝不能用 guest account = root —— OpenWrt 默认模板有 invalid users = root，
    # guest 映射成 root 会被直接拒绝连接（V15 实测踩坑）；force user 不改变认证身份，绕开此限制。
    sed -i '/^\[global\]/a\    force user = root' "$TPL"
    # OPL/PS2 性能项
    sed -i '/^\[global\]/a\    read raw = yes' "$TPL"
    sed -i '/^\[global\]/a\    write raw = yes' "$TPL"
    sed -i '/^\[global\]/a\    max xmit = 65535' "$TPL"
    sed -i '/^\[global\]/a\    min receivefile size = 16384' "$TPL"
    sed -i '/^\[global\]/a\    getwd cache = yes' "$TPL"
    sed -i '/^\[global\]/a\    deadtime = 15' "$TPL"
    sed -i '/^\[global\]/a\    strict allocate = no' "$TPL"
    # 实测结论（重要，别再改反）：
    #   OPL 在这台机器上必须保持 oplocks = yes！
    #   曾把 oplocks / level2 oplocks 改为 no，结果「能刷到游戏列表，但所有游戏都进不去」。
    sed -i '/^\[global\]/a\    oplocks = yes' "$TPL"
    sed -i '/^\[global\]/a\    level2 oplocks = yes' "$TPL"
    sed -i '/^\[global\]/a\    strict locking = no' "$TPL"
    sed -i '/^\[global\]/a\    large readwrite = yes' "$TPL"
    sed -i '/^\[global\]/a\    kernel oplocks = no' "$TPL"
    sed -i '/^\[global\]/a\    ea support = no' "$TPL"
    sed -i '/^\[global\]/a\    store dos attributes = no' "$TPL"
    sed -i '/^\[global\]/a\    unix extensions = no' "$TPL"
fi

# 9) samba 启动顺序从 60 提前到 40（仅 samba36 兜底后端用）
if [ -f /etc/init.d/samba ]; then
    sed -i 's/^START=60/START=40/' /etc/init.d/samba
fi

# 10) 禁用对 SMB 无用的启动项
/etc/init.d/cron disable 2>/dev/null || true
/etc/init.d/turboacc disable 2>/dev/null || true

# 11) 启用 ttyd 并设为开机启动
/etc/init.d/ttyd enable 2>/dev/null
/etc/init.d/ttyd restart 2>/dev/null

# 12) 默认 Material 主题
uci -q set luci.main.mediaurlbase='/luci-static/material' 2>/dev/null
uci -q commit luci 2>/dev/null

# 13) 开机自动修复目录 + 兜底挂载 + 同步 ps2 共享 + 拉起当前后端
cat > /etc/rc.local <<'RCEOF'
#!/bin/sh
# WPR003N V16: 每次开机兜底：samba 运行目录、U 盘挂载、ps2 共享、SMB 后端

# samba36 运行目录（procd 启动 nmbd 必需）+ ksmbd 配置生成目录
mkdir -p /var/run/samba /var/lib/samba /var/etc/ksmbd

# 若开机前已插 U 盘且尚未挂载，这里兜底挂载
if [ -b /dev/sda1 ] && ! grep -q ' /mnt/sda1 ' /proc/mounts; then
    mkdir -p /mnt/sda1
    mount -o rw /dev/sda1 /mnt/sda1 2>/dev/null
fi

# 只有 U 盘真的挂载成功，才保证 ps2 共享存在（幂等）。
# 挂载失败就保持无共享——宁可共享不出现，也不能让共享指向 flash 空目录
if grep -q ' /mnt/sda1 ' /proc/mounts; then
    # 两套 uci 配置都已同步则跳过，避免每次开机无谓重启 SMB 服务
    if ! uci -q get ksmbd.ps2.path >/dev/null 2>&1 || ! uci -q get samba.ps2.path >/dev/null 2>&1; then
        /usr/sbin/wpr003n-smb-share add
    fi
else
    if uci -q get ksmbd.ps2.path >/dev/null 2>&1 || uci -q get samba.ps2.path >/dev/null 2>&1; then
        /usr/sbin/wpr003n-smb-share remove
    fi
fi

# 当前后端若还没跑起来则拉起（首次开机 S98ksmbd 还不在本次 rcS 列表里，必须这里启动）
/etc/init.d/ksmbd running >/dev/null 2>&1 || /etc/init.d/samba running >/dev/null 2>&1 || /usr/sbin/wpr003n-smb-apply

exit 0
RCEOF
chmod +x /etc/rc.local

# 14) 只设置开机启动项（不在这里启动：S10boot 阶段 lan 还没起来；由 rc.local 在 S95 拉起）
/usr/sbin/wpr003n-smb-apply --no-start >/dev/null 2>&1

exit 0
EOF

# ============================================================
# 6) hotplug 脚本：U 盘插拔时自动挂载/卸载 + 动态增删 ps2 共享
# ============================================================
cat > files/etc/hotplug.d/block/20-wpr003n-smb <<'HOTP'
#!/bin/sh
# WPR003N V16: USB 磁盘插拔自动挂载/卸载，并动态增删 ps2 共享（ksmbd + samba 双后端同步）
# 设备名优先取 DEVNAME，其次 DEVICENAME，最后从 DEVPATH 兜底提取
DEV="$DEVNAME"
[ -n "$DEV" ] || DEV="$DEVICENAME"
[ -n "$DEV" ] || DEV="$(basename "$DEVPATH" 2>/dev/null)"

# 只处理第一个分区（sda1 / sdb1 / sdc1 ...），不处理整盘（sda）
case "$DEV" in
    sd[a-z]1) ;;
    *) exit 0 ;;
esac

MNT=/mnt/sda1

case "$ACTION" in
    add)
        mkdir -p /var/run/samba /var/lib/samba /var/etc/ksmbd "$MNT"

        # 等设备节点就绪（热插拔时 /dev/sdX1 可能还没生成）
        i=0
        while [ ! -b "/dev/$DEV" ] && [ $i -lt 5 ]; do
            i=$((i+1))
            sleep 1
        done

        # 若挂载点残留旧挂载（陈旧/stale），先懒卸载，避免 resource busy
        if grep -q " $MNT " /proc/mounts; then
            umount -l "$MNT" 2>/dev/null
            sleep 1
        fi

        # exFAT 优先显式指定类型，失败再自动探测（兼容 vfat / ext4）
        # 三层回退：exFAT 显式 → 自动探测+umask(vfat/exfat) → 纯 rw(ext4 等原生 fs)。
        # 注意 umask=000 只对 FAT 系有效，ext4 遇到未知选项会拒绝挂载，所以必须有纯 rw 兜底。
        mount -t exfat -o rw,umask=000 "/dev/$DEV" "$MNT" 2>/dev/null || \
            mount -o rw,umask=000 "/dev/$DEV" "$MNT" 2>/dev/null || \
            mount -o rw "/dev/$DEV" "$MNT" 2>/dev/null

        # 只有确实挂上了才加共享，避免产生空共享
        if grep -q " $MNT " /proc/mounts; then
            # 固定符号链接：sda1/sdb1 由内核分配、不可强改，
            # 但 /dev/usbdisk 永远指向当前挂载的 USB 分区，脚本/命令可稳定引用
            ln -sf "/dev/$DEV" /dev/usbdisk
            /usr/sbin/wpr003n-smb-share add
            logger -t wpr003n "USB $DEV -> $MNT mounted, ps2 share enabled"
        else
            # 挂载失败时把"U盘实际格式"和"内核支持的格式"打进日志，方便一眼看出
            # 是缺内核模块（如没装 kmod-fs-ext4）还是挂载选项错误
            logger -t wpr003n "USB $DEV mount FAILED, fstype=$(blkid -s TYPE -o value /dev/$DEV 2>/dev/null), supported=$(tr '\n' ' ' < /proc/filesystems)"
        fi
        ;;
    remove)
        # 拔掉 U 盘时删除共享，并懒卸载释放挂载点
        /usr/sbin/wpr003n-smb-share remove
        umount -l "$MNT" 2>/dev/null
        rm -f /dev/usbdisk
        logger -t wpr003n "USB $DEV removed, ps2 share disabled"
        ;;
esac
HOTP

chmod +x files/usr/sbin/wpr003n-smb-apply files/usr/sbin/wpr003n-smb-share \
         files/etc/uci-defaults/99-wpr003n-smb files/etc/hotplug.d/block/20-wpr003n-smb

echo "== diy-part1: V16 准备完成（ksmbd SMB1/2/3 + samba36 兜底 + 动态共享 + 后端切换页）=="

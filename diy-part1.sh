#!/bin/bash
#
# diy-part1.sh —— WPR003N V16（noame19/immortalwrt openwrt-18.06-k5.4）
#
# 本脚本在「更新/安装 feeds 之前」运行：
#   1) 从 openwrt-19.07 引入 ttyd 本体（18.06 feed 没有 ttyd）
#   2) 注入 rootfs 文件：
#        - /usr/sbin/wpr003n-smb-apply    SMB 后端切换（ksmbd <-> samba36）
#        - /usr/sbin/wpr003n-smb-share    ps2 共享同步（同时写 ksmbd 与 samba 两套 uci，幂等）
#        - /usr/sbin/wpr003n-usb          USB 挂载/卸载 + 增删共享（热插拔/开机助手共用，带锁）
#        - /usr/sbin/wpr003n-smb-boot     SMB 快速启动助手（LAN 就绪即拉起后端，不阻塞 rcS）
#        - /etc/init.d/wpr003n-smb        S10 启动快速助手（替代 samba/ksmbd 自带 rc.d 链接）
#        - /usr/sbin/wpr003n-wan          双网口模式切换（默认双 LAN / 恢复 LAN+WAN）
#        - /etc/config/wpr003n            默认后端 samba36（ksmbd 可选）
#        - LuCI 页面：NAS -> SMB 服务（合并页）/ UDPBD 服务；系统 -> TTYD 终端 / 双网口模式
#        - uci-defaults / hotplug / rc.local
#
# V16 设计（2027-01 修订）：
#   - 默认 SMB 后端 = samba36（Samba 3.6.25，SMB1）——实测老版本 OPL 走 SMB1 只能连 samba36，
#     ksmbd 的 SMB1 兼容层对老 OPL 不友好（RiptOPL 选 SMBv2/v3 时 ksmbd 正常）
#   - ksmbd（内核态，SMB2.0/2.1/3.x）保留为可选后端：在 NAS -> SMB 服务 页面一键切换，
#     并能兼容 Windows 10/11 与 RiptOPL 的 SMBv2/v3 模式
#   - 两个 SMB 菜单合并为一个「SMB 服务」页面（后端切换 + 基础设置 + 共享目录）
#   - 首次开机把 WAN 口(eth1) 并入 LAN 网桥：两个网口都能直接接 PS2 / 电脑；
#     wan/wan6 接口与防火墙 wan 配置原样保留、仅禁用，以后可在「系统 -> 双网口模式」一键恢复
#   - TTYD 网页终端菜单自建 18.06 Lua CBI 页面（不再引入 19.07 的 JS 版 luci-app-ttyd）
#   - 启动加速：SMB 不再依赖 rcS 跑到 S40/S95；S10 后台助手等 LAN + U 盘，就绪即启动；
#     共享配置一致时不重启 SMB；禁用 wsdd2（启动 sleep 5）与开机 fstab 同步挂载
#   - ps2 共享同时写入 ksmbd 与 samba 两套 uci 配置，热插拔/开机逻辑与 V15 一致
#

set -e

echo "== diy-part1: WPR003N V16 准备 =="

mkdir -p files/etc/uci-defaults files/etc/hotplug.d/block files/etc/config \
         files/usr/sbin files/usr/bin files/etc/init.d \
         files/usr/lib/lua/luci/controller files/usr/lib/lua/luci/model/cbi \
         files/usr/lib/lua/luci/view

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
# 1) 引入 ttyd 本体（18.06 feed 没有 ttyd，从 openwrt-19.07 packages 取）
#    注意：不再引入 19.07 的 luci-app-ttyd：
#      - 19.07 版是 JS 视图（htdocs/.../view/ttyd/*.js），18.06 的 Lua LuCI 无法渲染
#      - 它的 Makefile 写的是 include ../../luci.mk，复制到 package/ 后路径失效，
#        defconfig 会把整个包丢掉 —— 这就是之前 ttyd 能跑、菜单却没有的原因
#    网页终端菜单改为在 files/ 里自建 18.06 Lua CBI 页面，见下面 1b
# ============================================================
echo "== 引入 ttyd 本体（openwrt-19.07 packages）=="

IMPORT_DIR="package/ttyd-import"
mkdir -p "$IMPORT_DIR"

#  shallow clone 19.07 packages 到 /tmp，只复制 ttyd 及其依赖
#  支持 GH_PROXY 镜像前缀，失败自动 fallback 到 ghproxy，/tmp 已有完整缓存则跳过 clone
PKG_DIR="/tmp/openwrt-pkg-1907"
PKG_URL="https://github.com/openwrt/packages.git"
[ -n "$GH_PROXY" ] && PKG_URL="${GH_PROXY}${PKG_URL}"

need_clone=0
[ -d "$PKG_DIR/utils/ttyd" ] || need_clone=1
[ -d "$PKG_DIR/libs/libwebsockets" ] || need_clone=1
[ -d "$PKG_DIR/libs/libuv" ] || need_clone=1

if [ "$need_clone" = "1" ]; then
    echo "  本地缓存不完整，重新 clone openwrt-19.07 packages ..."
    rm -rf "$PKG_DIR"

    clone_pkg() {
        git clone --depth 1 -b openwrt-19.07 "$PKG_URL" "$PKG_DIR"
    }
    clone_pkg_fallback() {
        echo "  GitHub 直连失败，尝试 ghproxy 镜像 ..."
        git clone --depth 1 -b openwrt-19.07 "https://mirror.ghproxy.com/https://github.com/openwrt/packages.git" "$PKG_DIR"
    }

    if ! clone_pkg; then
        if ! clone_pkg_fallback; then
            echo ""
            echo "  错误：无法 clone openwrt-19.07 packages。"
            echo "  当前网络无法稳定访问 GitHub，请尝试以下任一方法："
            echo "    1) Windows 开启代理并打开'允许局域网连接/Allow LAN'，然后重跑脚本。"
            echo "    2) 手动 clone 到 /tmp 后重跑："
            echo "         rm -rf /tmp/openwrt-pkg-1907"
            echo "         git clone --depth 1 -b openwrt-19.07 https://mirror.ghproxy.com/https://github.com/openwrt/packages.git /tmp/openwrt-pkg-1907"
            echo "    3) 设置 GH_PROXY 环境变量："
            echo "         export GH_PROXY=https://mirror.ghproxy.com/"
            echo "         sudo bash build-locally.sh"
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

# ttyd 1.5.2 的 Makefile 里写着 PKG_BUILD_DEPENDS:=vim/host，只为了拿 host 版 xxd 生成 html.h。
# 但 18.06 feed 的 vim 包 include 了 host-build.mk 却没有 $(eval $(call HostBuild))，
# 一旦被这个依赖触发就会报：No rule to make target 'host-compile'。
# 直接去掉该依赖，改为在构建机上安装 xxd（Ubuntu: apt install xxd），ttyd 的 CMake 会用 PATH 里的 xxd。
sed -i '/^PKG_BUILD_DEPENDS:=vim\/host/d' "$IMPORT_DIR/ttyd/Makefile"
if grep -q 'vim/host' "$IMPORT_DIR/ttyd/Makefile"; then
    echo "  警告：未能从 ttyd/Makefile 移除 vim/host 依赖，请检查该文件"
fi

# 清理临时 clone（节省 /tmp 空间；若网络不稳，可注释掉这行保留缓存）
rm -rf "$PKG_DIR"

echo "== diy-part1: 已引入 ttyd 本体到 $IMPORT_DIR =="

# ============================================================
# 1b) 网页终端 LuCI 菜单（系统 -> TTYD 终端）：自建 18.06 Lua CBI
#     替代 19.07 的 luci-app-ttyd（其 JS 视图在 18.06 无法运行）
# ============================================================
cat > files/usr/lib/lua/luci/controller/ttyd.lua <<'TTYDCTRL'
module("luci.controller.ttyd", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/ttyd") then
		return
	end

	entry({"admin", "system", "ttyd"}, firstchild(), _("TTYD 终端"), 65).dependent = false
	entry({"admin", "system", "ttyd", "term"}, template("wpr003n_ttyd_term"), _("终端"), 1).leaf = true
	entry({"admin", "system", "ttyd", "config"}, cbi("wpr003n_ttyd"), _("设置"), 2).leaf = true
end
TTYDCTRL

cat > files/usr/lib/lua/luci/model/cbi/wpr003n_ttyd.lua <<'TTYDCFG'
local m = Map("ttyd", translate("TTYD 终端"),
	translate("网页命令行终端（ttyd）。默认只监听 LAN 网桥，用 root 与路由器管理密码登录。"))

local s = m:section(TypedSection, "ttyd", translate("终端设置"))
s.anonymous = true
s.addremove = false

local e = s:option(Flag, "enable", translate("启用"),
	translate("关闭后立即停止 ttyd，菜单仍保留"))
e.default = "1"
e.rmempty = false

local p = s:option(Value, "port", translate("端口"),
	translate("默认 7681；不要设为 0（随机端口无法在页面内嵌显示）"))
p.datatype = "port"
p.default = "7681"
p.rmempty = false

local i = s:option(ListValue, "interface", translate("监听接口"),
	translate("@lan = 仅局域网网桥；lo = 仅本机（外部无法访问）"))
i:value("@lan", "LAN（br-lan，推荐）")
i:value("lo", "仅本机（lo）")
i.default = "@lan"
i.rmempty = false

local c = s:option(Value, "credential", translate("登录凭据"),
	translate("可留空；格式 用户名:密码。留空时直接打开终端界面，由系统 root 密码登录。"))
c.placeholder = "username:password"
c.rmempty = true

local cmd = s:option(Value, "command", translate("启动命令"),
	translate("默认 /bin/login（要求输入账号密码）；改成 /bin/sh 可免登录直接进 shell（不安全，仅调试用）。"))
cmd.default = "/bin/login"
cmd.rmempty = true

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>保存后自动重启 ttyd；在左侧「终端」页即可直接操作路由器命令行（也可新窗口打开 http://路由器IP:端口）。</em>"
end

function m.on_after_commit(self)
	luci.sys.call("/etc/init.d/ttyd restart >/dev/null 2>&1")
end

return m
TTYDCFG

cat > files/usr/lib/lua/luci/view/wpr003n_ttyd_term.htm <<'TTYDTERM'
<%+header%>
<%
	local uci = require("luci.model.uci").cursor()
	local enabled = uci:get("ttyd", "ttyd", "enable")
	local port = uci:get("ttyd", "ttyd", "port") or "7681"
	local host = luci.http.getenv("SERVER_ADDR")
	if not host or host == "" then
		host = luci.http.getenv("HTTP_HOST") or ""
		host = host:gsub(":%d+$", "")
	end
	if not host:match("^[%w%.%-]+$") then
		host = "192.168.1.1"
	end
	if not tostring(port):match("^%d+$") then
		port = "7681"
	end
%>
<h2><%=translate("TTYD 终端")%></h2>
<% if enabled == "0" then %>
	<div class="alert-message warning"><%=translate("ttyd 已停用：请先到「设置」页启用并保存。")%></div>
<% elseif tonumber(port) == 0 then %>
	<div class="alert-message warning"><%=translate("当前端口为随机（0），无法内嵌显示，请到「设置」页改成固定端口（如 7681）。")%></div>
<% else %>
	<p><%=translate("下方为路由器命令行终端（ttyd）。登录用户名 root，密码为路由器管理密码。")%></p>
	<iframe src="http://<%=host%>:<%=port%>/" style="width:100%; height:70vh; min-height:480px; border:1px solid #ccc; border-radius:3px;"></iframe>
	<p><%=translate("若页面空白或被浏览器拦截，可")%> <a href="http://<%=host%>:<%=port%>/" target="_blank"><%=translate("在新窗口打开终端")%></a>。</p>
<% end %>
<%+footer%>
TTYDTERM

# ============================================================
# 1c) 双网口模式切换脚本 /usr/sbin/wpr003n-wan + LuCI 页面（系统 -> 双网口模式）
#     默认 dual：eth0 + eth1 都进 br-lan，两个网口都当 LAN；
#     切回 wan ：eth1 从 br-lan 拿出，恢复为独立 WAN（DHCP 客户端）。
#     wan/wan6 接口与防火墙 wan 区域从不清除，只给 wan/wan6 加 auto=0 禁止自动拉起，随时可来回切。
# ============================================================
cat > files/usr/sbin/wpr003n-wan <<'WANEOF'
#!/bin/sh
# WPR003N V16: 双网口模式切换
#   wpr003n-wan status   查看当前模式
#   wpr003n-wan dual     双 LAN（默认）：eth0 + eth1 都并入 br-lan，wan 接口禁用但保留配置
#   wpr003n-wan wan      LAN + WAN：eth0 当 LAN，eth1 恢复为独立 WAN（DHCP 客户端）
# 切换后自动在后台重载网络/防火墙（约 2 秒，LAN IP 192.168.1.1 不变）

MODE="${1:-status}"

has_eth1() {
	for w in $1; do
		[ "$w" = "eth1" ] && return 0
	done
	return 1
}

strip_eth1() {
	out=""
	for w in $1; do
		[ "$w" = "eth1" ] || out="${out:+$out }$w"
	done
	[ -n "$out" ] || out="eth0"
	echo "$out"
}

reload_net() {
	(
		sleep 2
		# 整段 restart（不是 reload）：先把 br-lan / wan 全部停掉释放 eth1，再按新配置启动，
		# 避免 eth1 还挂在网桥上时又被 wan 抢占的时序问题
		/etc/init.d/network restart >/dev/null 2>&1
		/etc/init.d/firewall reload >/dev/null 2>&1
	) >/dev/null 2>&1 &
}

case "$MODE" in
	dual)
		LAN_IF="$(uci -q get network.lan.ifname)"
		LAN_IF="${LAN_IF:-eth0}"
		if ! has_eth1 "$LAN_IF"; then
			uci -q set network.lan.ifname="$LAN_IF eth1"
		fi
		# 保留 wan 配置，只设 auto=0（netifd 认的自动启动开关）禁止其拉起；
		# 防火墙 wan 区域/规则、dhcp.wan 全部原样留着，以后切回 WAN 直接复用
		if uci -q get network.wan >/dev/null 2>&1; then
			uci -q set network.wan.auto='0'
		fi
		if uci -q get network.wan6 >/dev/null 2>&1; then
			uci -q set network.wan6.auto='0'
		fi
		uci -q commit network
		reload_net
		;;
	wan)
		LAN_IF="$(uci -q get network.lan.ifname)"
		uci -q set network.lan.ifname="$(strip_eth1 "$LAN_IF")"
		if ! uci -q get network.wan >/dev/null 2>&1; then
			uci -q set network.wan=interface
			uci -q set network.wan.ifname='eth1'
			uci -q set network.wan.proto='dhcp'
		fi
		uci -q delete network.wan.auto
		if ! uci -q get network.wan6 >/dev/null 2>&1; then
			uci -q set network.wan6=interface
			uci -q set network.wan6.ifname='@wan'
			uci -q set network.wan6.proto='dhcpv6'
		fi
		uci -q delete network.wan6.auto
		uci -q commit network
		reload_net
		;;
	status)
		LAN_IF="$(uci -q get network.lan.ifname)"
		if has_eth1 "$LAN_IF"; then
			echo "dual"
		else
			echo "wan"
		fi
		;;
	*)
		echo "用法: $0 [status|dual|wan]" >&2
		exit 1
		;;
esac
exit 0
WANEOF

cat > files/usr/lib/lua/luci/model/cbi/wpr003n_wan.lua <<'WANCBI'
local uci = require("luci.model.uci").cursor()

local m = Map("wpr003n", translate("双网口模式"),
	translate("WPR003N 有 eth0（原 LAN）和 eth1（原 WAN）两个网口。默认两个都当 LAN；需要外网时把 eth1 切回 WAN（DHCP 客户端）。"))

local s = m:section(NamedSection, "smb", "smb", translate("eth1（原 WAN 口）用途"))
s.addremove = false

local o = s:option(ListValue, "_wanmode", translate("网络模式"))
o:value("dual", translate("双 LAN（默认）：eth0 + eth1 都接入 br-lan，两个网口都能接 PS2 / 电脑"))
o:value("wan", translate("LAN + WAN：eth0 当 LAN，eth1 当 WAN（DHCP 客户端，接光猫 / 上级路由）"))
o.rmempty = false

function o.cfgvalue(self, section)
	local lan = uci:get("network", "lan", "ifname") or ""
	for w in lan:gmatch("%S+") do
		if w == "eth1" then
			return "dual"
		end
	end
	return "wan"
end

function o.write(self, section, value)
	luci.sys.call("/usr/sbin/wpr003n-wan " .. value .. " >/dev/null 2>&1")
	return true
end

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>切换后网络会重启（约 2 秒），LAN 地址仍为 192.168.1.1。原 wan/wan6 接口与防火墙 wan 区域一直保留，双 LAN 模式下只是 auto=0 不自动启动，随时可切回；命令行可用 wpr003n-wan wan / dual / status。</em>"
end

return m
WANCBI

# ============================================================
# 2) SMB 后端切换脚本 /usr/sbin/wpr003n-smb-apply
#    445 端口同一时间只能有一个服务监听：samba36（默认，SMB1 兼容 OPL）或 ksmbd（SMB2/3）
# ============================================================
cat > files/usr/sbin/wpr003n-smb-apply <<'APPLYEOF'
#!/bin/sh
# WPR003N V16: SMB 服务后端切换（445 端口同一时间只能由一个服务监听）
#   samba36 : Samba 3.6.25，SMB1（老 OPL 实测可连，默认，推荐）
#   ksmbd   : 内核态 ksmbd，SMB2.0/SMB2.1/SMB3.x（Windows 10/11、RiptOPL SMBv2/v3）
#
# 用法:
#   wpr003n-smb-apply                 # 读取 uci wpr003n.smb.backend 并切换
#   wpr003n-smb-apply samba36         # 切到 samba36（同时写入 uci）
#   wpr003n-smb-apply ksmbd           # 切到 ksmbd（同时写入 uci）
#   wpr003n-smb-apply --no-start      # 只设置开机项、不启动（首次开机 uci-defaults 用）
#   以上参数可任意顺序组合，例如：wpr003n-smb-apply samba36 --no-start

NO_START=0
BACKEND_ARG=""
for a in "$@"; do
    case "$a" in
        --no-start) NO_START=1 ;;
        ksmbd|samba36) BACKEND_ARG="$a" ;;
        *)
            echo "用法: $0 [ksmbd|samba36] [--no-start]" >&2
            exit 1
            ;;
    esac
done

if [ -n "$BACKEND_ARG" ]; then
    uci -q set wpr003n.smb=smb
    uci -q set wpr003n.smb.backend="$BACKEND_ARG"
    uci -q commit wpr003n
    BACKEND="$BACKEND_ARG"
else
    BACKEND=$(uci -q get wpr003n.smb.backend)
fi
case "$BACKEND" in
    ksmbd)   BACKEND=ksmbd ;;
    *)       BACKEND=samba36 ;;
esac

# 先停掉正在运行的 SMB 服务，把 445 端口让出来（没运行的不用停，省时间）
[ -x /etc/init.d/ksmbd ] && /etc/init.d/ksmbd running >/dev/null 2>&1 && /etc/init.d/ksmbd stop >/dev/null 2>&1
[ -x /etc/init.d/samba ] && /etc/init.d/samba running >/dev/null 2>&1 && /etc/init.d/samba stop >/dev/null 2>&1

# 开机统一由 /etc/init.d/wpr003n-smb（S10，后台等 LAN 就绪后拉起生效后端）负责：
# 清掉 samba/ksmbd 自带的 rc.d 链接，避免开机被启动两次（重复启动会重启进程、多花 1~3 秒）
rm -f /etc/rc.d/S??samba /etc/rc.d/K??samba /etc/rc.d/S??ksmbd /etc/rc.d/K??ksmbd
[ -x /etc/init.d/wpr003n-smb ] && /etc/init.d/wpr003n-smb enable >/dev/null 2>&1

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
#    同时维护 samba（默认后端）与 ksmbd（SMB2/3 可选后端）的 uci 共享配置
# ============================================================
cat > files/usr/sbin/wpr003n-smb-share <<'SHAREEOF'
#!/bin/sh
# WPR003N V16: 同步 ps2 共享到两套 SMB 后端的 uci 配置，并重启当前生效的后端
# 用法: wpr003n-smb-share add|remove|sync
#   add    : 写 ps2 共享（只有 U 盘真正挂载成功才允许调用）
#   remove : 删除 ps2 共享（U 盘拔出 / 未挂载）
#   sync   : 以 ksmbd 的 share 配置为准，镜像到 samba（LuCI 页面保存后调用）

MNT=/mnt/sda1

# 某后端配置是否真的变了（只有变了才 commit + 重启，避免启动关键路径上无谓重启 SMB）
SAMBA_CHANGED=0
KSMBD_CHANGED=0

# 仅在值不同时写 uci；返回 0 表示有改动
setv() {
    [ "$(uci -q get "$1")" = "$2" ] && return 1
    uci -q set "$1=$2"
    return 0
}

write_share() {
    SAMBA_CHANGED=0
    KSMBD_CHANGED=0

    # --- samba36（默认后端，SMB1，老 OPL 兼容）---
    ch=0
    [ "$(uci -q get samba.ps2)" = "sambashare" ] || { uci -q set samba.ps2=sambashare; ch=1; }
    setv samba.ps2.name ps2 && ch=1
    setv samba.ps2.path "$MNT" && ch=1
    setv samba.ps2.read_only no && ch=1
    setv samba.ps2.guest_ok yes && ch=1
    setv samba.ps2.create_mask 0777 && ch=1
    setv samba.ps2.dir_mask 0777 && ch=1
    if [ "$ch" = "1" ]; then
        uci -q commit samba
        SAMBA_CHANGED=1
    fi

    # --- ksmbd（可选后端，SMB2/3）---
    # force_root=1 -> init 脚本生成 "force user = root" / "force group = root"
    # 与 V15 的 samba "force user = root" 同理：匿名访客只改文件操作身份，OPL 才能保存设置
    ch=0
    [ "$(uci -q get ksmbd.ps2)" = "share" ] || { uci -q set ksmbd.ps2=share; ch=1; }
    setv ksmbd.ps2.name ps2 && ch=1
    setv ksmbd.ps2.path "$MNT" && ch=1
    setv ksmbd.ps2.browseable yes && ch=1
    setv ksmbd.ps2.read_only no && ch=1
    setv ksmbd.ps2.guest_ok yes && ch=1
    setv ksmbd.ps2.force_root 1 && ch=1
    setv ksmbd.ps2.create_mask 0777 && ch=1
    setv ksmbd.ps2.dir_mask 0777 && ch=1
    if [ "$ch" = "1" ]; then
        uci -q commit ksmbd
        KSMBD_CHANGED=1
    fi
}

remove_share() {
    SAMBA_CHANGED=0
    KSMBD_CHANGED=0
    if [ "$(uci -q get samba.ps2)" = "sambashare" ]; then
        uci -q delete samba.ps2
        uci -q commit samba
        SAMBA_CHANGED=1
    fi
    if [ "$(uci -q get ksmbd.ps2)" = "share" ]; then
        uci -q delete ksmbd.ps2
        uci -q commit ksmbd
        KSMBD_CHANGED=1
    fi
}

norm_yn() {
    case "$1" in
        1|yes|true|on)  echo yes ;;
        0|no|false|off) echo no ;;
        *)              echo "$2" ;;
    esac
}

# 把 ksmbd.<sec>=share 的共享目录镜像到 samba.<sec>=sambashare，
# 并把工作组/描述同步到 samba 全局段（「SMB 服务」页面编辑的就是 ksmbd 这套 uci）
sync_from_ksmbd() {
    local sec name path ro guest cm dm wg desc

    for sec in $(uci -q show samba 2>/dev/null | sed -n 's/^samba\.\([^.=]*\)=sambashare$/\1/p'); do
        uci -q delete "samba.$sec"
    done

    for sec in $(uci -q show ksmbd 2>/dev/null | sed -n 's/^ksmbd\.\([^.=]*\)=share$/\1/p'); do
        name=$(uci -q get "ksmbd.$sec.name")
        path=$(uci -q get "ksmbd.$sec.path")
        [ -n "$name" ] && [ -n "$path" ] || continue
        ro=$(norm_yn "$(uci -q get "ksmbd.$sec.read_only")" no)
        guest=$(norm_yn "$(uci -q get "ksmbd.$sec.guest_ok")" yes)
        cm=$(uci -q get "ksmbd.$sec.create_mask"); [ -n "$cm" ] || cm=0777
        dm=$(uci -q get "ksmbd.$sec.dir_mask");   [ -n "$dm" ] || dm=0777
        uci -q set "samba.$sec=sambashare"
        uci -q set "samba.$sec.name=$name"
        uci -q set "samba.$sec.path=$path"
        uci -q set "samba.$sec.read_only=$ro"
        uci -q set "samba.$sec.guest_ok=$guest"
        uci -q set "samba.$sec.create_mask=$cm"
        uci -q set "samba.$sec.dir_mask=$dm"
    done

    wg=$(uci -q get ksmbd.@globals[0].workgroup)
    desc=$(uci -q get ksmbd.@globals[0].description)
    [ -n "$wg" ]   && uci -q set "samba.@samba[0].workgroup=$wg"
    [ -n "$desc" ] && uci -q set "samba.@samba[0].description=$desc"

    uci -q commit samba
}

restart_active() {
    backend=$(uci -q get wpr003n.smb.backend)
    case "$backend" in
        ksmbd) svc=ksmbd; changed="$KSMBD_CHANGED" ;;
        *)     svc=samba;  changed="$SAMBA_CHANGED" ;;
    esac
    if ! /etc/init.d/$svc running >/dev/null 2>&1; then
        # 没运行就拉起（首次开机 / 服务异常退出）
        /etc/init.d/$svc start >/dev/null 2>&1
    elif [ "$changed" = "1" ]; then
        # 只有生效后端的共享配置真的变了才重启；配置没变（如开机时 U 盘到位、
        # uci 里 ps2 共享本来就在）则完全不动服务，避免启动关键路径白等重启
        /etc/init.d/$svc restart >/dev/null 2>&1
    fi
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
    sync)
        sync_from_ksmbd
        ;;
    *)
        echo "用法: $0 add|remove|sync" >&2
        exit 1
        ;;
esac
exit 0
SHAREEOF

# ============================================================
# 3b) 开机加速：USB 挂载助手 + SMB 快速启动（不再等 rcS 跑到 S95）
#   - /usr/sbin/wpr003n-usb      挂载/卸载 + 增删共享（热插拔与开机助手共用，互斥锁 + 幂等）
#   - /usr/sbin/wpr003n-smb-boot 后台等 LAN / 等 U 盘，LAN 一就绪就拉起 samba36/ksmbd
#   - /etc/init.d/wpr003n-smb    START=10，只把上面助手丢到后台，不阻塞 rcS
#   - 诊断：cat /tmp/wpr003n-boot.log（uptime 秒 + 事件），logread -e wpr003n
# ============================================================
cat > files/usr/sbin/wpr003n-usb <<'USBEOF'
#!/bin/sh
# WPR003N V16: USB 数据分区挂载/卸载（热插拔与开机助手共用，带互斥锁）
# 用法: wpr003n-usb up <sdX1> | down <sdX1>

MNT=/mnt/sda1
LOCK=/var/lock/wpr003n-usb.lock

if sleep 0.05 2>/dev/null; then
    nap() { sleep 0.2; }
else
    nap() { sleep 1; }
fi

ulog() {
    read UP _ < /proc/uptime 2>/dev/null
    echo "$UP usb: $*" >> /tmp/wpr003n-boot.log 2>/dev/null
    logger -t wpr003n "USB $*"
}

lock() {
    mkdir -p /var/lock
    i=0
    while ! mkdir "$LOCK" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -gt 150 ]; then
            rm -rf "$LOCK"
        fi
        nap
    done
    trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM HUP
}

DEV="$2"
DEV="${DEV#/dev/}"

case "$1" in
up)
    case "$DEV" in
        sd[a-z]1) ;;
        *) exit 0 ;;
    esac
    lock
    mkdir -p /var/run/samba /var/lib/samba /var/etc/ksmbd "$MNT"

    # 等设备节点就绪（最多约 3 秒）
    i=0
    while [ ! -b "/dev/$DEV" ] && [ "$i" -lt 15 ]; do
        i=$((i + 1)); nap
    done
    [ -b "/dev/$DEV" ] || { ulog "$DEV node missing"; exit 1; }

    # 挂载点当前挂的是谁：同一设备直接复用（避免重复挂载耗时）；别的设备先懒卸载
    cur=""
    while read -r d m _; do
        [ "$m" = "$MNT" ] && { cur="$d"; break; }
    done < /proc/mounts
    if [ -n "$cur" ] && [ "$cur" != "/dev/$DEV" ]; then
        umount -l "$MNT" 2>/dev/null
        nap
        cur=""
    fi

    if [ -z "$cur" ]; then
        # exFAT 优先显式指定类型，失败再自动探测（兼容 vfat / ext4）
        # 三层回退：exFAT 显式 → 自动探测+umask(vfat/exfat) → 纯 rw(ext4 等原生 fs)
        mount -t exfat -o rw,umask=000 "/dev/$DEV" "$MNT" 2>/dev/null || \
            mount -o rw,umask=000 "/dev/$DEV" "$MNT" 2>/dev/null || \
            mount -o rw "/dev/$DEV" "$MNT" 2>/dev/null
    fi

    if grep -q " $MNT " /proc/mounts; then
        # 固定符号链接：/dev/usbdisk 永远指向当前挂载的 USB 分区
        ln -sf "/dev/$DEV" /dev/usbdisk
        # 共享配置幂等写入：已一致时不写 flash、不重启 SMB（省 1~3 秒关键延时）
        /usr/sbin/wpr003n-smb-share add >/dev/null 2>&1
        ulog "$DEV -> $MNT mounted, ps2 share enabled"
        exit 0
    else
        ulog "$DEV mount FAILED, fstype=$(blkid -s TYPE -o value "/dev/$DEV" 2>/dev/null), supported=$(tr '\n' ' ' < /proc/filesystems)"
        exit 1
    fi
    ;;
down)
    lock
    /usr/sbin/wpr003n-smb-share remove >/dev/null 2>&1
    if grep -q " $MNT " /proc/mounts; then
        umount -l "$MNT" 2>/dev/null
    fi
    rm -f /dev/usbdisk
    ulog "${DEV:-usb} removed, ps2 share disabled"
    ;;
*)
    echo "用法: $0 up|down <sdX1>" >&2
    exit 1
    ;;
esac
exit 0
USBEOF

cat > files/usr/sbin/wpr003n-smb-boot <<'SMBBOOTEOF'
#!/bin/sh
# WPR003N V16: SMB 快速启动助手（/etc/init.d/wpr003n-smb 在 S10 后台拉起）
# 不等 rcS 跑到 S95：LAN 一旦拿到 IP 就拉起 samba36/ksmbd；U 盘尽早挂载、共享尽早生效
# 诊断：cat /tmp/wpr003n-boot.log（uptime 秒 + 事件）

LOG=/tmp/wpr003n-boot.log
MNT=/mnt/sda1

if sleep 0.05 2>/dev/null; then
    NAP=0.2
else
    NAP=1
fi
nap() { sleep "$NAP"; }

blog() {
    read UP _ < /proc/uptime 2>/dev/null
    echo "$UP smb-boot: $*" >> "$LOG" 2>/dev/null
}

lan_up() {
    # 与 samba/ksmbd init 的判定保持一致（network_is_up 走 ubus），拿不到时退回看 br-lan 有没有 IPv4
    if [ -f /lib/functions/network.sh ]; then
        ( . /lib/functions/network.sh; network_is_up lan ) >/dev/null 2>&1 && return 0
    fi
    /sbin/ifconfig br-lan 2>/dev/null | grep -Eq 'inet (addr:)?[0-9]'
}

find_usb() {
    for d in /dev/sda1 /dev/sdb1 /dev/sdc1 /dev/sdd1; do
        [ -b "$d" ] && { echo "${d#/dev/}"; return 0; }
    done
    return 1
}

try_usb() {
    grep -q " $MNT " /proc/mounts && return 0
    dev="$(find_usb)" || return 1
    [ -f "/tmp/.wpr003n-usb-tried-$dev" ] && return 1
    /usr/sbin/wpr003n-usb up "$dev" >/dev/null 2>&1
    if grep -q " $MNT " /proc/mounts; then
        return 0
    fi
    : > "/tmp/.wpr003n-usb-tried-$dev"
    return 1
}

mkdir -p /var/run/samba /var/lib/samba /var/etc/ksmbd /var/lock "$MNT"

# 开机只由本助手拉起 SMB 后端：清掉 samba/ksmbd 自带 rc.d 链接，避免 S40/S98 再启动一次（重复启动要重启进程）
rm -f /etc/rc.d/S??samba /etc/rc.d/K??samba /etc/rc.d/S??ksmbd /etc/rc.d/K??ksmbd 2>/dev/null

blog "start"

# 1) U 盘若已枚举，先挂上（与 rcS 并行，不等网络）
try_usb && blog "usb mounted early"

# 2) 等 br-lan 有 IPv4（samba/ksmbd 生成 interfaces= 需要 LAN 已就绪），最多约 10 秒
i=0
while [ "$i" -lt 50 ]; do
    lan_up && break
    try_usb && blog "usb mounted while waiting lan"
    i=$((i + 1)); nap
done
if lan_up; then blog "lan up"; else blog "lan NOT up after 10s"; fi

# 3) 拉起当前后端（默认 samba36）
backend="$(uci -q get wpr003n.smb.backend)"
case "$backend" in
    ksmbd) svc=ksmbd ;;
    *)     svc=samba ;;
esac
if [ -x "/etc/init.d/$svc" ]; then
    if /etc/init.d/$svc running >/dev/null 2>&1; then
        blog "$svc already running"
    else
        /etc/init.d/$svc start >/dev/null 2>&1
        blog "$svc start issued"
    fi
else
    blog "ERROR: /etc/init.d/$svc missing"
fi

# 4) 等 445 端口监听（只用于记录耗时，不阻塞任何流程）
i=0
while [ "$i" -lt 75 ]; do
    if grep -qi ':01BD ' /proc/net/tcp; then
        blog "$svc listening on 445"
        break
    fi
    try_usb && blog "usb mounted while waiting 445"
    i=$((i + 1)); nap
done
[ "$i" -ge 75 ] && blog "WARN: 445 not listening after 15s"

# 5) U 盘晚到：后台继续守候最多约 60 秒，出现就挂载+写共享（热插拔也会触发，锁保证幂等）
if ! grep -q " $MNT " /proc/mounts; then
    i=0
    while [ "$i" -lt 240 ]; do
        if try_usb; then
            blog "usb mounted in background"
            break
        fi
        i=$((i + 1)); nap
    done
fi

read UP _ < /proc/uptime 2>/dev/null
logger -t wpr003n "SMB boot helper done at ${UP}s ($svc)"
blog "done"
exit 0
SMBBOOTEOF

cat > files/etc/init.d/wpr003n-smb <<'SMBINITEOF'
#!/bin/sh /etc/rc.common
# WPR003N V16: SMB 快速启动（START=10，紧跟 boot，早于 S11 fstab / S20 network / S40 samba）
# 只把 /usr/sbin/wpr003n-smb-boot 丢到后台，立即返回，不阻塞 rcS
START=10
STOP=05

start() {
    mkdir -p /var/run/samba /var/lib/samba /var/etc/ksmbd /var/lock /mnt/sda1
    [ -x /usr/sbin/wpr003n-smb-boot ] && /usr/sbin/wpr003n-smb-boot >/dev/null 2>&1 &
    return 0
}

boot() { start "$@"; }

stop() { return 0; }
SMBINITEOF

# ============================================================
# 4) 默认 uci 配置 + LuCI 页面（NAS -> SMB 服务 / UDPBD 服务）
# ============================================================
cat > files/etc/config/wpr003n <<'WPRCFG'
config smb 'smb'
	option backend 'samba36'

config udpbd 'udpbd'
	option enabled '1'
	option autostart '1'
	option device 'auto'
WPRCFG

# --- 停用 luci-app-ksmbd 自带的「网络共享 (KSMB)」独立菜单 ---
# 它的基础设置与共享目录已合并进「SMB 服务」单页（wpr003n_smb.lua）
cat > files/usr/lib/lua/luci/controller/ksmbd.lua <<'KCTRL'
module("luci.controller.ksmbd", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/ksmbd") then
		return
	end
	-- 只保留 NAS 顶层菜单；「网络共享 (KSMB)」子菜单已合并进「SMB 服务」
	entry({"admin", "nas"}, firstchild(), "NAS", 44).dependent = false
end
KCTRL

cat > files/usr/lib/lua/luci/controller/wpr003n.lua <<'CTRLEOF'
module("luci.controller.wpr003n", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/wpr003n") then
		return
	end

	entry({"admin", "nas"}, firstchild(), _("NAS"), 44).dependent = false
	entry({"admin", "nas", "smb"}, cbi("wpr003n_smb"), _("SMB 服务"), 60).dependent = false
	entry({"admin", "nas", "udpbd"}, cbi("wpr003n_udpbd"), _("UDPBD 服务"), 61).dependent = false
	entry({"admin", "system", "wanmode"}, cbi("wpr003n_wan"), _("双网口模式"), 70).dependent = false
end
CTRLEOF

# --- SMB 服务：合并页（后端切换 + ksmbd 基础设置 + 共享目录）---
cat > files/usr/lib/lua/luci/model/cbi/wpr003n_smb.lua <<'CBIEOF'
local uci = require("luci.model.uci").cursor()

local m = Map("ksmbd", translate("SMB 服务"),
	translate("PS2 / PC 共享 U 盘（445 端口）。同一时间只运行一个后端：samba36 兼容老 OPL，ksmbd 支持 SMB2/3。"))

-- ---------- 基础设置 ----------
local s = m:section(TypedSection, "globals", translate("基础设置"))
s.anonymous = true
s.addremove = false

local b = s:option(ListValue, "_backend", translate("SMB 后端"))
b:value("samba36", translate("samba36（SMB1，兼容老 OPL，默认）"))
b:value("ksmbd", translate("ksmbd（SMB2 / SMB3，Windows、RiptOPL）"))
b.rmempty = false
function b.cfgvalue(self, section)
	return uci:get("wpr003n", "smb", "backend") or "samba36"
end
function b.write(self, section, value)
	uci:set("wpr003n", "smb", "backend", value)
	uci:commit("wpr003n")
	return true
end

local d = s:option(Value, "description", translate("描述"))
d.default = "WPR003N"

local w = s:option(Value, "workgroup", translate("工作组"))
w.default = "WORKGROUP"

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>切换后端后会自动停用另一个服务并重启；描述、工作组与下方共享目录会同时同步到 samba36 与 ksmbd。</em>"
end

-- ---------- 共享目录 ----------
s = m:section(TypedSection, "share", translate("共享目录"),
	translate("每个目录指向已挂载设备上的文件夹。"))
s.anonymous = true
s.addremove = true
s.template = "cbi/tblsection"

s:option(Value, "name", translate("Name"))
pth = s:option(Value, "path", translate("Path"))
if nixio.fs.access("/etc/config/fstab") then
	pth.titleref = luci.dispatcher.build_url("admin", "system", "fstab")
end

br = s:option(Flag, "browseable", translate("Browseable"))
br.rmempty = false
br.default = "yes"
br.enabled = "yes"
br.disabled = "no"

ro = s:option(Flag, "read_only", translate("Read-only"))
ro.rmempty = false
ro.enabled = "yes"
ro.disabled = "no"

fr = s:option(Flag, "force_root", translate("Force Root"))
fr.rmempty = false
fr.default = "1"
fr.enabled = "1"
fr.disabled = "0"

go = s:option(Flag, "guest_ok", translate("Allow guests"))
go.rmempty = false
go.enabled = "yes"
go.disabled = "no"
go.default = "yes"

io = s:option(Flag, "inherit_owner", translate("Inherit owner"))
hd = s:option(Flag, "hide_dot_files", translate("Hide dot files"))

cm = s:option(Value, "create_mask", translate("Create mask"), translate("Mask for new files"))
cm.rmempty = true
cm.size = 4
cm.default = "0666"

dm = s:option(Value, "dir_mask", translate("Directory mask"), translate("Mask for new directories"))
dm.rmempty = true
dm.size = 4
dm.default = "0777"

function m.on_after_commit(self)
	luci.sys.call("/usr/sbin/wpr003n-smb-share sync >/dev/null 2>&1; /usr/sbin/wpr003n-smb-apply >/dev/null 2>&1")
end

return m
CBIEOF

# ---------- UDPBD 服务：LuCI 页面（NAS -> UDPBD 服务）----------
cat > files/usr/lib/lua/luci/model/cbi/wpr003n_udpbd.lua <<'CBIEOF'
local m = Map("wpr003n", translate("UDPBD 服务"),
	translate("PS2 UDPBD 整盘共享（UDP 端口 48573）。RiptOPL 直接读取 U 盘或硬盘，速度比 SMB 更快。"))

local s = m:section(NamedSection, "udpbd", "udpbd", translate("UDPBD 设置"))
s.addremove = false

local e = s:option(Flag, "enabled", translate("启用 UDPBD 服务"),
	translate("关闭后立即停止 udpbd-server，开机也不运行"))
e.default = "1"
e.rmempty = false

local a = s:option(Flag, "autostart", translate("开机自启动"),
	translate("随系统启动自动运行"))
a.default = "1"
a.rmempty = false

local d = s:option(Value, "device", translate("共享设备"),
	translate("auto = 自动选第一块整盘；也可手填 /dev/sdb（必须是整盘，不能写分区）"))
d.default = "auto"
d.rmempty = false
d:value("auto", translate("自动（/dev/sda 优先）"))
d:value("/dev/sda", "/dev/sda")
d:value("/dev/sdb", "/dev/sdb")

local note = s:option(DummyValue, "_note", translate("说明"))
note.rawhtml = true
note.cfgvalue = function(self, section)
	return "<em>UDPBD 按整盘读取，不支持热插拔：换盘后请重启路由器，或在本页点「保存并应用」重启服务。PS2 端 RiptOPL 选 UDPBD 协议、静态 IP 与路由器同网段即可。</em>"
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
#   SMB 默认后端 samba36（SMB1，老 OPL 可连），ksmbd 作为 SMB2/3 可选后端（默认不启动）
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

# 1b) 双网口默认都当 LAN：WPR003N 默认 WAN=eth1（独立 GMAC）、LAN=switch0 端口1（eth0）
#     把 eth1 并入 lan 网桥，刷机后两个网口都可直接接 PS2 / 电脑。
#     注意：不删除 wan/wan6 接口，也不改 firewall/dhcp 里的 wan 配置，只给 wan/wan6 加
#     option auto '0'（netifd 的「开机/重载时不自动拉起」开关），接口原样保留 ——
#     以后需要 WAN 时在「系统 -> 双网口模式」切回即可（或命令行：/usr/sbin/wpr003n-wan wan）。
LAN_IF="$(uci -q get network.lan.ifname)"
case " $LAN_IF " in
    *" eth1 "*) ;;
    *)
        LAN_IF="$(echo "$LAN_IF" | sed 's/eth1//g; s/^ *//; s/  */ /g; s/ *$//')"
        uci -q set network.lan.ifname="${LAN_IF:-eth0} eth1"
        ;;
esac
if uci -q get network.wan >/dev/null 2>&1; then
    uci -q set network.wan.auto='0'
fi
if uci -q get network.wan6 >/dev/null 2>&1; then
    uci -q set network.wan6.auto='0'
fi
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
# 开机不再跑 /etc/init.d/fstab 的 /sbin/block mount（S11 同步等盘会拖慢启动）；
# fstab 配置仍保留，由 block hotplug(10-mount) / wpr003n-usb / smb 开机助手负责挂载
/etc/init.d/fstab disable 2>/dev/null
rm -f /etc/rc.d/S??fstab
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

# 5) samba36 全局配置（默认后端；格式与 V15 一致）
cat > /etc/config/samba <<'SAMBAEOF'
config samba
    option 'name' 'WPR003N'
    option 'workgroup' 'WORKGROUP'
    option 'description' 'WPR003N'
    option 'interface' 'lan'
SAMBAEOF

# 6) 默认后端 = samba36（SMB1，老 OPL 实测可连；ksmbd 作为 SMB2/3 可选后端）
#    /etc/config/wpr003n 随固件打包，这里再兜底写一次
uci -q set wpr003n.smb=smb
uci -q set wpr003n.smb.backend='samba36'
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

# 8) samba36 smb.conf 模板优化（默认后端生效；内容与 V15 实测定稿一致）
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

# 9) samba 启动顺序从 60 提前到 40（samba36 后端用）
if [ -f /etc/init.d/samba ]; then
    sed -i 's/^START=60/START=40/' /etc/init.d/samba
fi

# 10) 禁用对 SMB 无用的启动项
#   - wsdd2：Windows 网络发现用；其启动脚本里固定 sleep 5，白拖 5 秒还占内存（需要时 /etc/init.d/wsdd2 enable）
#   - cron / turboacc
/etc/init.d/cron disable 2>/dev/null || true
/etc/init.d/turboacc disable 2>/dev/null || true
/etc/init.d/wsdd2 disable 2>/dev/null || true
rm -f /etc/rc.d/S??wsdd2 /etc/rc.d/K??wsdd2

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

# 若开机前已插 U 盘且尚未挂载，这里兜底（与热插拔/开机助手共用 wpr003n-usb，带锁幂等）
if [ -b /dev/sda1 ] && ! grep -q ' /mnt/sda1 ' /proc/mounts; then
    /usr/sbin/wpr003n-usb up sda1 >/dev/null 2>&1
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

# 当前后端若还没跑起来则拉起（正常情况下 S10 的 wpr003n-smb 助手早已拉起，这里只兜底）
BACKEND="$(uci -q get wpr003n.smb.backend)"
case "$BACKEND" in
    ksmbd) SVC=ksmbd ;;
    *)     SVC=samba ;;
esac
/etc/init.d/$SVC running >/dev/null 2>&1 || /usr/sbin/wpr003n-smb-apply

exit 0
RCEOF
chmod +x /etc/rc.local

# 14) 只设置开机启动项（不在这里启动：S10boot 阶段 lan 还没起来）
#     由 /etc/init.d/wpr003n-smb（START=10）后台等 LAN 就绪后立即拉起生效后端；
#     本命令会清掉 samba/ksmbd 自带 rc.d 链接并确保 wpr003n-smb 已 enable
/usr/sbin/wpr003n-smb-apply --no-start >/dev/null 2>&1

exit 0
EOF

# ============================================================
# 6) hotplug 脚本：U 盘插拔时自动挂载/卸载 + 动态增删 ps2 共享
# ============================================================
cat > files/etc/hotplug.d/block/20-wpr003n-smb <<'HOTP'
#!/bin/sh
# WPR003N V16: USB 磁盘插拔 -> 调用 wpr003n-usb（挂载/卸载 + 增删 ps2 共享，带锁幂等）
# 设备名优先取 DEVNAME，其次 DEVICENAME，最后从 DEVPATH 兜底提取
DEV="$DEVNAME"
[ -n "$DEV" ] || DEV="$DEVICENAME"
[ -n "$DEV" ] || DEV="$(basename "$DEVPATH" 2>/dev/null)"

# 只处理第一个分区（sda1 / sdb1 / sdc1 ...），不处理整盘（sda）
case "$DEV" in
    sd[a-z]1) ;;
    *) exit 0 ;;
esac

case "$ACTION" in
    add)    /usr/sbin/wpr003n-usb up "$DEV" ;;
    remove) /usr/sbin/wpr003n-usb down "$DEV" ;;
esac
exit 0
HOTP

chmod +x files/usr/sbin/wpr003n-smb-apply files/usr/sbin/wpr003n-smb-share \
         files/usr/sbin/wpr003n-smb-boot files/usr/sbin/wpr003n-usb \
         files/usr/sbin/wpr003n-wan files/etc/init.d/wpr003n-smb \
         files/etc/uci-defaults/99-wpr003n-smb files/etc/hotplug.d/block/20-wpr003n-smb

echo "== diy-part1: V16 准备完成（默认 samba36 SMB1 + 可选 ksmbd SMB2/3 + 合并版 SMB 服务页 + 双网口 LAN）=="

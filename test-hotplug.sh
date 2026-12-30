#!/bin/bash
# ============================================================
# WPR003N V16 — 热插拔/开机挂载/SMB 共享同步 逻辑回归测试台
# 在普通 Linux 电脑上模拟路由器环境，验证 diy-part1.sh 生成的
# hotplug / rc.local / wpr003n-smb-share 脚本逻辑。编译固件前跑一遍，全 PASS 再编。
#
# 原理：mock 掉 mount/uci/logger/init.d（模拟内核与路由器环境），
#       但 /proc/mounts 判断、共享增删条件、/dev/usbdisk 链接
#       全部走真实代码路径。挂载"成功"用 bind mount 制造真实条目。
#       uci mock 带状态（set/delete/get 生效），能验证 rc.local 的“已同步则跳过”分支。
#
# 用法：sudo bash test-hotplug.sh     （需要 root；测试完自动还原系统）
# ============================================================
set -u
cd "$(dirname "$0")"
T=/tmp/wpr-test.$$; mkdir -p "$T"
SRC="$(pwd)/diy-part1.sh"
PASS=0; FAIL=0
MOCKS=(/usr/local/bin/mount /usr/local/bin/uci /usr/local/bin/logger /etc/init.d/samba /etc/init.d/ksmbd /usr/sbin/wpr003n-smb-share /usr/sbin/wpr003n-smb-apply)

cleanup() {
    for f in "${MOCKS[@]}"; do rm -f "$f"; done
    /usr/bin/umount -l /mnt/sda1 2>/dev/null
    rm -f /dev/usbdisk /dev/sda1 /dev/sdb1
    rm -rf "$T"
}
trap cleanup EXIT

# ---- 前置检查 ----
[ "$(id -u)" = 0 ] || { echo "请用 sudo 运行"; exit 1; }
for f in "${MOCKS[@]}"; do
    [ -e "$f" ] && { echo "检测到 $f 已存在，为避免污染系统退出"; exit 1; }
done
command -v awk >/dev/null || { echo "缺少 awk"; exit 1; }

# ---- 提取被测脚本（与固件里将生成的内容完全一致）----
awk '/<<.HOTP.$/{f=1;next} /^HOTP$/{f=0} f'        "$SRC" > "$T/hotplug.sh"
awk '/<<.RCEOF.$/{f=1;next} /^RCEOF$/{f=0} f'      "$SRC" > "$T/rc.local.sh"
awk '/<<.SHAREEOF.$/{f=1;next} /^SHAREEOF$/{f=0} f' "$SRC" > "$T/smb-share.sh"
awk '/<<.APPLYEOF.$/{f=1;next} /^APPLYEOF$/{f=0} f' "$SRC" > "$T/smb-apply.sh"
[ -s "$T/hotplug.sh" ] && [ -s "$T/rc.local.sh" ] && [ -s "$T/smb-share.sh" ] && [ -s "$T/smb-apply.sh" ] || { echo "提取失败：diy-part1.sh 格式变了？"; exit 1; }

# ---- 安装 mock ----
cat > /usr/local/bin/mount <<'MOCK'
#!/bin/bash
# 测试 mock：模拟内核对 fs 类型/选项的接受程度（受测脚本的真实逻辑不变）
SUP=/tmp/wpr-test.reg/supported-fs.txt; REG=/tmp/wpr-test.reg/dev-fs.reg
T=""; OPTS=""; POS=(); args=("$@")
for ((i=0;i<${#args[@]};i++)); do
    case "${args[$i]}" in
        -t) T="${args[$((i+1))]}"; ((i++)) ;;
        -o) OPTS="${args[$((i+1))]}"; ((i++)) ;;
        -*) ;;
        *)  POS+=("${args[$i]}") ;;
    esac
done
DEV="${POS[0]}"; MNT="${POS[1]}"
FS=$(awk -v d="$(basename "$DEV")" '$1==d{print $2}' "$REG" 2>/dev/null)
if [ -n "$T" ]; then
    if [ "$T" = "$FS" ] && grep -qx "$FS" "$SUP" 2>/dev/null; then OK=yes; else OK=no; fi
elif echo "$OPTS" | grep -q umask; then
    case "$FS" in vfat|exfat) OK=yes ;; *) OK=no ;; esac
else
    if [ -n "$FS" ] && grep -qx "$FS" "$SUP" 2>/dev/null; then OK=yes; else OK=no; fi
fi
if [ "$OK" = "yes" ] && [ -n "$MNT" ]; then
    mkdir -p "/tmp/wpr-test.reg/content-$FS" "$MNT"
    exec /usr/bin/mount --bind "/tmp/wpr-test.reg/content-$FS" "$MNT"
fi
exit 1
MOCK

# 有状态的 uci mock：set/delete/get 真正生效（commit 不做事），调用记录写 uci.log
cat > /usr/local/bin/uci <<'MOCK'
#!/bin/sh
REG=/tmp/wpr-test.reg
STATE=$REG/uci.state
: >> "$STATE"
[ "$1" = "-q" ] && shift
echo "uci $*" >> "$REG/uci.log"
case "$1" in
    get)
        v=$(grep "^$2=" "$STATE" 2>/dev/null | tail -n1 | cut -d= -f2-)
        [ -n "$v" ] || exit 1
        echo "$v"
        ;;
    set)
        kv="$2"; key="${kv%%=*}"; val="${kv#*=}"
        grep -v "^$key=" "$STATE" > "$STATE.tmp" 2>/dev/null
        mv "$STATE.tmp" "$STATE"
        printf '%s=%s\n' "$key" "$val" >> "$STATE"
        ;;
    delete)
        grep -v "^$2" "$STATE" > "$STATE.tmp" 2>/dev/null
        mv "$STATE.tmp" "$STATE"
        ;;
esac
exit 0
MOCK

printf '#!/bin/sh\necho "syslog: $*" >> /tmp/wpr-test.reg/syslog.log\nexit 0\n' > /usr/local/bin/logger
for s in samba ksmbd; do
    cat > /etc/init.d/$s <<MOCK
#!/bin/sh
echo "$s \$*" >> /tmp/wpr-test.reg/init.log
case "\$1" in
    running) exit 0 ;;   # 测试里视为“已在运行”，避免 rc.local 触发 smb-apply
    enable|disable) exit 0 ;;
esac
exit 0
MOCK
    chmod +x /etc/init.d/$s
done
cp "$T/smb-share.sh" /usr/sbin/wpr003n-smb-share
cp "$T/smb-apply.sh" /usr/sbin/wpr003n-smb-apply
chmod +x /usr/local/bin/mount /usr/local/bin/uci /usr/local/bin/logger /usr/sbin/wpr003n-smb-share /usr/sbin/wpr003n-smb-apply
mkdir -p /tmp/wpr-test.reg /mnt/sda1
dd if=/dev/zero of="$T/ext4.img"   bs=1M count=8 2>/dev/null
mkfs.ext4 -q -F "$T/ext4.img" 2>/dev/null
dd if=/dev/zero of="$T/dummy.img"  bs=1M count=8 2>/dev/null
dd if=/dev/urandom of="$T/garbage.img" bs=1M count=8 2>/dev/null
export T

# ---- 测试工具函数 ----
say()  { echo; echo "======== $* ========"; }
ok()   { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
have() { grep -q "$2" "$1" 2>/dev/null && ok "$3" || bad "$3"; }
reset() {
    /usr/bin/umount -l /mnt/sda1 2>/dev/null
    rm -f /dev/usbdisk /dev/sda1 /dev/sdb1
    : > /tmp/wpr-test.reg/uci.log 2>/dev/null
    : > /tmp/wpr-test.reg/syslog.log 2>/dev/null
    : > /tmp/wpr-test.reg/init.log 2>/dev/null
    : > /tmp/wpr-test.reg/uci.state 2>/dev/null
    echo "wpr003n.smb.backend=ksmbd" >> /tmp/wpr-test.reg/uci.state
}
set_reg() { printf '%s\n' "$@" > /tmp/wpr-test.reg/dev-fs.reg; }
set_sup() { printf '%s\n' "$@" > /tmp/wpr-test.reg/supported-fs.txt; }
plug()    { DEVNAME="$1" ACTION=add    sh "$T/hotplug.sh" >/dev/null 2>&1; }
unplug()  { DEVNAME="$1" ACTION=remove sh "$T/hotplug.sh" >/dev/null 2>&1; }

# ---- S1 exFAT（第一层）----
say "S1 exFAT U盘插入（驱动正常，第一层命中）"
reset; set_reg "sda1 exfat"; set_sup exfat vfat ext4
ln -sf "$T/dummy.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && ok "已挂载" || bad "未挂载"
have /tmp/wpr-test.reg/uci.log "samba.ps2.name=ps2" "自动添加 samba.ps2 共享（兜底后端）"
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.name=ps2" "自动添加 ksmbd.ps2 共享（默认后端）"
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.force_root=1" "ksmbd 共享启用 force_root（可写）"
have /tmp/wpr-test.reg/init.log "ksmbd restart" "重启当前后端 ksmbd"
ls -l /dev/usbdisk 2>/dev/null | grep -q sda1 && ok "/dev/usbdisk -> sda1" || bad "/dev/usbdisk 未创建"

# ---- S2 vfat（第二层 umask）----
say "S2 FAT32 U盘插入（第二层 umask 命中）"
reset; set_reg "sda1 vfat"; set_sup exfat vfat ext4
ln -sf "$T/dummy.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && ok "已挂载" || bad "未挂载"
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.name=ps2" "ps2 共享已添加"

# ---- S3 ext4（第三层纯 rw）----
say "S3 ext4 U盘插入（含 ext4 驱动，第三层命中）"
reset; set_reg "sda1 ext4"; set_sup exfat vfat ext4
ln -sf "$T/ext4.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && ok "已挂载" || bad "未挂载"
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.name=ps2" "ps2 共享已添加"
echo probe > /mnt/sda1/.w 2>/dev/null && rm -f /mnt/sda1/.w && ok "挂载后可写" || bad "不可写"

# ---- S4 ext4 无驱动（关键：不加共享）----
say "S4 ext4 U盘插入但无驱动（不应出共享）"
reset; set_reg "sda1 ext4"; set_sup exfat vfat
ln -sf "$T/ext4.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && bad "不应挂载" || ok "挂载失败（符合预期）"
grep -q "ps2" /tmp/wpr-test.reg/uci.log 2>/dev/null && bad "假共享漏洞未堵住！" || ok "未添加共享（假共享已堵住）"
have /tmp/wpr-test.reg/syslog.log "fstype=ext4" "失败日志标明 U 盘格式"

# ---- S5 坏盘 ----
say "S5 无文件系统的盘（不应出共享）"
reset; set_reg "sda1"; set_sup exfat vfat ext4
ln -sf "$T/garbage.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && bad "不应挂载" || ok "挂载失败（符合预期）"
grep -q "ps2" /tmp/wpr-test.reg/uci.log 2>/dev/null && bad "不应加共享" || ok "未添加共享"

# ---- S6 重插变 sdb1 ----
say "S6 运行中重插，设备名变 sdb1"
reset; set_reg "sda1 exfat" "sdb1 vfat"; set_sup exfat vfat ext4
ln -sf "$T/dummy.img" /dev/sda1
plug sda1
grep -q ' /mnt/sda1 ' /proc/mounts && ok "sda1 先挂上" || bad "sda1 未挂载"
ln -sf "$T/dummy.img" /dev/sdb1
plug sdb1
grep -q ' /mnt/sda1 ' /proc/mounts && ok "重插后挂载点有效" || bad "挂载点丢失"
ls -l /dev/usbdisk 2>/dev/null | grep -q sdb1 && ok "usbdisk 跟随 sdb1" || bad "usbdisk 未更新"
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.name=ps2" "共享保持存在"

# ---- S7 拔出 ----
say "S7 拔出 U 盘"
unplug sdb1
grep -q ' /mnt/sda1 ' /proc/mounts && bad "挂载未卸" || ok "挂载已卸载"
ls /dev/usbdisk >/dev/null 2>&1 && bad "usbdisk 未删" || ok "usbdisk 已删除"
have /tmp/wpr-test.reg/uci.log "delete samba.ps2" "samba 共享已移除"
have /tmp/wpr-test.reg/uci.log "delete ksmbd.ps2" "ksmbd 共享已移除"

# ---- S8 rc.local 开机逻辑 ----
sed 's|\[ -b /dev/sda1 \]|[ -e /dev/sda1 ]|' "$T/rc.local.sh" > "$T/rcl.sh"  # 测试机无块设备，入口条件放宽
say "S8a rc.local：U盘在但挂载失败 → 不加共享"
reset; set_reg "sda1 ext4"; set_sup exfat vfat
ln -sf "$T/ext4.img" /dev/sda1
sh "$T/rcl.sh" >/dev/null 2>&1
grep -q "ps2" /tmp/wpr-test.reg/uci.log 2>/dev/null && bad "不应加共享" || ok "未加共享（正确）"
say "S8b rc.local：U盘已挂载 → 幂等补共享"
set_sup exfat vfat ext4
/usr/local/bin/mount -t exfat -o rw,umask=000 /dev/sda1 /mnt/sda1
: > /tmp/wpr-test.reg/uci.log
sh "$T/rcl.sh" >/dev/null 2>&1
have /tmp/wpr-test.reg/uci.log "ksmbd.ps2.name=ps2" "rc.local 补上 ksmbd 共享"
say "S8c rc.local：配置已同步 → 不重复重启服务"
: > /tmp/wpr-test.reg/uci.log; : > /tmp/wpr-test.reg/init.log
sh "$T/rcl.sh" >/dev/null 2>&1
grep -q "ksmbd restart" /tmp/wpr-test.reg/init.log && bad "已同步仍重启（多余）" || ok "已同步不重启（幂等）"

# ---- S9 后端切换 ----
say "S9 后端切换：切到 samba36 后重启的是 samba"
reset; set_reg "sda1 exfat"; set_sup exfat vfat ext4
ln -sf "$T/dummy.img" /dev/sda1
echo "wpr003n.smb.backend=samba36" >> /tmp/wpr-test.reg/uci.state
plug sda1
have /tmp/wpr-test.reg/init.log "samba restart" "samba36 后端下重启 samba"
grep -q "ksmbd restart" /tmp/wpr-test.reg/init.log && bad "不应重启 ksmbd" || ok "未重启 ksmbd"

echo
echo "================ 结果: PASS=$PASS FAIL=$FAIL ================"
[ "$FAIL" = 0 ] && echo "全部通过，可以编译固件。" || echo "存在失败，先修再编！"
exit "$FAIL"

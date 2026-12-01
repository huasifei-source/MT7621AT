#!/bin/sh
# KUMA CONNECT 5G cellular LED daemon
# 流程：先从模组口 ping 119.29.29.29（-I 指定接口，剔除 WAN 插线干扰，
# 连试 3 次，任意一次通就算有网——单包会因瞬时卡顿误判断网），
# ping 不通灯灭；通了再拿驻网类型，来源优先级：
#   1) qmodem 网页缓存 /tmp/cache_info_<section>——不发 AT 最快，
#      但只信 60 秒内刷新过的（网页开着每 10 秒刷一次；网页一关就停在旧值）
#   2) 缓存拿不到才发 AT+QNWINFO 问模组，每 30 秒最多一条
# 5G(TDD NR5G 等) 快闪，4G 及其他慢闪。
. /lib/functions/leds.sh

# 取 qmodem 的模组配置段名（动态取，不写死，如 2_1）
# 多段并存时：跳过 disabled 和 path 已不存在的旧段，优先选网络接口已创建的段
find_section() {
	local s path nsect dev fallback live
	for s in $(uci show qmodem 2>/dev/null | sed -n 's/^qmodem\.\([A-Za-z0-9_]*\)=modem-device$/\1/p'); do
		[ "$(uci -q get qmodem.$s.state)" = "disabled" ] && continue
		[ -n "$fallback" ] || fallback=$s
		path=$(uci -q get qmodem.$s.path)
		[ -n "$path" ] && [ ! -e "$path" ] && continue
		[ -n "$live" ] || live=$s
		nsect=$(uci -q get qmodem.$s.alias)
		{ [ -z "$nsect" ] || [ "$nsect" = "-" ]; } && nsect=$s
		dev=$(uci -q get network.$nsect.device)
		[ -z "$dev" ] && dev=$(uci -q get network.$nsect.ifname)
		[ -n "$dev" ] && [ -e "/sys/class/net/$dev" ] && { echo "$s"; return 0; }
	done
	[ -n "$live" ] && { echo "$live"; return 0; }
	[ -n "$fallback" ] && { echo "$fallback"; return 0; }
	return 1
}

# 取拨号用的网络接口（netdev 名，如 wwan0_1）。
# 拨号接口段名 = qmodem 段名（modem_dial.sh:559，配了 alias 用 alias），
# 接口设备名优先读 device（22.03 正式字段），空了读 ifname（兼容写法）。
find_ping_iface() {
	local section="$1" nsect iface
	[ -n "$section" ] || return 1
	nsect=$(uci -q get qmodem.$section.alias)
	{ [ -z "$nsect" ] || [ "$nsect" = "-" ]; } && nsect=$section
	iface=$(uci -q get network.$nsect.device)
	[ -z "$iface" ] && iface=$(uci -q get network.$nsect.ifname)
	[ -n "$iface" ] && echo "$iface"
}

# 只有接口已经有 IPv4/IPv6 地址时才 ping；没拨号/没 DHCP 时 usb0 没有
# 地址，继续 ping 会把 cdc_ncm 的发送队列卡住，触发 NETDEV WATCHDOG。
iface_has_ip() {
	local iface="$1"
	[ -n "$iface" ] || return 1
	ip -4 addr show dev "$iface" 2>/dev/null | grep -q 'inet ' && return 0
	ip -6 addr show dev "$iface" 2>/dev/null | grep -q 'inet6 .*scope global' && return 0
	return 1
}

# 直接问模组当前驻网类型。AT 口取自 qmodem 配置（at_port，
# 手工指定的 override_at_port 优先）——跟网页发 AT 用的是同一个口。
# 回文形如 +QNWINFO: "TDD NR5G","460-00","NR5G SA",627264 → 取第一对引号里的值。
# 注意：本函数的 echo 就是要被捕获的返回值，别往 stdout 加调试打印。
get_net_type() {
	local section="$1" at_port override
	[ -n "$section" ] || return 1
	at_port=$(uci -q get qmodem.$section.at_port)
	override=$(uci -q get qmodem.$section.override_at_port)
	[ -n "$override" ] && at_port=$override
	[ -n "$at_port" ] || return 1
	tom_modem -d "$at_port" -o a -c "AT+QNWINFO" 2>/dev/null | grep "+QNWINFO:" | awk -F'"' '{print $2}'
}

# 读网页缓存里的 Network Type。文件超过 60 秒没刷新（网页已关）就当没有。
# 返回空 = 缓存不可用（文件不存在/过期/里面没这字段）。
read_cache_type() {
	local section="$1" cache_file age value
	[ -n "$section" ] || return 1
	cache_file="/tmp/cache_info_$section"
	[ -f "$cache_file" ] || return 1
	age=$(( $(date +%s) - $(stat -c %Y "$cache_file" 2>/dev/null || echo 0) ))
	[ "$age" -le 60 ] || return 1
	value=$(jsonfilter -i "$cache_file" -e "@.modem_info[@.key=\"Network Type\"].value" 2>/dev/null)
	[ -n "$value" ] && echo "$value"
}

# 判断模组口是否通外网：连试 3 次，任意一次通就算有网
net_ok() {
	local i
	for i in 1 2 3; do
		ping -c 1 -W 3 -I "$1" 119.29.29.29 >/dev/null 2>&1 && return 0
	done
	return 1
}

CELL_LED="green:cellular"
LAST=""
NET_TYPE=""
SRC="none"
NET_ATTEMPT=0

while true; do
	STATE="off"
	SECTION=$(find_section)
	PING_IFACE=$(find_ping_iface "$SECTION")
	if [ -n "$PING_IFACE" ] && iface_has_ip "$PING_IFACE" && net_ok "$PING_IFACE"; then
		# 1) 先读网页缓存（零 AT 开销）；缓存一可用就清 AT 计数，
		#    这样缓存一失效下一轮立刻问一次模组
		CACHE_TYPE=$(read_cache_type "$SECTION")
		if [ -n "$CACHE_TYPE" ]; then
			NET_TYPE="$CACHE_TYPE"
			SRC="cache"
			NET_ATTEMPT=0
		else
			# 2) 缓存拿不到：每 3 轮（约 30 秒）发一条 AT；问不到保持上次值
			NET_ATTEMPT=$((NET_ATTEMPT + 1))
			if [ $((NET_ATTEMPT % 3)) -eq 1 ]; then
				NEW_TYPE=$(get_net_type "$SECTION")
				if [ -n "$NEW_TYPE" ]; then
					NET_TYPE="$NEW_TYPE"
					SRC="at"
				fi
			fi
		fi

		case "$NET_TYPE" in
			*NR*) STATE="fast" ;;    # 5G 快闪（TDD NR5G / NR5G-SA / NR5G-NSA）
			*)    STATE="slow" ;;   # 4G 等慢闪，保住"连网必闪"
		esac
	fi

	# 只在状态变化时写灯——反复重写 delay 会打乱闪烁节奏
	if [ "$STATE" != "$LAST" ]; then
		case "$STATE" in
			fast)
				echo timer  > /sys/class/leds/$CELL_LED/trigger
				echo 200    > /sys/class/leds/$CELL_LED/delay_on
				echo 200    > /sys/class/leds/$CELL_LED/delay_off ;;
			slow)
				echo timer  > /sys/class/leds/$CELL_LED/trigger
				echo 1000   > /sys/class/leds/$CELL_LED/delay_on
				echo 1000   > /sys/class/leds/$CELL_LED/delay_off ;;
			off)
				echo none   > /sys/class/leds/$CELL_LED/trigger
				echo 0      > /sys/class/leds/$CELL_LED/brightness ;;
		esac
		echo "netled: $LAST -> $STATE (section=${SECTION:-none} iface=${PING_IFACE:-none} NET_TYPE=${NET_TYPE:-none} src=$SRC)"
		LAST="$STATE"
	fi

	sleep 10
done

#!/bin/sh
# Read-only collector for one L2TP/IPsec attempt, on Ubuntu or OpenWrt.
# Usage: sh collect-l2tp.sh PEER_IPV4 [SECONDS=90] [RUN_ID]
# Start on both endpoints, wait for READY, then dial once in another terminal.
# No service restarts, firewall changes, SA flushes, or credential-file reads.

LC_ALL=C
export LC_ALL
umask 077

usage() {
	printf 'Usage: sh %s PEER_IPV4 [SECONDS=90] [RUN_ID]\n' "$0" >&2
	exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 3 ] || usage
peer_ip=$1
duration=${2:-90}
run_id=${3:-$(date -u +%Y%m%dT%H%M%SZ)}

case "$peer_ip" in ''|*[!0-9.]*) usage ;; esac
printf '%s\n' "$peer_ip" | awk -F. '
	NF != 4 { exit 1 }
	{ for (i = 1; i <= 4; i++)
		if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i + 0 > 255) exit 1
	}' || usage
case "$duration" in ''|*[!0-9]*|0*) usage ;; esac
[ "${#duration}" -le 3 ] && [ "$duration" -le 300 ] || usage
case "$run_id" in ''|*[!A-Za-z0-9._-]*) usage ;; esac
[ "${#run_id}" -le 48 ] || usage

if [ "$(id -u)" != 0 ]; then
	printf 'Run as root (Ubuntu: sudo sh %s ...).\n' "$0" >&2
	exit 1
fi
command -v ip >/dev/null 2>&1 || { printf 'ip is required.\n' >&2; exit 1; }

out_dir=$(mktemp -d "/tmp/vpn-l2tp-${run_id}.XXXXXX") || exit 1
capture_pids=
finished=0
has_iptables=0
has_fw4=0
has_nokeys=0
command -v iptables >/dev/null 2>&1 && has_iptables=1
if command -v nft >/dev/null 2>&1; then
	nft list table inet fw4 >/dev/null 2>&1 && has_fw4=1
fi
ip -s xfrm state list nokeys >/dev/null 2>&1 && has_nokeys=1

stamp() {
	date -u '+%Y-%m-%dT%H:%M:%SZ'
}

firewall_snapshot() {
	local phase=$1
	if command -v iptables-save >/dev/null 2>&1; then
		iptables-save -c > "$out_dir/firewall-${phase}-iptables.txt" 2>&1
	fi
	if [ "$has_fw4" = 1 ]; then
		nft -a list table inet fw4 > "$out_dir/firewall-${phase}-nft.txt" 2>&1
	fi
	return 0
}

snapshot() {
	printf '\nTIME %s RUN %s PEER %s\n' "$(stamp)" "$run_id" "$peer_ip"
	printf '\n[XFRM state: key material redacted]\n'
	if [ "$has_nokeys" = 1 ]; then
		ip -s xfrm state list nokeys 2>&1
	else
		ip -s xfrm state 2>&1
	fi | sed -E '/^[[:space:]]*(auth(-trunc)?|enc|aead)[[:space:]]/s/0x[[:xdigit:]]+/[REDACTED]/g'
	printf '\n[XFRM policy]\n'
	ip -s xfrm policy 2>&1
	printf '\n[XFRM errors]\n'
	if [ -r /proc/net/xfrm_stat ]; then
		cat /proc/net/xfrm_stat
	else
		printf '/proc/net/xfrm_stat unavailable on this kernel\n'
	fi
	printf '\n[IPv4 interfaces]\n'
	ip -4 address show 2>&1
	if [ "$has_iptables" = 1 ]; then
		for chain in INPUT input_rule zone_wan_input zone_wan_src_REJECT; do
			printf '\n[iptables filter %s]\n' "$chain"
			iptables -t filter -nvxL "$chain" --line-numbers 2>&1
		done
	fi
	if [ "$has_fw4" = 1 ]; then
		for chain in input input_wan; do
			printf '\n[nft inet fw4 %s]\n' "$chain"
			nft -a list chain inet fw4 "$chain" 2>&1
		done
	fi
	return 0
}

finish() {
	[ "$finished" = 0 ] || return 0
	finished=1
	trap '' HUP INT TERM
	for child_pid in $capture_pids; do kill -INT "$child_pid" 2>/dev/null; done
	for child_pid in $capture_pids; do wait "$child_pid" 2>/dev/null; done
	firewall_snapshot after
	printf '\nEND %s\n' "$(stamp)" >> "$out_dir/environment.txt"
	printf '\nLogs: %s\n' "$out_dir"
	if command -v tar >/dev/null 2>&1; then
		if tar -czf "${out_dir}.tar.gz" -C /tmp "${out_dir##*/}"; then
			printf 'Archive: %s.tar.gz\n' "$out_dir"
		fi
	fi
	return 0
}

trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

{
	printf 'START %s\nRUN %s\nPEER %s\n' "$(stamp)" "$run_id" "$peer_ip"
	uname -a
	ip -4 address show
	ip -4 route show
	ip -4 rule show
	ip -4 route get "$peer_ip"
	if command -v ss >/dev/null 2>&1; then ss -uan; fi
	if command -v uci >/dev/null 2>&1; then uci -q show firewall; fi
} > "$out_dir/environment.txt" 2>&1
firewall_snapshot before

if command -v tcpdump >/dev/null 2>&1; then
	# Keep the decoder enabled for ESP-in-UDP SPI/sequence numbers on 4500.
	# Record UDP 1701 separately with -q to avoid decoding PPP credentials.
	tcpdump -nn -l -tttt -s 96 -i any \
		"host $peer_ip and (ip proto 50 or udp port 500 or udp port 4500)" \
		> "$out_dir/packets.txt" 2> "$out_dir/tcpdump-status.txt" &
	capture_pids=$!
	tcpdump -nn -q -l -tttt -s 96 -i any \
		"host $peer_ip and udp port 1701" \
		> "$out_dir/l2tp-udp.txt" 2> "$out_dir/l2tp-tcpdump-status.txt" &
	capture_pids="$capture_pids $!"
	sleep 1
	active_capture_pids=
	for child_pid in $capture_pids; do
		if kill -0 "$child_pid" 2>/dev/null; then
			active_capture_pids="$active_capture_pids $child_pid"
		else
			printf 'A tcpdump capture failed; see %s/*tcpdump-status.txt\n' "$out_dir" >&2
			wait "$child_pid" 2>/dev/null
		fi
	done
	capture_pids=$active_capture_pids
else
	printf 'tcpdump unavailable; collecting XFRM and firewall snapshots only.\n' >&2
fi

printf 'READY run=%s peer=%s duration=%ss dir=%s\n' "$run_id" "$peer_ip" "$duration" "$out_dir"
printf 'Dial once now in another terminal. Keep this collector running until it finishes.\n'
run_end=$(($(date +%s) + duration))
while :; do
	snapshot >> "$out_dir/timeline.txt" 2>&1
	[ "$(date +%s)" -lt "$run_end" ] || break
	sleep 1
done

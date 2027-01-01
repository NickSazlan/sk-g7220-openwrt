#!/bin/sh
LOG="logger -t ppe-hash-init"
REG=/sys/kernel/debug/ppe/regs

is_done() {
	[ -r "$REG" ] && grep -q '^offload_setup_done=1$' "$REG"
}

restore_off() {
	uci set firewall.@defaults[0].flow_offloading='0'
	uci set firewall.@defaults[0].flow_offloading_hw='0'
	uci commit firewall
	/etc/init.d/firewall reload >/dev/null 2>&1
	touch /tmp/ppe-boot-complete
}

i=0
while [ "$i" -lt 60 ]; do
	[ -r "$REG" ] && break
	sleep 1
	i=$((i+1))
done
if [ ! -r "$REG" ]; then
	$LOG "PPE debugfs unavailable; skipping"
	exit 1
fi
if is_done; then
	exit 0
fi

i=0
while [ "$i" -lt 90 ]; do
	nft list table inet fw4 >/dev/null 2>&1 && break
	sleep 1
	i=$((i+1))
done
if ! nft list table inet fw4 >/dev/null 2>&1; then
	$LOG "fw4 table unavailable; skipping"
	exit 1
fi

rm -f /tmp/ppe-boot-complete
start-stop-daemon -S -b -x /usr/local/bin/ppe-boot-watchdog.sh >/dev/null 2>&1
trap 'restore_off' EXIT INT TERM

uci set firewall.@defaults[0].flow_offloading='1'
uci set firewall.@defaults[0].flow_offloading_hw='1'
uci commit firewall
/etc/init.d/firewall reload >/dev/null 2>&1

ok=0
i=0
while [ "$i" -lt 12 ]; do
	if is_done; then
		ok=1
		break
	fi
	sleep 1
	i=$((i+1))
done

restore_off
trap - EXIT INT TERM
if [ "$ok" = "1" ]; then
	$LOG "boot PPE hash setup successful; flow offloading restored off"
	exit 0
fi
$LOG "boot PPE hash setup FAILED; flow offloading restored off"
exit 1

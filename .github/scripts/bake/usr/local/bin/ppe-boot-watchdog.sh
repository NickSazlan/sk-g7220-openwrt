#!/bin/sh
i=0
while [ "$i" -lt 45 ]; do
	if [ -e /tmp/ppe-boot-complete ]; then
		rm -f /tmp/ppe-boot-complete
		exit 0
	fi
	sleep 1
	i=$((i+1))
done
uci set firewall.@defaults[0].flow_offloading='0'
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci commit firewall
/etc/init.d/firewall reload >/dev/null 2>&1
logger -t ppe-hash-init "boot watchdog restored flow offloading off"

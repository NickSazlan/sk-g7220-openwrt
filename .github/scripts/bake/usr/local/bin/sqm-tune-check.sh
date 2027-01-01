#!/bin/sh
# Verify RPS/XPS tuning; re-apply if drift is detected.
bad=0
[ "$(cat /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null)" = "32768" ] || bad=1
for dev in pon0 pppoe-wan eth0 lan1; do
	q="/sys/class/net/$dev/queues/rx-0"
	[ -d "$q" ] || continue
	[ "$(cat "$q/rps_cpus" 2>/dev/null)" = "f" ] || bad=1
	[ "$(cat "$q/rps_flow_cnt" 2>/dev/null)" = "1024" ] || bad=1
done
i=0
for want in 1 2 4 8; do
	q="/sys/class/net/ifb4pppoe-wan/queues/tx-$i/xps_cpus"
	[ -e "$q" ] || { bad=1; break; }
	[ "$(cat "$q" 2>/dev/null)" = "$want" ] || bad=1
	i=$((i+1))
done
if [ $bad -eq 0 ]; then
	exit 0
fi
logger -t sqm-tune "RPS/XPS drift detected; re-applying" 2>/dev/null
exec /usr/local/bin/sqm-tune.sh

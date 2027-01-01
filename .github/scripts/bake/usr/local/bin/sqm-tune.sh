#!/bin/sh
# Re-apply RPS/XPS for multi-core cake_mq SQM on SK-G7220.
# Called after SQM start (init.d), on WAN ifup (hotplug) and at boot rc.local.
log() { logger -t sqm-tune "$*" 2>/dev/null; }
fail=0

set_sys() {
	p="$1"; want="$2"
	[ -e "$p" ] || return 0
	if [ ! -w "$p" ]; then
		log "ERROR not writable: $p"
		fail=1
		return 1
	fi
	if ! echo "$want" > "$p" 2>/dev/null; then
		log "ERROR write failed: $p=$want"
		fail=1
		return 1
	fi
	got=$(cat "$p" 2>/dev/null | tr -d '\r\n')
	if [ "$got" != "$want" ]; then
		log "ERROR verify failed: $p want=$want got=$got"
		fail=1
		return 1
	fi
	return 0
}

if [ -w /proc/sys/net/core/rps_sock_flow_entries ]; then
	echo 32768 > /proc/sys/net/core/rps_sock_flow_entries
fi

# Spread RX processing across all 4 CPUs and enable flow-aware RPS tables.
for dev in pon0 pppoe-wan eth0 lan1; do
	for q in /sys/class/net/$dev/queues/rx-*; do
		[ -d "$q" ] || continue
		set_sys "$q/rps_cpus" f || true
		set_sys "$q/rps_flow_cnt" 1024 || true
	done
done

# Wait for SQM's multiqueue IFB, then map TX queues to CPUs 0..3.
i=0
while [ $i -lt 20 ]; do
	[ -d /sys/class/net/ifb4pppoe-wan/queues/tx-3 ] && break
	sleep 1
	i=$((i+1))
done
for q in 0 1 2 3; do
	set_sys "/sys/class/net/ifb4pppoe-wan/queues/tx-$q/xps_cpus" $((1 << q)) || true
done

if [ $fail -eq 0 ]; then
	log "applied: sock_flow=32768; rps f/1024 pon0+pppoe-wan+eth0+lan1; ifb XPS 1 2 4 8"
else
	log "completed with errors (see above)"
fi
exit $fail

#!/bin/sh
apply() {
	i=0
	while [ "$i" -lt 20 ]; do
		[ -w /proc/irq/33/smp_affinity ] && [ -w /proc/irq/37/smp_affinity ] && break
		sleep 1
		i=$((i+1))
	done
	[ -w /proc/irq/33/smp_affinity ] && [ -w /proc/irq/37/smp_affinity ] || return 1
	echo 4 > /proc/irq/33/smp_affinity || return 1
	echo 8 > /proc/irq/37/smp_affinity || return 1
	sleep 1
	e33=$(cat /proc/irq/33/effective_affinity_list 2>/dev/null)
	e37=$(cat /proc/irq/37/effective_affinity_list 2>/dev/null)
	[ "$e33" = "2" ] && [ "$e37" = "3" ]
}
rollback() {
	echo f > /proc/irq/33/smp_affinity 2>/dev/null || true
	echo f > /proc/irq/37/smp_affinity 2>/dev/null || true
}
if [ "$1" = "rollback" ]; then
	rollback
	logger -t irq-affinity "manual rollback restored f"
	exit 0
fi
if apply; then
	logger -t irq-affinity "applied IRQ33=CPU2 IRQ37=CPU3"
	exit 0
fi
rollback
logger -t irq-affinity "apply failed; restored f"
exit 1

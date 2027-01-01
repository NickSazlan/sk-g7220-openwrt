#!/bin/sh
i=0
while [ "$i" -lt 600 ]; do
	if [ -e /etc/irq-affinity.verified ]; then
		exit 0
	fi
	sleep 1
	i=$((i+1))
done
if [ ! -e /etc/irq-affinity.verified ]; then
	echo f > /proc/irq/33/smp_affinity 2>/dev/null
	echo f > /proc/irq/37/smp_affinity 2>/dev/null
	logger -t irq-affinity "first-boot verification timeout; restored f"
fi

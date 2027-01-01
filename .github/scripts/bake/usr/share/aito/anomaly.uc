// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 2 anomaly detector: rolling median/MAD + time-of-day baseline.

'use strict';

import { median, mad, numOrNull, absNum, minNum, maxNum, clamp, round2, confidenceFromCount, confidenceLevel } from './stats.uc';

const RULES = {
	ping_tm_avg_ms: { dir: 'high', min_delta: 5, min_scale: 1, z: 4 },
	ping_public_avg_ms: { dir: 'high', min_delta: 5, min_scale: 1, z: 4 },
	ping_tm_jitter_ms: { dir: 'high', min_delta: 3, min_scale: 0.5, z: 4 },
	ping_public_jitter_ms: { dir: 'high', min_delta: 3, min_scale: 0.5, z: 4 },
	ping_tm_loss_pct: { dir: 'high', min_delta: 1, min_scale: 0.3, z: 4 },
	ping_public_loss_pct: { dir: 'high', min_delta: 1, min_scale: 0.3, z: 4 },
	line_ping_ms: { dir: 'high', min_delta: 5, min_scale: 1, z: 4 },
	line_loss_pct: { dir: 'high', min_delta: 1, min_scale: 0.3, z: 4 },
	cpu_busy_pct_avg: { dir: 'high', min_delta: 15, min_scale: 5, z: 4 },
	load1: { dir: 'high', min_delta: 1.5, min_scale: 0.3, z: 4 },
	mem_available_kb: { dir: 'low', min_delta: 20000, min_scale: 3000, z: 4 },
	conntrack_count: { dir: 'high', min_delta: 500, min_scale: 100, z: 4 },
	wifi_2g_busy_pct: { dir: 'high', min_delta: 15, min_scale: 5, z: 4 },
	wifi_5g_busy_pct: { dir: 'high', min_delta: 15, min_scale: 5, z: 4 },
	wifi_2g_noise_dbm: { dir: 'high', min_delta: 5, min_scale: 2, z: 4 },
	wifi_5g_noise_dbm: { dir: 'high', min_delta: 5, min_scale: 2, z: 4 },
	wifi_2g_avg_signal_dbm: { dir: 'low', min_delta: 6, min_scale: 2, z: 4 },
	wifi_5g_avg_signal_dbm: { dir: 'low', min_delta: 6, min_scale: 2, z: 4 },
	wifi_2g_tx_retries_delta: { dir: 'high', min_delta: 10, min_scale: 5, z: 4 },
	wifi_5g_tx_retries_delta: { dir: 'high', min_delta: 10, min_scale: 5, z: 4 },
	wifi_2g_tx_failed_delta: { dir: 'high', min_delta: 2, min_scale: 1, z: 4 },
	wifi_5g_tx_failed_delta: { dir: 'high', min_delta: 2, min_scale: 1, z: 4 },
	wan_down_bps: { dir: 'high', min_delta: 50000000, min_scale: 1000000, z: 4, rel: 2.0 },
	wan_up_bps: { dir: 'high', min_delta: 15000000, min_scale: 500000, z: 4, rel: 2.0 },
	wifi_down_bps_total: { dir: 'high', min_delta: 25000000, min_scale: 1000000, z: 4, rel: 3.0 },
	cabled_down_bps_total: { dir: 'high', min_delta: 25000000, min_scale: 1000000, z: 4, rel: 3.0 },
	if_errors_delta: { dir: 'high', min_delta: 1, min_scale: 0.5, z: 4 },
	if_drops_delta: { dir: 'high', min_delta: 5, min_scale: 2, z: 4 }
};

export function detect(state, values, ts, cfg) {
	let anomalies = [];
	let minSamples = cfg.min_baseline_samples || 8;
	let minHour = cfg.min_hour_samples || 5;
	let hourKey = '' + localtime(ts).hour;
	for (let key in RULES) {
		let v = values[key];
		if (v == null) continue;
		let rule = RULES[key];
		let m = state.metrics[key];
		if (!m || length(m.recent) < minSamples) continue;
		let med = median(m.recent);
		let md = mad(m.recent, med);
		let center = med;
		let source = 'rolling';
		let h = m.hours[hourKey];
		if (h && h.n >= minHour && h.mean != null) {
			center = h.mean;
			source = 'hour';
		}
		let scale = maxNum(md * 1.4826, rule.min_scale || 0);
		if (scale <= 0) scale = maxNum(absNum(center) * 0.05, 1e-6);
		let diff = v - center;
		if (rule.dir == 'high' && diff <= 0) continue;
		if (rule.dir == 'low' && diff >= 0) continue;
		if (absNum(diff) < rule.min_delta) continue;
		if (rule.rel != null && absNum(diff) < absNum(center) * rule.rel) continue;
		let z = absNum(diff) * 1.0 / scale;
		if (z < (rule.z || 4)) continue;
		let n = length(m.recent);
		let baseConf = confidenceFromCount(m.n, minSamples, cfg.warmup_records || 30);
		let zConf = clamp((z - 4) * 0.1, 0, 0.25);
		let conf = clamp(baseConf + zConf, 0, 0.95);
		if (n < 12) conf = minNum(conf, 0.6);
		if (n < 30) conf = minNum(conf, 0.75);
		conf = round2(conf);
		push(anomalies, {
			metric: key,
			value: round2(v),
			baseline: round2(center),
			baseline_source: source,
			median: round2(med),
			mad: round2(md),
			z: round2(z),
			direction: rule.dir,
			confidence: conf,
			confidence_level: confidenceLevel(conf),
			samples: m.n,
			recent_samples: n
		});
	}
	return anomalies;
}

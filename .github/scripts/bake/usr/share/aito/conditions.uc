// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 3 - correlation-based condition evaluators (advisory only).

'use strict';

import { formatNumber, round1, round2, clamp, median, numOrNull } from './stats.uc';
import { excursion, corrMulti, corrBestLag, windowGapCount, confidenceFromEvidence, confidenceLevel, lastValid } from './correlation.uc';

export const WINDOW_KEYS = [
	'wan_down_bps', 'wan_up_bps', 'wan_total_bps',
	'ping_tm_avg_ms', 'ping_public_avg_ms', 'ping_tm_jitter_ms', 'ping_public_jitter_ms',
	'ping_tm_loss_pct', 'ping_public_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'conntrack_pct',
	'wifi_2g_busy_pct', 'wifi_5g_busy_pct', 'wifi_2g_noise_dbm', 'wifi_5g_noise_dbm',
	'wifi_2g_clients', 'wifi_5g_clients', 'wifi_2g_avg_signal_dbm', 'wifi_5g_avg_signal_dbm',
	'wifi_2g_tx_retries_delta', 'wifi_5g_tx_retries_delta',
	'wifi_2g_tx_failed_delta', 'wifi_5g_tx_failed_delta',
	'wifi_down_bps_total', 'wifi_up_bps_total', 'wifi_total_bps',
	'line_state', 'line_ping_ms', 'line_loss_pct'
];

const MIN_ADVISORY_CONF = 0.2;

function nnum(v) { return numOrNull(v); }

function jitter(rec, prefix) {
	let mn = nnum(rec[prefix + '_min_ms']), mx = nnum(rec[prefix + '_max_ms']);
	if (mn == null || mx == null || mx < mn) return null;
	return round2(mx - mn);
}

export function extractValues(rec) {
	let v = {};
	for (let k in WINDOW_KEYS) v[k] = nnum(rec[k]);
	v.ping_tm_jitter_ms = jitter(rec, 'ping_tm');
	v.ping_public_jitter_ms = jitter(rec, 'ping_public');
	if (v.wan_down_bps != null && v.wan_up_bps != null) v.wan_total_bps = v.wan_down_bps + v.wan_up_bps;
	else v.wan_total_bps = null;
	if (v.wifi_down_bps_total != null && v.wifi_up_bps_total != null) v.wifi_total_bps = v.wifi_down_bps_total + v.wifi_up_bps_total;
	else v.wifi_total_bps = null;
	let ctm = nnum(rec.conntrack_max);
	if (v.conntrack_count != null && ctm != null && ctm > 0) v.conntrack_pct = round1(v.conntrack_count * 100.0 / ctm);
	else v.conntrack_pct = null;
	return v;
}

function fmtValue(metric, v) {
	if (v == null) return 'n/a';
	if (match(metric, /bps$/)) return formatNumber(v * 1.0 / 1000000, 2) + ' Mbps';
	if (match(metric, /_kb$/)) return formatNumber(v * 1.0 / 1024, 1) + ' MB';
	if (match(metric, /_pct$/)) return formatNumber(v, 1) + ' %';
	if (match(metric, /_ms$/)) return formatNumber(v, 2) + ' ms';
	if (match(metric, /dbm$/)) return formatNumber(v, 0) + ' dBm';
	return formatNumber(v, 2);
}

function evItem(metric, ex, extra) {
	let item = {
		metric: metric,
		current: ex.recent_mean == null ? null : round2(ex.recent_mean),
		baseline: ex.median == null ? null : round2(ex.median),
		mad: ex.mad == null ? null : round2(ex.mad),
		deviation_z: ex.deviation_z == null ? null : round2(ex.deviation_z),
		recent_samples: ex.recent_n,
		baseline_samples: ex.baseline_n,
		summary: metric + ': current ' + fmtValue(metric, ex.recent_mean) +
			', baseline ' + fmtValue(metric, ex.median) +
			(ex.mad == null ? '' : ' (MAD ' + formatNumber(ex.mad, 2) + ')')
	};
	if (extra) for (let k in extra) item[k] = extra[k];
	return item;
}

function corrItem(xKey, yKey, c) {
	return {
		metric_a: xKey,
		metric_b: yKey,
		pearson_r: c.whole.r,
		paired_samples: c.whole.n,
		lag_samples: c.lag,
		repeated_windows: c.support,
		window_r: { whole: c.whole.r, older: c.older.r, recent: c.recent.r }
	};
}

function countValid(win, key) {
	let arr = win && win.values ? win.values[key] : null;
	let n = 0;
	if (type(arr) == 'array') for (let i = 0; i < length(arr); i++) if (arr[i] != null) n++;
	return n;
}

function emit(trigger, out) {
	push(out.triggers, trigger);
}

// ---------------------------------------------------------------------------
// A. Upload-related latency degradation
// ---------------------------------------------------------------------------
export function evalUploadBufferbloat(win, cfg) {
	let out = { triggers: [], evaluated: {} };
	let id = 'possible_upload_bufferbloat';
	let upOpts = { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 1000000, floor: 2000000, minRatio: 1.5 };
	let upEx = excursion(win, 'wan_up_bps', upOpts);
	if (!upEx.evaluated) return out;
	let latDefs = [
		{ key: 'ping_public_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 }, weight: 1.0 },
		{ key: 'ping_tm_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 }, weight: 0.95 },
		{ key: 'ping_public_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 }, weight: 0.9 },
		{ key: 'ping_tm_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 }, weight: 0.9 }
	];
	let anyLatEval = false;
	for (let d in latDefs) {
		if (excursion(win, d.key, d.opts).evaluated) anyLatEval = true;
	}
	if (!anyLatEval) return out;
	out.evaluated[id] = true;
	if (!upEx.high) return out;

	// Line health: if line indicators are available and degraded, leave the
	// diagnosis to the WAN line rule instead of blaming local upload.
	let ls = lastValid(win.values.line_state);
	let ll = lastValid(win.values.line_loss_pct);
	let llEx = excursion(win, 'line_loss_pct', { z: 3, minDelta: 1, minRatio: 1.5, floor: 1 });
	let lineDegraded = (ls != null && ls != 5) || (llEx.evaluated && llEx.high);
	if (lineDegraded) return out;
	let lineKnown = ls != null || llEx.evaluated;

	let best = null;
	for (let d in latDefs) {
		let latEx = excursion(win, d.key, d.opts);
		if (!latEx.evaluated || !latEx.high) continue;
		let c = corrBestLag(win, 'wan_up_bps', d.key, 2, cfg.min_paired_samples, cfg.min_r);
		if (!c) continue;
		let score = c.whole.r * d.weight;
		if (best == null || score > best.score) best = { def: d, latEx: latEx, corr: c, score: score };
	}
	if (!best) return out;
	let gaps = windowGapCount(win, cfg.gap_threshold_s);
	let conf = confidenceFromEvidence(best.corr.whole.n, best.corr.whole.r, {
		evidenceFactor: lineKnown ? 1 : 0.88,
		windowGaps: gaps
	}, cfg);
	if (conf < MIN_ADVISORY_CONF) return out;

	let latMetric = best.def.key;
	let sev = 'medium';
	if (match(latMetric, /avg_ms$/) && best.latEx.recent_mean >= 80) sev = 'high';
	if (match(latMetric, /avg_ms$/) && best.latEx.recent_mean >= 150) sev = 'high';
	if (best.corr.whole.n < 15 || conf < 0.4) { if (sev == 'high') sev = 'medium'; }

	let evidence = [
		evItem('wan_up_bps', upEx),
		evItem(latMetric, best.latEx),
		corrItem('wan_up_bps', latMetric, best.corr)
	];
	if (ls != null) push(evidence, { metric: 'line_state', current: ls, baseline: 5, summary: 'line_state=' + ls + ' (5 = connected as observed in line monitor)' });
	if (ll != null) push(evidence, { metric: 'line_loss_pct', current: ll, summary: 'line monitor loss ' + formatNumber(ll, 1) + ' %' });

	emit({
		id: id,
		category: 'latency',
		condition: 'possible_upload_bufferbloat',
		observation: sprintf('WAN upload rose to %s vs baseline %s while %s rose to %s vs baseline %s, and the two series were positively correlated across the observation window (r=%s, n=%d). Line health indicators were %s.',
			fmtValue('wan_up_bps', upEx.recent_mean), fmtValue('wan_up_bps', upEx.median),
			latMetric, fmtValue(latMetric, best.latEx.recent_mean), fmtValue(latMetric, best.latEx.median),
			formatNumber(best.corr.whole.r, 2), best.corr.whole.n,
			lineKnown ? 'normal/not degraded' : 'not available'),
		evidence: evidence,
		correlated_metrics: [ corrItem('wan_up_bps', latMetric, best.corr) ],
		sample_count: best.corr.whole.n,
		confidence: conf,
		severity: sev,
		estimated_impact: 'Latency and jitter may rise for interactive traffic (calls, gaming, browsing) when the upload direction is busy; this is a correlation-based hypothesis, not a proven bufferbloat diagnosis.',
		possible_causes: [
			'Upload queueing/bufferbloat at the router or ISP edge during upload bursts',
			'Concurrent upload from a client (backup, sync, video call, cloud storage)',
			'ISP upstream congestion coinciding with local upload'
		],
		alternative_explanations: [
			'Wi-Fi contention or retries on the client path',
			'Transient ISP/peering congestion unrelated to the upload burst',
			'Line or optical degradation (line indicators were not degraded here)',
			'Router CPU/resource pressure coinciding with traffic'
		],
		suggested_action: 'Continue observing across more windows. If repeated, investigate upload bursts on clients and, only after a separate benchmark and explicit human approval, evaluate upload-side shaping. No traffic shaping, tc, CAKE/SQM or configuration changes are permitted in this phase.',
		risk: 'Low - advisory only; no router configuration, traffic shaping or filtering was changed.',
		approval_required: true
	}, out);
	return out;
}

// ---------------------------------------------------------------------------
// B. Wi-Fi congestion (per band)
// ---------------------------------------------------------------------------
export function evalWifiCongestion(win, cfg) {
	let out = { triggers: [], evaluated: {} };
	for (let band in [ '2g', '5g' ]) {
		let id = 'possible_wifi_congestion_' + band;
		let busyKey = 'wifi_' + band + '_busy_pct';
		let retryKey = 'wifi_' + band + '_tx_retries_delta';
		let failedKey = 'wifi_' + band + '_tx_failed_delta';
		let noiseKey = 'wifi_' + band + '_noise_dbm';
		let clientKey = 'wifi_' + band + '_clients';
		let sigKey = 'wifi_' + band + '_avg_signal_dbm';
		let busyEx = excursion(win, busyKey, { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 10, floor: 40, minRatio: 1.4 });
		let retEx = excursion(win, retryKey, { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 10, floor: 10, minRatio: 1.5 });
		if (!busyEx.evaluated || !retEx.evaluated) continue;
		out.evaluated[id] = true;
		if (!busyEx.high || !retEx.high) continue;
		let clients = lastValid(win.values[clientKey]);
		if (clients != null && clients <= 0) continue;
		let corr = corrMulti(win, busyKey, retryKey, 0, cfg.min_paired_samples, cfg.min_r);
		if (!corr.repeated) {
			// If enough paired samples exist but they do not correlate, reject
			// the relationship. With too few pairs, only very strong dual
			// excursions may proceed at low confidence.
			if (corr.whole.n >= cfg.min_paired_samples && corr.whole.r != null) continue;
			if (corr.whole.n >= cfg.min_paired_samples) continue;
			if (!(busyEx.recent_mean >= busyEx.median * 2 && retEx.recent_mean >= retEx.median * 2)) continue;
		}
		let failEx = excursion(win, failedKey, { z: 3, minDelta: 2, floor: 2, minRatio: 1.5 });
		let noiseEx = excursion(win, noiseKey, { z: 3, minDelta: 5, floor: -90, minRatio: 0 });
		let wifiTpEx = excursion(win, 'wifi_total_bps', { z: 3, minDelta: 2000000, minRatio: 1.5 });
		let throughputDrop = false;
		if (wifiTpEx.evaluated && wifiTpEx.median != null && wifiTpEx.median > 0) {
			if (wifiTpEx.recent_mean != null && wifiTpEx.recent_mean <= wifiTpEx.median * 0.65) throughputDrop = true;
		}
		let evidenceFactor = 1;
		if (noiseEx.evaluated && !noiseEx.high) evidenceFactor *= 0.94;
		if (clients == null) evidenceFactor *= 0.9;
		if (corr.whole.n < cfg.min_paired_samples) evidenceFactor *= 0.8;
		if (failEx.evaluated && failEx.high) evidenceFactor = evidenceFactor; // recorded support only
		let gaps = windowGapCount(win, cfg.gap_threshold_s);
		let conf = confidenceFromEvidence(corr.whole.n, corr.whole.r, { evidenceFactor: evidenceFactor, windowGaps: gaps }, cfg);
		if (corr.whole.n < cfg.min_paired_samples && conf > 0.45) conf = 0.45;
		if (conf < MIN_ADVISORY_CONF) continue;

		let sev = 'medium';
		if (throughputDrop && (busyEx.recent_mean >= 70 || (failEx.evaluated && failEx.high))) sev = 'high';
		if (conf < 0.4 && sev == 'high') sev = 'medium';

		let evidence = [ evItem(busyKey, busyEx), evItem(retryKey, retEx) ];
		if (failEx.evaluated) push(evidence, evItem(failedKey, failEx));
		if (noiseEx.evaluated) push(evidence, evItem(noiseKey, noiseEx));
		if (clients != null) push(evidence, { metric: clientKey, current: clients, summary: clientKey + ': ' + clients + ' associated station(s)' });
		let sig = lastValid(win.values[sigKey]);
		if (sig != null) push(evidence, { metric: sigKey, current: sig, summary: sigKey + ': ' + formatNumber(sig, 0) + ' dBm average signal' });
		if (wifiTpEx.evaluated) push(evidence, evItem('wifi_total_bps', wifiTpEx, { note: throughputDrop ? 'recent client throughput below baseline' : 'no clear throughput drop detected' }));
		let corrList = [];
		if (corr.whole.r != null) corrList = [ corrItem(busyKey, retryKey, corr) ];

		emit({
			id: id,
			category: 'wifi',
			condition: 'possible_wifi_congestion',
			observation: sprintf('Wi-Fi %s channel busy time rose to %s%% vs baseline %s%% while TX retries rose to %s vs baseline %s; %s. Correlation r=%s across n=%d paired samples.%s',
				band, formatNumber(busyEx.recent_mean, 1), formatNumber(busyEx.median, 1),
				formatNumber(retEx.recent_mean, 1), formatNumber(retEx.median, 1),
				clients == null ? 'station count unavailable' : (clients + ' client(s) associated'),
				corr.whole.r == null ? 'n/a' : formatNumber(corr.whole.r, 2), corr.whole.n,
				throughputDrop ? ' Client throughput also dropped below baseline.' : ' No clear throughput drop was observed.'),
			evidence: evidence,
			correlated_metrics: corrList,
			sample_count: corr.whole.n,
			confidence: conf,
			severity: sev,
			estimated_impact: 'Clients on the ' + band + ' band may see higher latency, jitter and lower effective throughput during busy periods.',
			possible_causes: [
				'Overlapping neighbouring Wi-Fi networks sharing the channel',
				'Non-Wi-Fi interference or high airtime consumption on the channel',
				'Weak client signal or distant client causing retries',
				'Air channel bonding/coexistence behaviour in the current radio configuration'
			],
			alternative_explanations: [
				'Client-side roaming or power-save behaviour',
				'Temporary burst from a single client/device on the band',
				'Broadband/WAN slowdown coinciding with Wi-Fi activity'
			],
			suggested_action: 'Continue observing across multiple windows and coordinate with the existing alphawrt-chanheal behaviour. Do not change channel or radio settings from a single observation; any channel/radio change requires separate explicit approval. No changes applied.',
			risk: 'Low - advisory only; no Wi-Fi, channel or radio settings were changed.',
			approval_required: true
		}, out);
	}
	return out;
}

// ---------------------------------------------------------------------------
// C. CPU / resource pressure
// ---------------------------------------------------------------------------
export function evalResourcePressure(win, cfg) {
	let out = { triggers: [], evaluated: {} };
	let id = 'network_resource_pressure';
	let cpuEx = excursion(win, 'cpu_busy_pct_avg', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 15, floor: 50, minRatio: 1.5 });
	if (!cpuEx.evaluated) return out;
	let latDefs = [
		{ key: 'ping_public_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_tm_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_public_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 } },
		{ key: 'ping_tm_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 } },
		{ key: 'ping_public_loss_pct', opts: { z: 3, minDelta: 1, minRatio: 1.5, floor: 1 } },
		{ key: 'ping_tm_loss_pct', opts: { z: 3, minDelta: 1, minRatio: 1.5, floor: 1 } }
	];
	let anyNetEval = excursion(win, 'wan_total_bps', { z: 3, minDelta: 1000000 }).evaluated;
	for (let d in latDefs) if (excursion(win, d.key, d.opts).evaluated) anyNetEval = true;
	if (!anyNetEval) return out;
	out.evaluated[id] = true;
	if (!cpuEx.high) return out;

	let loadEx = excursion(win, 'load1', { z: 3, minDelta: 0.8, floor: 1.0, minRatio: 1.5 });
	let memEx = excursion(win, 'mem_available_kb', { z: 3, minDelta: 20000, minRatio: 1.0 });
	let ctEx = excursion(win, 'conntrack_count', { z: 3, minDelta: 300, floor: 300, minRatio: 1.5 });
	let ctPct = lastValid(win.values.conntrack_pct);
	let support = 0;
	if (loadEx.evaluated && loadEx.high) support++;
	if (memEx.evaluated && memEx.low) support++;
	if (ctEx.evaluated && ctEx.high) support++;
	if (ctPct != null && ctPct >= 70) support++;
	if (support < 1) return out;

	// Network degradation must be concurrent.
	let latBest = null;
	for (let d in latDefs) {
		let ex = excursion(win, d.key, d.opts);
		if (ex.evaluated && ex.high) {
			if (latBest == null || ex.recent_mean > latBest.ex.recent_mean) latBest = { def: d, ex: ex };
		}
	}
	let wanDrop = false;
	let tpEx = excursion(win, 'wan_total_bps', { z: 3, minDelta: 1000000 });
	if (tpEx.evaluated && tpEx.median != null && tpEx.median > 0 && tpEx.recent_mean != null && tpEx.recent_mean <= tpEx.median * 0.6) wanDrop = true;
	if (latBest == null && !wanDrop) return out;

	// Correlation between CPU and traffic or latency.
	let corr = null, corrPair = null;
	let c = corrBestLag(win, 'cpu_busy_pct_avg', 'wan_total_bps', 1, cfg.min_paired_samples, cfg.min_r);
	if (c) { corr = c; corrPair = [ 'cpu_busy_pct_avg', 'wan_total_bps' ]; }
	if (latBest != null) {
		let c2 = corrBestLag(win, 'cpu_busy_pct_avg', latBest.def.key, 1, cfg.min_paired_samples, cfg.min_r);
		if (c2 && (corr == null || c2.whole.r > corr.whole.r)) { corr = c2; corrPair = [ 'cpu_busy_pct_avg', latBest.def.key ]; }
	}
	if (!corr) return out;

	let gaps = windowGapCount(win, cfg.gap_threshold_s);
	let conf = confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: gaps }, cfg);
	if (conf < MIN_ADVISORY_CONF) return out;

	let evidence = [ evItem('cpu_busy_pct_avg', cpuEx) ];
	if (loadEx.evaluated) push(evidence, evItem('load1', loadEx));
	if (memEx.evaluated) push(evidence, evItem('mem_available_kb', memEx));
	if (ctEx.evaluated) push(evidence, evItem('conntrack_count', ctEx));
	if (ctPct != null) push(evidence, { metric: 'conntrack_pct', current: ctPct, summary: 'conntrack table ' + formatNumber(ctPct, 1) + ' % of maximum' });
	if (latBest != null) push(evidence, evItem(latBest.def.key, latBest.ex));
	if (tpEx.evaluated) push(evidence, evItem('wan_total_bps', tpEx, { note: wanDrop ? 'recent WAN throughput below baseline' : 'WAN throughput not clearly reduced' }));
	push(evidence, corrItem(corrPair[0], corrPair[1], corr));

	let sev = 'medium';
	if (cpuEx.recent_mean >= 85 || (latBest != null && match(latBest.def.key, /avg_ms$/) && latBest.ex.recent_mean >= 80)) sev = 'high';
	if (conf < 0.4 && sev == 'high') sev = 'medium';

	emit({
		id: id,
		category: 'resource',
		condition: 'network_resource_pressure',
		observation: sprintf('Router CPU rose to %s%% vs baseline %s%% with supporting resource signals (%d of load/memory/conntrack), while %s, and CPU correlated with %s (r=%s, n=%d).',
			formatNumber(cpuEx.recent_mean, 1), formatNumber(cpuEx.median, 1), support,
			latBest != null ? (latBest.def.key + ' rose to ' + fmtValue(latBest.def.key, latBest.ex.recent_mean) + ' vs ' + fmtValue(latBest.def.key, latBest.ex.median)) : 'WAN throughput dropped',
			corrPair[1], formatNumber(corr.whole.r, 2), corr.whole.n),
		evidence: evidence,
		correlated_metrics: [ corrItem(corrPair[0], corrPair[1], corr) ],
		sample_count: corr.whole.n,
		confidence: conf,
		severity: sev,
		estimated_impact: 'Sustained resource pressure can increase router scheduling latency and reduce forwarding/control-plane responsiveness for clients.',
		possible_causes: [
			'High forwarded traffic load combined with router software processing',
			'Wi-Fi retries/interrupt activity consuming CPU',
			'Local services on the router (FileBrowser, logging, scripts) running concurrently',
			'Conntrack table growth from many active connections'
		],
		alternative_explanations: [
			'Normal short-term CPU variation caused by management or backup activity',
			'Latency degradation originating at the ISP/line rather than the router',
			'Measurement noise from concurrent Wi-Fi retries'
		],
		suggested_action: 'Review top CPU processes, conntrack entries and local service activity manually during the next occurrence. Do not restart services or change firewall/network settings automatically; any intervention requires explicit approval.',
		risk: 'Low - advisory only; no services were restarted or reconfigured.',
		approval_required: true
	}, out);
	return out;
}

// ---------------------------------------------------------------------------
// D. WAN and optical line health (reuses existing line monitor values)
// ---------------------------------------------------------------------------
export function evalWanLine(win, cfg) {
	let out = { triggers: [], evaluated: {} };
	let id = 'possible_wan_line_degradation';
	let latDefs = [
		{ key: 'ping_public_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_tm_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_public_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 } },
		{ key: 'ping_tm_jitter_ms', opts: { z: 3, minDelta: 2, minRatio: 1.5 } },
		{ key: 'ping_public_loss_pct', opts: { z: 3, minDelta: 1, floor: 1, minRatio: 1.5 } },
		{ key: 'ping_tm_loss_pct', opts: { z: 3, minDelta: 1, floor: 1, minRatio: 1.5 } }
	];
	let ls = lastValid(win.values.line_state);
	let llEx = excursion(win, 'line_loss_pct', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 1, floor: 1, minRatio: 1.5 });
	let lpEx = excursion(win, 'line_ping_ms', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 5, floor: 30, minRatio: 1.3 });
	let lineEvaluated = ls != null || llEx.evaluated || lpEx.evaluated;
	let anyLatEval = false;
	for (let d in latDefs) if (excursion(win, d.key, d.opts).evaluated) anyLatEval = true;
	if (!lineEvaluated || !anyLatEval) return out;
	out.evaluated[id] = true;

	let stateDegraded = ls != null && ls != 5;
	let lossDegraded = llEx.evaluated && llEx.high;
	let pingDegraded = lpEx.evaluated && lpEx.high;
	if (!(stateDegraded || lossDegraded || pingDegraded)) return out;

	let latBest = null;
	for (let d in latDefs) {
		let ex = excursion(win, d.key, d.opts);
		if (ex.evaluated && ex.high) {
			let score = ex.recent_mean - ex.median;
			if (latBest == null || score > latBest.score) latBest = { def: d, ex: ex, score: score };
		}
	}
	if (!latBest) return out;

	// Correlation: line-monitor ping/loss with public/TM ping/loss when
	// paired samples exist. Direct line-state/loss degradation is strong
	// evidence on its own, but correlation is recorded whenever available.
	let pairs = [
		[ 'line_ping_ms', 'ping_public_avg_ms' ],
		[ 'line_ping_ms', 'ping_tm_avg_ms' ],
		[ 'line_loss_pct', 'ping_public_loss_pct' ],
		[ 'line_loss_pct', 'ping_tm_loss_pct' ]
	];
	let corr = null, pair = null;
	for (let p in pairs) {
		let c = corrMulti(win, p[0], p[1], 0, cfg.min_paired_samples, cfg.min_r);
		if (c.repeated && (corr == null || c.whole.r > corr.whole.r)) { corr = c; pair = p; }
	}
	if (!corr) {
		if (!(stateDegraded || lossDegraded)) return out;
	}

	let n = corr ? corr.whole.n : countValid(win, lossDegraded ? 'line_loss_pct' : (pingDegraded ? 'line_ping_ms' : latBest.def.key));
	if (n < cfg.min_paired_samples) return out;
	let gaps = windowGapCount(win, cfg.gap_threshold_s);
	let conf;
	if (corr) {
		conf = confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: gaps }, cfg);
	} else {
		let base = confidenceFromEvidence(n, 0.6, { evidenceFactor: 0.85, windowGaps: gaps }, cfg);
		conf = base;
	}
	if (conf < MIN_ADVISORY_CONF) return out;

	let evidence = [];
	if (ls != null) push(evidence, { metric: 'line_state', current: ls, baseline: 5, summary: 'line_state=' + ls + ' (5 = connected in observed line monitor data)' });
	if (llEx.evaluated) push(evidence, evItem('line_loss_pct', llEx));
	if (lpEx.evaluated) push(evidence, evItem('line_ping_ms', lpEx));
	push(evidence, evItem(latBest.def.key, latBest.ex));
	if (corr) push(evidence, corrItem(pair[0], pair[1], corr));
	let corrList = corr ? [ corrItem(pair[0], pair[1], corr) ] : [];

	let sev = 'medium';
	if (stateDegraded || (llEx.evaluated && llEx.recent_mean >= 5)) sev = 'high';
	if (latBest.ex.recent_mean != null && match(latBest.def.key, /avg_ms$/) && latBest.ex.recent_mean >= 100) sev = 'high';
	if (conf < 0.4 && sev == 'high') sev = 'medium';

	emit({
		id: id,
		category: 'line',
		condition: 'possible_wan_line_degradation',
		observation: sprintf('WAN latency/loss indicator %s rose to %s vs baseline %s while line-monitor indicators showed %s. %s',
			latBest.def.key, fmtValue(latBest.def.key, latBest.ex.recent_mean), fmtValue(latBest.def.key, latBest.ex.median),
			stateDegraded ? ('line_state=' + ls) : ((lossDegraded ? ('line loss ' + formatNumber(llEx.recent_mean, 1) + '%') : ('line ping ' + formatNumber(lpEx.recent_mean, 1) + ' ms'))),
			corr ? ('Line and WAN series correlated (r=' + formatNumber(corr.whole.r, 2) + ', n=' + corr.whole.n + ').') : 'Correlation was unavailable or not repeated; direct line indicators are degraded.'),
		evidence: evidence,
		correlated_metrics: corrList,
		sample_count: n,
		confidence: conf,
		severity: sev,
		estimated_impact: 'If the optical/WAN line is degrading, all clients may experience higher latency, jitter, packet loss or reduced throughput, independent of local Wi-Fi conditions.',
		possible_causes: [
			'Optical fibre/ONT signal or PON link degradation',
			'ISP access/backhaul congestion or maintenance',
			'PPPoE/WAN session instability',
			'Physical fibre/connector issue'
		],
		alternative_explanations: [
			'ISP upstream congestion while the access line itself is healthy (line indicators normal would fall outside this condition)',
			'Local router saturation coinciding with latency (compare with network_resource_pressure)',
			'Remote target or DNS/routing path change'
		],
		suggested_action: 'Continue monitoring. PON/LOS/OMCI optical telemetry is not collected in this passive schema, so inspect ONT/ISP line status and existing alphawrt-linemon history manually. If degradation persists, contact the ISP; do not change PPPoE, WAN, GPON, VLAN or firewall settings automatically.',
		risk: 'Low - advisory only; no WAN, optical, firewall or service changes applied.',
		approval_required: true
	}, out);
	return out;
}

// ---------------------------------------------------------------------------
// E. Recurring time-of-day patterns (bounded hourly buckets)
// ---------------------------------------------------------------------------
export function newHourBuckets() { return {}; }

export function accumulateHour(hours, ts, win, cfg) {
	let lt = localtime(ts);
	let h = lt.hour;
	if (h < 0 || h > 23) return;
	let hk = '' + h;
	let dayKey = sprintf('%d-%d', lt.year, lt.yday);
	if (hours[hk] == null) {
		hours[hk] = {
			n: 0, high_latency: 0, wifi_congested: 0, resource_pressure: 0, traffic_peak: 0,
			traffic_sum: 0, traffic_n: 0, last_day: null, day_count: 0
		};
	}
	let b = hours[hk];
	b.n++;
	if (b.last_day == null) { b.last_day = dayKey; b.day_count = 1; }
	else if (b.last_day != dayKey) { b.last_day = dayKey; b.day_count++; }

	let tp = lastValid(win.values.wan_total_bps);
	if (tp != null) { b.traffic_sum += tp; b.traffic_n++; }

	let latHigh = false;
	let latDefs = [
		{ key: 'ping_public_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_tm_avg_ms', opts: { z: 3, minDelta: 3, minRatio: 1.25 } },
		{ key: 'ping_public_loss_pct', opts: { z: 3, minDelta: 1, floor: 1, minRatio: 1.5 } },
		{ key: 'ping_tm_loss_pct', opts: { z: 3, minDelta: 1, floor: 1, minRatio: 1.5 } }
	];
	for (let d in latDefs) {
		let ex = excursion(win, d.key, d.opts);
		if (ex.evaluated && ex.high) latHigh = true;
	}
	if (latHigh) b.high_latency++;

	let wifiCong = false;
	for (let band in [ '2g', '5g' ]) {
		let busyEx = excursion(win, 'wifi_' + band + '_busy_pct', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 10, floor: 40, minRatio: 1.4 });
		let retEx = excursion(win, 'wifi_' + band + '_tx_retries_delta', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 10, floor: 10, minRatio: 1.5 });
		if (busyEx.evaluated && busyEx.high && retEx.evaluated && retEx.high) wifiCong = true;
	}
	if (wifiCong) b.wifi_congested++;

	let cpuEx = excursion(win, 'cpu_busy_pct_avg', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 15, floor: 50, minRatio: 1.5 });
	if (cpuEx.evaluated && cpuEx.high) {
		let loadEx = excursion(win, 'load1', { z: 3, minDelta: 0.8, floor: 1.0, minRatio: 1.5 });
		let memEx = excursion(win, 'mem_available_kb', { z: 3, minDelta: 20000, minRatio: 1.0 });
		let ctEx = excursion(win, 'conntrack_count', { z: 3, minDelta: 300, floor: 300, minRatio: 1.5 });
		if ((loadEx.evaluated && loadEx.high) || (memEx.evaluated && memEx.low) || (ctEx.evaluated && ctEx.high)) b.resource_pressure++;
	}

	let tpx = excursion(win, 'wan_total_bps', { lookback: cfg.recent_lookback || 3, z: 3, minDelta: 2000000, floor: 3000000, minRatio: 1.8 });
	if (tpx.evaluated && tpx.high) b.traffic_peak++;
}

function recurConf(n, ratio, days) {
	let c = 0.3 + 0.4 * clamp(ratio, 0, 1);
	if (days > 2) c += 0.03 * (days - 2 > 4 ? 4 : days - 2);
	return round2(clamp(c, 0, 0.78));
}

export function evalRecurring(hours, ts, cfg) {
	let out = { triggers: [], evaluated: {} };
	if (!hours) return out;
	let minHour = cfg.min_hour_samples || 8;
	let minDays = cfg.min_hour_days || 2;
	let means = [];
	let hourList = [];
	for (let h = 0; h < 24; h++) {
		let b = hours['' + h];
		if (!b) continue;
		push(hourList, { h: h, b: b });
		if (b.n >= minHour && b.day_count >= minDays && b.traffic_n > 0) {
			push(means, b.traffic_sum * 1.0 / b.traffic_n);
		}
	}
	let typicalMedian = length(means) > 0 ? median(means) : null;

	for (let item in hourList) {
		let h = item.h, b = item.b;
		if (b.n < minHour || b.day_count < minDays) continue;
		let hh = h < 10 ? ('0' + h) : ('' + h);
		let ratio = b.high_latency * 1.0 / b.n;
		let idLat = 'recurring_latency_pattern_h' + hh;
		out.evaluated[idLat] = true;
		if (b.high_latency >= 3 && ratio >= 0.5) {
			let conf = recurConf(b.n, ratio, b.day_count);
			emit({
				id: idLat, category: 'time_pattern', condition: 'recurring_latency_pattern',
				observation: sprintf('Elevated latency/loss was observed in %d of %d samples during the %02d:00-%02d:59 local hour across %d day(s) (%.0f%% of samples in that hour).',
					b.high_latency, b.n, h, h, b.day_count, ratio * 100),
				evidence: [
					{ metric: 'hour_of_day', current: h, summary: sprintf('local hour %02d:00-%02d:59', h, h) },
					{ metric: 'hour_samples', current: b.n, summary: b.n + ' valid telemetry samples in this hour' },
					{ metric: 'hour_days', current: b.day_count, baseline: minDays, summary: b.day_count + ' distinct local days observed' },
					{ metric: 'high_latency_samples', current: b.high_latency, summary: b.high_latency + ' of ' + b.n + ' samples showed elevated latency/loss' }
				],
				correlated_metrics: [],
				sample_count: b.n, confidence: conf, severity: 'low',
				estimated_impact: 'Clients may experience recurring higher latency during this local hour.',
				possible_causes: [ 'Recurring local network activity (backups, streaming, downloads)', 'Regular household occupancy pattern', 'ISP scheduled maintenance or peak-hour congestion' ],
				alternative_explanations: [ 'Coincidental short-term events on the observed days', 'Daylight/occupancy changes not yet represented in the sample count' ],
				suggested_action: 'Inspect recurring activity during this hour and collect more days of telemetry before drawing conclusions. No automated changes.',
				risk: 'Low - advisory only; no configuration changes applied.', approval_required: true
			}, out);
		}

		let idWifi = 'recurring_wifi_congestion_pattern_h' + hh;
		out.evaluated[idWifi] = true;
		let wratio = b.wifi_congested * 1.0 / b.n;
		if (b.wifi_congested >= 3 && wratio >= 0.5) {
			let conf = recurConf(b.n, wratio, b.day_count);
			emit({
				id: idWifi, category: 'time_pattern', condition: 'recurring_wifi_congestion_pattern',
				observation: sprintf('Wi-Fi congestion indicators were present in %d of %d samples during the %02d:00-%02d:59 local hour across %d day(s) (%.0f%%).',
					b.wifi_congested, b.n, h, h, b.day_count, wratio * 100),
				evidence: [
					{ metric: 'hour_of_day', current: h, summary: sprintf('local hour %02d:00-%02d:59', h, h) },
					{ metric: 'hour_samples', current: b.n, summary: b.n + ' valid telemetry samples in this hour' },
					{ metric: 'hour_days', current: b.day_count, baseline: minDays, summary: b.day_count + ' distinct local days observed' },
					{ metric: 'wifi_congested_samples', current: b.wifi_congested, summary: b.wifi_congested + ' of ' + b.n + ' samples had busy time + retry excursions' }
				],
				correlated_metrics: [], sample_count: b.n, confidence: conf, severity: 'low',
				estimated_impact: 'Wi-Fi clients may see recurring slowdowns during this local hour.',
				possible_causes: [ 'Recurring neighbour/household Wi-Fi usage', 'Scheduled syncs or streaming during this hour', 'Regular interference pattern' ],
				alternative_explanations: [ 'Short sample history; patterns may not persist', 'Temporary interference on the observed days' ],
				suggested_action: 'Continue observing across more days; respect alphawrt-chanheal. Any channel/radio change needs separate explicit approval.',
				risk: 'Low - advisory only; no Wi-Fi settings changed.', approval_required: true
			}, out);
		}

		let idRes = 'recurring_resource_pressure_pattern_h' + hh;
		out.evaluated[idRes] = true;
		let rratio = b.resource_pressure * 1.0 / b.n;
		if (b.resource_pressure >= 3 && rratio >= 0.5) {
			let conf = recurConf(b.n, rratio, b.day_count);
			emit({
				id: idRes, category: 'time_pattern', condition: 'recurring_resource_pressure_pattern',
				observation: sprintf('Router resource pressure indicators were present in %d of %d samples during the %02d:00-%02d:59 local hour across %d day(s) (%.0f%%).',
					b.resource_pressure, b.n, h, h, b.day_count, rratio * 100),
				evidence: [
					{ metric: 'hour_of_day', current: h, summary: sprintf('local hour %02d:00-%02d:59', h, h) },
					{ metric: 'hour_samples', current: b.n, summary: b.n + ' valid telemetry samples in this hour' },
					{ metric: 'hour_days', current: b.day_count, baseline: minDays, summary: b.day_count + ' distinct local days observed' },
					{ metric: 'resource_pressure_samples', current: b.resource_pressure, summary: b.resource_pressure + ' of ' + b.n + ' samples had CPU + resource excursions' }
				],
				correlated_metrics: [], sample_count: b.n, confidence: conf, severity: 'low',
				estimated_impact: 'Router responsiveness may dip during this recurring hour.',
				possible_causes: [ 'Scheduled backups/syncs or local services', 'Recurring peak traffic period', 'Recurring Wi-Fi retry load' ],
				alternative_explanations: [ 'Isolated events coinciding on observed days', 'Short sample history' ],
				suggested_action: 'Review recurring local tasks/processes during this hour. No automatic service or network changes.',
				risk: 'Low - advisory only.', approval_required: true
			}, out);
		}

		let idTp = 'recurring_traffic_peak_h' + hh;
		out.evaluated[idTp] = true;
		if (b.traffic_n >= minHour && typicalMedian != null) {
			let mean = b.traffic_sum * 1.0 / b.traffic_n;
			let threshold = typicalMedian * 1.5;
			if (threshold < 2000000) threshold = 2000000;
			if (mean >= threshold) {
				let ratioTp = typicalMedian > 0 ? mean / typicalMedian : 1;
				let conf = round2(clamp(0.35 + 0.25 * clamp((ratioTp - 1.5), 0, 2) + 0.03 * clamp(b.day_count - 2, 0, 4), 0, 0.75));
				emit({
					id: idTp, category: 'time_pattern', condition: 'recurring_traffic_peak',
					observation: sprintf('Average WAN traffic during the %02d:00-%02d:59 local hour was %s, about %sx the typical hourly median (%s) across %d day(s) and %d samples.',
						h, h, fmtValue('wan_total_bps', mean), formatNumber(ratioTp, 2), fmtValue('wan_total_bps', typicalMedian), b.day_count, b.traffic_n),
					evidence: [
						{ metric: 'hour_of_day', current: h, summary: sprintf('local hour %02d:00-%02d:59', h, h) },
						{ metric: 'wan_total_bps', current: round2(mean), baseline: round2(typicalMedian), summary: 'hour mean ' + fmtValue('wan_total_bps', mean) + ' vs typical ' + fmtValue('wan_total_bps', typicalMedian) },
						{ metric: 'hour_samples', current: b.traffic_n, summary: b.traffic_n + ' samples with WAN throughput in this hour' },
						{ metric: 'hour_days', current: b.day_count, baseline: minDays, summary: b.day_count + ' distinct local days observed' }
					],
					correlated_metrics: [], sample_count: b.traffic_n, confidence: conf, severity: 'low',
					estimated_impact: 'Higher bandwidth usage during this hour may increase contention for latency-sensitive traffic.',
					possible_causes: [ 'Regular streaming/download/backup activity', 'Household usage pattern' ],
					alternative_explanations: [ 'One-off large transfer on observed days', 'Short sample history' ],
					suggested_action: 'Review whether regular local traffic peaks align with desired usage; no shaping or policy changes are automated.',
					risk: 'Low - advisory only.', approval_required: true
				}, out);
			}
		}
	}
	return out;
}

export function evaluateAll(win, hours, ts, cfg) {
	let out = { triggers: [], evaluated: {} };
	let parts = [
		evalUploadBufferbloat(win, cfg),
		evalWifiCongestion(win, cfg),
		evalResourcePressure(win, cfg),
		evalWanLine(win, cfg),
		evalRecurring(hours, ts, cfg)
	];
	for (let p in parts) {
		for (let t in p.triggers) push(out.triggers, t);
		for (let k in p.evaluated) if (p.evaluated[k]) out.evaluated[k] = true;
	}
	return out;
}

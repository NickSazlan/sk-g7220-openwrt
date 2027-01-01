// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 4.4 - simulation-only historical replay and decision evaluation.
// Built on Phase 4.3 with: explicit bootstrap calibration-window safety,
// CLI checkpoint/resume + max-record cap in chunk mode, and bounded
// time-of-day reference evaluation metadata.
//
// This file is pure advisory/simulation logic plus a read-only CLI wrapper.
// It never executes a network or configuration action, never imports an
// action runner, and never modifies source telemetry or Phase 2/3 state.
// Default behavior without the new options remains Phase 4.3-compatible.

'use strict';

import { readfile, writefile, lsdir, lstat, popen } from 'fs';
import { sqrt } from 'math';

const PHASE = 4;
const MODE = 'simulation_only';

const ALLOWED_STATUSES = [ 'proposed', 'accepted_for_simulation', 'rejected', 'simulated', 'inconclusive' ];
const MATURITY_ORDER = [ 'insufficient', 'warming', 'usable', 'mature' ];

const SCENARIO_ORDER = [
	'upload_bufferbloat',
	'wifi_congestion_2g',
	'wifi_congestion_5g',
	'resource_pressure',
	'wan_line_degradation'
];

const CONDITION_BY_SCENARIO = {
	upload_bufferbloat: 'possible_upload_bufferbloat',
	wifi_congestion_2g: 'possible_wifi_congestion',
	wifi_congestion_5g: 'possible_wifi_congestion',
	resource_pressure: 'network_resource_pressure',
	wan_line_degradation: 'possible_wan_line_degradation'
};

const METRIC_KEYS = [
	'wan_up_bps', 'wan_down_bps', 'wan_total_bps',
	'ping_public_avg_ms', 'ping_public_jitter_ms', 'ping_public_loss_pct',
	'ping_tm_avg_ms', 'ping_tm_jitter_ms', 'ping_tm_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'conntrack_pct',
	'wifi_2g_busy_pct', 'wifi_2g_tx_retries_delta', 'wifi_2g_tx_failed_delta',
	'wifi_2g_clients', 'wifi_2g_noise_dbm', 'wifi_2g_avg_signal_dbm',
	'wifi_5g_busy_pct', 'wifi_5g_tx_retries_delta', 'wifi_5g_tx_failed_delta',
	'wifi_5g_clients', 'wifi_5g_noise_dbm', 'wifi_5g_avg_signal_dbm',
	'wifi_down_bps_total', 'wifi_up_bps_total', 'wifi_total_bps',
	'line_state', 'line_ping_ms', 'line_loss_pct'
];


// Phase 4.2 long-term reference key set and contamination guard thresholds.
const LT_METRIC_KEYS = [
	'wan_up_bps', 'wan_down_bps', 'wan_total_bps',
	'ping_public_avg_ms', 'ping_public_jitter_ms', 'ping_public_loss_pct',
	'ping_tm_avg_ms', 'ping_tm_jitter_ms', 'ping_tm_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'conntrack_pct',
	'wifi_2g_busy_pct', 'wifi_2g_tx_retries_delta', 'wifi_2g_tx_failed_delta', 'wifi_2g_clients', 'wifi_2g_noise_dbm',
	'wifi_5g_busy_pct', 'wifi_5g_tx_retries_delta', 'wifi_5g_tx_failed_delta', 'wifi_5g_clients', 'wifi_5g_noise_dbm',
	'wifi_total_bps', 'line_state', 'line_ping_ms', 'line_loss_pct'
];

const LT_GUARDS = {
	wan_up_bps: { dir: 'high', z: 3, minDelta: 1000000, floor: 2000000, minRatio: 1.5 },
	wan_down_bps: { dir: 'high', z: 3, minDelta: 3000000, floor: 6000000, minRatio: 2.0 },
	wan_total_bps: { dir: 'high', z: 3, minDelta: 3000000, floor: 6000000, minRatio: 1.8 },
	ping_public_avg_ms: { dir: 'high', z: 3, minDelta: 3, minRatio: 1.25 },
	ping_public_jitter_ms: { dir: 'high', z: 3, minDelta: 2, minRatio: 1.5 },
	ping_public_loss_pct: { dir: 'high', z: 3, minDelta: 1, floor: 1, minRatio: 1.5 },
	ping_tm_avg_ms: { dir: 'high', z: 3, minDelta: 3, minRatio: 1.25 },
	ping_tm_jitter_ms: { dir: 'high', z: 3, minDelta: 2, minRatio: 1.5 },
	ping_tm_loss_pct: { dir: 'high', z: 3, minDelta: 1, floor: 1, minRatio: 1.5 },
	cpu_busy_pct_avg: { dir: 'high', z: 3, minDelta: 15, floor: 50, minRatio: 1.5 },
	load1: { dir: 'high', z: 3, minDelta: 0.8, floor: 1.0, minRatio: 1.5 },
	mem_available_kb: { dir: 'low', z: 3, minDelta: 20000 },
	conntrack_count: { dir: 'high', z: 3, minDelta: 300, floor: 300, minRatio: 1.5 },
	conntrack_pct: { dir: 'high', z: 3, minDelta: 20, floor: 60, minRatio: 1.4 },
	wifi_2g_busy_pct: { dir: 'high', z: 3, minDelta: 10, floor: 40, minRatio: 1.4 },
	wifi_2g_tx_retries_delta: { dir: 'high', z: 3, minDelta: 10, floor: 10, minRatio: 1.5 },
	wifi_2g_tx_failed_delta: { dir: 'high', z: 3, minDelta: 2, floor: 2, minRatio: 1.5 },
	wifi_2g_clients: { dir: 'high', z: 4, minDelta: 50 },
	wifi_2g_noise_dbm: { dir: 'high', z: 3, minDelta: 5 },
	wifi_5g_busy_pct: { dir: 'high', z: 3, minDelta: 10, floor: 40, minRatio: 1.4 },
	wifi_5g_tx_retries_delta: { dir: 'high', z: 3, minDelta: 10, floor: 10, minRatio: 1.5 },
	wifi_5g_tx_failed_delta: { dir: 'high', z: 3, minDelta: 2, floor: 2, minRatio: 1.5 },
	wifi_5g_clients: { dir: 'high', z: 4, minDelta: 50 },
	wifi_5g_noise_dbm: { dir: 'high', z: 3, minDelta: 5 },
	wifi_total_bps: { dir: 'high', z: 3, minDelta: 2000000, floor: 2000000, minRatio: 1.5 },
	line_ping_ms: { dir: 'high', z: 3, minDelta: 5, floor: 30, minRatio: 1.3 },
	line_loss_pct: { dir: 'high', z: 3, minDelta: 1, floor: 1, minRatio: 1.5 }
};

const DEFAULTS = {
	records: 240,
	max_records: 1000,
	window_size: 60,
	min_samples: 30,
	expected_interval_s: 60,
	gap_threshold_s: 180,
	significant_gap_s: 300,
	max_missing_ratio: 0.15,
	min_paired_samples: 8,
	min_r: 0.5,
	simulation_min_confidence: 0.70,
	// Re-evaluate rolling windows at a bounded stride (final window always evaluated).
	eval_stride: 5,
	baseline_min_samples: 8,
	baseline_warmup_records: 30,
	baseline_mature_records: 180,
	// Phase 4.2 dual-baseline / contamination protection / persistence options
	lt_window: 120,
	lt_min_reference_samples: 30,
	lt_mature_samples: 90,
	lt_promote_samples: 60,
	lt_stats_refresh_evals: 3,
	lt_min_guard_samples: 4,
	persistent_min_observations: 3,
	persistent_min_duration_s: 120,
	recovery_healthy_evals: 3,
	// Phase 4.4 bootstrap calibration safety (opt-in; legacy default preserved)
	bootstrap_safety: 0,
	bootstrap_confirm_samples: 90,
	// Phase 4.4 time-of-day reference evaluation thresholds (descriptive only)
	tod_min_hours: 6,
	tod_min_samples_per_hour: 8
};

// ---------------------------------------------------------------------------
// Simulation-only descriptive action catalogue.
// These are data objects, not executable commands.
// ---------------------------------------------------------------------------
const ACTION_CATALOGUE = {
	sim_upload_queue_investigation: {
		id: 'sim_upload_queue_investigation',
		title: 'Recommend investigating upload queue behaviour',
		kind: 'investigation',
		description: 'Review upload traffic patterns and queueing indicators during upload bursts; no configuration change is proposed or executed.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: false,
		risk_level: 'low',
		reversibility: 'no_change_fully_reversible',
		potential_harm: 'No operational change is made; review activity itself has no network impact.',
		limitations: [ 'Cannot establish upload queueing as the cause from correlation alone.' ]
	},
	sim_wifi_congestion_review: {
		id: 'sim_wifi_congestion_review',
		title: 'Recommend reviewing Wi-Fi congestion evidence',
		kind: 'investigation',
		description: 'Review channel busy time, retries and client impact over multiple windows; respect existing alphawrt-chanheal behaviour. No channel or radio change is proposed or executed.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: false,
		risk_level: 'low',
		reversibility: 'no_change_fully_reversible',
		potential_harm: 'No operational change is made; no channel/radio setting is touched.',
		limitations: [ 'A single observation is not enough to justify a channel change.' ]
	},
	sim_resource_pressure_check: {
		id: 'sim_resource_pressure_check',
		title: 'Recommend checking resource pressure',
		kind: 'investigation',
		description: 'Review router CPU, memory, conntrack and local service/process activity together with network degradation indicators. No service restart or configuration change is proposed or executed.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: false,
		risk_level: 'low',
		reversibility: 'no_change_fully_reversible',
		potential_harm: 'No operational change is made; no service is restarted.',
		limitations: [ 'CPU correlation does not prove a CPU bottleneck.' ]
	},
	sim_wan_line_health_investigation: {
		id: 'sim_wan_line_health_investigation',
		title: 'Recommend investigating WAN line health',
		kind: 'investigation',
		description: 'Review existing line-monitor history and ONT/ISP line status manually. No PPPoE, WAN, GPON, VLAN or firewall change is proposed or executed.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: false,
		risk_level: 'low',
		reversibility: 'no_change_fully_reversible',
		potential_harm: 'No operational change is made; no WAN or optical configuration is touched.',
		limitations: [ 'PON/LOS/OMCI optical indicators are not available in the passive telemetry schema.' ]
	},
	hypothetical_upload_shaping_model: {
		id: 'hypothetical_upload_shaping_model',
		title: 'Hypothetical upload shaping model (not executed)',
		kind: 'hypothetical_model',
		description: 'Descriptive model placeholder for a future upload-only shaping study. It is not approved for execution and performs no action.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: true,
		risk_level: 'medium',
		reversibility: 'configuration_change_required_separate_approval',
		potential_harm: 'Any real shaping change could affect queues/latency if applied; this model executes nothing.',
		limitations: [ 'No intervention model calibrated; no throughput or latency improvement is estimated.' ]
	},
	hypothetical_channel_management_model: {
		id: 'hypothetical_channel_management_model',
		title: 'Hypothetical Wi-Fi channel management model (not executed)',
		kind: 'hypothetical_model',
		description: 'Descriptive model placeholder for a future channel-management study, coordinated with alphawrt-chanheal. It is not approved for execution and performs no action.',
		executable: false,
		simulation_only: true,
		requires_approval: true,
		approved_for_simulation: true,
		hypothetical: true,
		risk_level: 'medium',
		reversibility: 'configuration_change_required_separate_approval',
		potential_harm: 'A real radio change could disconnect clients; this model executes nothing.',
		limitations: [ 'No channel-change effect can be estimated from passive telemetry alone.' ]
	}
};

const SCENARIO_TO_ACTION = {
	upload_bufferbloat: 'sim_upload_queue_investigation',
	wifi_congestion_2g: 'sim_wifi_congestion_review',
	wifi_congestion_5g: 'sim_wifi_congestion_review',
	resource_pressure: 'sim_resource_pressure_check',
	wan_line_degradation: 'sim_wan_line_health_investigation'
};

// ---------------------------------------------------------------------------
// Small numeric / statistics helpers (no external dependencies).
// ---------------------------------------------------------------------------
function numOrNull(v) {
	if (v == null) return null;
	let t = type(v);
	if (t != 'int' && t != 'double' && t != 'string') return null;
	let s = trim('' + v);
	if (s == '' || !match(s, /^-?[0-9]+(\.[0-9]+)?$/)) return null;
	return +s;
}

function round1(v) {
	if (v == null) return null;
	return int(v * 10 + (v >= 0 ? 0.5 : -0.5)) * 0.1;
}

function round2(v) {
	if (v == null) return null;
	return int(v * 100 + (v >= 0 ? 0.5 : -0.5)) * 0.01;
}

function clampNum(v, lo, hi) {
	if (v < lo) return lo;
	if (v > hi) return hi;
	return v;
}

function containsValue(arr, val) {
	if (type(arr) != 'array') return false;
	for (let v in arr) if (v == val) return true;
	return false;
}

function fmtNumber(v, digits) {
	if (v == null) return 'n/a';
	if (digits == null) digits = 2;
	let m = 1;
	for (let i = 0; i < digits; i++) m *= 10;
	return '' + (int(v * m + (v >= 0 ? 0.5 : -0.5)) / (m * 1.0));
}

function formatLocal(ts) {
	if (ts == null) return null;
	let lt = localtime(ts);
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', lt.year, lt.mon, lt.mday, lt.hour, lt.min, lt.sec);
}

function sortNums(a) {
	let out = [];
	for (let v in a) if (v != null) push(out, v);
	for (let i = 1; i < length(out); i++) {
		let x = out[i], j = i - 1;
		while (j >= 0 && out[j] > x) { out[j + 1] = out[j]; j--; }
		out[j + 1] = x;
	}
	return out;
}

function medianArr(arr) {
	let a = sortNums(arr);
	if (length(a) == 0) return null;
	let n = length(a);
	return n % 2 ? a[(n - 1) / 2] : (a[n / 2 - 1] + a[n / 2]) * 0.5;
}

function medianMad(arr) {
	let vals = [];
	for (let v in arr) if (v != null) push(vals, v);
	if (length(vals) == 0) return { n: 0, median: null, mad: null, scaled_mad: null };
	let med = medianArr(vals);
	let devs = [];
	for (let v in vals) {
		let d = v - med;
		if (d < 0) d = -d;
		push(devs, d);
	}
	let md = medianArr(devs);
	return { n: length(vals), median: round2(med), mad: round2(md), scaled_mad: round2(md * 1.4826) };
}

function lastValid(arr) {
	if (type(arr) != 'array') return null;
	for (let i = length(arr) - 1; i >= 0; i--) if (arr[i] != null) return arr[i];
	return null;
}

function countValid(arr) {
	let n = 0;
	if (type(arr) == 'array') for (let v in arr) if (v != null) n++;
	return n;
}

function recentMean(arr, lookback) {
	let vals = [];
	if (type(arr) != 'array') return { mean: null, n: 0 };
	// Only the literal recent lookback positions count; missing recent samples
	// must not be silently filled with older stale values.
	let start = length(arr) - lookback;
	if (start < 0) start = 0;
	for (let i = start; i < length(arr); i++) {
		if (arr[i] != null) push(vals, arr[i]);
	}
	if (length(vals) == 0) return { mean: null, n: 0 };
	let sum = 0;
	for (let v in vals) sum += v;
	return { mean: sum * 1.0 / length(vals), n: length(vals) };
}

function windowGapCount(win, gapThreshold) {
	let n = 0;
	for (let i = 1; i < length(win); i++) {
		let gap = win[i].ts - win[i - 1].ts;
		if (gap > gapThreshold) n++;
	}
	return n;
}

// Recent lookback mean vs median/MAD baseline from earlier samples.
// Nulls are excluded, never treated as zero.
function excursion(arr, opts) {
	opts = opts || {};
	if (type(arr) != 'array' || length(arr) == 0) return { evaluated: false, high: false, low: false };
	let look = opts.lookback || 3;
	let m = length(arr);
	let baseEnd = m - look;
	if (baseEnd < 1) baseEnd = 1;
	let base = [];
	for (let i = 0; i < baseEnd && i < m; i++) if (arr[i] != null) push(base, arr[i]);
	let recentArr = arr;
	if (length(base) < 4) {
		let vals = [];
		for (let v in arr) if (v != null) push(vals, v);
		if (length(vals) < 4) return { evaluated: false, high: false, low: false };
		let split = length(vals) - look;
		if (split < 1) split = 1;
		base = [];
		for (let i = 0; i < split; i++) push(base, vals[i]);
		recentArr = [];
		for (let i = split; i < length(vals); i++) push(recentArr, vals[i]);
	}
	let bs = medianMad(base);
	if (bs.n < 3 || bs.median == null) return { evaluated: false, high: false, low: false };
	let rec = recentMean(recentArr, look);
	if (rec.n == 0) return { evaluated: false, high: false, low: false };
	let z = opts.z || 3;
	let minDelta = opts.minDelta == null ? 0 : opts.minDelta;
	let floor = opts.floor == null ? 0 : opts.floor;
	let minRatio = opts.minRatio == null ? 0 : opts.minRatio;
	let scaled = bs.scaled_mad == null ? 0 : bs.scaled_mad;
	let threshold = z * scaled;
	if (threshold < minDelta) threshold = minDelta;
	let diff = rec.mean - bs.median;
	let high = diff >= threshold;
	if (high && floor > 0 && rec.mean < floor) high = false;
	if (high && minRatio > 0 && bs.median > 0 && rec.mean < bs.median * minRatio) high = false;
	let low = (-diff) >= threshold;
	return {
		evaluated: true,
		high: high,
		low: low,
		median: bs.median,
		mad: bs.mad,
		scaled_mad: scaled,
		baseline_n: bs.n,
		recent_mean: round2(rec.mean),
		recent_n: rec.n,
		delta: round2(diff),
		threshold: round2(threshold),
		deviation_z: scaled > 0 ? round2(diff * 1.0 / scaled) : null
	};
}

function pearsonRange(xs, ys, lag, from, to) {
	let px = [], py = [];
	if (type(xs) != 'array' || type(ys) != 'array') return { r: null, n: 0 };
	let s = from < 0 ? 0 : from;
	let e = to > length(xs) ? length(xs) : to;
	for (let i = s; i < e; i++) {
		let j = i + lag;
		if (j < 0 || j >= length(ys) || j >= length(xs)) continue;
		let a = xs[i], b = ys[j];
		if (a == null || b == null) continue;
		push(px, a);
		push(py, b);
	}
	let n = length(px);
	if (n < 2) return { r: null, n: n };
	let sx = 0, sy = 0;
	for (let i = 0; i < n; i++) { sx += px[i]; sy += py[i]; }
	let mx = sx * 1.0 / n, my = sy * 1.0 / n;
	let sxx = 0, syy = 0, sxy = 0;
	for (let i = 0; i < n; i++) {
		let dx = px[i] - mx, dy = py[i] - my;
		sxx += dx * dx;
		syy += dy * dy;
		sxy += dx * dy;
	}
	if (sxx <= 1e-12 || syy <= 1e-12) return { r: null, n: n };
	let r = sxy * 1.0 / sqrt(sxx * syy);
	if (r > 1) r = 1;
	if (r < -1) r = -1;
	return { r: round2(r), raw_r: r, n: n };
}

function corrMultiArrays(xs, ys, minPaired, minR, lag) {
	if (lag == null) lag = 0;
	let m = length(xs);
	let whole = pearsonRange(xs, ys, lag, 0, m);
	let mid = int(m * 0.5);
	let older = pearsonRange(xs, ys, lag, 0, mid);
	let recent = pearsonRange(xs, ys, lag, mid, m);
	let halfMin = int(minPaired * 0.5);
	if (halfMin < 4) halfMin = 4;
	let support = 0;
	let wholeOk = whole.r != null && whole.n >= minPaired && whole.r >= minR;
	let olderOk = older.r != null && older.n >= halfMin && older.r >= minR - 0.1;
	let recentOk = recent.r != null && recent.n >= halfMin && recent.r >= minR - 0.1;
	if (wholeOk) support++;
	if (olderOk) support++;
	if (recentOk) support++;
	let repeated = wholeOk && (olderOk || recentOk);
	return {
		repeated: repeated,
		whole: { r: whole.r, n: whole.n },
		older: { r: older.r, n: older.n },
		recent: { r: recent.r, n: recent.n },
		support: support,
		lag: lag
	};
}

function confidenceFromEvidence(n, r, opts, options) {
	opts = opts || {};
	let minPaired = options.min_paired_samples || 8;
	let target = 30;
	if (n == null || n < minPaired) return 0;
	let span = target - minPaired;
	if (span < 1) span = 1;
	let frac = clampNum((n - minPaired) * 1.0 / span, 0, 1);
	let base = 0.25 + 0.7 * frac;
	let rStrength = 0.5;
	if (r != null) rStrength = clampNum((r - 0.4) * 1.0 / 0.6, 0, 1);
	let conf = base * (0.62 + 0.38 * rStrength);
	if (opts.evidenceFactor != null) conf *= opts.evidenceFactor;
	if (opts.windowGaps != null && opts.windowGaps > 0) {
		let penalty = 1 - 0.08 * opts.windowGaps;
		if (penalty < 0.6) penalty = 0.6;
		conf *= penalty;
	}
	if (n < 15) conf = conf < 0.6 ? conf : 0.6;
	if (n < target) conf = conf < 0.78 ? conf : 0.78;
	if (conf > 0.85) conf = 0.85;
	return round2(conf);
}

function confidenceLevelOf(conf) {
	if (conf == null) return 'insufficient';
	if (conf >= 0.7) return 'high';
	if (conf >= 0.4) return 'medium';
	return 'low';
}

function severityWeight(sev) {
	if (sev == 'high') return 1.0;
	if (sev == 'medium') return 0.6;
	if (sev == 'low') return 0.3;
	return 0;
}

// ---------------------------------------------------------------------------
// Metric extraction (preserves null/missing as null; never zero-fills).
// ---------------------------------------------------------------------------
function jitterPair(rec, prefix) {
	let mn = numOrNull(rec[prefix + '_min_ms']);
	let mx = numOrNull(rec[prefix + '_max_ms']);
	if (mn == null || mx == null || mx < mn) return null;
	return round2(mx - mn);
}

function extractMetrics(rec) {
	let m = {};
	for (let k in METRIC_KEYS) m[k] = numOrNull(rec[k]);
	m.ping_public_jitter_ms = jitterPair(rec, 'ping_public');
	m.ping_tm_jitter_ms = jitterPair(rec, 'ping_tm');
	if (m.wan_down_bps != null && m.wan_up_bps != null) m.wan_total_bps = m.wan_down_bps + m.wan_up_bps;
	else m.wan_total_bps = null;
	if (m.wifi_down_bps_total != null && m.wifi_up_bps_total != null) m.wifi_total_bps = m.wifi_down_bps_total + m.wifi_up_bps_total;
	else m.wifi_total_bps = null;
	let ctm = numOrNull(rec.conntrack_max);
	if (m.conntrack_count != null && ctm != null && ctm > 0) m.conntrack_pct = round1(m.conntrack_count * 100.0 / ctm);
	else m.conntrack_pct = null;
	return m;
}

// ---------------------------------------------------------------------------
// Telemetry replay: parse, validate, sort chronologically, bound window,
// detect gaps and preserve original timestamps/nulls.
// ---------------------------------------------------------------------------
function normalizeOptions(options) {
	let o = {};
	for (let k in DEFAULTS) o[k] = DEFAULTS[k];
	if (type(options) == 'object') {
		for (let k in DEFAULTS) {
			if (options[k] != null) o[k] = options[k];
		}
		o.now_ts = options.now_ts;
		o.action_overrides = options.action_overrides;
		o.metric_overrides_for_test = options.metric_overrides_for_test;
	}
	for (let k in [ 'records', 'max_records', 'window_size', 'min_samples', 'expected_interval_s',
		'gap_threshold_s', 'significant_gap_s', 'min_paired_samples', 'eval_stride',
		'baseline_min_samples', 'baseline_warmup_records', 'baseline_mature_records',
		'lt_window', 'lt_min_reference_samples', 'lt_mature_samples', 'lt_promote_samples',
		'lt_stats_refresh_evals', 'lt_min_guard_samples', 'persistent_min_observations',
		'persistent_min_duration_s', 'recovery_healthy_evals',
		'bootstrap_safety', 'bootstrap_confirm_samples', 'tod_min_hours', 'tod_min_samples_per_hour' ])
		o[k] = int(o[k]);
	o.max_missing_ratio = +o.max_missing_ratio;
	o.min_r = +o.min_r;
	o.simulation_min_confidence = +o.simulation_min_confidence;
	if (o.records < 1) o.records = 1;
	if (o.records > o.max_records) o.records = o.max_records;
	if (o.window_size < 4) o.window_size = 4;
	if (o.window_size > o.records) o.window_size = o.records;
	if (o.min_samples < 4) o.min_samples = 4;
	if (o.expected_interval_s < 1) o.expected_interval_s = 60;
	if (o.gap_threshold_s < o.expected_interval_s) o.gap_threshold_s = o.expected_interval_s + 1;
	if (o.significant_gap_s < o.gap_threshold_s) o.significant_gap_s = o.gap_threshold_s;
	if (o.eval_stride < 1) o.eval_stride = 5;
	if (o.lt_window < 30) o.lt_window = 30;
	if (o.lt_window > 360) o.lt_window = 360;
	if (o.lt_min_reference_samples < 8) o.lt_min_reference_samples = 8;
	if (o.lt_mature_samples < o.lt_min_reference_samples) o.lt_mature_samples = o.lt_min_reference_samples;
	if (o.lt_promote_samples < 10) o.lt_promote_samples = 10;
	if (o.lt_stats_refresh_evals < 1) o.lt_stats_refresh_evals = 1;
	if (o.lt_min_guard_samples < 4) o.lt_min_guard_samples = 4;
	if (o.persistent_min_observations < 2) o.persistent_min_observations = 2;
	if (o.persistent_min_duration_s < 0) o.persistent_min_duration_s = 0;
	if (o.recovery_healthy_evals < 2) o.recovery_healthy_evals = 2;
	if (o.bootstrap_safety != 0) o.bootstrap_safety = 1;
	if (o.bootstrap_confirm_samples < 1) o.bootstrap_confirm_samples = 90;
	if (o.tod_min_hours < 1) o.tod_min_hours = 6;
	if (o.tod_min_samples_per_hour < 1) o.tod_min_samples_per_hour = 8;
	return o;
}

function replayTelemetry(telemetryText, options) {
	let text = telemetryText == null ? '' : '' + telemetryText;
	let lines = split(text, '\n');
	let parsed = [];
	let invalidCount = 0;
	let invalidDetails = [];
	let duplicates = 0;
	for (let i = 0; i < length(lines); i++) {
		let line = lines[i];
		if (trim(line) == '') continue;
		let obj = null;
		try { obj = json(line); } catch (e) { obj = null; }
		if (obj == null || type(obj) != 'object') {
			invalidCount++;
			if (length(invalidDetails) < 20) push(invalidDetails, { line: i + 1, reason: 'invalid_json_object' });
			continue;
		}
		let ts = numOrNull(obj.ts);
		if (ts == null) {
			invalidCount++;
			if (length(invalidDetails) < 20) push(invalidDetails, { line: i + 1, reason: 'missing_or_invalid_ts' });
			continue;
		}
		push(parsed, { ts: ts, metrics: extractMetrics(obj) });
	}
	// Chronological stable sort by ts.
	for (let i = 1; i < length(parsed); i++) {
		let x = parsed[i], j = i - 1;
		while (j >= 0 && parsed[j].ts > x.ts) { parsed[j + 1] = parsed[j]; j--; }
		parsed[j + 1] = x;
	}
	// Drop duplicate timestamps deterministically (keep first sorted occurrence).
	let unique = [];
	for (let i = 0; i < length(parsed); i++) {
		if (length(unique) > 0 && parsed[i].ts == unique[length(unique) - 1].ts) {
			duplicates++;
			continue;
		}
		push(unique, parsed[i]);
	}
	let truncated = 0;
	let kept = unique;
	if (length(unique) > options.records) {
		truncated = length(unique) - options.records;
		kept = [];
		let start = length(unique) - options.records;
		for (let i = start; i < length(unique); i++) push(kept, unique[i]);
	}
	let gaps = [];
	let gapCount = 0;
	let maxGapS = 0;
	let missingEstimate = 0;
	let significantGaps = false;
	let significantReasons = [];
	for (let i = 1; i < length(kept); i++) {
		let delta = kept[i].ts - kept[i - 1].ts;
		if (delta > options.gap_threshold_s) {
			gapCount++;
			if (delta > maxGapS) maxGapS = delta;
			let missed = int(delta * 1.0 / options.expected_interval_s) - 1;
			if (missed < 0) missed = 0;
			missingEstimate += missed;
			let significant = delta > options.significant_gap_s;
			if (significant) significantGaps = true;
			if (length(gaps) < 50) push(gaps, {
				from_ts: kept[i - 1].ts,
				to_ts: kept[i].ts,
				gap_s: delta,
				expected_missing_records: missed,
				significant: significant
			});
		}
	}
	let expectedSlots = 0;
	let durationS = 0;
	if (length(kept) >= 2) {
		durationS = kept[length(kept) - 1].ts - kept[0].ts;
		expectedSlots = int(durationS * 1.0 / options.expected_interval_s) + 1;
	} else if (length(kept) == 1) {
		expectedSlots = 1;
	}
	let missingRatio = expectedSlots > 0 ? missingEstimate * 1.0 / expectedSlots : 0;
	if (missingRatio > options.max_missing_ratio) {
		significantGaps = true;
		push(significantReasons, 'missing_ratio_above_threshold');
	}
	if (gapCount > 0 && maxGapS > options.significant_gap_s) push(significantReasons, 'gap_above_significant_threshold');
	let metricAvailability = {};
	for (let k in METRIC_KEYS) {
		let samples = 0, nulls = 0;
		for (let r in kept) {
			if (r.metrics[k] != null) samples++; else nulls++;
		}
		metricAvailability[k] = { samples: samples, nulls: nulls, available: samples > 0, total: length(kept) };
	}
	return {
		records: kept,
		invalid_count: invalidCount,
		invalid_details: invalidDetails,
		duplicate_timestamps_skipped: duplicates,
		source_valid_records: length(unique),
		truncated_records: truncated,
		first_ts: length(kept) > 0 ? kept[0].ts : null,
		last_ts: length(kept) > 0 ? kept[length(kept) - 1].ts : null,
		duration_s: durationS,
		expected_slots: expectedSlots,
		missing_estimated_records: missingEstimate,
		missing_ratio: round2(missingRatio),
		gaps: gaps,
		gap_count: gapCount,
		max_gap_s: maxGapS,
		significant_gaps: significantGaps,
		significant_reasons: significantReasons,
		metric_availability: metricAvailability
	};
}

function deriveMaturityFromRecords(records, options) {
	if (records == null) return 'insufficient';
	if (records < options.baseline_min_samples) return 'insufficient';
	if (records < options.baseline_warmup_records) return 'warming';
	if (records < options.baseline_mature_records) return 'usable';
	return 'mature';
}

function maturityRank(m) {
	for (let i = 0; i < length(MATURITY_ORDER); i++) if (MATURITY_ORDER[i] == m) return i;
	return -1;
}

function buildContext(inputs, replay, options, replayRecordCount) {
	let p2s = inputs && inputs.phase2_state ? inputs.phase2_state : null;
	let p2i = inputs && inputs.phase2_insights ? inputs.phase2_insights : null;
	let p3s = inputs && inputs.phase3_state ? inputs.phase3_state : null;
	let p3a = inputs && inputs.phase3_advisories ? inputs.phase3_advisories : null;
	let p2 = { available: false, state_available: p2s != null, insights_available: p2i != null };
	if (p2s || p2i) {
		p2.available = true;
		p2.records_processed = p2s && p2s.processed_records != null ? p2s.processed_records : (p2i && p2i.records_processed != null ? p2i.records_processed : null);
		let dq = p2i && p2i.data_quality ? p2i.data_quality : {};
		p2.maturity = dq.baseline_maturity != null ? dq.baseline_maturity : deriveMaturityFromRecords(p2.records_processed, options);
		p2.maturity_source = 'phase2_insights';
		p2.time_of_day_ready = dq.time_of_day_ready != null ? dq.time_of_day_ready : null;
		p2.gaps = p2s && p2s.gap_count != null ? p2s.gap_count : (dq.gaps != null ? dq.gaps : null);
		p2.max_gap_s = p2s && p2s.max_gap_s != null ? p2s.max_gap_s : (dq.max_gap_s != null ? dq.max_gap_s : null);
		p2.invalid_lines = p2s && p2s.invalid_lines != null ? p2s.invalid_lines : (dq.invalid_lines != null ? dq.invalid_lines : null);
		p2.missing_metric_counts = dq.missing_metric_counts != null ? dq.missing_metric_counts : (p2s && p2s.metric_nulls ? p2s.metric_nulls : {});
	} else {
		p2.maturity = null;
		p2.maturity_source = 'unavailable';
	}
	let p3 = { available: false, state_available: p3s != null, advisories_available: p3a != null, advisories: [] };
	if (p3s || p3a) {
		p3.available = true;
		p3.records_processed = p3a && p3a.records_processed != null ? p3a.records_processed : (p3s && p3s.processed_records != null ? p3s.processed_records : null);
		p3.window_samples = p3a && p3a.window_samples != null ? p3a.window_samples : (p3s && p3s.window && type(p3s.window.ts) == 'array' ? length(p3s.window.ts) : null);
		p3.gaps = p3s && p3s.gap_count != null ? p3s.gap_count : null;
		p3.max_gap_s = p3s && p3s.max_gap_s != null ? p3s.max_gap_s : null;
		p3.invalid_lines = p3s && p3s.invalid_lines != null ? p3s.invalid_lines : null;
		p3.active_count = p3a && p3a.active_count != null ? p3a.active_count : 0;
		p3.resolved_count = p3a && p3a.resolved_count != null ? p3a.resolved_count : 0;
		if (p3a && type(p3a.advisories) == 'array') {
			for (let a in p3a.advisories) {
				if (length(p3.advisories) >= 20) break;
				push(p3.advisories, {
					id: a.id,
					condition: a.condition,
					status: a.status,
					category: a.category,
					confidence: a.confidence,
					confidence_level: a.confidence_level,
					severity: a.severity,
					first_seen: a.first_seen,
					last_seen: a.last_seen,
					occurrences: a.occurrences,
					resolved_at: a.resolved_at
				});
			}
		}
	}
	let replayCount = replayRecordCount != null ? replayRecordCount : (replay != null && replay.records != null ? length(replay.records) : 0);
	let replayMaturity = deriveMaturityFromRecords(replayCount, options);
	let finalMaturity = replayMaturity;
	let basis = 'replay_record_count';
	if (p2.maturity != null && maturityRank(p2.maturity) >= 0) {
		if (maturityRank(p2.maturity) < maturityRank(replayMaturity)) {
			finalMaturity = p2.maturity;
			basis = 'lower_of_phase2_and_replay';
		} else {
			finalMaturity = replayMaturity;
			basis = 'lower_of_phase2_and_replay';
		}
	}
	return {
		phase2: p2,
		phase3: p3,
		replay_maturity: replayMaturity,
		baseline_maturity: finalMaturity,
		baseline_maturity_basis: basis
	};
}

function findPhase3Advisory(ctx, scenario) {
	let cond = CONDITION_BY_SCENARIO[scenario];
	let refs = [];
	for (let a in ctx.phase3.advisories) {
		if (a.condition == cond) {
			if (match(scenario, /^wifi_congestion_(2g|5g)$/)) {
				let band = substr(scenario, length(scenario) - 2);
				if (a.id != null && index(a.id, band) < 0) continue;
			}
			push(refs, a);
		}
	}
	return refs;
}

// ---------------------------------------------------------------------------
// Scenario evaluation helpers.
// ---------------------------------------------------------------------------
function metricArray(win, key) {
	let a = [];
	for (let r in win) push(a, r.metrics[key]);
	return a;
}

function metricStatus(win, keys) {
	let out = {};
	for (let k in keys) {
		let arr = metricArray(win, k);
		let samples = 0, nulls = 0;
		for (let v in arr) { if (v != null) samples++; else nulls++; }
		let recentStart = length(arr) - 3;
		if (recentStart < 0) recentStart = 0;
		let recentSamples = 0;
		for (let i = recentStart; i < length(arr); i++) if (arr[i] != null) recentSamples++;
		out[k] = { key: k, samples: samples, nulls: nulls, recent_samples: recentSamples, available: samples > 0 };
	}
	return out;
}

function evidenceItem(metric, ex, label) {
	let item = {
		metric: metric,
		role: label || 'supporting_excursion',
		current: ex.recent_mean == null ? null : round2(ex.recent_mean),
		baseline: ex.median == null ? null : round2(ex.median),
		mad: ex.mad == null ? null : round2(ex.mad),
		delta: ex.delta == null ? null : round2(ex.delta),
		deviation_z: ex.deviation_z == null ? null : round2(ex.deviation_z),
		recent_samples: ex.recent_n,
		baseline_samples: ex.baseline_n,
		summary: metric + ': recent ' + fmtNumber(ex.recent_mean, 2) + ', baseline median ' + fmtNumber(ex.median, 2)
	};
	return item;
}

function corrEvidence(metricA, metricB, corr) {
	return {
		metric_a: metricA,
		metric_b: metricB,
		role: 'repeated_correlation',
		pearson_r: corr.whole.r,
		paired_samples: corr.whole.n,
		repeated_windows: corr.support,
		window_r: { whole: corr.whole.r, older: corr.older.r, recent: corr.recent.r },
		summary: metricA + ' vs ' + metricB + ': r=' + fmtNumber(corr.whole.r, 2) + ' (n=' + corr.whole.n + ')'
	};
}

function impactStat(metric, ex) {
	if (ex == null || !ex.evaluated || ex.median == null || ex.recent_mean == null) return null;
	return {
		metric: metric,
		recent_mean: round2(ex.recent_mean),
		baseline_median: round2(ex.median),
		delta: round2(ex.recent_mean - ex.median),
		recent_samples: ex.recent_n,
		baseline_samples: ex.baseline_n,
		note: 'Observed in replay window; association only, not a causal effect of any action.'
	};
}


// ---------------------------------------------------------------------------
// Phase 4.2: dual baseline (short-term window + long-term quarantined reference).
// ---------------------------------------------------------------------------
function zeroHourArray() {
	let a = [];
	for (let i = 0; i < 24; i++) push(a, 0);
	return a;
}

function createLtState(options) {
	let lt = {
		metrics: {}, stats: {}, dirty: true, trusted_once: false, eval_since_refresh: 0,
		global_suspicion: false, last_record_ts: null,
		calibration: {
			enabled: options != null && options.bootstrap_safety === 1,
			manifest_present: false, manifest_valid: false,
			state: (options != null && options.bootstrap_safety === 1) ? 'no_manifest' : 'not_enabled',
			reasons: [], manifest: null, provenance: null,
			start_ts: null, end_ts: null, metrics_covered: [],
			cal_records: 0, cal_first_ts: null, cal_last_ts: null, cal_prev_ts: null,
			cal_max_gap_s: 0, cal_gap_events: 0, cal_health_failures: [],
			cal_invalid_seen: false, cal_window_failed: false,
			seeded_metrics: 0, confirmed_events: 0, reset_events: 0
		},
		totals: {
			accepted_samples: 0, quarantined_samples: 0, promoted_samples: 0, promotion_events: 0,
			missing_samples: 0, blocked_by_suspicion: 0, blocked_by_unreliable: 0, unreliable_records: 0
		}
	};
	for (let k in LT_METRIC_KEYS) {
		lt.metrics[k] = {
			samples: [], candidate: [], accepted: 0, quarantined: 0, promoted: 0, missing: 0,
			last_updated_ts: null, last_promotion_ts: null, last_missing_ts: null,
			calibrated: false, calibration_confirmed: false, confirm_clean: 0,
			cal_missing: 0, cal_values: [], cal_hour_counts: zeroHourArray(), cal_hour_sums: zeroHourArray(),
			hour_counts: zeroHourArray(), hour_sums: zeroHourArray()
		};
		lt.stats[k] = { n: 0, median: null, mad: null, scaled_mad: null, maturity: 'insufficient', trust: 'untrusted', confidence: 0, bootstrap_status: 'legacy' };
	}
	return lt;
}

// ---------------------------------------------------------------------------
// Phase 4.4: explicit bootstrap calibration manifest validation and helpers.
// ---------------------------------------------------------------------------
function validLtMetricKey(k) {
	for (let i = 0; i < length(LT_METRIC_KEYS); i++) if (LT_METRIC_KEYS[i] == k) return true;
	return false;
}

function configureLtCalibration(lt, inputs, options) {
	if (lt == null || lt.calibration == null) return;
	let cal = lt.calibration;
	cal.enabled = options.bootstrap_safety === 1;
	if (!cal.enabled) {
		cal.state = 'not_enabled';
		cal.reasons = [];
		return;
	}
	let man = inputs && type(inputs.calibration_manifest) == 'object' ? inputs.calibration_manifest : null;
	if (man == null) {
		cal.manifest_present = false;
		cal.manifest_valid = false;
		cal.state = 'no_manifest';
		cal.reasons = [ 'calibration_manifest_absent' ];
		return;
	}
	cal.manifest_present = true;
	let reasons = [];
	let start = numOrNull(man.start_ts);
	let end = numOrNull(man.end_ts);
	if (numOrNull(man.schema) != 1) push(reasons, 'schema_must_be_1');
	if (man.reference_origin != 'explicit_calibration') push(reasons, 'reference_origin_must_be_explicit_calibration');
	if (start == null || end == null) push(reasons, 'start_ts_and_end_ts_required');
	else if (end <= start) push(reasons, 'end_ts_must_exceed_start_ts');
	if (type(man.attested_by) != 'string' || trim(man.attested_by) == '') push(reasons, 'operator_attestation_required');
	if (type(man.attestation) != 'string' || trim(man.attestation) == '') push(reasons, 'attestation_text_required');
	if (man.source_sha256 != null) {
		if (type(man.source_sha256) != 'string' || match(man.source_sha256, /^[0-9a-fA-F]{64}$/) == null) push(reasons, 'source_sha256_must_be_64_hex');
	}
	let covered = [];
	let map = {};
	if (type(man.metrics) != 'array' || length(man.metrics) == 0) {
		push(reasons, 'metrics_array_required');
	} else {
		for (let m in man.metrics) {
			if (m == '*') {
				for (let k in LT_METRIC_KEYS) { map[k] = true; push(covered, k); }
			} else if (type(m) == 'string' && validLtMetricKey(m)) {
				if (!map[m]) { map[m] = true; push(covered, m); }
			} else {
				push(reasons, 'invalid_metric_in_calibration_manifest:' + ('' + m));
			}
		}
	}
	if (length(reasons) > 0) {
		cal.manifest_valid = false;
		cal.state = 'manifest_invalid';
		cal.reasons = reasons;
		cal.manifest = {
			start_ts: start, end_ts: end,
			attested_by: man.attested_by == null ? null : '' + man.attested_by,
			attestation: man.attestation == null ? null : '' + man.attestation,
			source_sha256: man.source_sha256 == null ? null : '' + man.source_sha256,
			metrics: man.metrics
		};
		return;
	}
	cal.manifest_valid = true;
	cal.state = 'collecting';
	cal.reasons = [];
	cal.start_ts = start;
	cal.end_ts = end;
	cal.metrics_covered = covered;
	cal.metrics_map = map;
	cal.manifest = {
		schema: 1,
		reference_origin: 'explicit_calibration',
		start_ts: start, end_ts: end,
		start_local: formatLocal(start), end_local: formatLocal(end),
		metrics: man.metrics,
		covered_metrics_count: length(covered),
		attested_by: '' + man.attested_by,
		attestation: '' + man.attestation,
		source_sha256: man.source_sha256 == null ? null : '' + man.source_sha256
	};
	cal.provenance = {
		reference_origin: 'explicit_calibration',
		manifest_schema: 1,
		attested_by: '' + man.attested_by,
		attestation: '' + man.attestation,
		source_sha256: man.source_sha256 == null ? null : '' + man.source_sha256,
		calibration_start_ts: start,
		calibration_end_ts: end,
		calibration_start_local: formatLocal(start),
		calibration_end_local: formatLocal(end),
		validation: 'pending'
	};
}

function normalizeLtMetricFields(lt) {
	if (lt == null || lt.metrics == null) return;
	for (let k in LT_METRIC_KEYS) {
		let m = lt.metrics[k];
		if (m == null) continue;
		if (m.calibrated == null) m.calibrated = false;
		if (m.calibration_confirmed == null) m.calibration_confirmed = false;
		if (m.confirm_clean == null) m.confirm_clean = 0;
		if (m.cal_missing == null) m.cal_missing = 0;
		if (m.cal_values == null) m.cal_values = [];
		if (m.cal_hour_counts == null) m.cal_hour_counts = zeroHourArray();
		if (m.cal_hour_sums == null) m.cal_hour_sums = zeroHourArray();
		if (m.hour_counts == null) m.hour_counts = zeroHourArray();
		if (m.hour_sums == null) m.hour_sums = zeroHourArray();
	}
	if (lt.calibration == null) {
		lt.calibration = {
			enabled: false, manifest_present: false, manifest_valid: false, state: 'not_enabled',
			reasons: [], manifest: null, provenance: null,
			start_ts: null, end_ts: null, metrics_covered: [], cal_records: 0,
			cal_first_ts: null, cal_last_ts: null, cal_prev_ts: null, cal_max_gap_s: 0,
			cal_gap_events: 0, cal_health_failures: [], cal_invalid_seen: false,
			cal_window_failed: false, seeded_metrics: 0, confirmed_events: 0, reset_events: 0
		};
	}
}

function recordHourBucket(counts, sums, ts, v) {
	let lt = localtime(ts);
	if (lt == null || lt.hour == null) return;
	let h = lt.hour;
	if (h < 0 || h > 23) return;
	counts[h] = (counts[h] || 0) + 1;
	sums[h] = (sums[h] || 0) + v;
}

function resetUnconfirmedCalibration(lt, reason) {
	if (lt == null || lt.calibration == null || lt.calibration.enabled !== true) return;
	let didReset = false;
	for (let k in LT_METRIC_KEYS) {
		let m = lt.metrics[k];
		if (m == null || m.calibrated !== true || m.calibration_confirmed === true) continue;
		if ((m.confirm_clean || 0) > 0) didReset = true;
		m.confirm_clean = 0;
	}
	if (didReset) lt.calibration.reset_events = (lt.calibration.reset_events || 0) + 1;
}

let refreshLtStats = null;

function sealLtCalibration(lt, options) {
	if (lt == null || lt.calibration == null) return;
	let cal = lt.calibration;
	if (cal.enabled !== true || cal.state != 'collecting') return;
	let reasons = [];
	if (cal.cal_invalid_seen === true) push(reasons, 'corrupt_records_in_calibration_window');
	if (cal.cal_records < options.lt_min_reference_samples) push(reasons, 'calibration_records_below_minimum(' + cal.cal_records + '<' + options.lt_min_reference_samples + ')');
	if (cal.cal_gap_events > 0 || cal.cal_max_gap_s > options.gap_threshold_s) push(reasons, 'calibration_gap_or_unreliable_data(max_gap_s=' + cal.cal_max_gap_s + ')');
	if (cal.cal_first_ts == null || cal.cal_last_ts == null) push(reasons, 'calibration_window_empty');
	else {
		let tol = options.expected_interval_s;
		if (cal.cal_first_ts > cal.start_ts + tol) push(reasons, 'calibration_window_start_not_covered');
		if (cal.cal_last_ts < cal.end_ts - tol) push(reasons, 'calibration_window_end_not_covered');
	}
	if (length(cal.cal_health_failures) > 0) push(reasons, 'calibration_health_check_failed:' + join(',', cal.cal_health_failures));
	// per-metric sample sufficiency for covered metrics
	let covered = cal.metrics_covered || [];
	for (let k in covered) {
		let m = lt.metrics[k];
		let total = cal.cal_records;
		let miss = m.cal_missing || 0;
		let valid = total - miss;
		if (valid < options.lt_min_reference_samples) push(reasons, 'calibration_metric_samples_below_minimum:' + k + '(' + valid + '<' + options.lt_min_reference_samples + ')');
		else if (total > 0 && (miss * 1.0 / total) > options.max_missing_ratio) push(reasons, 'calibration_metric_missing_ratio_too_high:' + k);
	}
	if (length(reasons) > 0) {
		cal.state = 'window_failed';
		cal.cal_window_failed = true;
		cal.reasons = reasons;
		if (cal.provenance != null) cal.provenance.validation = 'rejected';
		return;
	}
	// Seed calibrated metrics from the last lt_window calibration samples only.
	let seeded = 0;
	for (let k in covered) {
		let m = lt.metrics[k];
		let vals = m.cal_values || [];
		let start = length(vals) > options.lt_window ? length(vals) - options.lt_window : 0;
		let seedSamples = [];
		for (let i = start; i < length(vals); i++) push(seedSamples, vals[i]);
		m.samples = seedSamples;
		m.candidate = [];
		m.calibrated = true;
		m.calibration_confirmed = false;
		m.confirm_clean = 0;
		m.cal_seeded_ts = cal.cal_last_ts;
		m.hour_counts = m.cal_hour_counts;
		m.hour_sums = m.cal_hour_sums;
		lt.stats[k] = { n: length(seedSamples), median: null, mad: null, scaled_mad: null, maturity: 'insufficient', trust: 'untrusted', confidence: 0, bootstrap_status: 'calibrated_awaiting_confirmation' };
		seeded++;
	}
	cal.seeded_metrics = seeded;
	cal.state = 'awaiting_confirmation';
	if (cal.provenance != null) cal.provenance.validation = 'accepted';
	lt.dirty = true;
	refreshLtStats(lt, options, true);
}

refreshLtStats = function(lt, options, force) {
	if (lt == null) return;
	if (!force && lt.trusted_once && lt.eval_since_refresh < options.lt_stats_refresh_evals) return;
	for (let k in LT_METRIC_KEYS) {
		let m = lt.metrics[k];
		let st;
		if (length(m.samples) == 0) {
			st = { n: 0, median: null, mad: null, scaled_mad: null, maturity: 'insufficient', trust: 'untrusted', confidence: 0, bootstrap_status: 'legacy' };
		} else {
			let mm = medianMad(m.samples);
			let n = mm.n;
			let maturity = 'insufficient';
			if (n >= options.lt_min_reference_samples) maturity = n >= options.lt_mature_samples ? 'mature' : 'usable';
			else if (n >= 8) maturity = 'warming';
			let trust = (n >= options.lt_min_reference_samples && mm.median != null) ? 'trusted' : (n >= 8 ? 'provisional' : 'untrusted');
			let conf = 0;
			if (n >= 8) {
				let span = options.lt_mature_samples - 8;
				if (span < 1) span = 1;
				conf = 0.25 + 0.65 * clampNum((n - 8) * 1.0 / span, 0, 1);
				conf = conf > 0.9 ? 0.9 : conf;
			}
			st = {
				n: n, median: mm.median, mad: mm.mad, scaled_mad: mm.scaled_mad,
				maturity: maturity, trust: trust, confidence: round2(conf), bootstrap_status: 'legacy'
			};
		}
		if (lt.calibration != null && lt.calibration.enabled === true) {
			if (m.calibrated !== true) {
				st.trust = 'untrusted';
				st.bootstrap_status = 'uncalibrated';
			} else if (m.calibration_confirmed !== true) {
				if (st.trust == 'trusted') st.trust = 'provisional';
				if (maturityRank(st.maturity) > maturityRank('usable')) st.maturity = 'usable';
				if (st.confidence != null && st.confidence > 0.5) st.confidence = 0.5;
				st.bootstrap_status = 'calibrated_awaiting_confirmation';
			} else {
				st.bootstrap_status = 'confirmed';
			}
		}
		lt.stats[k] = st;
		if (st.trust == 'trusted') lt.trusted_once = true;
	}
	lt.dirty = false;
	lt.eval_since_refresh = 0;
};

function ltStatFor(lt, key) {
	if (lt == null || lt.stats == null) return null;
	return lt.stats[key] == null ? null : lt.stats[key];
}

function ltExcursionFromStats(arr, opts, st) {
	opts = opts || {};
	if (type(arr) != 'array' || st == null || st.median == null) return { evaluated: false, high: false, low: false };
	let look = opts.lookback || 3;
	let rec = recentMean(arr, look);
	if (rec.n == 0) return { evaluated: false, high: false, low: false };
	let z = opts.z || 3;
	let minDelta = opts.minDelta == null ? 0 : opts.minDelta;
	let floor = opts.floor == null ? 0 : opts.floor;
	let minRatio = opts.minRatio == null ? 0 : opts.minRatio;
	let scaled = st.scaled_mad == null ? 0 : st.scaled_mad;
	let threshold = z * scaled;
	if (threshold < minDelta) threshold = minDelta;
	let diff = rec.mean - st.median;
	let high = diff >= threshold;
	if (high && floor > 0 && rec.mean < floor) high = false;
	if (high && minRatio > 0 && st.median > 0 && rec.mean < st.median * minRatio) high = false;
	let low = (-diff) >= threshold;
	return {
		evaluated: true, high: high, low: low,
		median: st.median, mad: st.mad, scaled_mad: scaled, baseline_n: st.n,
		recent_mean: round2(rec.mean), recent_n: rec.n, delta: round2(diff), threshold: round2(threshold),
		deviation_z: scaled > 0 ? round2(diff * 1.0 / scaled) : null,
		baseline_type: 'long_term', baseline_maturity: st.maturity, baseline_trust: st.trust
	};
}

function referenceExcursion(arr, opts, lt, key) {
	let st = excursion(arr, opts);
	let lstat = ltStatFor(lt, key);
	if (lstat != null && lstat.n >= 4 && lstat.median != null) {
		let lex = ltExcursionFromStats(arr, opts, lstat);
		if (lex.evaluated) {
			lex.short_term_median = st.median;
			lex.short_term_high = st.high;
			lex.short_term_evaluated = st.evaluated;
			lex.long_term_maturity = lstat.maturity;
			lex.long_term_trust = lstat.trust;
			return lex;
		}
	}
	st.baseline_type = 'short_term';
	st.short_term_median = st.median;
	st.short_term_high = st.high;
	st.short_term_evaluated = st.evaluated;
	st.long_term_median = null;
	st.long_term_maturity = 'insufficient';
	st.long_term_trust = 'untrusted';
	return st;
}

function compareBaselines(arr, opts, lt, key) {
	let st = excursion(arr, opts);
	let lstat = ltStatFor(lt, key);
	let lex = null;
	if (lstat != null && lstat.n >= 4 && lstat.median != null) {
		lex = ltExcursionFromStats(arr, opts, lstat);
		if (!lex.evaluated) lex = null;
	}
	let ref = lex != null ? lex : st;
	if (lex == null) {
		ref.baseline_type = 'short_term';
		ref.short_term_median = st.median;
		ref.short_term_high = st.high;
		ref.short_term_evaluated = st.evaluated;
		ref.long_term_median = null;
		ref.long_term_maturity = 'insufficient';
		ref.long_term_trust = 'untrusted';
	}
	return {
		metric: key,
		reference_used: ref.baseline_type,
		reference: ref,
		short_term: {
			evaluated: st.evaluated, median: st.median, mad: st.mad, scaled_mad: st.scaled_mad,
			recent_mean: st.recent_mean, high: st.high, low: st.low,
			deviation_z: st.deviation_z == null ? null : st.deviation_z, baseline_n: st.baseline_n
		},
		long_term: lex == null ? null : {
			evaluated: true, median: lex.median, mad: lex.mad, scaled_mad: lex.scaled_mad,
			recent_mean: lex.recent_mean, high: lex.high, low: lex.low,
			deviation_z: lex.deviation_z == null ? null : lex.deviation_z, baseline_n: lex.baseline_n,
			maturity: lstat.maturity, trust: lstat.trust, confidence: lstat.confidence
		}
	};
}

function guardExceeded(value, key, st) {
	if (value == null || st == null || st.median == null) return false;
	if (key == 'line_state') return value != 5;
	let g = LT_GUARDS[key];
	if (g == null) return false;
	let scaled = st.scaled_mad == null ? 0 : st.scaled_mad;
	let threshold = (g.z || 3) * scaled;
	let minDelta = g.minDelta == null ? 0 : g.minDelta;
	if (threshold < minDelta) threshold = minDelta;
	let diff = (g.dir == 'low') ? (st.median - value) : (value - st.median);
	let exceeded = diff >= threshold;
	if (exceeded && g.dir != 'low' && g.floor != null && value < g.floor) exceeded = false;
	if (exceeded && g.dir != 'low' && g.minRatio != null && st.median > 0 && value < st.median * g.minRatio) exceeded = false;
	return exceeded;
}

function addCalHealthFailure(cal, reason) {
	for (let r in cal.cal_health_failures) if (r == reason) return;
	if (length(cal.cal_health_failures) < 20) push(cal.cal_health_failures, reason);
}

function calibrationHealthCheck(lt, rec) {
	let cal = lt.calibration;
	let ls = rec.metrics['line_state'];
	let loss = rec.metrics['line_loss_pct'];
	let ping = rec.metrics['ping_public_avg_ms'];
	let ploss = rec.metrics['ping_public_loss_pct'];
	if (ls == null || ls != 5) addCalHealthFailure(cal, 'line_state_not_connected_or_missing');
	if (loss == null || loss > 0) addCalHealthFailure(cal, 'line_loss_nonzero_or_missing');
	if (ping == null || ping > 100) addCalHealthFailure(cal, 'ping_public_avg_out_of_healthy_range_or_missing');
	if (ploss == null || ploss > 0) addCalHealthFailure(cal, 'ping_public_loss_nonzero_or_missing');
}

let updateLtForRecord = null;

function processLtRecord(lt, rec, ts, options) {
	if (lt == null) return;
	normalizeLtMetricFields(lt);
	let cal = lt.calibration;
	if (cal == null || cal.enabled !== true) {
		updateLtForRecord(lt, rec, ts, options);
		return;
	}
	if (cal.state == 'collecting') {
		if (ts < cal.start_ts) {
			cal.state = 'window_failed';
			cal.cal_window_failed = true;
			push(cal.reasons, 'record_before_calibration_start');
			if (cal.provenance != null) cal.provenance.validation = 'rejected';
			updateLtForRecord(lt, rec, ts, options);
			return;
		}
		if (ts <= cal.end_ts) {
			if (cal.cal_prev_ts != null) {
				let d = ts - cal.cal_prev_ts;
				if (d > options.gap_threshold_s) {
					cal.cal_gap_events++;
					if (d > cal.cal_max_gap_s) cal.cal_max_gap_s = d;
				}
			}
			cal.cal_prev_ts = ts;
			if (cal.cal_first_ts == null) cal.cal_first_ts = ts;
			cal.cal_last_ts = ts;
			cal.cal_records++;
			for (let k in cal.metrics_covered) {
				let m = lt.metrics[k];
				let v = rec.metrics[k];
				if (v == null) { m.cal_missing = (m.cal_missing || 0) + 1; continue; }
				push(m.cal_values, v);
				let maxStored = options.lt_window * 2;
				if (length(m.cal_values) > maxStored) m.cal_values = slice(m.cal_values, length(m.cal_values) - maxStored);
				recordHourBucket(m.cal_hour_counts, m.cal_hour_sums, ts, v);
			}
			calibrationHealthCheck(lt, rec);
			lt.last_record_ts = ts;
			if (ts >= cal.end_ts) sealLtCalibration(lt, options);
			return;
		}
		// First online record after calibration window: seal before processing.
		sealLtCalibration(lt, options);
	}
	updateLtForRecord(lt, rec, ts, options);
	if (cal.state == 'awaiting_confirmation') {
		let any = false, all = true;
		for (let k in cal.metrics_covered) {
			any = true;
			let m = lt.metrics[k];
			if (!(m != null && m.calibrated === true && m.calibration_confirmed === true)) { all = false; break; }
		}
		if (any && all) cal.state = 'confirmed';
	}
}

updateLtForRecord = function(lt, rec, ts, options) {
	let gap = lt.last_record_ts != null && (ts - lt.last_record_ts) > options.gap_threshold_s;
	if (gap) {
		lt.totals.unreliable_records++;
		resetUnconfirmedCalibration(lt, 'gap');
	}
	lt.last_record_ts = ts;
	let activeSuspicion = lt.global_suspicion === true;
	if (activeSuspicion) {
		for (let k in LT_METRIC_KEYS) lt.metrics[k].candidate = [];
		resetUnconfirmedCalibration(lt, 'suspicion');
	}
	for (let k in LT_METRIC_KEYS) {
		let m = lt.metrics[k];
		let v = rec.metrics[k];
		if (v == null) {
			m.missing++; lt.totals.missing_samples++; m.last_missing_ts = ts;
			continue;
		}
		if (activeSuspicion) {
			m.quarantined++; lt.totals.quarantined_samples++; lt.totals.blocked_by_suspicion++;
			continue;
		}
		if (gap) {
			m.quarantined++; lt.totals.quarantined_samples++; lt.totals.blocked_by_unreliable++;
			continue;
		}
		let st = lt.stats[k];
		let canGuard = st != null && st.n >= (options.lt_min_guard_samples || 4) && st.median != null;
		if (canGuard && guardExceeded(v, k, st)) {
			m.quarantined++; lt.totals.quarantined_samples++;
			push(m.candidate, v);
			let maxCand = options.lt_promote_samples * 2;
			if (length(m.candidate) > maxCand) m.candidate = slice(m.candidate, length(m.candidate) - maxCand);
			if (length(m.candidate) >= options.lt_promote_samples) {
				let cnt = length(m.candidate);
				for (let cv in m.candidate) {
					push(m.samples, cv);
					if (length(m.samples) > options.lt_window) m.samples = slice(m.samples, length(m.samples) - options.lt_window);
				}
				m.promoted += cnt; lt.totals.promoted_samples += cnt; lt.totals.promotion_events++;
				m.last_promotion_ts = ts;
				m.candidate = [];
				m.dirty = true; lt.dirty = true;
			}
			continue;
		}
		push(m.samples, v);
		if (length(m.samples) > options.lt_window) m.samples = slice(m.samples, length(m.samples) - options.lt_window);
		m.accepted++; lt.totals.accepted_samples++; m.last_updated_ts = ts;
		m.candidate = [];
		recordHourBucket(m.hour_counts, m.hour_sums, ts, v);
		if (lt.calibration != null && lt.calibration.enabled === true &&
			m.calibrated === true && m.calibration_confirmed !== true) {
			m.confirm_clean = (m.confirm_clean || 0) + 1;
			if (m.confirm_clean >= options.bootstrap_confirm_samples) {
				m.calibration_confirmed = true;
				m.calibration_confirmed_ts = ts;
				lt.calibration.confirmed_events = (lt.calibration.confirmed_events || 0) + 1;
				lt.dirty = true;
			}
		}
		m.dirty = true; lt.dirty = true;
	}
};

function updateLtSuspicion(lt, states, trackers, options) {
	let suspicious = false;
	for (let s in SCENARIO_ORDER) {
		if (states[s] != null && states[s].active === true) suspicious = true;
		let tr = trackers[s];
		if (tr != null && tr.classification != 'resolved') suspicious = true;
	}
	lt.global_suspicion = suspicious;
	if (suspicious) {
		for (let k in LT_METRIC_KEYS) lt.metrics[k].candidate = [];
		resetUnconfirmedCalibration(lt, 'suspicion');
	}
}

function calibrationSummary(lt, options) {
	let cal = lt.calibration == null ? {} : lt.calibration;
	let enabled = cal.enabled === true;
	let reasons = cal.reasons == null ? [] : cal.reasons;
	let state = enabled ? (cal.state == null ? 'no_manifest' : cal.state) : 'not_enabled';
	let covered = cal.metrics_covered == null ? [] : cal.metrics_covered;
	let seeded = 0, confirmed = 0, awaiting = 0;
	for (let k in covered) {
		let m = lt.metrics[k];
		if (m != null && m.calibrated === true) {
			seeded++;
			if (m.calibration_confirmed === true) confirmed++; else awaiting++;
		}
	}
	if (enabled && state == 'awaiting_confirmation' && seeded > 0 && confirmed >= seeded) state = 'confirmed';
	return {
		bootstrap_safety_enabled: enabled,
		manifest_present: cal.manifest_present === true,
		manifest_valid: cal.manifest_valid === true,
		state: state,
		reasons: reasons,
		reference_origin: cal.manifest && cal.manifest.reference_origin != null ? cal.manifest.reference_origin : null,
		manifest: cal.manifest == null ? null : cal.manifest,
		provenance: cal.provenance == null ? null : cal.provenance,
		calibration_window: {
			start_ts: cal.start_ts == null ? null : cal.start_ts,
			end_ts: cal.end_ts == null ? null : cal.end_ts,
			start_local: formatLocal(cal.start_ts),
			end_local: formatLocal(cal.end_ts),
			records_collected: cal.cal_records == null ? 0 : cal.cal_records,
			first_ts: cal.cal_first_ts == null ? null : cal.cal_first_ts,
			last_ts: cal.cal_last_ts == null ? null : cal.cal_last_ts,
			max_gap_s: cal.cal_max_gap_s == null ? 0 : cal.cal_max_gap_s,
			gap_events: cal.cal_gap_events == null ? 0 : cal.cal_gap_events,
			health_failures: cal.cal_health_failures == null ? [] : cal.cal_health_failures
		},
		metrics_covered: covered,
		metrics_seeded: seeded,
		metrics_confirmed: confirmed,
		metrics_awaiting_confirmation: awaiting,
		confirmation_samples_required: options.bootstrap_confirm_samples,
		confirmation_reset_events: cal.reset_events == null ? 0 : cal.reset_events,
		confirmed_events: cal.confirmed_events == null ? 0 : cal.confirmed_events,
		bootstrap_risk_unconfirmed: enabled && (seeded == 0 || confirmed < seeded),
		note: enabled
			? 'Bootstrap calibration safety enabled; unconfirmed or uncalibrated long-term references are untrusted/provisional and rejected by the safety gate.'
			: 'Legacy Phase 4.3 behavior (bootstrap calibration safety disabled).'
	};
}

function ltSummary(lt, options) {
	let metrics = {};
	let trusted = 0, provisional = 0, untrusted = 0, insufficient = 0;
	let todMetricsWithCoverage = 0;
	for (let k in LT_METRIC_KEYS) {
		let m = lt.metrics[k];
		let st = lt.stats[k] == null ? { n: 0, median: null, mad: null, scaled_mad: null, maturity: 'insufficient', trust: 'untrusted', confidence: 0, bootstrap_status: 'legacy' } : lt.stats[k];
		if (st.trust == 'trusted') trusted++;
		else if (st.trust == 'provisional') provisional++;
		else if (st.trust == 'untrusted') untrusted++;
		if (st.maturity == 'insufficient') insufficient++;
		let hc = m.hour_counts == null ? zeroHourArray() : m.hour_counts;
		let hs = m.hour_sums == null ? zeroHourArray() : m.hour_sums;
		let hourCounts = [], hourMeans = [];
		let hoursCovered = 0, hoursWithMin = 0;
		for (let h = 0; h < 24; h++) {
			let c = hc[h] == null ? 0 : hc[h];
			let mean = c > 0 ? round2((hs[h] || 0) * 1.0 / c) : null;
			push(hourCounts, c);
			push(hourMeans, mean);
			if (c > 0) hoursCovered++;
			if (c >= options.tod_min_samples_per_hour) hoursWithMin++;
		}
		if (hoursWithMin >= options.tod_min_hours) todMetricsWithCoverage++;
		metrics[k] = {
			n: st.n, median: st.median, mad: st.mad, maturity: st.maturity, trust: st.trust, confidence: st.confidence,
			bootstrap_status: st.bootstrap_status == null ? 'legacy' : st.bootstrap_status,
			calibrated: m.calibrated === true,
			calibration_confirmed: m.calibration_confirmed === true,
			confirmation_clean_samples: m.confirm_clean == null ? 0 : m.confirm_clean,
			hours_covered: hoursCovered,
			hours_with_min_samples: hoursWithMin,
			hour_sample_counts: hourCounts,
			hour_means: hourMeans,
			accepted: m.accepted, quarantined: m.quarantined, promoted: m.promoted, missing: m.missing,
			candidate_samples: length(m.candidate), last_updated_ts: m.last_updated_ts, last_promotion_ts: m.last_promotion_ts
		};
	}
	let totals = {};
	for (let k in lt.totals) totals[k] = lt.totals[k];
	return {
		short_term_window_size: options.window_size,
		long_term_window_limit: options.lt_window,
		min_reference_samples: options.lt_min_reference_samples,
		mature_reference_samples: options.lt_mature_samples,
		promote_candidate_samples: options.lt_promote_samples,
		reference_policy: 'short-term rolling median/MAD tracks current conditions; long-term reference learns only from healthy eligible samples, quarantines threshold exceedances/active suspicion/unreliable gaps, and promotes stable candidate shifts after sufficient clean candidate samples with no active suspicion',
		metrics: metrics,
		totals: totals,
		trust_summary: {
			trusted_metrics: trusted, provisional_metrics: provisional,
			untrusted_metrics: untrusted, insufficient_metrics: insufficient
		},
		has_trusted_reference: trusted > 0,
		global_suspicion_active: lt.global_suspicion === true,
		calibration: calibrationSummary(lt, options),
		time_of_day: {
			basis: 'descriptive_evaluation_only_no_stratified_reference_active',
			min_hours_required: options.tod_min_hours,
			min_samples_per_hour: options.tod_min_samples_per_hour,
			metrics_total: length(LT_METRIC_KEYS),
			metrics_with_sufficient_coverage: todMetricsWithCoverage,
			note: 'Bounded per-hour accepted-sample counts/means for evaluating future time-of-day stratification; no behavior change to reference selection or trust.'
		}
	};
}

function buildScenarioState(scenario, win, ctx, options, parts, lt) {
	let required = parts.required_metrics || [];
	let status = metricStatus(win, required);
	let missing = [];
	let insufficient = [];
	for (let k in required) {
		let st = status[k];
		if (st == null || st.samples == 0) push(missing, k);
		else if (st.samples < options.min_samples) push(insufficient, k);
	}
	let recentMissing = [];
	for (let k in required) {
		let st = status[k];
		if (st == null || st.recent_samples == 0) push(recentMissing, k);
	}
	let active = parts.active ? true : false;
	let supporting = parts.supporting_evidence || [];
	// Attach Phase 3 advisory context when present.
	let refs = findPhase3Advisory(ctx, scenario);
	for (let a in refs) {
		push(supporting, {
			role: 'phase3_advisory_context',
			advisory_id: a.id,
			condition: a.condition,
			status: a.status,
			confidence: a.confidence,
			severity: a.severity,
			summary: 'Phase 3 context: ' + a.id + ' status=' + a.status + ' confidence=' + a.confidence
		});
	}
	let validReq = 0, sufficientReq = 0;
	for (let k in required) {
		let st = status[k];
		if (st != null && st.samples > 0) validReq++;
		if (st != null && st.samples >= options.min_samples) sufficientReq++;
	}
	let completenessScore = 0;
	if (length(required) > 0) {
		completenessScore = validReq * 1.0 / length(required);
		let sampleFactor = length(win) >= options.min_samples ? 1.0 : length(win) * 1.0 / options.min_samples;
		completenessScore *= sampleFactor;
	}
	let confidence = active ? (parts.confidence == null ? 0 : parts.confidence) : 0;
	let severity = active ? (parts.severity || 'medium') : 'none';
	let comps = parts.baseline_comparisons || [];
	let refMetrics = [];
	let refMaturity = 'mature';
	let refTrusted = true;
	let refConf = 1;
	for (let k in required) {
		let lst = ltStatFor(lt, k);
		let lm = lst == null ? 'insufficient' : lst.maturity;
		let ltr = lst == null ? 'untrusted' : lst.trust;
		let lc = lst == null ? 0 : lst.confidence;
		push(refMetrics, {
			metric: k, n: lst == null ? 0 : lst.n, median: lst == null ? null : lst.median,
			mad: lst == null ? null : lst.mad, maturity: lm, trust: ltr, confidence: lc
		});
		if (maturityRank(lm) < maturityRank(refMaturity)) refMaturity = lm;
		if (!(maturityRank(lm) >= maturityRank('usable') && ltr == 'trusted')) refTrusted = false;
		if (lc < refConf) refConf = lc;
	}
	let refUsed = 'short_term';
	if (length(comps) > 0 && comps[0].reference_used != null) refUsed = comps[0].reference_used;
	else if (refTrusted) refUsed = 'long_term';
	return {
		scenario: scenario,
		condition: CONDITION_BY_SCENARIO[scenario],
		active: active,
		required_metrics: required,
		required_metric_status: status,
		missing_required_metrics: missing,
		insufficient_required_metrics: insufficient,
		recent_missing_required_metrics: recentMissing,
		supporting_evidence: supporting,
		conflicting_evidence: parts.conflicting_evidence || [],
		notes: parts.notes || [],
		data_completeness: {
			window_records: length(win),
			window_size: options.window_size,
			min_samples_required: options.min_samples,
			required_metrics_count: length(required),
			required_metrics_available: validReq,
			required_metrics_sufficient: sufficientReq,
			missing_required_metrics: missing,
			insufficient_required_metrics: insufficient,
			recent_missing_required_metrics: recentMissing,
			completeness_score: round2(completenessScore),
			incomplete_window: length(win) < options.window_size,
			final_window_gap_events: windowGapCount(win, options.gap_threshold_s)
		},
		baseline_maturity: ctx.baseline_maturity,
		baseline_integrity: {
			reference_used: refUsed,
			required_reference_metrics: refMetrics,
			reference_maturity: refMaturity,
			reference_trusted: refTrusted,
			reference_confidence: length(required) > 0 ? round2(refConf) : 0
		},
		baseline_comparisons: comps,
		confidence: confidence,
		confidence_level: confidenceLevelOf(confidence),
		severity: severity,
		impact_stats: parts.impact_stats || []
	};
}

function evalUploadScenario(win, ctx, options, lt) {
	let required = [ 'wan_up_bps', 'ping_public_avg_ms' ];
	let upArr = metricArray(win, 'wan_up_bps');
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let upCmp = compareBaselines(upArr, { lookback: 3, z: 3, minDelta: 1000000, floor: 2000000, minRatio: 1.5 }, lt, 'wan_up_bps');
	let latCmp = compareBaselines(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 }, lt, 'ping_public_avg_ms');
	let upEx = upCmp.reference;
	let latEx = latCmp.reference;
	let corr = corrMultiArrays(upArr, pingArr, options.min_paired_samples, options.min_r, 0);
	let active = upEx.evaluated && upEx.high && latEx.evaluated && latEx.high && corr.repeated;
	let supporting = [];
	let conflicting = [];
	let notes = [];
	if (upEx.evaluated) push(supporting, evidenceItem('wan_up_bps', upEx, 'upload_excursion'));
	if (latEx.evaluated) push(supporting, evidenceItem('ping_public_avg_ms', latEx, 'latency_excursion'));
	if (corr.whole.r != null) push(supporting, corrEvidence('wan_up_bps', 'ping_public_avg_ms', corr));
	let lineArr = metricArray(win, 'line_state');
	let lossArr = metricArray(win, 'line_loss_pct');
	let ls = lastValid(lineArr);
	let lineLossEx = referenceExcursion(lossArr, { lookback: 3, z: 3, minDelta: 1, floor: 1, minRatio: 1.5 }, lt, 'line_loss_pct');
	if (active && ((ls != null && ls != 5) || (lineLossEx.evaluated && lineLossEx.high))) {
		push(conflicting, {
			code: 'wan_line_degraded',
			metrics: [ 'line_state', 'line_loss_pct' ],
			detail: 'WAN line indicators degraded (line_state=' + (ls == null ? 'unknown' : ls) + ', line_loss recent=' + (lineLossEx.recent_mean == null ? 'unknown' : lineLossEx.recent_mean) + '); latency rise may be line-related rather than upload'
		});
	}
	if (active && !(ls != null || lineLossEx.evaluated)) push(notes, 'line health indicators unavailable; treated as unknown, not normal');
	let conf = active ? confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: windowGapCount(win, options.gap_threshold_s) }, options) : 0;
	let sev = 'medium';
	if (active && latEx.recent_mean != null && latEx.recent_mean >= 80) sev = 'high';
	let impacts = [];
	let ist = impactStat('ping_public_avg_ms', latEx);
	if (ist != null) push(impacts, ist);
	let ist2 = impactStat('wan_up_bps', upEx);
	if (ist2 != null) push(impacts, ist2);
	return buildScenarioState('upload_bufferbloat', win, ctx, options, {
		required_metrics: required,
		active: active,
		supporting_evidence: supporting,
		conflicting_evidence: conflicting,
		notes: notes,
		severity: sev,
		confidence: conf,
		impact_stats: impacts,
		baseline_comparisons: [ upCmp, latCmp ]
	}, lt);
}

function evalWifiScenario(win, ctx, options, lt, band) {
	let busyKey = 'wifi_' + band + '_busy_pct';
	let retryKey = 'wifi_' + band + '_tx_retries_delta';
	let failedKey = 'wifi_' + band + '_tx_failed_delta';
	let clientKey = 'wifi_' + band + '_clients';
	let noiseKey = 'wifi_' + band + '_noise_dbm';
	let required = [ busyKey, retryKey, clientKey ];
	let busyArr = metricArray(win, busyKey);
	let retryArr = metricArray(win, retryKey);
	let clientArr = metricArray(win, clientKey);
	let busyCmp = compareBaselines(busyArr, { lookback: 3, z: 3, minDelta: 10, floor: 40, minRatio: 1.4 }, lt, busyKey);
	let retCmp = compareBaselines(retryArr, { lookback: 3, z: 3, minDelta: 10, floor: 10, minRatio: 1.5 }, lt, retryKey);
	let busyEx = busyCmp.reference;
	let retEx = retCmp.reference;
	let corr = corrMultiArrays(busyArr, retryArr, options.min_paired_samples, options.min_r, 0);
	let active = busyEx.evaluated && busyEx.high && retEx.evaluated && retEx.high && corr.repeated;
	let clientsLast = lastValid(clientArr);
	let supporting = [];
	let conflicting = [];
	let notes = [];
	if (busyEx.evaluated) push(supporting, evidenceItem(busyKey, busyEx, 'busy_time_excursion'));
	if (retEx.evaluated) push(supporting, evidenceItem(retryKey, retEx, 'retry_excursion'));
	if (corr.whole.r != null) push(supporting, corrEvidence(busyKey, retryKey, corr));
	if (clientsLast != null) push(supporting, {
		role: 'associated_clients',
		metric: clientKey,
		current: clientsLast,
		summary: clientKey + ': ' + clientsLast + ' client(s) associated'
	});
	let failedEx = referenceExcursion(metricArray(win, failedKey), { lookback: 3, z: 3, minDelta: 2, floor: 2, minRatio: 1.5 }, lt, failedKey);
	if (failedEx.evaluated) push(supporting, evidenceItem(failedKey, failedEx, 'tx_failed_excursion'));
	let noiseEx = referenceExcursion(metricArray(win, noiseKey), { lookback: 3, z: 3, minDelta: 5, minRatio: 0 }, lt, noiseKey);
	if (noiseEx.evaluated) push(supporting, evidenceItem(noiseKey, noiseEx, 'noise_observation'));
	if (active && clientsLast != null && clientsLast <= 0) {
		push(conflicting, {
			code: 'no_active_clients',
			metrics: [ clientKey ],
			detail: 'No associated clients reported; congestion impact on clients cannot be supported'
		});
	}
	let tpCmp = compareBaselines(metricArray(win, 'wifi_total_bps'), { lookback: 3, z: 3, minDelta: 2000000 }, lt, 'wifi_total_bps');
	let tpEx = tpCmp.reference;
	let throughputDrop = false;
	if (tpEx.evaluated && tpEx.median != null && tpEx.median > 0 && tpEx.recent_mean != null && tpEx.recent_mean <= tpEx.median * 0.65) throughputDrop = true;
	if (tpEx.evaluated) push(supporting, evidenceItem('wifi_total_bps', tpEx, throughputDrop ? 'throughput_below_baseline' : 'throughput_observation'));
	let conf = active ? confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: windowGapCount(win, options.gap_threshold_s) }, options) : 0;
	let sev = 'medium';
	if (active && ((busyEx.recent_mean != null && busyEx.recent_mean >= 70 && (failedEx.evaluated && failedEx.high)) || throughputDrop)) sev = 'high';
	let impacts = [];
	let i1 = impactStat(busyKey, busyEx); if (i1 != null) push(impacts, i1);
	let i2 = impactStat(retryKey, retEx); if (i2 != null) push(impacts, i2);
	if (tpEx.evaluated && tpEx.median != null && tpEx.recent_mean != null) push(impacts, {
		metric: 'wifi_total_bps',
		recent_mean: round2(tpEx.recent_mean),
		baseline_median: round2(tpEx.median),
		delta: round2(tpEx.recent_mean - tpEx.median),
		recent_samples: tpEx.recent_n,
		baseline_samples: tpEx.baseline_n,
		note: 'Observed in replay window; association only, not a causal effect of any action.'
	});
	return buildScenarioState('wifi_congestion_' + band, win, ctx, options, {
		required_metrics: required,
		active: active,
		supporting_evidence: supporting,
		conflicting_evidence: conflicting,
		notes: notes,
		severity: sev,
		confidence: conf,
		impact_stats: impacts,
		baseline_comparisons: [ busyCmp, retCmp, tpCmp ]
	}, lt);
}

function evalResourceScenario(win, ctx, options, lt) {
	let required = [ 'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'ping_public_avg_ms', 'wan_total_bps' ];
	let cpuArr = metricArray(win, 'cpu_busy_pct_avg');
	let loadArr = metricArray(win, 'load1');
	let memArr = metricArray(win, 'mem_available_kb');
	let ctArr = metricArray(win, 'conntrack_count');
	let ctPctArr = metricArray(win, 'conntrack_pct');
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let wanArr = metricArray(win, 'wan_total_bps');
	let cpuCmp = compareBaselines(cpuArr, { lookback: 3, z: 3, minDelta: 15, floor: 50, minRatio: 1.5 }, lt, 'cpu_busy_pct_avg');
	let loadCmp = compareBaselines(loadArr, { lookback: 3, z: 3, minDelta: 0.8, floor: 1.0, minRatio: 1.5 }, lt, 'load1');
	let memCmp = compareBaselines(memArr, { lookback: 3, z: 3, minDelta: 20000 }, lt, 'mem_available_kb');
	let ctCmp = compareBaselines(ctArr, { lookback: 3, z: 3, minDelta: 300, floor: 300, minRatio: 1.5 }, lt, 'conntrack_count');
	let cpuEx = cpuCmp.reference;
	let loadEx = loadCmp.reference;
	let memEx = memCmp.reference;
	let ctEx = ctCmp.reference;
	let ctPct = lastValid(ctPctArr);
	let pingCmp = compareBaselines(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 }, lt, 'ping_public_avg_ms');
	let pingEx = pingCmp.reference;
	let support = 0;
	if (loadEx.evaluated && loadEx.high) support++;
	if (memEx.evaluated && memEx.low) support++;
	if (ctEx.evaluated && ctEx.high) support++;
	if (ctPct != null && ctPct >= 70) support++;
	let corrA = corrMultiArrays(cpuArr, wanArr, options.min_paired_samples, options.min_r, 0);
	let corrB = corrMultiArrays(cpuArr, pingArr, options.min_paired_samples, options.min_r, 0);
	let corr = corrA;
	let corrBName = 'wan_total_bps';
	if (corrB.repeated && (!corrA.repeated || (corrB.whole.r != null && corrA.whole.r != null && corrB.whole.r > corrA.whole.r))) {
		corr = corrB;
		corrBName = 'ping_public_avg_ms';
	}
	let active = cpuEx.evaluated && cpuEx.high && support >= 1 && pingEx.evaluated && pingEx.high && corr.repeated;
	let supporting = [];
	let conflicting = [];
	let notes = [];
	if (cpuEx.evaluated) push(supporting, evidenceItem('cpu_busy_pct_avg', cpuEx, 'cpu_excursion'));
	if (loadEx.evaluated) push(supporting, evidenceItem('load1', loadEx, 'load_excursion'));
	if (memEx.evaluated) push(supporting, evidenceItem('mem_available_kb', memEx, 'memory_observation'));
	if (ctEx.evaluated) push(supporting, evidenceItem('conntrack_count', ctEx, 'conntrack_excursion'));
	if (ctPct != null) push(supporting, { role: 'conntrack_usage', metric: 'conntrack_pct', current: ctPct, summary: 'conntrack table ' + ctPct + ' % of maximum' });
	if (pingEx.evaluated) push(supporting, evidenceItem('ping_public_avg_ms', pingEx, 'network_degradation'));
	if (corr.whole.r != null) push(supporting, corrEvidence('cpu_busy_pct_avg', corrBName, corr));
	if (active && support < 1) push(conflicting, { code: 'no_supporting_resource_signal', metrics: [ 'load1', 'mem_available_kb', 'conntrack_count' ], detail: 'CPU excursion lacked supporting resource evidence' });
	let conf = active ? confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: windowGapCount(win, options.gap_threshold_s) }, options) : 0;
	let sev = 'medium';
	if (active && ((cpuEx.recent_mean != null && cpuEx.recent_mean >= 85) || (pingEx.recent_mean != null && pingEx.recent_mean >= 80))) sev = 'high';
	let impacts = [];
	let i1 = impactStat('cpu_busy_pct_avg', cpuEx); if (i1 != null) push(impacts, i1);
	let i2 = impactStat('ping_public_avg_ms', pingEx); if (i2 != null) push(impacts, i2);
	return buildScenarioState('resource_pressure', win, ctx, options, {
		required_metrics: required,
		active: active,
		supporting_evidence: supporting,
		conflicting_evidence: conflicting,
		notes: notes,
		severity: sev,
		confidence: conf,
		impact_stats: impacts,
		baseline_comparisons: [ cpuCmp, pingCmp, loadCmp, memCmp, ctCmp ]
	}, lt);
}

function evalWanLineScenario(win, ctx, options, lt) {
	let required = [ 'ping_public_avg_ms', 'line_state', 'line_ping_ms', 'line_loss_pct' ];
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let linePingArr = metricArray(win, 'line_ping_ms');
	let lineLossArr = metricArray(win, 'line_loss_pct');
	let lineStateArr = metricArray(win, 'line_state');
	let pingCmp = compareBaselines(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 }, lt, 'ping_public_avg_ms');
	let linePingCmp = compareBaselines(linePingArr, { lookback: 3, z: 3, minDelta: 5, floor: 30, minRatio: 1.3 }, lt, 'line_ping_ms');
	let lineLossCmp = compareBaselines(lineLossArr, { lookback: 3, z: 3, minDelta: 1, floor: 1, minRatio: 1.5 }, lt, 'line_loss_pct');
	let pingEx = pingCmp.reference;
	let linePingEx = linePingCmp.reference;
	let lineLossEx = lineLossCmp.reference;
	let ls = lastValid(lineStateArr);
	let lineDegraded = (ls != null && ls != 5) || (lineLossEx.evaluated && lineLossEx.high) || (linePingEx.evaluated && linePingEx.high);
	let wanDegraded = pingEx.evaluated && pingEx.high;
	let corrPing = corrMultiArrays(linePingArr, pingArr, options.min_paired_samples, options.min_r, 0);
	let corrLoss = corrMultiArrays(lineLossArr, metricArray(win, 'ping_public_loss_pct'), options.min_paired_samples, options.min_r, 0);
	let corr = corrPing;
	let corrMetricB = 'ping_public_avg_ms';
	if (corrLoss.repeated && (!corrPing.repeated || (corrLoss.whole.r != null && corrPing.whole.r != null && corrLoss.whole.r > corrPing.whole.r))) {
		corr = corrLoss;
		corrMetricB = 'ping_public_loss_pct';
	}
	let strongDirect = (ls != null && ls != 5) || (lineLossEx.evaluated && lineLossEx.high);
	let active = lineDegraded && wanDegraded && (corr.repeated || strongDirect);
	let supporting = [];
	let conflicting = [];
	let notes = [];
	if (ls != null) push(supporting, { role: 'line_state', metric: 'line_state', current: ls, baseline: 5, summary: 'line_state=' + ls + ' (5 = connected as observed in line monitor)' });
	if (linePingEx.evaluated) push(supporting, evidenceItem('line_ping_ms', linePingEx, 'line_ping_excursion'));
	if (lineLossEx.evaluated) push(supporting, evidenceItem('line_loss_pct', lineLossEx, 'line_loss_excursion'));
	if (pingEx.evaluated) push(supporting, evidenceItem('ping_public_avg_ms', pingEx, 'wan_latency_excursion'));
	if (corr.whole.r != null) push(supporting, corrEvidence('line_ping_ms', corrMetricB, corr));
	if (active && !corr.repeated && !strongDirect) push(conflicting, { code: 'weak_line_correlation', metrics: [ 'line_ping_ms', 'line_loss_pct', 'ping_public_avg_ms' ], detail: 'Line and WAN indicators lacked repeated correlation' });
	if (active && ls == null && !lineLossEx.evaluated) push(conflicting, { code: 'line_state_unknown', metrics: [ 'line_state', 'line_loss_pct' ], detail: 'Line state unavailable and no line loss excursion available' });
	let conf = 0;
	if (active) {
		if (corr.repeated) conf = confidenceFromEvidence(corr.whole.n, corr.whole.r, { windowGaps: windowGapCount(win, options.gap_threshold_s) }, options);
		else conf = confidenceFromEvidence(countValid(pingArr), 0.6, { evidenceFactor: 0.85, windowGaps: windowGapCount(win, options.gap_threshold_s) }, options);
	}
	let sev = 'medium';
	if (active && ((ls != null && ls != 5) || (lineLossEx.evaluated && lineLossEx.high && lineLossEx.recent_mean >= 5) || (pingEx.recent_mean != null && pingEx.recent_mean >= 100))) sev = 'high';
	let impacts = [];
	let i1 = impactStat('ping_public_avg_ms', pingEx); if (i1 != null) push(impacts, i1);
	let i2 = impactStat('line_loss_pct', lineLossEx); if (i2 != null) push(impacts, i2);
	return buildScenarioState('wan_line_degradation', win, ctx, options, {
		required_metrics: required,
		active: active,
		supporting_evidence: supporting,
		conflicting_evidence: conflicting,
		notes: notes,
		severity: sev,
		confidence: conf,
		impact_stats: impacts,
		baseline_comparisons: [ pingCmp, linePingCmp, lineLossCmp ]
	}, lt);
}

function evaluateScenarios(win, ctx, options, lt) {
	let out = {};
	if (length(win) == 0) {
		for (let s in SCENARIO_ORDER) {
			out[s] = buildScenarioState(s, win, ctx, options, {
				required_metrics: [],
				active: false,
				supporting_evidence: [],
				conflicting_evidence: [],
				notes: [ 'empty replay window' ],
				severity: 'none',
				confidence: 0,
				impact_stats: []
			}, lt);
		}
		return out;
	}
	out.upload_bufferbloat = evalUploadScenario(win, ctx, options, lt);
	out.wifi_congestion_2g = evalWifiScenario(win, ctx, options, lt, '2g');
	out.wifi_congestion_5g = evalWifiScenario(win, ctx, options, lt, '5g');
	out.resource_pressure = evalResourceScenario(win, ctx, options, lt);
	out.wan_line_degradation = evalWanLineScenario(win, ctx, options, lt);
	return out;
}

// ---------------------------------------------------------------------------
// Impact, risk, safety gate, simulation, decision lifecycle.
// ---------------------------------------------------------------------------
function estimateImpact(state, options) {
	let measuredMetrics = [];
	let stats = state.impact_stats || [];
	for (let st in stats) {
		if (st != null) push(measuredMetrics, st);
	}
	let measured;
	if (length(measuredMetrics) > 0) {
		measured = {
			status: 'available',
			scope: 'historical association measured in replay window; not a causal effect of any action',
			metrics: measuredMetrics,
			limitations: [ 'Observed association only; no controlled intervention exists.', 'Values depend on the bounded replay window and may not generalize.' ]
		};
	} else {
		measured = {
			status: 'unknown',
			scope: 'historical association in replay window',
			metrics: [],
			reason: 'no valid baseline/recent comparison metrics available',
			limitations: [ 'Cannot estimate historical impact without paired valid observations.' ]
		};
	}
	let estimated = {
		status: 'unknown',
		claimed_improvement: false,
		summary: 'No intervention effect estimated. The proposed action is a descriptive investigation recommendation; passive telemetry and simulation cannot quantify any throughput or latency gain.',
		uncertainty: 'not_quantifiable',
		basis: 'No controlled intervention data exists in telemetry; no percentages, throughput gains or latency reductions are invented.',
		limitations: [ 'Future optimization effects would require a separate benchmark and human approval.' ]
	};
	return {
		measured_historical_impact: measured,
		estimated_potential_impact: estimated,
		unknown_impact: [
			'Effect of any future configuration change on client throughput and latency',
			'Client-perceived QoE and application-specific impact',
			'Interaction with ISP, upstream and other concurrent network activity'
		],
		impact_classification: {
			measured: measured.status,
			estimated: estimated.status,
			unknown: true
		}
	};
}

function computeRiskEstimate(state, action) {
	if (action == null || action.risk_level == null || state.severity == null || state.severity == 'none' || severityWeight(state.severity) <= 0) {
		return { estimable: false, reason: 'missing_action_risk_or_valid_scenario_severity' };
	}
	let conf = state.confidence == null ? 0 : state.confidence;
	let uncertainty = conf >= 0.7 ? 'medium' : 'high';
	let level = action.risk_level;
	// A low-risk investigation stays low; hypothetical models keep their own risk.
	return {
		estimable: true,
		level: level,
		reversibility: action.reversibility,
		uncertainty: uncertainty,
		rationale: 'Descriptive simulation/investigation only; nothing is executed or changed.',
		mitigation: 'Human review and separate explicit approval are required before any real change.',
		affected_scope: 'advisory simulation only'
	};
}

function expectedBenefitFor(state, action) {
	return {
		status: 'unknown',
		claimed_improvement: false,
		summary: 'No benefit is claimed or quantified. Suggested action is descriptive investigation only; measured replay data describes the existing condition, not the outcome of an action.',
		basis: 'No controlled intervention data; recommended actions are not executed.'
	};
}

function potentialHarmFor(state, action) {
	return {
		status: 'estimated',
		level: action && action.risk_level != null ? action.risk_level : 'unknown',
		summary: action && action.potential_harm != null ? action.potential_harm : 'Unknown; no action executed.',
		affected_scope: 'none (simulation only; no change executed)'
	};
}

function runSafetyGate(decision, state, replay, options, finalActive, ltState) {
	let reasons = [];
	let missing = [];
	let insufficientMetrics = [];
	let required = state.required_metrics || [];
	for (let k in required) {
		let st = state.required_metric_status ? state.required_metric_status[k] : null;
		if (st == null || st.samples == 0) push(missing, k);
		else if (st.samples < options.min_samples) push(insufficientMetrics, k + '(' + st.samples + ')');
	}
	if (length(missing) > 0) push(reasons, { code: 'required_metrics_unavailable', detail: 'required metric(s) unavailable: ' + join(', ', missing), metrics: missing });
	let windowRecords = state.data_completeness ? state.data_completeness.window_records : 0;
	if (windowRecords < options.min_samples || length(insufficientMetrics) > 0) {
		push(reasons, {
			code: 'insufficient_samples',
			detail: 'window records=' + windowRecords + ' (need ' + options.min_samples + ')' +
				(length(insufficientMetrics) > 0 ? '; metrics below sample minimum: ' + join(', ', insufficientMetrics) : '')
		});
	}
	let maturity = replay.baseline_maturity || state.baseline_maturity;
	if (maturity == null || maturityRank(maturity) < maturityRank('usable')) {
		push(reasons, {
			code: 'baseline_immature',
			detail: 'baseline maturity is ' + (maturity == null ? 'unknown' : maturity) + '; need usable or mature for simulation decisions'
		});
	}
	let ltInsufficient = [];
	let ltUntrusted = [];
	if (ltState != null) {
		let req = state.required_metrics || [];
		for (let k in req) {
			let lst = ltStatFor(ltState, k);
			if (lst == null || lst.median == null || maturityRank(lst.maturity) < maturityRank('usable')) {
				push(ltInsufficient, k + '(' + (lst == null ? 'none' : lst.maturity) + ')');
			} else if (lst.trust != 'trusted') {
				push(ltUntrusted, k + '(' + lst.trust + ')');
			}
		}
		if (length(ltInsufficient) > 0) {
			push(reasons, { code: 'insufficient_reference_baseline', detail: 'long-term reference baseline insufficient for: ' + join(', ', ltInsufficient), metrics: ltInsufficient });
		}
		if (length(ltUntrusted) > 0) {
			push(reasons, { code: 'untrustworthy_reference_baseline', detail: 'long-term reference baseline untrusted for: ' + join(', ', ltUntrusted), metrics: ltUntrusted });
		}
	}
	let rp = replay && replay.replay_period != null ? replay.replay_period : replay;
	let sigGaps = rp && rp.significant_gaps === true;
	if (sigGaps) {
		push(reasons, {
			code: 'significant_telemetry_gaps',
			detail: 'gap_count=' + rp.gap_count + ' max_gap_s=' + rp.max_gap_s + ' missing_ratio=' + rp.missing_ratio + ' significant_reasons=' + join(',', rp.significant_reasons || [])
		});
	}
	if (state.conflicting_evidence && length(state.conflicting_evidence) > 0) {
		let codes = [];
		for (let c in state.conflicting_evidence) push(codes, c.code);
		push(reasons, { code: 'conflicting_evidence', detail: 'conflicting evidence: ' + join(', ', codes), conflicts: codes });
	}
	if (decision.risk_estimate == null || decision.risk_estimate.estimable !== true) {
		push(reasons, { code: 'risk_unestimable', detail: decision.risk_estimate && decision.risk_estimate.reason ? decision.risk_estimate.reason : 'risk estimate unavailable' });
	}
	let action = decision.proposed_action;
	let actionOk = action != null && decision.action_in_catalogue === true && action.executable === false && action.simulation_only === true && action.approved_for_simulation === true;
	if (!actionOk) {
		push(reasons, {
			code: 'action_not_in_catalogue',
			detail: 'proposed action id=' + (decision.proposed_action_id == null ? 'null' : decision.proposed_action_id) + ' is not an approved simulation-only catalogue object'
		});
	}
	let recoveryVerified = false;
	if (!finalActive) {
		let res = decision.resolution;
		if (res != null && res.resolved === true) {
			recoveryVerified = true;
			push(reasons, {
				code: 'condition_resolved_before_replay_end',
				detail: 'condition was observed earlier in replay and recovery was verified with ' + res.healthy_recovery_evaluations + ' healthy evaluations'
			});
		} else if (res != null && res.status == 'insufficient_evidence') {
			push(reasons, {
				code: 'insufficient_evidence_for_recovery',
				detail: 'missing or incomplete telemetry prevents recovery verification'
			});
		} else {
			push(reasons, {
				code: 'recovery_not_verified',
				detail: 'condition is not active at replay end but sustained healthy recovery evidence is insufficient (' +
					(res != null && res.healthy_recovery_evaluations != null ? res.healthy_recovery_evaluations : 0) + '/' + options.recovery_healthy_evals + ')'
			});
		}
	}
	if (decision.simulation_only !== true || decision.execution_allowed !== false || decision.approval_required !== true) {
		push(reasons, { code: 'unsafe_decision_invariants', detail: 'decision must remain simulation_only, approval_required and not executable' });
	}
	return {
		passed: length(reasons) == 0,
		reasons: reasons,
		checks: {
			required_metrics_available: length(missing) == 0,
			sufficient_samples: windowRecords >= options.min_samples && length(insufficientMetrics) == 0,
			baseline_mature_enough: maturity != null && maturityRank(maturity) >= maturityRank('usable'),
			no_significant_gaps: sigGaps !== true,
			no_conflicting_evidence: !(state.conflicting_evidence && length(state.conflicting_evidence) > 0),
			risk_estimable: decision.risk_estimate != null && decision.risk_estimate.estimable === true,
			action_in_catalogue: actionOk,
			baseline_reference_trustworthy: ltState == null || (length(ltInsufficient) == 0 && length(ltUntrusted) == 0),
			condition_active_at_replay_end: finalActive === true,
			condition_recovery_verified: finalActive === true || recoveryVerified === true,
			simulation_only_invariants: decision.simulation_only === true && decision.execution_allowed === false && decision.approval_required === true
		}
	};
}

function simulateDecision(decision, state, replay, atTs, options) {
	let reasons = [];
	let minConf = options.simulation_min_confidence == null ? 0.70 : +options.simulation_min_confidence;
	if (decision.confidence == null || +decision.confidence < minConf) {
		push(reasons, {
			code: 'confidence_below_simulation_threshold',
			detail: 'confidence ' + (decision.confidence == null ? 'null' : decision.confidence) + ' is below conservative simulation threshold ' + minConf
		});
	}
	if (decision.measured_historical_impact == null || decision.measured_historical_impact.status != 'available') {
		push(reasons, {
			code: 'measured_impact_unavailable',
			detail: decision.measured_historical_impact && decision.measured_historical_impact.reason ? decision.measured_historical_impact.reason : 'no measured historical comparison available'
		});
	}
	if (decision.risk_estimate == null || decision.risk_estimate.estimable !== true) {
		push(reasons, { code: 'risk_unestimable', detail: 'risk estimate unavailable during simulation' });
	}
	let completed = length(reasons) == 0;
	return {
		completed: completed,
		simulation_only: true,
		executed: false,
		improvement_claimed: false,
		outcome_summary: completed ? 'Simulation completed from historical replay data only; no action executed and no improvement claimed.' : 'Simulation inconclusive; not enough trustworthy evidence for a simulated decision outcome.',
		estimated_effect_supported: false,
		reasons: reasons,
		completed_at: atTs
	};
}

function actionById(id) {
	if (id == null) return null;
	return ACTION_CATALOGUE[id] == null ? null : ACTION_CATALOGUE[id];
}

function copyAction(action) {
	let out = {};
	for (let k in action) {
		if (type(action[k]) == 'array') {
			let a = [];
			for (let v in action[k]) push(a, v);
			out[k] = a;
		} else out[k] = action[k];
	}
	return out;
}

function buildDecision(tracker, state, replay, ctx, options, finalActive, atTs, ltState) {
	let scenario = tracker.key;
	let overrideId = options.action_overrides && options.action_overrides[scenario] != null ? options.action_overrides[scenario] : null;
	let proposedActionId = overrideId != null ? overrideId : SCENARIO_TO_ACTION[scenario];
	let action = actionById(proposedActionId);
	let decision = {
		decision_id: 'phase4_' + scenario,
		scenario: scenario,
		condition: CONDITION_BY_SCENARIO[scenario],
		simulation_only: true,
		execution_allowed: false,
		approval_required: true,
		status: 'proposed',
		proposed_action_id: proposedActionId,
		proposed_action: action == null ? null : copyAction(action),
		action_in_catalogue: action != null,
		supporting_evidence: state.supporting_evidence || [],
		conflicting_evidence: state.conflicting_evidence || [],
		notes: state.notes || [],
		data_completeness: state.data_completeness,
		baseline_maturity: replay.baseline_maturity,
		confidence: state.confidence,
		confidence_level: state.confidence_level,
		severity: state.severity,
		expected_benefit: expectedBenefitFor(state, action),
		potential_harm: potentialHarmFor(state, action),
		reversibility: action == null ? null : action.reversibility,
		risk_estimate: computeRiskEstimate(state, action),
		first_seen: tracker.first_seen,
		last_seen: tracker.last_seen,
		occurrences: tracker.occurrences,
		resolution: null,
		baseline_integrity: state.baseline_integrity,
		persistent_tracking: null,
		phase3_advisory_context: findPhase3Advisory(ctx, scenario),
		limitations: [
			'Historical replay association does not prove causation.',
			'Simulation does not predict or guarantee improvement from any future action.',
			'Baseline integrity depends on healthy reference samples; prolonged anomalies are quarantined and require verified recovery.',
			'Every decision is simulation-only and requires human approval; nothing is executed.'
		]
	};
	if (!finalActive) {
		let cls = tracker.classification == null ? 'insufficient_evidence' : tracker.classification;
		if (cls == 'resolved') {
			decision.resolution = {
				resolved: true, status: 'resolved', resolved_at: tracker.resolved_at,
				healthy_recovery_evaluations: tracker.healthy_evaluations || 0,
				required_recovery_evaluations: options.recovery_healthy_evals || 3
			};
		} else if (cls == 'insufficient_evidence') {
			decision.resolution = {
				resolved: false, status: 'insufficient_evidence', resolved_at: null,
				healthy_recovery_evaluations: tracker.healthy_evaluations || 0,
				required_recovery_evaluations: options.recovery_healthy_evals || 3,
				reason: 'missing or incomplete telemetry prevents recovery verification'
			};
		} else {
			decision.resolution = {
				resolved: false, status: cls, resolved_at: null,
				healthy_recovery_evaluations: tracker.healthy_evaluations || 0,
				required_recovery_evaluations: options.recovery_healthy_evals || 3
			};
		}
	}
	decision.persistent_tracking = {
		classification: tracker.classification == null ? (finalActive ? 'emerging' : 'insufficient_evidence') : tracker.classification,
		first_observed: tracker.first_seen,
		last_observed: tracker.last_seen,
		duration_s: (tracker.first_seen != null && tracker.last_seen != null) ? tracker.last_seen - tracker.first_seen : null,
		elevated_observations: tracker.elevated_observations == null ? tracker.occurrences : tracker.elevated_observations,
		consecutive_elevated: tracker.consecutive_elevated == null ? tracker.occurrences : tracker.consecutive_elevated,
		episodes: tracker.episodes == null ? 1 : tracker.episodes,
		severity_trend: tracker.severity_trend == null ? 'unknown' : tracker.severity_trend,
		short_term_deviation: tracker.last_deviation == null ? null : tracker.last_deviation.short_term,
		long_term_deviation: tracker.last_deviation == null ? null : tracker.last_deviation.long_term,
		reference_metric: tracker.last_deviation == null ? null : tracker.last_deviation.metric,
		missing_evidence_evaluations: tracker.missing_evidence_count || 0,
		gap_evidence_evaluations: tracker.gap_evidence_count || 0,
		healthy_recovery_evaluations: tracker.healthy_evaluations || 0,
		required_recovery_evaluations: options.recovery_healthy_evals || 3,
		resolved: tracker.classification == 'resolved',
		resolved_at: tracker.resolved_at
	};
	let impact = estimateImpact(state, options);
	decision.measured_historical_impact = impact.measured_historical_impact;
	decision.estimated_potential_impact = impact.estimated_potential_impact;
	decision.unknown_impact = impact.unknown_impact;
	decision.impact_classification = impact.impact_classification;
	decision.reasoning = 'Simulation-only decision evaluated from replay window for ' + scenario +
		' (confidence ' + (state.confidence == null ? 'n/a' : state.confidence) + ', severity ' + state.severity + '). ' +
		'Supporting evidence items: ' + length(state.supporting_evidence || []) +
		', conflicting evidence items: ' + length(state.conflicting_evidence || []) + '. ' +
		'No action has been executed; human approval is required.';
	decision.lifecycle = [ { status: 'proposed', at: atTs } ];
	let gate = runSafetyGate(decision, state, replay, options, finalActive, ltState);
	decision.safety_gate = gate;
	if (!gate.passed) {
		decision.status = 'rejected';
		let codes = [];
		for (let r in gate.reasons) push(codes, r.code);
		push(decision.lifecycle, { status: 'rejected', at: atTs, reasons: codes });
		decision.inconclusive_reasons = null;
		return decision;
	}
	decision.status = 'accepted_for_simulation';
	push(decision.lifecycle, { status: 'accepted_for_simulation', at: atTs });
	let sim = simulateDecision(decision, state, replay, atTs, options);
	decision.simulation = sim;
	if (sim.completed) {
		decision.status = 'simulated';
		push(decision.lifecycle, { status: 'simulated', at: atTs });
		decision.inconclusive_reasons = [];
	} else {
		decision.status = 'inconclusive';
		let reasons = [];
		for (let r in sim.reasons) push(reasons, r.code);
		decision.inconclusive_reasons = reasons;
		push(decision.lifecycle, { status: 'inconclusive', at: atTs, reasons: reasons });
	}
	// Enforce invariant: no applied/executed state can ever be produced.
	for (let l in decision.lifecycle) {
		if (!containsValue(ALLOWED_STATUSES, l.status)) {
			decision.status = 'rejected';
			push(decision.lifecycle, { status: 'rejected', at: atTs, reasons: [ 'invalid_lifecycle_state' ] });
		}
	}
	return decision;
}

// ---------------------------------------------------------------------------
// Replay run + report builders.
// ---------------------------------------------------------------------------
function buildReplaySummary(replay, ctx, options, scenarioSummary, generatedAt) {
	let processedCount = replay.records_processed != null ? replay.records_processed : length(replay.records);
	let period = {
		first_ts: replay.first_ts,
		last_ts: replay.last_ts,
		first_local: formatLocal(replay.first_ts),
		last_local: formatLocal(replay.last_ts),
		duration_s: replay.duration_s,
		expected_interval_s: options.expected_interval_s,
		expected_slots: replay.expected_slots,
		records_processed: processedCount,
		source_valid_records: replay.source_valid_records,
		truncated_records: replay.truncated_records,
		invalid_records: replay.invalid_count,
		invalid_details: replay.invalid_details,
		duplicate_timestamps_skipped: replay.duplicate_timestamps_skipped,
		gap_count: replay.gap_count,
		gaps: replay.gaps,
		max_gap_s: replay.max_gap_s,
		missing_estimated_records: replay.missing_estimated_records,
		missing_ratio: replay.missing_ratio,
		significant_gaps: replay.significant_gaps,
		significant_reasons: replay.significant_reasons,
		window_size: options.window_size,
		final_window_records: processedCount < options.window_size ? processedCount : options.window_size,
		incomplete_window: processedCount < options.window_size
	};
	return {
		schema: 1,
		phase: PHASE,
		mode: MODE,
		generated_at: generatedAt,
		generated_at_local: formatLocal(generatedAt),
		simulation_only: true,
		replay_period: period,
		replay_window: {
			window_size: options.window_size,
			min_samples: options.min_samples,
			records_processed: processedCount
		},
		baseline_maturity: ctx.baseline_maturity,
		baseline_maturity_basis: ctx.baseline_maturity_basis,
		replay_maturity: ctx.replay_maturity,
		phase2_context: ctx.phase2,
		phase3_context: ctx.phase3,
		metric_availability: replay.metric_availability,
		scenario_observations: scenarioSummary,
		options: {
			records: options.records,
			window_size: options.window_size,
			min_samples: options.min_samples,
			expected_interval_s: options.expected_interval_s,
			gap_threshold_s: options.gap_threshold_s,
			significant_gap_s: options.significant_gap_s,
			min_paired_samples: options.min_paired_samples,
			min_r: options.min_r,
			simulation_min_confidence: options.simulation_min_confidence,
			eval_stride: options.eval_stride
		}
	};
}

function buildReport(replay, summary, decisions, generatedAt) {
	let counts = { evaluated: length(decisions), simulated: 0, inconclusive: 0, rejected_final: 0 };
	let gatePassed = 0, gateRejected = 0;
	let reasonCounts = {};
	let confidenceDist = { insufficient: 0, low: 0, medium: 0, high: 0 };
	let riskDist = { low: 0, medium: 0, high: 0, unknown: 0 };
	let impactClass = { measured_available: 0, measured_unknown: 0, estimated_available: 0, estimated_unknown: 0 };
	let inconclusiveReasons = [];
	for (let d in decisions) {
		if (d.status == 'simulated') counts.simulated++;
		else if (d.status == 'inconclusive') counts.inconclusive++;
		else if (d.status == 'rejected') counts.rejected_final++;
		if (d.safety_gate && d.safety_gate.passed) gatePassed++; else gateRejected++;
		if (d.safety_gate && d.safety_gate.reasons) {
			for (let r in d.safety_gate.reasons) {
				let c = r.code;
				reasonCounts[c] = (reasonCounts[c] == null ? 0 : reasonCounts[c]) + 1;
			}
		}
		let cl = d.confidence_level == null ? 'insufficient' : d.confidence_level;
		if (confidenceDist[cl] == null) cl = 'insufficient';
		confidenceDist[cl]++;
		let rl = d.risk_estimate && d.risk_estimate.estimable && d.risk_estimate.level ? d.risk_estimate.level : 'unknown';
		if (riskDist[rl] == null) rl = 'unknown';
		riskDist[rl]++;
		if (d.measured_historical_impact && d.measured_historical_impact.status == 'available') impactClass.measured_available++;
		else impactClass.measured_unknown++;
		if (d.estimated_potential_impact && d.estimated_potential_impact.status != 'unknown') impactClass.estimated_available++;
		else impactClass.estimated_unknown++;
		if (d.status == 'inconclusive' && d.inconclusive_reasons) push(inconclusiveReasons, { decision_id: d.decision_id, reasons: d.inconclusive_reasons });
	}
	return {
		schema: 1,
		phase: PHASE,
		mode: MODE,
		generated_at: generatedAt,
		generated_at_local: formatLocal(generatedAt),
		simulation_only: true,
		autonomous_actions: false,
		execution_allowed: false,
		replay_reference: {
			first_ts: summary.replay_period.first_ts,
			last_ts: summary.replay_period.last_ts,
			first_local: summary.replay_period.first_local,
			last_local: summary.replay_period.last_local,
			duration_s: summary.replay_period.duration_s
		},
		records_processed: summary.replay_period.records_processed,
		invalid_records: summary.replay_period.invalid_records,
		gap_count: summary.replay_period.gap_count,
		max_gap_s: summary.replay_period.max_gap_s,
		significant_gaps: summary.replay_period.significant_gaps,
		incomplete_window: summary.replay_period.incomplete_window,
		baseline_maturity: summary.baseline_maturity,
		baseline_integrity: summary.baseline_integrity,
		persistent_anomalies: summary.persistent_anomalies,
		decisions_evaluated: counts.evaluated,
		accepted_for_simulation: gatePassed,
		rejected_decisions: gateRejected,
		simulated_decisions: counts.simulated,
		inconclusive_decisions: counts.inconclusive,
		decision_status_counts: counts,
		safety_gate: {
			passed: gatePassed,
			rejected: gateRejected,
			rejection_reason_counts: reasonCounts,
			policy: [
				'required metrics must be available',
				'sample count must meet minimum (' + summary.options.min_samples + ')',
				'baseline maturity must be usable or mature',
				'significant telemetry gaps reject decisions',
				'conflicting evidence rejects decisions',
				'risk must be estimable',
				'action must be in the approved simulation-only catalogue',
				'every decision remains simulation-only and approval-required'
			]
		},
		confidence_distribution: confidenceDist,
		risk_distribution: riskDist,
		impact_classification: impactClass,
		inconclusive_reasons: inconclusiveReasons,
		safety: {
			simulation_only: true,
			execution_allowed: false,
			approval_required_for_all: true,
			no_autonomous_authority: true,
			allowed_statuses: ALLOWED_STATUSES
		},
		decisions: decisions,
		limitations: [
			'Historical replay uses only the bounded passive telemetry window; correlations are associations, not causation.',
			'No controlled intervention data exists, so estimated potential impact is unknown and no improvement is claimed.',
			'Synthetic test results are not router measurements; real replay results depend on available telemetry.',
			'PON/LOS/OMCI optical indicators are unavailable in the passive schema.'
		]
	};
}

function renderHtmlReport(report, summary) {
	let esc = function(s) {
		if (s == null) return '';
		let x = '' + s;
		x = join('&amp;', split(x, '&'));
		x = join('&lt;', split(x, '<'));
		x = join('&gt;', split(x, '>'));
		x = join('&quot;', split(x, '"'));
		return x;
	};
	let css = 'body{font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;margin:0;background:#0f172a;color:#e2e8f0}' +
		'header{background:#111827;border-bottom:1px solid #334155;padding:14px 18px}' +
		'h1{font-size:18px;margin:0 0 4px}h2{font-size:15px;margin:0 0 10px;color:#93c5fd}h3{font-size:13px;margin:0 0 6px}' +
		'.wrap{max-width:1100px;margin:0 auto;padding:16px 14px 60px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-bottom:14px}' +
		'.card{background:#1e293b;border:1px solid #334155;border-radius:10px;padding:12px;overflow-wrap:anywhere;margin-bottom:14px}' +
		'.muted{color:#94a3b8;font-size:12px}.big{font-size:20px;font-weight:700;margin:4px 0}' +
		'.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;background:#334155}' +
		'.badge.ok{background:#14532d;color:#86efac}.badge.warn{background:#713f12;color:#fde68a}.badge.bad{background:#7f1d1d;color:#fecaca}.badge.info{background:#1e3a8a;color:#bfdbfe}' +
		'table{width:100%;border-collapse:collapse;font-size:12px}th,td{text-align:left;padding:6px;border-bottom:1px solid #334155;vertical-align:top}th{color:#94a3b8}' +
		'ul{margin:6px 0 0 18px;padding:0}li{margin:2px 0;font-size:12px}code{background:#0b1220;padding:1px 5px;border-radius:4px;font-size:12px}' +
		'@media(max-width:600px){.wrap{padding:10px 8px 50px}h1{font-size:16px}}';
	let h = [];
	push(h, '<!doctype html><html lang="en"><head><meta charset="utf-8">');
	push(h, '<meta name="viewport" content="width=device-width,initial-scale=1">');
	push(h, '<title>AITO Phase 4 Simulation Report</title><style>' + css + '</style></head><body>');
	push(h, '<header><h1>AITO Phase 4 — Simulation-only Decision Report</h1>');
	push(h, '<div class="muted">Generated ' + esc(report.generated_at_local) + ' · simulation only · no action executed · approval required</div>');
	push(h, '<div class="muted">Data source: ' + esc(report.data_source == null ? 'unspecified' : report.data_source) + '</div></header>');
	push(h, '<div class="wrap">');
	push(h, '<div class="grid">');
	push(h, '<div class="card"><div class="muted">Records processed</div><div class="big">' + esc(report.records_processed) + '</div><div class="muted">Invalid: ' + esc(report.invalid_records) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Decisions evaluated</div><div class="big">' + esc(report.decisions_evaluated) + '</div><div class="muted">Simulated: ' + esc(report.simulated_decisions) + ' · Rejected: ' + esc(report.rejected_decisions) + ' · Inconclusive: ' + esc(report.inconclusive_decisions) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Baseline maturity</div><div class="big">' + esc(report.baseline_maturity) + '</div><div class="muted">Gaps: ' + esc(report.gap_count) + ' · max gap ' + esc(report.max_gap_s) + ' s</div></div>');
	push(h, '<div class="card"><div class="muted">Replay period</div><div class="muted">' + esc(report.replay_reference.first_local) + ' → ' + esc(report.replay_reference.last_local) + '</div><div class="muted">Window: ' + esc(summary.replay_period.window_size) + ' records · duration ' + esc(report.replay_reference.duration_s) + ' s</div></div>');
	push(h, '</div>');

	push(h, '<div class="card"><h2>Safety gate</h2>');
	push(h, '<div class="muted">Passed: ' + esc(report.safety_gate.passed) + ' · Rejected: ' + esc(report.safety_gate.rejected) + '</div>');
	push(h, '<details><summary>Policy checks</summary><ul>');
	push(h, '<li>' + esc(join('</li><li>', report.safety_gate.policy || [])) + '</li>');
	push(h, '</ul></details>');
	if (length(report.inconclusive_reasons) > 0) {
		push(h, '<h3>Inconclusive results</h3><ul>');
		for (let x in report.inconclusive_reasons) push(h, '<li><code>' + esc(x.decision_id) + '</code>: ' + esc(join(', ', x.reasons)) + '</li>');
		push(h, '</ul>');
	}
	push(h, '</div>');

	push(h, '<div class="card"><h2>Decisions</h2>');
	if (length(report.decisions) == 0) push(h, '<div class="muted">No active scenario decisions in this replay window.</div>');
	for (let d in report.decisions) {
		let stKind = d.status == 'simulated' ? 'ok' : (d.status == 'rejected' ? 'bad' : 'warn');
		push(h, '<div style="border-top:1px solid #334155;padding:10px 0">');
		push(h, '<div><strong>' + esc(d.decision_id) + '</strong> ' + '<span class="badge ' + stKind + '">' + esc(d.status) + '</span> ' +
			'<span class="badge info">' + esc(d.condition) + '</span> <span class="badge">severity ' + esc(d.severity) + '</span> ' +
			'<span class="badge info">confidence ' + esc(d.confidence) + ' (' + esc(d.confidence_level) + ')</span></div>');
		push(h, '<div class="muted">Proposed action: ' + esc(d.proposed_action ? d.proposed_action.title : d.proposed_action_id) + ' · executable: ' + esc(d.proposed_action ? (d.proposed_action.executable ? 'yes' : 'no') : 'n/a') + '</div>');
		push(h, '<div class="muted">First seen ' + esc(formatLocal(d.first_seen)) + ' · last seen ' + esc(formatLocal(d.last_seen)) + ' · occurrences ' + esc(d.occurrences) + '</div>');
		push(h, '<div class="muted">Reasoning: ' + esc(d.reasoning) + '</div>');
		push(h, '<details><summary>Evidence, impact, risk and safety gate</summary>');
		push(h, '<h3>Supporting evidence</h3><ul>');
		for (let e in d.supporting_evidence || []) push(h, '<li>' + esc(e.summary || sprintf('%J', e)) + '</li>');
		push(h, '</ul><h3>Conflicting evidence</h3><ul>');
		if (!length(d.conflicting_evidence || [])) push(h, '<li>None</li>');
		for (let e in d.conflicting_evidence || []) push(h, '<li>' + esc(e.detail || sprintf('%J', e)) + '</li>');
		push(h, '</ul>');
		push(h, '<h3>Measured historical impact</h3><ul>');
		for (let m in d.measured_historical_impact.metrics || []) push(h, '<li>' + esc(m.metric) + ': recent ' + esc(m.recent_mean) + ' vs baseline ' + esc(m.baseline_median) + ' (delta ' + esc(m.delta) + '; association only)</li>');
		if (d.measured_historical_impact.status != 'available') push(h, '<li>Unknown: ' + esc(d.measured_historical_impact.reason || 'unavailable') + '</li>');
		push(h, '</ul>');
		push(h, '<h3>Estimated potential impact</h3><div class="muted">' + esc(d.estimated_potential_impact.summary) + ' (claimed improvement: ' + esc(d.estimated_potential_impact.claimed_improvement ? 'yes' : 'no') + ')</div>');
		push(h, '<h3>Risk and reversibility</h3><div class="muted">Risk: ' + esc(sprintf('%J', d.risk_estimate)) + '</div><div class="muted">Reversibility: ' + esc(d.reversibility) + '</div>');
		push(h, '<h3>Safety gate</h3><div class="muted">Passed: ' + esc(d.safety_gate.passed ? 'yes' : 'no') + '</div><ul>');
		for (let r in d.safety_gate.reasons || []) push(h, '<li>' + esc(r.code + ': ' + r.detail) + '</li>');
		push(h, '</ul></details></div>');
	}
	push(h, '</div>');

	push(h, '<div class="card"><h2>Replay summary</h2>');
	push(h, '<div class="muted">Records ' + esc(report.records_processed) + ' · invalid ' + esc(report.invalid_records) + ' · gaps ' + esc(report.gap_count) + ' · max gap ' + esc(report.max_gap_s) + ' s · missing ratio ' + esc(summary.replay_period.missing_ratio) + '</div>');
	push(h, '<div class="muted">Phase 2 context: ' + esc(sprintf('%J', summary.phase2_context)) + '</div>');
	push(h, '<div class="muted">Phase 3 context: ' + esc(sprintf('%J', summary.phase3_context)) + '</div>');
	if (summary.baseline_integrity) {
		let bi = summary.baseline_integrity;
		push(h, '<div class="muted">Long-term reference trust: ' + esc(sprintf('%J', bi.trust_summary)) +
			' ? quarantined ' + esc(bi.totals.quarantined_samples) + ' ? promoted ' + esc(bi.totals.promoted_samples) +
			' ? missing ' + esc(bi.totals.missing_samples) + '</div>');
		if (summary.persistent_anomalies && length(summary.persistent_anomalies) > 0) {
			for (let pa in summary.persistent_anomalies) {
				push(h, '<div class="muted">Persistent tracking: ' + esc(pa.scenario) + ' ? ' + esc(pa.classification) +
					' (elevated ' + esc(pa.elevated_observations) + ', recovery ' + esc(pa.healthy_recovery_evaluations) + '/' + esc(pa.required_recovery_evaluations) + ')</div>');
			}
		}
	}
	push(h, '</div>');
	push(h, '</div></body></html>');
	return join('\n', h);
}


function absNumVal(v) {
	if (v == null) return 0;
	return v < 0 ? -v : v;
}

function persistentDeviation(state) {
	let comps = state.baseline_comparisons || [];
	let best = null;
	for (let c in comps) {
		let se = c.short_term || {};
		let le = c.long_term;
		let sz = se.deviation_z == null ? null : se.deviation_z;
		let lz = le != null && le.deviation_z != null ? le.deviation_z : null;
		let score = lz == null ? 0 : absNumVal(lz);
		if (score == 0 && sz != null) score = absNumVal(sz);
		if (best == null || score > best.score) {
			best = {
				metric: c.metric,
				reference_used: c.reference_used,
				short_term: {
					median: se.median == null ? null : se.median,
					recent_mean: se.recent_mean == null ? null : se.recent_mean,
					high: se.high == true,
					deviation_z: sz
				},
				long_term: le == null ? null : {
					median: le.median, recent_mean: le.recent_mean, high: le.high == true,
					deviation_z: lz, maturity: le.maturity, trust: le.trust, baseline_n: le.baseline_n
				},
				score: score
			};
		}
	}
	return best;
}

function updatePersistentTrackers(trackers, states, ts, options) {
	for (let s in SCENARIO_ORDER) {
		let st = states[s];
		if (st == null) continue;
		let tr = trackers[s];
		let requiredOk = length(st.missing_required_metrics) == 0 && length(st.insufficient_required_metrics) == 0 && length(st.recent_missing_required_metrics) == 0;
		let gapInWindow = st.data_completeness != null && st.data_completeness.final_window_gap_events > 0;
		let evaluableHealthy = !st.active && requiredOk && !gapInWindow && st.data_completeness.window_records >= options.min_samples;
		let sevW = severityWeight(st.severity);
		if (st.active) {
			let startingNewEpisode = tr != null && tr._was_active === false;
			if (tr == null) {
				tr = {
					key: s, first_seen: ts, last_seen: ts, occurrences: 0, max_confidence: 0, max_severity: 'none',
					resolved_at: null, last_active_state: st,
					elevated_observations: 0, consecutive_elevated: 0, episodes: 1,
					episode_start_ts: ts, classification: 'emerging',
					healthy_evaluations: 0, missing_evidence_count: 0, gap_evidence_count: 0,
					_was_active: true, first_severity_weight: sevW, last_severity_weight: sevW,
					max_severity_weight: sevW, severity_trend: 'stable',
					last_deviation: persistentDeviation(st), last_evaluated_ts: ts
				};
				trackers[s] = tr;
			} else if (startingNewEpisode) {
				tr.episodes++;
				tr.episode_start_ts = ts;
				tr.consecutive_elevated = 0;
				tr.resolved_at = null;
				tr._was_active = true;
			} else if (tr._was_active == null) {
				tr._was_active = true;
			}
			tr._was_active = true;
			tr.last_seen = ts;
			tr.last_evaluated_ts = ts;
			tr.occurrences++;
			tr.elevated_observations++;
			tr.consecutive_elevated++;
			if (st.confidence > tr.max_confidence) tr.max_confidence = st.confidence;
			if (sevW > tr.max_severity_weight) {
				tr.max_severity_weight = sevW;
				tr.max_severity = st.severity;
			}
			tr.last_severity_weight = sevW;
			if (tr.last_severity_weight > tr.first_severity_weight) tr.severity_trend = 'worsening';
			else if (tr.last_severity_weight < tr.first_severity_weight) tr.severity_trend = 'improving';
			else tr.severity_trend = 'stable';
			let dur = ts - tr.episode_start_ts;
			if (tr.consecutive_elevated >= options.persistent_min_observations && dur >= options.persistent_min_duration_s) {
				tr.classification = 'persistent';
			} else if (tr.episodes >= 2) {
				tr.classification = 'intermittent';
			} else {
				tr.classification = 'emerging';
			}
			tr.healthy_evaluations = 0;
			tr.last_active_state = st;
			tr.last_deviation = persistentDeviation(st);
		} else if (tr != null && tr.classification != 'resolved') {
			tr.last_evaluated_ts = ts;
			tr._was_active = false;
			if (evaluableHealthy) {
				tr.healthy_evaluations = (tr.healthy_evaluations || 0) + 1;
				if (tr.healthy_evaluations >= options.recovery_healthy_evals) {
					tr.classification = 'resolved';
					tr.resolved_at = ts;
				} else {
					tr.classification = 'recovering';
				}
			} else {
				tr.healthy_evaluations = 0;
				tr.missing_evidence_count = (tr.missing_evidence_count || 0) + 1;
				if (gapInWindow || !requiredOk) tr.gap_evidence_count = (tr.gap_evidence_count || 0) + 1;
				tr.classification = 'insufficient_evidence';
			}
		}
	}
}


function buildScenarioSummary(finalStates, trackers, options) {
	let scenarioSummary = [];
	for (let s in SCENARIO_ORDER) {
		let st = finalStates[s];
		let tr = trackers[s];
		push(scenarioSummary, {
			scenario: s,
			condition: CONDITION_BY_SCENARIO[s],
			active_at_replay_end: st ? st.active === true : false,
			observed_active_during_replay: tr != null,
			occurrences: tr == null ? 0 : tr.occurrences,
			first_seen: tr == null ? null : tr.first_seen,
			last_seen: tr == null ? null : tr.last_seen,
			resolved_at: tr == null ? null : tr.resolved_at,
			confidence: st ? st.confidence : 0,
			severity: st ? st.severity : 'none',
			missing_required_metrics: st ? st.missing_required_metrics : [],
			conflicting_evidence_count: st ? length(st.conflicting_evidence) : 0,
			supporting_evidence_count: st ? length(st.supporting_evidence) : 0,
			persistent_classification: tr == null ? 'not_observed' : tr.classification,
			elevated_observations: tr == null ? 0 : tr.elevated_observations,
			consecutive_elevated: tr == null ? 0 : tr.consecutive_elevated,
			episodes: tr == null ? 0 : tr.episodes,
			healthy_recovery_evaluations: tr == null ? 0 : (tr.healthy_evaluations || 0),
			required_recovery_evaluations: options.recovery_healthy_evals,
			missing_evidence_evaluations: tr == null ? 0 : (tr.missing_evidence_count || 0),
			gap_evidence_evaluations: tr == null ? 0 : (tr.gap_evidence_count || 0),
			baseline_reference_trusted: st && st.baseline_integrity ? st.baseline_integrity.reference_trusted : false,
			baseline_reference_maturity: st && st.baseline_integrity ? st.baseline_integrity.reference_maturity : 'insufficient'
		});
	}
	return scenarioSummary;
}

function buildPersistentAnomalies(trackers, options) {
	let persistentAnomalies = [];
	for (let s in SCENARIO_ORDER) {
		let tr = trackers[s];
		if (tr == null) continue;
		push(persistentAnomalies, {
			scenario: s, condition: CONDITION_BY_SCENARIO[s], classification: tr.classification,
			first_observed: tr.first_seen, last_observed: tr.last_seen,
			duration_s: tr.last_seen - tr.first_seen,
			elevated_observations: tr.elevated_observations, consecutive_elevated: tr.consecutive_elevated,
			episodes: tr.episodes, severity_trend: tr.severity_trend,
			healthy_recovery_evaluations: tr.healthy_evaluations || 0,
			required_recovery_evaluations: options.recovery_healthy_evals,
			missing_evidence_evaluations: tr.missing_evidence_count || 0,
			gap_evidence_evaluations: tr.gap_evidence_count || 0,
			resolved_at: tr.resolved_at
		});
	}
	return persistentAnomalies;
}

function runPhase4Engine(inputs, rawOptions) {
	let options = normalizeOptions(rawOptions);
	let sourceLabel = inputs && inputs.source_label != null ? '' + inputs.source_label : 'unspecified';
	let replay = replayTelemetry(inputs && inputs.telemetry_text != null ? inputs.telemetry_text : '', options);
	let ctx = buildContext(inputs, replay, options);
	let generatedAt = options.now_ts != null ? +options.now_ts : time();
	// Evaluate scenarios along replay timeline on bounded rolling windows with
	// Phase 4.2 dual baselines and persistent-anomaly tracking.
	let ltState = createLtState(options);
	configureLtCalibration(ltState, inputs, options);
	normalizeLtMetricFields(ltState);
	if (ltState.calibration.enabled === true && replay.invalid_count > 0) ltState.calibration.cal_invalid_seen = true;
	let trackers = {};
	let window = [];
	let windowsEvaluated = 0;
	let finalStates = evaluateScenarios(window, ctx, options, ltState);
	for (let i = 0; i < length(replay.records); i++) {
		let rec = replay.records[i];
		push(window, rec);
		while (length(window) > options.window_size) {
			let nw = [];
			for (let j = 1; j < length(window); j++) push(nw, window[j]);
			window = nw;
		}
		processLtRecord(ltState, rec, rec.ts, options);
		let isLast = (i == length(replay.records) - 1);
		if (isLast || (i % options.eval_stride) == 0) {
			ltState.eval_since_refresh = (ltState.eval_since_refresh || 0) + 1;
			let forceRefresh = (i == 0 || !ltState.trusted_once || ltState.eval_since_refresh >= options.lt_stats_refresh_evals || isLast);
			refreshLtStats(ltState, options, forceRefresh);
			let states = evaluateScenarios(window, ctx, options, ltState);
			windowsEvaluated++;
			updatePersistentTrackers(trackers, states, rec.ts, options);
			updateLtSuspicion(ltState, states, trackers, options);
			finalStates = states;
		}
	}
	if (ltState.calibration != null && ltState.calibration.state == 'collecting') sealLtCalibration(ltState, options);
	// Build scenario summary for all evaluated scenarios.
	let scenarioSummary = buildScenarioSummary(finalStates, trackers, options);
	let replaySummary = buildReplaySummary(replay, ctx, options, scenarioSummary, generatedAt);
	replaySummary.data_source = sourceLabel;
	replaySummary.baseline_integrity = ltSummary(ltState, options);
	replaySummary.persistent_anomalies = buildPersistentAnomalies(trackers, options);
	// One decision per observed scenario (duplicate ongoing windows suppressed/updated).
	let decisions = [];
	let atTs = replay.last_ts != null ? replay.last_ts : generatedAt;
	for (let s in SCENARIO_ORDER) {
		let tr = trackers[s];
		if (tr == null) continue;
		let finalActive = finalStates[s] && finalStates[s].active === true;
		let state = finalActive ? finalStates[s] : tr.last_active_state;
		push(decisions, buildDecision(tr, state, replaySummary, ctx, options, finalActive, atTs, ltState));
	}
	let report = buildReport(replay, replaySummary, decisions, generatedAt);
	report.data_source = sourceLabel;
	let html = renderHtmlReport(report, replaySummary);
	let jsonlLines = [];
	for (let d in decisions) push(jsonlLines, sprintf('%J', d));
	return {
		report: report,
		replay_summary: replaySummary,
		decisions: decisions,
		decision_lines: jsonlLines,
		outputs: {
			'report_json': sprintf('%J', report) + '\n',
			'replay_summary_json': sprintf('%J', replaySummary) + '\n',
			'decisions_jsonl': length(jsonlLines) > 0 ? join('\n', jsonlLines) + '\n' : '',
			'report_html': html
		},
		windows_evaluated: windowsEvaluated
	};
}


// ---------------------------------------------------------------------------
// Phase 4.3: bounded chronological streaming/chunk replay (additive interface).
// Existing runPhase4Engine()/Phase 4.2 interfaces remain unchanged.
// ---------------------------------------------------------------------------
function physicalLines(text) {
	if (text == null) return [];
	let t = '' + text;
	if (t == '') return [];
	let lines = split(t, '\n');
	if (length(lines) > 0 && lines[length(lines) - 1] == '') lines = slice(lines, 0, length(lines) - 1);
	return lines;
}

function createStreamSession(inputs, rawOptions) {
	let options = normalizeOptions(rawOptions);
	let sourceLabel = inputs && inputs.source_label != null ? '' + inputs.source_label : 'unspecified';
	let metricCounts = {};
	for (let k in METRIC_KEYS) metricCounts[k] = { samples: 0, nulls: 0 };
	let ltState = createLtState(options);
	configureLtCalibration(ltState, inputs, options);
	normalizeLtMetricFields(ltState);
	return {
		options: options, inputs: inputs, sourceLabel: sourceLabel,
		line_offset: 0,
		processed_records: 0, source_valid_records: 0,
		invalid_count: 0, invalid_details: [], duplicate_timestamps_skipped: 0,
		first_ts: null, last_ts: null, last_accepted_ts: null,
		gaps: [], gap_count: 0, max_gap_s: 0, missing_estimated_records: 0, significant_seen: false,
		metric_counts: metricCounts,
		window: [], ltState: ltState, trackers: {},
		windows_evaluated: 0, finalStates: null, last_evaluated_index: null
	};
}

function processStreamLines(session, lines, isFinal) {
	let records = [];
	let invalid = 0;
	let details = [];
	let offset = session.line_offset;
	let p = 0;
	for (let i = 0; i < length(lines); i++) {
		let line = lines[i];
		if (trim(line) == '') continue;
		let obj = null;
		try { obj = json(line); } catch (e) { obj = null; }
		if (obj == null || type(obj) != 'object') {
			invalid++;
			if (length(session.invalid_details) < 20) push(details, { line: offset + i + 1, reason: 'invalid_json_object' });
			continue;
		}
		let ts = numOrNull(obj.ts);
		if (ts == null) {
			invalid++;
			if (length(session.invalid_details) < 20) push(details, { line: offset + i + 1, reason: 'missing_or_invalid_ts' });
			continue;
		}
		push(records, { ts: ts, metrics: extractMetrics(obj) });
	}
	session.line_offset = offset + length(lines);
	session.invalid_count += invalid;
	if (invalid > 0 && session.ltState != null && session.ltState.calibration != null &&
		session.ltState.calibration.state == 'collecting') session.ltState.calibration.cal_invalid_seen = true;
	for (let d in details) push(session.invalid_details, d);
	// chronological stable sort within chunk (archive chunks are chronological)
	for (let i = 1; i < length(records); i++) {
		let x = records[i], j = i - 1;
		while (j >= 0 && records[j].ts > x.ts) { records[j + 1] = records[j]; j--; }
		records[j + 1] = x;
	}
	let accepted = [];
	let tempLast = session.last_accepted_ts;
	let dup = 0;
	for (let r in records) {
		if (tempLast != null && r.ts <= tempLast) { dup++; continue; }
		push(accepted, r);
		tempLast = r.ts;
	}
	session.duplicate_timestamps_skipped += dup;
	if (length(accepted) == 0) return 0;
	let options = session.options;
	let totalForCtx = session.processed_records + length(accepted);
	let ctx = buildContext(session.inputs, null, options, totalForCtx);
	let ltState = session.ltState;
	for (let idx = 0; idx < length(accepted); idx++) {
		let rec = accepted[idx];
		session.source_valid_records++;
		if (session.first_ts == null) session.first_ts = rec.ts;
		if (session.last_accepted_ts != null) {
			let delta = rec.ts - session.last_accepted_ts;
			if (delta > options.gap_threshold_s) {
				session.gap_count++;
				if (delta > session.max_gap_s) session.max_gap_s = delta;
				let missed = int(delta * 1.0 / options.expected_interval_s) - 1;
				if (missed < 0) missed = 0;
				session.missing_estimated_records += missed;
				let significant = delta > options.significant_gap_s;
				if (significant) session.significant_seen = true;
				if (length(session.gaps) < 50) push(session.gaps, {
					from_ts: session.last_accepted_ts, to_ts: rec.ts, gap_s: delta,
					expected_missing_records: missed, significant: significant
				});
			}
		}
		session.last_accepted_ts = rec.ts;
		session.last_ts = rec.ts;
		for (let k in METRIC_KEYS) {
			let mc = session.metric_counts[k];
			if (rec.metrics[k] != null) mc.samples++; else mc.nulls++;
		}
		push(session.window, rec);
		while (length(session.window) > options.window_size) {
			let nw = [];
			for (let j = 1; j < length(session.window); j++) push(nw, session.window[j]);
			session.window = nw;
		}
		processLtRecord(ltState, rec, rec.ts, options);
		let i = session.processed_records;
		let isLast = isFinal === true && idx == length(accepted) - 1;
		if (isLast || (i % options.eval_stride) == 0) {
			ltState.eval_since_refresh = (ltState.eval_since_refresh || 0) + 1;
			let forceRefresh = (i == 0 || !ltState.trusted_once || ltState.eval_since_refresh >= options.lt_stats_refresh_evals || isLast);
			refreshLtStats(ltState, options, forceRefresh);
			let states = evaluateScenarios(session.window, ctx, options, ltState);
			session.windows_evaluated++;
			updatePersistentTrackers(session.trackers, states, rec.ts, options);
			updateLtSuspicion(ltState, states, session.trackers, options);
			session.finalStates = states;
			session.last_evaluated_index = i;
		}
		session.processed_records++;
	}
	return length(accepted);
}

function finalizeStream(session) {
	let options = session.options;
	let n = session.processed_records;
	let ctxFinal = buildContext(session.inputs, null, options, n);
	let ltState = session.ltState;
	if (ltState != null && ltState.calibration != null && ltState.calibration.state == 'collecting') sealLtCalibration(ltState, options);
	// If the final input chunk contained no valid records, the last valid
	// record still needs the final-window evaluation (isLast semantics).
	if (n > 0 && session.last_evaluated_index !== n - 1) {
		ltState.eval_since_refresh = (ltState.eval_since_refresh || 0) + 1;
		refreshLtStats(ltState, options, true);
		let states = evaluateScenarios(session.window, ctxFinal, options, ltState);
		session.windows_evaluated++;
		updatePersistentTrackers(session.trackers, states, session.last_ts, options);
		updateLtSuspicion(ltState, states, session.trackers, options);
		session.finalStates = states;
		session.last_evaluated_index = n - 1;
	}
	if (session.finalStates == null) {
		session.finalStates = evaluateScenarios([], ctxFinal, options, ltState);
	}
	let duration = (session.first_ts != null && session.last_ts != null) ? session.last_ts - session.first_ts : 0;
	let expectedSlots = 0;
	if (n >= 2) expectedSlots = int(duration * 1.0 / options.expected_interval_s) + 1;
	else if (n == 1) expectedSlots = 1;
	let missingRatio = expectedSlots > 0 ? session.missing_estimated_records * 1.0 / expectedSlots : 0;
	let significantGaps = session.significant_seen === true;
	let significantReasons = [];
	if (missingRatio > options.max_missing_ratio) {
		significantGaps = true;
		push(significantReasons, 'missing_ratio_above_threshold');
	}
	if (session.gap_count > 0 && session.max_gap_s > options.significant_gap_s) {
		push(significantReasons, 'gap_above_significant_threshold');
	}
	let metricAvailability = {};
	for (let k in METRIC_KEYS) {
		let mc = session.metric_counts[k];
		metricAvailability[k] = { samples: mc.samples, nulls: mc.nulls, available: mc.samples > 0, total: n };
	}
	let replaySummaryObj = {
		records_processed: n,
		source_valid_records: session.source_valid_records,
		truncated_records: 0,
		invalid_count: session.invalid_count,
		invalid_details: session.invalid_details,
		duplicate_timestamps_skipped: session.duplicate_timestamps_skipped,
		first_ts: session.first_ts,
		last_ts: session.last_ts,
		duration_s: duration,
		expected_slots: expectedSlots,
		missing_estimated_records: session.missing_estimated_records,
		missing_ratio: round2(missingRatio),
		gaps: session.gaps,
		gap_count: session.gap_count,
		max_gap_s: session.max_gap_s,
		significant_gaps: significantGaps,
		significant_reasons: significantReasons,
		metric_availability: metricAvailability
	};
	let generatedAt = options.now_ts != null ? +options.now_ts : time();
	let scenarioSummary = buildScenarioSummary(session.finalStates, session.trackers, options);
	let replaySummary = buildReplaySummary(replaySummaryObj, ctxFinal, options, scenarioSummary, generatedAt);
	replaySummary.data_source = session.sourceLabel;
	replaySummary.baseline_integrity = ltSummary(ltState, options);
	replaySummary.persistent_anomalies = buildPersistentAnomalies(session.trackers, options);
	let decisions = [];
	let atTs = replaySummaryObj.last_ts != null ? replaySummaryObj.last_ts : generatedAt;
	for (let s in SCENARIO_ORDER) {
		let tr = session.trackers[s];
		if (tr == null) continue;
		let finalActive = session.finalStates[s] && session.finalStates[s].active === true;
		let state = finalActive ? session.finalStates[s] : tr.last_active_state;
		push(decisions, buildDecision(tr, state, replaySummary, ctxFinal, options, finalActive, atTs, ltState));
	}
	let report = buildReport(replaySummaryObj, replaySummary, decisions, generatedAt);
	report.data_source = session.sourceLabel;
	let html = renderHtmlReport(report, replaySummary);
	let jsonlLines = [];
	for (let d in decisions) push(jsonlLines, sprintf('%J', d));
	return {
		report: report,
		replay_summary: replaySummary,
		decisions: decisions,
		decision_lines: jsonlLines,
		outputs: {
			'report_json': sprintf('%J', report) + '\n',
			'replay_summary_json': sprintf('%J', replaySummary) + '\n',
			'decisions_jsonl': length(jsonlLines) > 0 ? join('\n', jsonlLines) + '\n' : '',
			'report_html': html
		},
		windows_evaluated: session.windows_evaluated
	};
}

function runPhase4EngineChunked(inputs, rawOptions, chunkSize) {
	let session = createStreamSession(inputs, rawOptions);
	let cs = int(chunkSize);
	if (cs < 1) cs = 100;
	let lines = physicalLines(inputs && inputs.telemetry_text != null ? inputs.telemetry_text : '');
	let total = length(lines);
	if (total == 0) {
		session.chunks_processed = 0;
		return finalizeStream(session);
	}
	let chunks = 0;
	for (let start = 0; start < total; start += cs) {
		let end = start + cs;
		if (end > total) end = total;
		let part = [];
		for (let j = start; j < end; j++) push(part, lines[j]);
		let isFinal = (end >= total);
		processStreamLines(session, part, isFinal);
		chunks++;
	}
	session.chunks_processed = chunks;
	return finalizeStream(session);
}

function serializeStreamSession(session) {
	let cp = {
		version: 1,
		line_offset: session.line_offset,
		processed_records: session.processed_records,
		source_valid_records: session.source_valid_records,
		invalid_count: session.invalid_count,
		invalid_details: session.invalid_details,
		duplicate_timestamps_skipped: session.duplicate_timestamps_skipped,
		first_ts: session.first_ts,
		last_ts: session.last_ts,
		last_accepted_ts: session.last_accepted_ts,
		gaps: session.gaps,
		gap_count: session.gap_count,
		max_gap_s: session.max_gap_s,
		missing_estimated_records: session.missing_estimated_records,
		significant_seen: session.significant_seen,
		metric_counts: session.metric_counts,
		window: session.window,
		ltState: session.ltState,
		trackers: session.trackers,
		windows_evaluated: session.windows_evaluated,
		finalStates: session.finalStates,
		last_evaluated_index: session.last_evaluated_index
	};
	return sprintf('%J', cp);
}

function restoreStreamSession(inputs, rawOptions, checkpointString) {
	let cp = json(checkpointString);
	if (cp == null || type(cp) != 'object') return null;
	let session = createStreamSession(inputs, rawOptions);
	for (let k in [ 'line_offset', 'processed_records', 'source_valid_records', 'invalid_count',
		'invalid_details', 'duplicate_timestamps_skipped', 'first_ts', 'last_ts', 'last_accepted_ts',
		'gaps', 'gap_count', 'max_gap_s', 'missing_estimated_records', 'significant_seen',
		'metric_counts', 'window', 'ltState', 'trackers', 'windows_evaluated', 'finalStates',
		'last_evaluated_index' ]) {
		if (cp[k] != null) session[k] = cp[k];
	}
	if (session.ltState != null) {
		normalizeLtMetricFields(session.ltState);
		let wantSafety = session.options.bootstrap_safety === 1;
		if (session.ltState.calibration == null ||
			(session.ltState.calibration.enabled === true) !== wantSafety) {
			configureLtCalibration(session.ltState, inputs, session.options);
			normalizeLtMetricFields(session.ltState);
		}
	}
	return session;
}

// ---------------------------------------------------------------------------
// CLI wrapper (read-only inputs; writes only to explicit output directories).
// Hardened Phase 4.1: directory validation, bounded tail reads, staged batch
// write with backup/rollback, and optional USB-mount/fallback handling.
// ---------------------------------------------------------------------------
function safePath(p) {
	return type(p) == 'string' && match(p, /^\/[A-Za-z0-9_./-]+$/) != null;
}

function readTextBounded(path, maxBytes, ioTimeout) {
	if (!safePath(path)) return null;
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d cat %s 2>/dev/null', ioTimeout, path));
	} catch (e) { return null; }
	if (!p) return null;
	let out = p.read('all');
	let rc = p.close();
	if (rc != 0) return null;
	if (out == null) return '';
	if (maxBytes != null && length(out) > maxBytes) return null;
	return out;
}

function isMountedPath(mp) {
	if (!safePath(mp)) return false;
	let mounts = readTextBounded('/proc/mounts', 65536, 4);
	if (mounts == null) return false;
	return index(mounts, ' ' + mp + ' ') >= 0;
}

function parseJsonSafe(path, maxBytes, ioTimeout) {
	let raw = readTextBounded(path, maxBytes, ioTimeout);
	if (raw == null || trim(raw) == '') return null;
	try {
		let j = json(raw);
		return type(j) == 'object' ? j : null;
	} catch (e) { return null; }
}

function listTelemetryDesc(dir) {
	let out = [];
	if (!safePath(dir)) return out;
	let names = null;
	try { names = lsdir(dir); } catch (e) { names = null; }
	if (!names || type(names) != 'array') return out;
	for (let n in names) if (match(n, /^telemetry-[0-9]{8}\.jsonl$/)) push(out, n);
	for (let i = 1; i < length(out); i++) {
		let x = out[i], j = i - 1;
		while (j >= 0 && out[j] < x) { out[j + 1] = out[j]; j--; }
		out[j + 1] = x;
	}
	return out;
}

function readBoundedTelemetry(dir, maxRecords, ioTimeout) {
	let files = listTelemetryDesc(dir);
	if (length(files) == 0) return '';
	let chunks = [];
	let have = 0;
	for (let i = 0; i < length(files) && have < maxRecords && i < 14; i++) {
		let path = dir + '/' + files[i];
		let need = maxRecords - have;
		let p = null;
		try {
			p = popen(sprintf('/usr/bin/timeout %d tail -n %d %s 2>/dev/null', ioTimeout, need, path));
		} catch (e) { p = null; }
		if (!p) continue;
		let out = p.read('all');
		let rc = p.close();
		if (rc != 0 || out == null) continue;
		let lines = split(out, '\n');
		let nonEmpty = [];
		for (let l in lines) if (trim(l) != '') push(nonEmpty, l);
		if (length(nonEmpty) == 0) continue;
		if (length(nonEmpty) > need) {
			let start = length(nonEmpty) - need;
			let trimmed = [];
			for (let l = start; l < length(nonEmpty); l++) push(trimmed, nonEmpty[l]);
			nonEmpty = trimmed;
		}
		let nchunks = [ join('\n', nonEmpty) + '\n' ];
		for (let c in chunks) push(nchunks, c);
		chunks = nchunks;
		have += length(nonEmpty);
	}
	return join('', chunks);
}

let listTelemetryAsc = null;
let readArchiveChunk = null;

function dirAndBaseForPath(p) {
	if (!safePath(p)) return null;
	let idx = -1;
	for (let i = 0; i < length(p); i++) if (substr(p, i, 1) == '/') idx = i;
	if (idx < 0) return null;
	let dir = idx == 0 ? '/' : substr(p, 0, idx);
	let base = substr(p, idx + 1);
	if (base == '') return null;
	return { dir: dir, base: base };
}

function runShellQuiet(cmd, ioTimeout) {
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d sh -c \'%s\' 2>/dev/null', ioTimeout, cmd));
	} catch (e) { p = null; }
	if (!p) return -1;
	p.read('all');
	return p.close();
}

function writeCheckpointFile(path, text) {
	let parts = dirAndBaseForPath(path);
	if (parts == null) return false;
	let stage = '/tmp/phase44-checkpoint-stage.tmp';
	try { writefile(stage, text); } catch (e) { return false; }
	let cmd = 'cd ' + parts.dir + ' || { rm -f ' + stage + '; exit 1; }; ' +
		'[ -e ' + parts.base + ' ] && [ ! -f ' + parts.base + ' ] && { rm -f ' + stage + '; exit 1; }; ' +
		'if ! cat ' + stage + ' > ' + parts.base + '.tmp; then rm -f ' + parts.base + '.tmp ' + stage + '; exit 2; fi; ' +
		'mv -f ' + parts.base + '.tmp ' + parts.base + ' || { rm -f ' + parts.base + '.tmp ' + stage + '; exit 3; }; ' +
		'rm -f ' + stage + '; exit 0';
	let rc = runShellQuiet(cmd, 4);
	return rc == 0;
}

function countArchiveLines(path, ioTimeout) {
	if (!safePath(path)) return null;
	let p = null;
	try { p = popen(sprintf('/usr/bin/timeout %d wc -l %s 2>/dev/null', ioTimeout, path)); } catch (e) { return null; }
	if (!p) return null;
	let out = p.read('all');
	let rc = p.close();
	if (rc != 0 || out == null) return null;
	let s = trim('' + out);
	let digits = '';
	for (let i = 0; i < length(s); i++) {
		let c = substr(s, i, 1);
		if (c >= '0' && c <= '9') digits += c; else break;
	}
	if (digits == '') return null;
	return int(digits);
}

function buildCliCheckpointDoc(session, fileOffsets) {
	let o = session.options;
	return {
		format: 'aito-phase44-checkpoint',
		version: 1,
		created_at_ts: time(),
		options_snapshot: {
			window_size: o.window_size,
			min_samples: o.min_samples,
			expected_interval_s: o.expected_interval_s,
			gap_threshold_s: o.gap_threshold_s,
			significant_gap_s: o.significant_gap_s,
			eval_stride: o.eval_stride,
			lt_window: o.lt_window,
			lt_min_reference_samples: o.lt_min_reference_samples,
			lt_mature_samples: o.lt_mature_samples,
			lt_promote_samples: o.lt_promote_samples,
			lt_stats_refresh_evals: o.lt_stats_refresh_evals,
			lt_min_guard_samples: o.lt_min_guard_samples,
			bootstrap_safety: o.bootstrap_safety,
			bootstrap_confirm_samples: o.bootstrap_confirm_samples,
			calibration_manifest: session.inputs && session.inputs.calibration_manifest != null ? session.inputs.calibration_manifest : null
		},
		file_offsets: fileOffsets,
		session: json(serializeStreamSession(session))
	};
}

function checkpointOptionsCompatible(snapshot, options, inputs) {
	if (snapshot == null || type(snapshot) != 'object') return false;
	let keys = [ 'window_size', 'min_samples', 'expected_interval_s', 'gap_threshold_s', 'significant_gap_s',
		'eval_stride', 'lt_window', 'lt_min_reference_samples', 'lt_mature_samples', 'lt_promote_samples',
		'lt_stats_refresh_evals', 'lt_min_guard_samples', 'bootstrap_safety', 'bootstrap_confirm_samples' ];
	for (let k in keys) {
		let a = snapshot[k];
		if (a == null || +a != +options[k]) return false;
	}
	let am = inputs && inputs.calibration_manifest != null ? inputs.calibration_manifest : null;
	if (sprintf('%J', snapshot.calibration_manifest) != sprintf('%J', am)) return false;
	return true;
}

function baseNameOfPath(p) {
	let idx = -1;
	for (let i = 0; i < length(p); i++) if (substr(p, i, 1) == '/') idx = i;
	return idx < 0 ? p : substr(p, idx + 1);
}

function runCliArchiveStream(telemetryDir, session, fileOffsets, maxRecords, chunkSize, ioTimeout) {
	let files = listTelemetryAsc(telemetryDir);
	for (let fn in fileOffsets) {
		let off = int(fileOffsets[fn]);
		if (off <= 0) continue;
		let found = false;
		for (let x in files) if (baseNameOfPath(x) == fn) found = true;
		if (!found) return { ok: false, error: 'checkpoint references missing telemetry file: ' + fn, chunks: 0 };
	}
	let chunks = 0;
	let stop = false;
	for (let full in files) {
		if (stop) break;
		let name = baseNameOfPath(full);
		let path = full;
		let offset = int(fileOffsets[name] || 0);
		if (offset > 0) {
			let total = countArchiveLines(path, ioTimeout);
			if (total == null) return { ok: false, error: 'cannot count telemetry lines for ' + name, chunks: chunks };
			if (offset > total) return { ok: false, error: 'checkpoint offset ' + offset + ' exceeds line count ' + total + ' for ' + name, chunks: chunks };
			if (offset == total) continue;
		}
		let start = offset + 1;
		while (!stop) {
			let readCount = chunkSize;
			if (maxRecords > 0) {
				let remaining = maxRecords - session.processed_records;
				if (remaining <= 0) { stop = true; break; }
				if (readCount > remaining) readCount = remaining;
			}
			if (readCount < 1) { stop = true; break; }
			let raw = readArchiveChunk(path, start, readCount, ioTimeout);
			if (raw == null || raw == '') break;
			let part = physicalLines(raw);
			if (length(part) == 0) break;
			processStreamLines(session, part, false);
			chunks++;
			fileOffsets[name] = start - 1 + length(part);
			start += length(part);
			if (length(part) < readCount) break;
			if (maxRecords > 0 && session.processed_records >= maxRecords) { stop = true; break; }
		}
	}
	return { ok: true, error: null, chunks: chunks, file_offsets: fileOffsets };
}

function cleanupStageFiles() {
	let p = null;
	try {
		p = popen('/usr/bin/timeout 4 rm -f /tmp/phase4-stage-0.tmp /tmp/phase4-stage-1.tmp /tmp/phase4-stage-2.tmp /tmp/phase4-stage-3.tmp 2>/dev/null');
	} catch (e) { p = null; }
	if (p) { p.read('all'); p.close(); }
}

function writeReportsBatch(outDir, names, dataList, ioTimeout) {
	if (!safePath(outDir) || length(names) != 4 || length(dataList) != 4) return false;
	// Stage all four payloads in tmpfs first so out-dir is not touched if memory/disk staging fails.
	for (let i = 0; i < 4; i++) {
		try {
			writefile('/tmp/phase4-stage-' + i + '.tmp', dataList[i]);
		} catch (e) {
			cleanupStageFiles();
			return false;
		}
	}
	let cleanArtifacts = 'rm -f phase4-report.json.tmp phase4-report.html.tmp phase4-decisions.jsonl.tmp phase4-replay-summary.json.tmp /tmp/phase4-stage-0.tmp /tmp/phase4-stage-1.tmp /tmp/phase4-stage-2.tmp /tmp/phase4-stage-3.tmp; ';
	let cleanMeta = 'rm -f phase4-report.json.bak phase4-report.html.bak phase4-decisions.jsonl.bak phase4-replay-summary.json.bak phase4-report.json.absent phase4-report.html.absent phase4-decisions.jsonl.absent phase4-replay-summary.json.absent; ';
	let script = 'cleanup(){ ' + cleanArtifacts + '}; ';
	script += 'cd ' + outDir + ' || exit 1; ';
	// Preflight: existing final names must be regular files (never overwrite directories/special files).
	script += 'for f in phase4-report.json phase4-report.html phase4-decisions.jsonl phase4-replay-summary.json; do [ -e "$f" ] && [ ! -f "$f" ] && exit 1; done; ';
	// Copy staged payloads to temporary files in output dir.
	for (let i = 0; i < 4; i++) {
		script += 'if ! cat /tmp/phase4-stage-' + i + '.tmp > ' + names[i] + '.tmp; then cleanup; exit 2; fi; ';
	}
	// Back up existing regular outputs (or record absence) before replacing any.
	for (let i = 0; i < 4; i++) {
		let n = names[i];
		script += 'if [ -f ' + n + ' ]; then cp -f ' + n + ' ' + n + '.bak || { cleanup; ' + cleanMeta + ' exit 3; }; else : > ' + n + '.absent || { cleanup; ' + cleanMeta + ' exit 3; }; fi; ';
	}
	// Replace all four; on any failure restore backups and remove newly created finals.
	for (let i = 0; i < 4; i++) {
		let n = names[i];
		script += 'if ! mv -f ' + n + '.tmp ' + n + '; then ';
		for (let j = 0; j < 4; j++) {
			let m = names[j];
			script += 'if [ -f ' + m + '.bak ]; then mv -f ' + m + '.bak ' + m + '; else rm -f ' + m + '; fi; rm -f ' + m + '.absent; ';
		}
		script += cleanArtifacts + 'exit 4; fi; ';
	}
	// Success cleanup.
	script += cleanMeta + cleanArtifacts + 'exit 0';
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d sh -c \'%s\' 2>/dev/null', ioTimeout, script));
	} catch (e) { p = null; }
	if (!p) { cleanupStageFiles(); return false; }
	p.read('all');
	let rc = p.close();
	cleanupStageFiles();
	return rc == 0;
}


listTelemetryAsc = function(dir) {
	let names = listTelemetryDesc(dir);
	let n = length(names);
	for (let i = 0; i < int(n / 2); i++) {
		let j = n - 1 - i;
		let tmp = names[i]; names[i] = names[j]; names[j] = tmp;
	}
	let out = [];
	for (let nm in names) push(out, dir + '/' + nm);
	return out;
};

readArchiveChunk = function(path, startLine, count, ioTimeout) {
	if (!safePath(path)) return null;
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d sed -n "%d,%dp" %s 2>/dev/null', ioTimeout, startLine, startLine + count - 1, path));
	} catch (e) { return null; }
	if (!p) return null;
	let out = p.read('all');
	let rc = p.close();
	if (rc != 0) return null;
	return out == null ? '' : out;
};

function nextArchiveChunk(iter, files, count, ioTimeout) {
	while (iter.file_idx < length(files)) {
		let raw = readArchiveChunk(files[iter.file_idx], iter.start_line, count, ioTimeout);
		if (raw == null || raw == '') {
			iter.file_idx++;
			iter.start_line = 1;
			continue;
		}
		iter.start_line += count;
		return raw;
	}
	return null;
}

function cliUsage() {
	print('Usage: ucode phase44-engine.uc --out-dir DIR [--fallback-dir DIR] [--usb-mountpoint DIR] [--telemetry-dir DIR] [--records N] [--window N] [--min-samples N] [--chunk-size N] [--checkpoint-in PATH] [--checkpoint-out PATH] [--max-records N] [--bootstrap-safety] [--calibration-file PATH]\n');
}

function cliMain() {
	let args = {};
	for (let i = 0; i < length(ARGV); i++) {
		let a = ARGV[i];
		if (match(a, /^--[a-z-]+$/)) {
			if (i + 1 < length(ARGV) && !match(ARGV[i + 1], /^--[a-z-]+$/)) { args[substr(a, 2)] = ARGV[i + 1]; i++; }
			else args[substr(a, 2)] = 'true';
		}
	}
	if (args.help != null) { cliUsage(); exit(0); }
	let telemetryDir = args['telemetry-dir'] != null ? args['telemetry-dir'] : '/mnt/usb/.aito';
	let outDir = args['out-dir'];
	let fallbackDir = args['fallback-dir'];
	let usbMountpoint = args['usb-mountpoint'];
	if (outDir == null || !safePath(outDir)) { cliUsage(); exit(1); }
	if (fallbackDir != null && !safePath(fallbackDir)) { print('invalid --fallback-dir\n'); exit(1); }
	if (usbMountpoint != null && !safePath(usbMountpoint)) { print('invalid --usb-mountpoint\n'); exit(1); }
	if (!safePath(telemetryDir)) { print('invalid --telemetry-dir\n'); exit(1); }
	if (outDir == telemetryDir || (fallbackDir != null && fallbackDir == telemetryDir)) {
		print('error: output/fallback directory must differ from telemetry input directory\n');
		exit(1);
	}
	let checkpointIn = args['checkpoint-in'] != null ? args['checkpoint-in'] : null;
	let checkpointOut = args['checkpoint-out'] != null ? args['checkpoint-out'] : null;
	if (checkpointIn != null && !safePath(checkpointIn)) { print('invalid --checkpoint-in\n'); exit(1); }
	if (checkpointOut != null && !safePath(checkpointOut)) { print('invalid --checkpoint-out\n'); exit(1); }
	if (checkpointOut != null && outDir == checkpointOut) { print('error: checkpoint-out must not be output directory\n'); exit(1); }
	let maxRecords = 0;
	if (args['max-records'] != null) {
		maxRecords = int(args['max-records']);
		if (maxRecords < 1) { print('invalid --max-records\n'); exit(1); }
	}
	let bootstrapSafety = args['bootstrap-safety'] != null;
	let calibrationManifest = null;
	if (args['calibration-file'] != null) {
		if (!safePath(args['calibration-file'])) { print('invalid --calibration-file\n'); exit(1); }
		let rawMan = readTextBounded(args['calibration-file'], 256 * 1024, 4);
		if (rawMan == null) { print('error: cannot read calibration file\n'); exit(1); }
		let man = null;
		try { man = json(rawMan); } catch (e) { man = null; }
		if (man == null || type(man) != 'object') { print('error: invalid calibration manifest JSON\n'); exit(1); }
		calibrationManifest = man;
		bootstrapSafety = true;
	}
	let teleFiles = listTelemetryDesc(telemetryDir);
	if (length(teleFiles) == 0) {
		print('error: no telemetry input files in ' + telemetryDir + '\n');
		exit(1);
	}
	let records = args.records != null ? int(args.records) : DEFAULTS.records;
	if (records < 1) records = DEFAULTS.records;
	if (records > DEFAULTS.max_records) records = DEFAULTS.max_records;
	let options = {
		records: records,
		window_size: args.window != null ? int(args.window) : DEFAULTS.window_size,
		min_samples: args['min-samples'] != null ? int(args['min-samples']) : DEFAULTS.min_samples,
		bootstrap_safety: bootstrapSafety ? 1 : 0
	};
	let chunkSize = args['chunk-size'] != null ? int(args['chunk-size']) : 0;
	let streamMode = chunkSize > 0 || checkpointIn != null || checkpointOut != null || maxRecords > 0;
	if (streamMode && chunkSize <= 0) chunkSize = 100;
	if (chunkSize > 0) {
		if (chunkSize < 10) chunkSize = 10;
		if (chunkSize > 1000) chunkSize = 1000;
	}
	let inputs = {
		source_label: streamMode ? 'router_files_chunked' : 'router_files',
		telemetry_text: '',
		calibration_manifest: calibrationManifest,
		phase2_state: parseJsonSafe(telemetryDir + '/learning-state.json', 1024 * 1024, 4),
		phase2_insights: parseJsonSafe(telemetryDir + '/insights-latest.json', 1024 * 1024, 4),
		phase3_state: parseJsonSafe(telemetryDir + '/advisory-state.json', 1024 * 1024, 4),
		phase3_advisories: parseJsonSafe(telemetryDir + '/advisories-latest.json', 1024 * 1024, 4)
	};
	let result;
	let chunkCount = 0;
	if (streamMode) {
		let normalized = normalizeOptions(options);
		let session = null;
		let fileOffsets = {};
		if (checkpointIn != null) {
			let rawCp = readTextBounded(checkpointIn, 4 * 1024 * 1024, 4);
			if (rawCp == null) { print('error: cannot read checkpoint-in\n'); exit(1); }
			let doc = null;
			try { doc = json(rawCp); } catch (e) { doc = null; }
			if (doc == null || type(doc) != 'object' || doc.format != 'aito-phase44-checkpoint' || numOrNull(doc.version) != 1) {
				print('error: invalid checkpoint-in format/version\n');
				exit(1);
			}
			if (!checkpointOptionsCompatible(doc.options_snapshot, normalized, inputs)) {
				print('error: checkpoint options or calibration manifest incompatible with current run\n');
				exit(1);
			}
			if (type(doc.file_offsets) != 'object') { print('error: invalid checkpoint file_offsets\n'); exit(1); }
			for (let fn in doc.file_offsets) fileOffsets[fn] = int(doc.file_offsets[fn]);
			session = restoreStreamSession(inputs, normalized, sprintf('%J', doc.session));
			if (session == null) { print('error: cannot restore checkpoint session\n'); exit(1); }
		} else {
			session = createStreamSession(inputs, normalized);
		}
		let runRes = runCliArchiveStream(telemetryDir, session, fileOffsets, maxRecords, chunkSize, 4);
		if (runRes.ok !== true) { print('error: ' + runRes.error + '\n'); exit(1); }
		chunkCount = runRes.chunks;
		let checkpointSessionSnapshot = null;
		if (checkpointOut != null) checkpointSessionSnapshot = serializeStreamSession(session);
		session.chunks_processed = chunkCount;
		result = finalizeStream(session);
		if (checkpointOut != null) {
			let doc = buildCliCheckpointDoc(session, fileOffsets);
			doc.session = json(checkpointSessionSnapshot);
			doc.chunks_processed = chunkCount;
			if (!writeCheckpointFile(checkpointOut, sprintf('%J', doc) + '\n')) {
				print('error: cannot write checkpoint-out\n');
				exit(1);
			}
		}
	} else {
		inputs.telemetry_text = readBoundedTelemetry(telemetryDir, records + 20, 4);
		result = runPhase4Engine(inputs, options);
	}
	let names = [ 'phase4-report.json', 'phase4-report.html', 'phase4-decisions.jsonl', 'phase4-replay-summary.json' ];
	let data = [ result.outputs.report_json, result.outputs.report_html, result.outputs.decisions_jsonl, result.outputs.replay_summary_json ];
	let usedDir = null;
	let fallbackUsed = false;
	let primaryAllowed = !(usbMountpoint != null && !isMountedPath(usbMountpoint));
	if (primaryAllowed && writeReportsBatch(outDir, names, data, 4)) {
		usedDir = outDir;
	} else if (fallbackDir != null && fallbackDir != outDir && writeReportsBatch(fallbackDir, names, data, 4)) {
		usedDir = fallbackDir;
		fallbackUsed = true;
	} else {
		print('write failed: no safe output directory available\n');
		exit(1);
	}
	if (streamMode) {
		print(sprintf('phase4 simulation complete: records=%d decisions=%d simulated=%d rejected=%d inconclusive=%d out_dir=%s fallback=%s chunk_size=%d chunks=%d\n',
			result.report.records_processed, result.report.decisions_evaluated, result.report.simulated_decisions,
			result.report.rejected_decisions, result.report.inconclusive_decisions,
			usedDir, fallbackUsed ? 'true' : 'false', chunkSize, chunkCount));
	} else {
		print(sprintf('phase4 simulation complete: records=%d decisions=%d simulated=%d rejected=%d inconclusive=%d out_dir=%s fallback=%s\n',
			result.report.records_processed, result.report.decisions_evaluated, result.report.simulated_decisions,
			result.report.rejected_decisions, result.report.inconclusive_decisions,
			usedDir, fallbackUsed ? 'true' : 'false'));
	}
}

if (length(ARGV) > 0) cliMain();

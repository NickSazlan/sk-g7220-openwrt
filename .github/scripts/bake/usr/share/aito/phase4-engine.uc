// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 4 - simulation-only historical replay and decision evaluation.
//
// This file is pure advisory/simulation logic plus a read-only CLI wrapper.
// It never executes a network or configuration action, never imports an
// action runner, and never modifies source telemetry or Phase 2/3 state.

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
	baseline_mature_records: 180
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
	for (let i = length(arr) - 1; i >= 0 && length(vals) < lookback; i--) {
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
		'baseline_min_samples', 'baseline_warmup_records', 'baseline_mature_records' ])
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

function buildContext(inputs, replay, options) {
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
	let replayMaturity = deriveMaturityFromRecords(length(replay.records), options);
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
		out[k] = { key: k, samples: samples, nulls: nulls, available: samples > 0 };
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

function buildScenarioState(scenario, win, ctx, options, parts) {
	let required = parts.required_metrics || [];
	let status = metricStatus(win, required);
	let missing = [];
	let insufficient = [];
	for (let k in required) {
		let st = status[k];
		if (st == null || st.samples == 0) push(missing, k);
		else if (st.samples < options.min_samples) push(insufficient, k);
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
	return {
		scenario: scenario,
		condition: CONDITION_BY_SCENARIO[scenario],
		active: active,
		required_metrics: required,
		required_metric_status: status,
		missing_required_metrics: missing,
		insufficient_required_metrics: insufficient,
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
			completeness_score: round2(completenessScore),
			incomplete_window: length(win) < options.window_size,
			final_window_gap_events: windowGapCount(win, options.gap_threshold_s)
		},
		baseline_maturity: ctx.baseline_maturity,
		confidence: confidence,
		confidence_level: confidenceLevelOf(confidence),
		severity: severity,
		impact_stats: parts.impact_stats || []
	};
}

function evalUploadScenario(win, ctx, options) {
	let required = [ 'wan_up_bps', 'ping_public_avg_ms' ];
	let upArr = metricArray(win, 'wan_up_bps');
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let upEx = excursion(upArr, { lookback: 3, z: 3, minDelta: 1000000, floor: 2000000, minRatio: 1.5 });
	let latEx = excursion(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 });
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
	let lineLossEx = excursion(lossArr, { lookback: 3, z: 3, minDelta: 1, floor: 1, minRatio: 1.5 });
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
		impact_stats: impacts
	});
}

function evalWifiScenario(win, ctx, options, band) {
	let busyKey = 'wifi_' + band + '_busy_pct';
	let retryKey = 'wifi_' + band + '_tx_retries_delta';
	let failedKey = 'wifi_' + band + '_tx_failed_delta';
	let clientKey = 'wifi_' + band + '_clients';
	let noiseKey = 'wifi_' + band + '_noise_dbm';
	let required = [ busyKey, retryKey, clientKey ];
	let busyArr = metricArray(win, busyKey);
	let retryArr = metricArray(win, retryKey);
	let clientArr = metricArray(win, clientKey);
	let busyEx = excursion(busyArr, { lookback: 3, z: 3, minDelta: 10, floor: 40, minRatio: 1.4 });
	let retEx = excursion(retryArr, { lookback: 3, z: 3, minDelta: 10, floor: 10, minRatio: 1.5 });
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
	let failedEx = excursion(metricArray(win, failedKey), { lookback: 3, z: 3, minDelta: 2, floor: 2, minRatio: 1.5 });
	if (failedEx.evaluated) push(supporting, evidenceItem(failedKey, failedEx, 'tx_failed_excursion'));
	let noiseEx = excursion(metricArray(win, noiseKey), { lookback: 3, z: 3, minDelta: 5, minRatio: 0 });
	if (noiseEx.evaluated) push(supporting, evidenceItem(noiseKey, noiseEx, 'noise_observation'));
	if (active && clientsLast != null && clientsLast <= 0) {
		push(conflicting, {
			code: 'no_active_clients',
			metrics: [ clientKey ],
			detail: 'No associated clients reported; congestion impact on clients cannot be supported'
		});
	}
	let tpEx = excursion(metricArray(win, 'wifi_total_bps'), { lookback: 3, z: 3, minDelta: 2000000 });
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
		impact_stats: impacts
	});
}

function evalResourceScenario(win, ctx, options) {
	let required = [ 'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'ping_public_avg_ms', 'wan_total_bps' ];
	let cpuArr = metricArray(win, 'cpu_busy_pct_avg');
	let loadArr = metricArray(win, 'load1');
	let memArr = metricArray(win, 'mem_available_kb');
	let ctArr = metricArray(win, 'conntrack_count');
	let ctPctArr = metricArray(win, 'conntrack_pct');
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let wanArr = metricArray(win, 'wan_total_bps');
	let cpuEx = excursion(cpuArr, { lookback: 3, z: 3, minDelta: 15, floor: 50, minRatio: 1.5 });
	let loadEx = excursion(loadArr, { lookback: 3, z: 3, minDelta: 0.8, floor: 1.0, minRatio: 1.5 });
	let memEx = excursion(memArr, { lookback: 3, z: 3, minDelta: 20000 });
	let ctEx = excursion(ctArr, { lookback: 3, z: 3, minDelta: 300, floor: 300, minRatio: 1.5 });
	let ctPct = lastValid(ctPctArr);
	let pingEx = excursion(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 });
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
		impact_stats: impacts
	});
}

function evalWanLineScenario(win, ctx, options) {
	let required = [ 'ping_public_avg_ms', 'line_state', 'line_ping_ms', 'line_loss_pct' ];
	let pingArr = metricArray(win, 'ping_public_avg_ms');
	let linePingArr = metricArray(win, 'line_ping_ms');
	let lineLossArr = metricArray(win, 'line_loss_pct');
	let lineStateArr = metricArray(win, 'line_state');
	let pingEx = excursion(pingArr, { lookback: 3, z: 3, minDelta: 3, minRatio: 1.25 });
	let linePingEx = excursion(linePingArr, { lookback: 3, z: 3, minDelta: 5, floor: 30, minRatio: 1.3 });
	let lineLossEx = excursion(lineLossArr, { lookback: 3, z: 3, minDelta: 1, floor: 1, minRatio: 1.5 });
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
		impact_stats: impacts
	});
}

function evaluateScenarios(win, ctx, options) {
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
			});
		}
		return out;
	}
	out.upload_bufferbloat = evalUploadScenario(win, ctx, options);
	out.wifi_congestion_2g = evalWifiScenario(win, ctx, options, '2g');
	out.wifi_congestion_5g = evalWifiScenario(win, ctx, options, '5g');
	out.resource_pressure = evalResourceScenario(win, ctx, options);
	out.wan_line_degradation = evalWanLineScenario(win, ctx, options);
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

function runSafetyGate(decision, state, replay, options, finalActive) {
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
	if (!finalActive) {
		push(reasons, {
			code: 'condition_resolved_before_replay_end',
			detail: 'condition was observed earlier in replay but is not active at replay end'
		});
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
			condition_active_at_replay_end: finalActive === true,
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

function buildDecision(tracker, state, replay, ctx, options, finalActive, atTs) {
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
		resolution: finalActive ? null : { resolved: true, resolved_at: tracker.resolved_at },
		phase3_advisory_context: findPhase3Advisory(ctx, scenario),
		limitations: [
			'Historical replay association does not prove causation.',
			'Simulation does not predict or guarantee improvement from any future action.',
			'Every decision is simulation-only and requires human approval; nothing is executed.'
		]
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
	let gate = runSafetyGate(decision, state, replay, options, finalActive);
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
	let period = {
		first_ts: replay.first_ts,
		last_ts: replay.last_ts,
		first_local: formatLocal(replay.first_ts),
		last_local: formatLocal(replay.last_ts),
		duration_s: replay.duration_s,
		expected_interval_s: options.expected_interval_s,
		expected_slots: replay.expected_slots,
		records_processed: length(replay.records),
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
		final_window_records: length(replay.records) < options.window_size ? length(replay.records) : options.window_size,
		incomplete_window: length(replay.records) < options.window_size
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
			records_processed: length(replay.records)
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
	push(h, '</div>');
	push(h, '</div></body></html>');
	return join('\n', h);
}

function runPhase4Engine(inputs, rawOptions) {
	let options = normalizeOptions(rawOptions);
	let sourceLabel = inputs && inputs.source_label != null ? '' + inputs.source_label : 'unspecified';
	let replay = replayTelemetry(inputs && inputs.telemetry_text != null ? inputs.telemetry_text : '', options);
	let ctx = buildContext(inputs, replay, options);
	let generatedAt = options.now_ts != null ? +options.now_ts : time();
	// Evaluate scenarios along replay timeline on bounded rolling windows.
	let trackers = {};
	let window = [];
	let windowsEvaluated = 0;
	let finalStates = evaluateScenarios(window, ctx, options);
	for (let i = 0; i < length(replay.records); i++) {
		push(window, replay.records[i]);
		while (length(window) > options.window_size) {
			let nw = [];
			for (let j = 1; j < length(window); j++) push(nw, window[j]);
			window = nw;
		}
		let isLast = (i == length(replay.records) - 1);
		if (isLast || (i % options.eval_stride) == 0) {
			let states = evaluateScenarios(window, ctx, options);
			windowsEvaluated++;
			for (let s in SCENARIO_ORDER) {
				let st = states[s];
				let tr = trackers[s];
				if (st.active) {
					if (tr == null) {
						tr = { key: s, first_seen: replay.records[i].ts, last_seen: replay.records[i].ts, occurrences: 0, max_confidence: 0, max_severity: 'none', resolved_at: null, last_active_state: st };
						trackers[s] = tr;
					}
					tr.last_seen = replay.records[i].ts;
					tr.occurrences++;
					if (st.confidence > tr.max_confidence) tr.max_confidence = st.confidence;
					if (severityWeight(st.severity) > severityWeight(tr.max_severity)) tr.max_severity = st.severity;
					tr.last_active_state = st;
				} else if (tr != null && tr.resolved_at == null) {
					tr.resolved_at = replay.records[i].ts;
				}
			}
			finalStates = states;
		}
	}
	// Build scenario summary for all evaluated scenarios.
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
			supporting_evidence_count: st ? length(st.supporting_evidence) : 0
		});
	}
	let replaySummary = buildReplaySummary(replay, ctx, options, scenarioSummary, generatedAt);
	replaySummary.data_source = sourceLabel;
	// One decision per observed scenario (duplicate ongoing windows suppressed/updated).
	let decisions = [];
	let atTs = replay.last_ts != null ? replay.last_ts : generatedAt;
	for (let s in SCENARIO_ORDER) {
		let tr = trackers[s];
		if (tr == null) continue;
		let finalActive = finalStates[s] && finalStates[s].active === true;
		let state = finalActive ? finalStates[s] : tr.last_active_state;
		push(decisions, buildDecision(tr, state, replaySummary, ctx, options, finalActive, atTs));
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

function cliUsage() {
	print('Usage: ucode phase4-engine.uc --out-dir DIR [--fallback-dir DIR] [--usb-mountpoint DIR] [--telemetry-dir DIR] [--records N] [--window N] [--min-samples N]\n');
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
		min_samples: args['min-samples'] != null ? int(args['min-samples']) : DEFAULTS.min_samples
	};
	let inputs = {
		source_label: 'router_files',
		telemetry_text: readBoundedTelemetry(telemetryDir, records + 20, 4),
		phase2_state: parseJsonSafe(telemetryDir + '/learning-state.json', 1024 * 1024, 4),
		phase2_insights: parseJsonSafe(telemetryDir + '/insights-latest.json', 1024 * 1024, 4),
		phase3_state: parseJsonSafe(telemetryDir + '/advisory-state.json', 1024 * 1024, 4),
		phase3_advisories: parseJsonSafe(telemetryDir + '/advisories-latest.json', 1024 * 1024, 4)
	};
	let result = runPhase4Engine(inputs, options);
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
	print(sprintf('phase4 simulation complete: records=%d decisions=%d simulated=%d rejected=%d inconclusive=%d out_dir=%s fallback=%s\n',
		result.report.records_processed, result.report.decisions_evaluated, result.report.simulated_decisions,
		result.report.rejected_decisions, result.report.inconclusive_decisions,
		usedDir, fallbackUsed ? 'true' : 'false'));
}

if (length(ARGV) > 0) cliMain();

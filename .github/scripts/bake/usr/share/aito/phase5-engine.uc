// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 5 - predictive telemetry forecasting (observe / predict only).
//
// This file is pure advisory/forecast logic plus a read-only CLI wrapper.
// It never executes a network or configuration action, never imports an
// action runner, never modifies telemetry or Phase 2/3 state, and writes
// only the explicit output files in the caller-supplied --out-dir.
//
// Status: isolated Phase 5 prototype; production AITO keeps running
// Phase 1/2/3/3.5 in observe mode. This file is not deployed to the router.

'use strict';

import { readfile, writefile, lsdir, lstat, popen } from 'fs';
import { sqrt } from 'math';

const PHASE = 5;
const NAME = 'predictive_forecast';
const MODE = 'observe_predict_only';

const HORIZONS_MIN = [ 15, 30, 60 ];
const HORIZON_DAMP = { '15': 0.9, '30': 0.75, '60': 0.5 };
const INTERVAL_Z = 1.96;

const METRIC_ORDER = [
	'wan_up_bps', 'wan_down_bps', 'wan_total_bps',
	'ping_public_avg_ms', 'ping_public_jitter_ms', 'ping_public_loss_pct',
	'ping_tm_avg_ms', 'ping_tm_jitter_ms', 'ping_tm_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'conntrack_pct',
	'wifi_2g_busy_pct', 'wifi_2g_tx_retries_delta', 'wifi_2g_tx_failed_delta',
	'wifi_5g_busy_pct', 'wifi_5g_tx_retries_delta', 'wifi_5g_tx_failed_delta',
	'wifi_total_bps', 'line_ping_ms', 'line_loss_pct'
];

// Unit/physical bounds and a per-metric characteristic scale used only for
// the heuristic confidence score (not a threshold claim).
const METRIC_DEFS = {
	wan_up_bps: { unit: 'bps', min: 0, max: null, scale: 1000000 },
	wan_down_bps: { unit: 'bps', min: 0, max: null, scale: 5000000 },
	wan_total_bps: { unit: 'bps', min: 0, max: null, scale: 6000000 },
	ping_public_avg_ms: { unit: 'ms', min: 0, max: null, scale: 5 },
	ping_public_jitter_ms: { unit: 'ms', min: 0, max: null, scale: 3 },
	ping_public_loss_pct: { unit: 'pct', min: 0, max: 100, scale: 2 },
	ping_tm_avg_ms: { unit: 'ms', min: 0, max: null, scale: 5 },
	ping_tm_jitter_ms: { unit: 'ms', min: 0, max: null, scale: 3 },
	ping_tm_loss_pct: { unit: 'pct', min: 0, max: 100, scale: 2 },
	cpu_busy_pct_avg: { unit: 'pct', min: 0, max: 100, scale: 10 },
	load1: { unit: 'load', min: 0, max: null, scale: 0.5 },
	mem_available_kb: { unit: 'kB', min: 0, max: null, scale: 50000 },
	conntrack_count: { unit: 'count', min: 0, max: null, scale: 100 },
	conntrack_pct: { unit: 'pct', min: 0, max: 100, scale: 5 },
	wifi_2g_busy_pct: { unit: 'pct', min: 0, max: 100, scale: 10 },
	wifi_2g_tx_retries_delta: { unit: 'count', min: 0, max: null, scale: 10 },
	wifi_2g_tx_failed_delta: { unit: 'count', min: 0, max: null, scale: 5 },
	wifi_5g_busy_pct: { unit: 'pct', min: 0, max: 100, scale: 10 },
	wifi_5g_tx_retries_delta: { unit: 'count', min: 0, max: null, scale: 10 },
	wifi_5g_tx_failed_delta: { unit: 'count', min: 0, max: null, scale: 5 },
	wifi_total_bps: { unit: 'bps', min: 0, max: null, scale: 1000000 },
	line_ping_ms: { unit: 'ms', min: 0, max: null, scale: 5 },
	line_loss_pct: { unit: 'pct', min: 0, max: 100, scale: 2 }
};

// Heuristic fixed watch levels for descriptive crossing notes only.
// They are NOT incidents, alerts, thresholds for action, or adaptive baselines.
const WATCH_LEVELS = {
	ping_public_avg_ms: { direction: 'above', threshold: 100 },
	ping_tm_avg_ms: { direction: 'above', threshold: 100 },
	ping_public_loss_pct: { direction: 'above', threshold: 5 },
	ping_tm_loss_pct: { direction: 'above', threshold: 5 },
	cpu_busy_pct_avg: { direction: 'above', threshold: 80 },
	load1: { direction: 'above', threshold: 2.0 },
	conntrack_pct: { direction: 'above', threshold: 80 },
	mem_available_kb: { direction: 'below', threshold: 50000 },
	wifi_2g_busy_pct: { direction: 'above', threshold: 70 },
	wifi_5g_busy_pct: { direction: 'above', threshold: 70 },
	wifi_2g_tx_retries_delta: { direction: 'above', threshold: 100 },
	wifi_5g_tx_retries_delta: { direction: 'above', threshold: 100 },
	line_ping_ms: { direction: 'above', threshold: 100 },
	line_loss_pct: { direction: 'above', threshold: 5 }
};

const RAW_METRIC_KEYS = [
	'wan_up_bps', 'wan_down_bps',
	'ping_public_avg_ms', 'ping_public_loss_pct',
	'ping_tm_avg_ms', 'ping_tm_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count', 'conntrack_max',
	'wifi_2g_busy_pct', 'wifi_2g_tx_retries_delta', 'wifi_2g_tx_failed_delta',
	'wifi_5g_busy_pct', 'wifi_5g_tx_retries_delta', 'wifi_5g_tx_failed_delta',
	'wifi_down_bps_total', 'wifi_up_bps_total', 'line_ping_ms', 'line_loss_pct'
];

const DEFAULTS = {
	records: 120,
	window_size: 120,
	max_records: 1000,
	min_samples: 30,
	expected_interval_s: 60,
	gap_threshold_s: 180,
	significant_gap_s: 300,
	max_missing_ratio: 0.15
};

let renderHtmlReport = null;

const LIMITATIONS = [
	'Forecasts are statistical extrapolations from a short trailing window, not calibrated probabilities or guarantees.',
	'Network traffic is bursty and non-stationary; future values may fall outside the heuristic range.',
	'Real SK-G7220 history is still short; multi-day, weekly and time-of-day patterns are not validated yet.',
	'Known Phase 4.1/4.3 baseline-adaptation and bootstrap limitations are not resolved by this predictive layer.',
	'No accuracy, false-positive or false-negative rate is claimed.',
	'Watch levels are fixed heuristics for descriptive notes only; they are not incidents, alerts or actions.',
	'No action is executed, proposed for execution, or authorised by this report.'
];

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

function roundNum(v, digits) {
	if (v == null) return null;
	if (digits == null) digits = 2;
	let m = 1;
	for (let i = 0; i < digits; i++) m *= 10;
	return int(v * m + (v >= 0 ? 0.5 : -0.5)) / (m * 1.0);
}

function round1(v) { return roundNum(v, 1); }
function round2(v) { return roundNum(v, 2); }
function round4(v) { return roundNum(v, 4); }

function clampNum(v, lo, hi) {
	if (lo != null && v < lo) v = lo;
	if (hi != null && v > hi) v = hi;
	return v;
}

function fmtNumber(v, digits) {
	if (v == null) return 'n/a';
	if (digits == null) digits = 2;
	return '' + roundNum(v, digits);
}

function formatLocal(ts) {
	if (ts == null) return null;
	let lt = localtime(ts);
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', lt.year, lt.mon, lt.mday, lt.hour, lt.min, lt.sec);
}

function qsortNums(a, lo, hi) {
	while (lo < hi) {
		let pivot = a[int((lo + hi) / 2)];
		let i = lo, j = hi;
		while (i <= j) {
			while (a[i] < pivot) i++;
			while (a[j] > pivot) j--;
			if (i <= j) {
				let t = a[i]; a[i] = a[j]; a[j] = t;
				i++; j--;
			}
		}
		// Recurse into the smaller partition; loop on the larger one.
		if (j - lo < hi - i) {
			if (lo < j) qsortNums(a, lo, j);
			lo = i;
		} else {
			if (i < hi) qsortNums(a, i, hi);
			hi = j;
		}
	}
}

function sortNums(a) {
	let out = [];
	if (type(a) == 'array') for (let v in a) if (v != null) push(out, v);
	if (length(out) > 1) qsortNums(out, 0, length(out) - 1);
	return out;
}

function medianArr(arr) {
	let a = sortNums(arr);
	if (length(a) == 0) return null;
	let n = length(a);
	return n % 2 ? a[(n - 1) / 2] : (a[n / 2 - 1] + a[n / 2]) * 0.5;
}

function absNum(v) {
	return v < 0 ? -v : v;
}

function jitterPair(rec, prefix) {
	let mn = numOrNull(rec[prefix + '_min_ms']);
	let mx = numOrNull(rec[prefix + '_max_ms']);
	if (mn == null || mx == null || mx < mn) return null;
	return mx - mn;
}

function extractMetrics(rec) {
	let m = {};
	for (let k in RAW_METRIC_KEYS) m[k] = numOrNull(rec[k]);
	m.ping_public_jitter_ms = jitterPair(rec, 'ping_public');
	m.ping_tm_jitter_ms = jitterPair(rec, 'ping_tm');
	if (m.wan_down_bps != null && m.wan_up_bps != null) m.wan_total_bps = m.wan_down_bps + m.wan_up_bps;
	else m.wan_total_bps = null;
	if (m.wifi_down_bps_total != null && m.wifi_up_bps_total != null) m.wifi_total_bps = m.wifi_down_bps_total + m.wifi_up_bps_total;
	else m.wifi_total_bps = null;
	if (m.conntrack_count != null && m.conntrack_max != null && m.conntrack_max > 0) m.conntrack_pct = round1(m.conntrack_count * 100.0 / m.conntrack_max);
	else m.conntrack_pct = null;
	return m;
}

function normalizeOptions(rawOptions) {
	let o = {};
	for (let k in DEFAULTS) o[k] = DEFAULTS[k];
	if (rawOptions != null && type(rawOptions) == 'object') {
		for (let k in o) {
			if (rawOptions[k] != null) {
				let v = numOrNull(rawOptions[k]);
				if (v != null) o[k] = v;
			}
		}
		if (rawOptions.now_ts != null) {
			let n = numOrNull(rawOptions.now_ts);
			if (n != null) o.now_ts = n;
		}
	}
	if (o.records < 1) o.records = DEFAULTS.records;
	if (o.records > DEFAULTS.max_records) o.records = DEFAULTS.max_records;
	if (o.window_size < 2) o.window_size = DEFAULTS.window_size;
	if (o.window_size > o.records) o.window_size = o.records;
	if (o.min_samples < 2) o.min_samples = 2;
	if (o.min_samples > o.window_size) o.min_samples = o.window_size;
	if (o.expected_interval_s < 1) o.expected_interval_s = DEFAULTS.expected_interval_s;
	if (o.gap_threshold_s < 1) o.gap_threshold_s = DEFAULTS.gap_threshold_s;
	if (o.significant_gap_s < 1) o.significant_gap_s = DEFAULTS.significant_gap_s;
	if (o.max_missing_ratio < 0) o.max_missing_ratio = DEFAULTS.max_missing_ratio;
	return o;
}

// ---------------------------------------------------------------------------
// Telemetry parsing: null-preserving, chronological, bounded trailing window.
// ---------------------------------------------------------------------------
function parseTelemetry(telemetryText, options) {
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
	// Chronological stable insertion sort by ts.
	for (let i = 1; i < length(parsed); i++) {
		let x = parsed[i], j = i - 1;
		while (j >= 0 && parsed[j].ts > x.ts) { parsed[j + 1] = parsed[j]; j--; }
		parsed[j + 1] = x;
	}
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
	if (length(unique) > options.window_size) {
		truncated = length(unique) - options.window_size;
		kept = [];
		let start = length(unique) - options.window_size;
		for (let i = start; i < length(unique); i++) push(kept, unique[i]);
	}
	let gaps = [];
	let gapCount = 0;
	let maxGapS = 0;
	let missingEstimate = 0;
	let significantGap = false;
	let windowGapIssue = false;
	for (let i = 1; i < length(kept); i++) {
		let delta = kept[i].ts - kept[i - 1].ts;
		if (delta > options.gap_threshold_s) {
			gapCount++;
			windowGapIssue = true;
			if (delta > maxGapS) maxGapS = delta;
			let missed = int(delta * 1.0 / options.expected_interval_s) - 1;
			if (missed < 0) missed = 0;
			missingEstimate += missed;
			let significant = delta > options.significant_gap_s;
			if (significant) significantGap = true;
			if (length(gaps) < 50) push(gaps, {
				from_ts: kept[i - 1].ts,
				to_ts: kept[i].ts,
				gap_s: delta,
				expected_missing_records: missed,
				significant: significant
			});
		}
	}
	let durationS = 0;
	let expectedSlots = 0;
	if (length(kept) >= 2) {
		durationS = kept[length(kept) - 1].ts - kept[0].ts;
		expectedSlots = int(durationS * 1.0 / options.expected_interval_s) + 1;
	} else if (length(kept) == 1) {
		expectedSlots = 1;
	}
	let missingRatio = expectedSlots > 0 ? missingEstimate * 1.0 / expectedSlots : 0;
	let windowIssues = [];
	if (length(kept) == 0) push(windowIssues, 'no_valid_records');
	if (length(kept) < options.min_samples) push(windowIssues, 'records_below_min_samples');
	if (gapCount > 0) push(windowIssues, 'gap_in_window');
	if (missingRatio > options.max_missing_ratio) push(windowIssues, 'missing_ratio_above_threshold');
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
		missing_ratio: round4(missingRatio),
		gaps: gaps,
		gap_count: gapCount,
		max_gap_s: maxGapS,
		significant_gap: significantGap,
		window_gap_issue: windowGapIssue,
		window_quality_ok: length(windowIssues) == 0,
		window_issues: windowIssues
	};
}

// ---------------------------------------------------------------------------
// Robust forecasting model: Theil-Sen trend + damped extrapolation.
// ---------------------------------------------------------------------------
function theilSen(points) {
	let n = length(points);
	let slopes = [];
	for (let i = 0; i < n; i++) {
		for (let j = i + 1; j < n; j++) {
			let dx = points[j].x - points[i].x;
			if (dx <= 0) continue;
			push(slopes, (points[j].y - points[i].y) / dx);
		}
	}
	let slope = length(slopes) > 0 ? medianArr(slopes) : 0;
	let intercepts = [];
	for (let i = 0; i < n; i++) push(intercepts, points[i].y - slope * points[i].x);
	let intercept = medianArr(intercepts);
	let residuals = [];
	for (let i = 0; i < n; i++) {
		let r = points[i].y - (intercept + slope * points[i].x);
		push(residuals, absNum(r));
	}
	let residualMad = medianArr(residuals);
	return {
		slope: slope,
		intercept: intercept,
		residual_mad: residualMad,
		scaled_mad: residualMad == null ? null : residualMad * 1.4826,
		pairs: length(slopes)
	};
}

function confidenceLevelOf(conf) {
	if (conf == null) return 'none';
	if (conf >= 0.75) return 'high';
	if (conf >= 0.55) return 'medium';
	if (conf >= 0.35) return 'low';
	return 'very_low';
}

function applyUnitBounds(v, def) {
	return clampNum(v, def.min == null ? null : def.min, def.max == null ? null : def.max);
}

function evaluateWatch(metric, fittedLevel, low60, high60) {
	let w = WATCH_LEVELS[metric];
	if (w == null) return null;
	let state = 'no_projection_to_watch_level';
	let reaches = false;
	if (w.direction == 'above') {
		if (fittedLevel >= w.threshold) state = 'already_at_or_above_watch_level';
		else if (high60 != null && high60 >= w.threshold) { state = 'projected_range_reaches_watch_level'; reaches = true; }
	} else {
		if (fittedLevel <= w.threshold) state = 'already_at_or_below_watch_level';
		else if (low60 != null && low60 <= w.threshold) { state = 'projected_range_reaches_watch_level'; reaches = true; }
	}
	return {
		direction: w.direction,
		threshold: w.threshold,
		basis: 'heuristic_fixed_watch_level_not_an_alert_or_action',
		state: state,
		projected_range_reaches: reaches
	};
}

function forecastMetric(metric, def, replay, window, options) {
	let total = length(window);
	let points = [];
	let missing = 0;
	let firstTs = window[0].ts;
	for (let i = 0; i < total; i++) {
		let rec = window[i];
		let v = rec.metrics[metric];
		if (v == null) { missing++; continue; }
		push(points, { x: (rec.ts - firstTs) / 60.0, y: v });
	}
	let n = length(points);
	let missingRatio = total > 0 ? missing * 1.0 / total : 1;
	let base = {
		metric: metric,
		unit: def.unit,
		status: 'ok',
		reason: null,
		samples: n,
		missing: missing,
		missing_ratio: round4(missingRatio),
		fitted_level: null,
		slope_per_min: null,
		residual_mad: null,
		trend_strength: null,
		direction: 'unknown',
		confidence: null,
		confidence_level: 'none',
		confidence_basis: 'heuristic_uncalibrated',
		forecasts: [],
		watch: null,
		limitations: [
			'Short-window statistical extrapolation only; not a calibrated probability.',
			'No action is proposed or executed.'
		]
	};
	if (n < options.min_samples) {
		base.status = 'insufficient_metric_samples';
		base.reason = 'valid_samples_below_min(' + n + '<' + options.min_samples + ')';
		return base;
	}
	if (!replay.window_quality_ok) {
		base.status = 'data_quality_issue';
		base.reason = join(',', replay.window_issues);
		return base;
	}
	if (missingRatio > options.max_missing_ratio) {
		base.status = 'data_quality_issue';
		base.reason = 'metric_missing_ratio_above_threshold(' + fmtNumber(missingRatio, 4) + '>' + options.max_missing_ratio + ')';
		return base;
	}
	let ts = theilSen(points);
	let lastX = (replay.last_ts - firstTs) / 60.0;
	let fitted = ts.intercept + ts.slope * lastX;
	let scaledMad = ts.scaled_mad == null ? 0 : ts.scaled_mad;
	let forecasts = [];
	let watch = null;
	for (let h in HORIZONS_MIN) {
		let horizon = h;
		let damp = HORIZON_DAMP['' + horizon];
		let raw = fitted + ts.slope * horizon * damp;
		let half = INTERVAL_Z * scaledMad * sqrt(1 + horizon / 60.0);
		let value = applyUnitBounds(raw, def);
		let low = applyUnitBounds(raw - half, def);
		let high = applyUnitBounds(raw + half, def);
		if (low > value) low = value;
		if (high < value) high = value;
		push(forecasts, {
			horizon_min: horizon,
			target_ts: replay.last_ts + horizon * 60,
			target_local: formatLocal(replay.last_ts + horizon * 60),
			value: round2(value),
			low: round2(low),
			high: round2(high),
			damping_factor: damp
		});
	}
	let lastF = forecasts[length(forecasts) - 1];
	watch = evaluateWatch(metric, fitted, lastF.low, lastF.high);
	let delta60 = ts.slope * 60 * HORIZON_DAMP['60'];
	let noiseBand = 1.96 * scaledMad;
	let direction = 'stable';
	if (delta60 > noiseBand && delta60 > 0) direction = 'rising';
	else if (delta60 < -noiseBand && delta60 < 0) direction = 'falling';
	// Bounded, documented heuristic confidence (uncalibrated).
	let sampleScore = clampNum(n / (options.min_samples * 2.0), 0, 1);
	let qualityScore = clampNum(1 - missingRatio, 0, 1);
	let noiseScore = 1.0 / (1.0 + scaledMad / def.scale);
	let conf = clampNum(0.15 + 0.35 * sampleScore + 0.20 * qualityScore + 0.30 * noiseScore, 0, 0.90);
	base.fitted_level = round2(fitted);
	base.slope_per_min = round4(ts.slope);
	base.residual_mad = round4(ts.residual_mad);
	base.trend_strength = round4(ts.slope * 60.0 / (scaledMad + def.scale * 1e-9));
	base.direction = direction;
	base.confidence = round2(conf);
	base.confidence_level = confidenceLevelOf(conf);
	base.forecasts = forecasts;
	base.watch = watch;
	return base;
}

function buildInputSummary(replay, options) {
	return {
		records_processed: length(replay.records),
		source_valid_records: replay.source_valid_records,
		truncated_records: replay.truncated_records,
		invalid_records: replay.invalid_count,
		invalid_details: replay.invalid_details,
		duplicate_timestamps_skipped: replay.duplicate_timestamps_skipped,
		first_ts: replay.first_ts,
		first_local: formatLocal(replay.first_ts),
		last_ts: replay.last_ts,
		last_local: formatLocal(replay.last_ts),
		duration_s: replay.duration_s,
		expected_interval_s: options.expected_interval_s,
		expected_slots: replay.expected_slots,
		missing_estimated_records: replay.missing_estimated_records,
		missing_ratio: replay.missing_ratio,
		gap_count: replay.gap_count,
		max_gap_s: replay.max_gap_s,
		significant_gap: replay.significant_gap,
		window_gap_issue: replay.window_gap_issue,
		window_quality_ok: replay.window_quality_ok,
		window_issues: replay.window_issues,
		gaps: replay.gaps
	};
}

function buildPhase2Context(inputs) {
	let ins = inputs && type(inputs.phase2_insights) == 'object' ? inputs.phase2_insights : null;
	if (ins == null) {
		return {
			available: false,
			records_processed: null,
			baseline_maturity: null,
			gap_count: null,
			invalid_lines: null,
			note: 'Phase 2 insights unavailable; Phase 5 forecast does not require or modify them.'
		};
	}
	let dq = type(ins.data_quality) == 'object' ? ins.data_quality : {};
	return {
		available: true,
		records_processed: numOrNull(ins.records_processed),
		baseline_maturity: dq.baseline_maturity != null ? dq.baseline_maturity : null,
		gap_count: numOrNull(dq.gaps),
		invalid_lines: numOrNull(dq.invalid_lines),
		note: 'Read-only Phase 2 context; Phase 5 does not modify Phase 2 state.'
	};
}

function runPhase5Engine(inputs, rawOptions) {
	let options = normalizeOptions(rawOptions);
	let sourceLabel = inputs && inputs.source_label != null ? '' + inputs.source_label : 'unspecified';
	let telemetryText = inputs && inputs.telemetry_text != null ? '' + inputs.telemetry_text : '';
	let replay = parseTelemetry(telemetryText, options);
	let window = replay.records;
	let generatedAt = options.now_ts != null ? options.now_ts : time();
	let forecasts = [];
	for (let m in METRIC_ORDER) {
		push(forecasts, forecastMetric(m, METRIC_DEFS[m], replay, window, options));
	}
	let okCount = 0, insufficientCount = 0, dqCount = 0, watchCount = 0, pointCount = 0;
	for (let f in forecasts) {
		if (f.status == 'ok') {
			okCount++;
			pointCount += length(f.forecasts);
		} else if (f.status == 'insufficient_metric_samples') insufficientCount++;
		else if (f.status == 'data_quality_issue') dqCount++;
		if (f.watch != null && f.watch.projected_range_reaches === true) watchCount++;
	}
	let overallStatus = 'ok';
	if (length(window) < options.min_samples) overallStatus = 'insufficient_history';
	else if (!replay.window_quality_ok) overallStatus = 'data_quality_issue';
	let inputSummary = buildInputSummary(replay, options);
	let phase2Context = buildPhase2Context(inputs);
	let summary = {
		overall_status: overallStatus,
		records_processed: length(window),
		metrics_total: length(forecasts),
		metrics_ok: okCount,
		metrics_insufficient: insufficientCount,
		metrics_data_quality: dqCount,
		forecast_points_total: pointCount,
		emerging_watch_count: watchCount,
		horizons_min: HORIZONS_MIN
	};
	let model = {
		name: NAME,
		method: 'theil_sen_robust_linear_trend_damped',
		window_records: options.window_size,
		min_samples: options.min_samples,
		expected_interval_s: options.expected_interval_s,
		gap_threshold_s: options.gap_threshold_s,
		significant_gap_s: options.significant_gap_s,
		max_missing_ratio: options.max_missing_ratio,
		horizons_min: HORIZONS_MIN,
		damping_factors: HORIZON_DAMP,
		interval_method: 'max(0) heuristic: value +/- 1.96 * 1.4826 * MAD(residual) * sqrt(1 + horizon_min/60); clamped to unit bounds',
		confidence_method: 'heuristic_uncalibrated: 0.15 + 0.35*min(1,n/(2*min_samples)) + 0.20*(1-missing_ratio) + 0.30*(1/(1+scaledMAD/scale)); capped 0.90',
		watch_basis: 'fixed heuristic watch levels for descriptive crossing notes only'
	};
	let safetyInvariants = {
		predictive_only: true,
		execution_allowed: false,
		autonomous_actions: false,
		approval_required: true,
		read_only_inputs: true,
		network_calls: false,
		config_changes: false,
		action_catalogue_present: false,
		output_writes_limited_to_explicit_out_dir: true
	};
	let report = {
		schema: 1,
		phase: PHASE,
		name: NAME,
		mode: MODE,
		predictive_only: true,
		execution_allowed: false,
		approval_required: true,
		autonomous_actions: false,
		generated_at: generatedAt,
		generated_at_local: formatLocal(generatedAt),
		data_source: sourceLabel,
		input_summary: inputSummary,
		phase2_context: phase2Context,
		model: model,
		summary: summary,
		forecasts: forecasts,
		safety_invariants: safetyInvariants,
		limitations: LIMITATIONS
	};
	let forecastsDoc = {
		schema: 1,
		phase: PHASE,
		name: NAME,
		mode: MODE,
		predictive_only: true,
		execution_allowed: false,
		approval_required: true,
		generated_at: generatedAt,
		generated_at_local: formatLocal(generatedAt),
		data_source: sourceLabel,
		summary: summary,
		horizons_min: HORIZONS_MIN,
		metrics: forecasts
	};
	let html = renderHtmlReport(report);
	return {
		report: report,
		forecasts_doc: forecastsDoc,
		outputs: {
			report_json: sprintf('%J', report) + '\n',
			report_html: html,
			forecasts_json: sprintf('%J', forecastsDoc) + '\n'
		}
	};
}

// ---------------------------------------------------------------------------
// HTML report: standalone, no scripts, safety banner first.
// ---------------------------------------------------------------------------
function htmlEsc(s) {
	if (s == null) return '';
	let x = '' + s;
	x = join('&amp;', split(x, '&'));
	x = join('&lt;', split(x, '<'));
	x = join('&gt;', split(x, '>'));
	x = join('&quot;', split(x, '"'));
	return x;
}

renderHtmlReport = function(report) {
	let css = 'body{font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;margin:0;background:#0f172a;color:#e2e8f0}' +
		'header{background:#111827;border-bottom:1px solid #334155;padding:14px 18px}' +
		'h1{font-size:18px;margin:0 0 4px}h2{font-size:15px;margin:0 0 10px;color:#93c5fd}h3{font-size:13px;margin:0 0 6px}' +
		'.wrap{max-width:1100px;margin:0 auto;padding:16px 14px 60px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-bottom:14px}' +
		'.card{background:#1e293b;border:1px solid #334155;border-radius:10px;padding:12px;overflow-wrap:anywhere;margin-bottom:14px}' +
		'.muted{color:#94a3b8;font-size:12px}.big{font-size:20px;font-weight:700;margin:4px 0}' +
		'.banner{background:#14532d;border:1px solid #22c55e;color:#dcfce7;border-radius:10px;padding:10px 12px;margin-bottom:14px;font-size:13px}' +
		'.badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;background:#334155}' +
		'.badge.ok{background:#14532d;color:#86efac}.badge.warn{background:#713f12;color:#fde68a}.badge.bad{background:#7f1d1d;color:#fecaca}.badge.info{background:#1e3a8a;color:#bfdbfe}' +
		'table{width:100%;border-collapse:collapse;font-size:12px}th,td{text-align:left;padding:6px;border-bottom:1px solid #334155;vertical-align:top}th{color:#94a3b8}' +
		'ul{margin:6px 0 0 18px;padding:0}li{margin:2px 0;font-size:12px}code{background:#0b1220;padding:1px 5px;border-radius:4px;font-size:12px}' +
		'@media(max-width:600px){.wrap{padding:10px 8px 50px}h1{font-size:16px}}';
	let h = [];
	push(h, '<!doctype html><html lang="en"><head><meta charset="utf-8">');
	push(h, '<meta name="viewport" content="width=device-width,initial-scale=1">');
	push(h, '<title>AITO Phase 5 Predictive Forecast</title><style>' + css + '</style></head><body>');
	push(h, '<header><h1>AITO Phase 5 - Predictive Telemetry Forecast</h1>');
	push(h, '<div class="muted">Generated ' + htmlEsc(report.generated_at_local) + ' - predictive only - no action executed - approval required</div>');
	push(h, '<div class="muted">Data source: ' + htmlEsc(report.data_source) + '</div></header>');
	push(h, '<div class="wrap">');
	push(h, '<div class="banner"><strong>Predictive only.</strong> This report extrapolates a short trailing telemetry window. It is not a calibrated probability, not an incident, proposes no action, and changes no router configuration. Phase 5 remains isolated and undeployed.</div>');
	push(h, '<div class="grid">');
	push(h, '<div class="card"><div class="muted">Records processed</div><div class="big">' + htmlEsc(report.summary.records_processed) + '</div><div class="muted">Invalid: ' + htmlEsc(report.input_summary.invalid_records) + ' - duplicates skipped: ' + htmlEsc(report.input_summary.duplicate_timestamps_skipped) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Metrics with forecasts</div><div class="big">' + htmlEsc(report.summary.metrics_ok) + ' / ' + htmlEsc(report.summary.metrics_total) + '</div><div class="muted">Insufficient: ' + htmlEsc(report.summary.metrics_insufficient) + ' - data quality: ' + htmlEsc(report.summary.metrics_data_quality) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Overall status</div><div class="big">' + htmlEsc(report.summary.overall_status) + '</div><div class="muted">Window quality: ' + (report.input_summary.window_quality_ok ? 'ok' : htmlEsc(join(', ', report.input_summary.window_issues))) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Heuristic watch crossings</div><div class="big">' + htmlEsc(report.summary.emerging_watch_count) + '</div><div class="muted">Descriptive only; not alerts or actions</div></div>');
	push(h, '</div>');
	push(h, '<div class="card"><h2>Replay window</h2>');
	push(h, '<div class="muted">' + htmlEsc(report.input_summary.first_local) + ' to ' + htmlEsc(report.input_summary.last_local) + ' (' + htmlEsc(report.input_summary.duration_s) + ' s) - window ' + htmlEsc(report.model.window_records) + ' records - expected interval ' + htmlEsc(report.model.expected_interval_s) + ' s</div>');
	push(h, '<div class="muted">Gaps: ' + htmlEsc(report.input_summary.gap_count) + ' (max ' + htmlEsc(report.input_summary.max_gap_s) + ' s) - missing ratio ' + htmlEsc(report.input_summary.missing_ratio) + ' - Phase 2 maturity: ' + htmlEsc(report.phase2_context.baseline_maturity) + '</div>');
	push(h, '</div>');
	push(h, '<div class="card"><h2>Forecasts</h2>');
	if (report.summary.metrics_ok == 0) push(h, '<div class="muted">No metric had enough trustworthy trailing samples for a forecast.</div>');
	else {
		push(h, '<table><thead><tr><th>Metric</th><th>Status</th><th>Direction / confidence</th><th>Now (fitted)</th><th>+15 min</th><th>+30 min</th><th>+60 min</th><th>Watch note</th></tr></thead><tbody>');
		for (let f in report.forecasts) {
			let badge = f.status == 'ok' ? 'ok' : (f.status == 'data_quality_issue' ? 'warn' : 'bad');
			push(h, '<tr><td><code>' + htmlEsc(f.metric) + '</code><div class="muted">' + htmlEsc(f.unit) + ' - n=' + htmlEsc(f.samples) + '</div></td>');
			push(h, '<td><span class="badge ' + badge + '">' + htmlEsc(f.status) + '</span>' + (f.reason ? '<div class="muted">' + htmlEsc(f.reason) + '</div>' : '') + '</td>');
			if (f.status == 'ok') {
				push(h, '<td>' + htmlEsc(f.direction) + ' <span class="badge info">' + htmlEsc(f.confidence) + ' ' + htmlEsc(f.confidence_level) + '</span></td>');
				push(h, '<td>' + htmlEsc(fmtNumber(f.fitted_level, 2)) + '</td>');
				for (let x in f.forecasts) {
					push(h, '<td>' + htmlEsc(fmtNumber(x.value, 2)) + '<div class="muted">' + htmlEsc(fmtNumber(x.low, 2)) + ' .. ' + htmlEsc(fmtNumber(x.high, 2)) + '</div></td>');
				}
				push(h, '<td>' + (f.watch ? htmlEsc(f.watch.state) + '<div class="muted">' + htmlEsc(f.watch.direction + ' ' + f.watch.threshold) + '</div>' : '<span class="muted">none</span>') + '</td>');
			} else {
				push(h, '<td colspan="6" class="muted">No forecast value emitted for this metric.</td>');
			}
			push(h, '</tr>');
		}
		push(h, '</tbody></table>');
	}
	push(h, '</div>');
	push(h, '<div class="card"><h2>Model and safety invariants</h2>');
	push(h, '<div class="muted">Method: ' + htmlEsc(report.model.method) + ' - horizons ' + htmlEsc(join(', ', report.model.horizons_min)) + ' min</div>');
	push(h, '<div class="muted">Interval: ' + htmlEsc(report.model.interval_method) + '</div>');
	push(h, '<div class="muted">Confidence: ' + htmlEsc(report.model.confidence_method) + '</div>');
	push(h, '<div class="muted">Predictive only: ' + htmlEsc(report.predictive_only) + ' - Execution allowed: ' + htmlEsc(report.execution_allowed) + ' - Approval required: ' + htmlEsc(report.approval_required) + ' - Autonomous actions: ' + htmlEsc(report.autonomous_actions) + '</div>');
	push(h, '</div>');
	push(h, '<div class="card"><h2>Limitations</h2><ul>');
	for (let l in LIMITATIONS) push(h, '<li>' + htmlEsc(l) + '</li>');
	push(h, '</ul></div>');
	push(h, '</div></body></html>');
	return join('\n', h);
};

// ---------------------------------------------------------------------------
// Read-only input helpers and staged output writer.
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

function cleanupStageFiles(count) {
	let list = '';
	for (let i = 0; i < count; i++) list += ' /tmp/phase5-stage-' + i + '.tmp';
	let p = null;
	try {
		p = popen('/usr/bin/timeout 4 rm -f' + list + ' 2>/dev/null');
	} catch (e) { p = null; }
	if (p) { p.read('all'); p.close(); }
}

function writeOutputsBatch(outDir, names, dataList, ioTimeout) {
	let n = length(names);
	if (!safePath(outDir) || n == 0 || length(dataList) != n) return false;
	for (let i = 0; i < n; i++) {
		try {
			writefile('/tmp/phase5-stage-' + i + '.tmp', dataList[i]);
		} catch (e) {
			cleanupStageFiles(n);
			return false;
		}
	}
	let cleanArtifacts = 'rm -f';
	let cleanMeta = 'rm -f';
	for (let i = 0; i < n; i++) {
		let nm = names[i];
		cleanArtifacts += ' ' + nm + '.tmp';
		cleanMeta += ' ' + nm + '.bak ' + nm + '.absent';
	}
	cleanArtifacts += ' /tmp/phase5-stage-0.tmp /tmp/phase5-stage-1.tmp /tmp/phase5-stage-2.tmp; ';
	cleanMeta += '; ';
	let script = 'cleanup(){ ' + cleanArtifacts + '}; ';
	script += 'cd ' + outDir + ' || exit 1; ';
	script += 'for f in';
	for (let i = 0; i < n; i++) script += ' ' + names[i];
	script += '; do [ -e "$f" ] && [ ! -f "$f" ] && exit 1; done; ';
	for (let i = 0; i < n; i++) {
		script += 'if ! cat /tmp/phase5-stage-' + i + '.tmp > ' + names[i] + '.tmp; then cleanup; exit 2; fi; ';
	}
	for (let i = 0; i < n; i++) {
		let nm = names[i];
		script += 'if [ -f ' + nm + ' ]; then cp -f ' + nm + ' ' + nm + '.bak || { cleanup; ' + cleanMeta + 'exit 3; }; else : > ' + nm + '.absent || { cleanup; ' + cleanMeta + 'exit 3; }; fi; ';
	}
	for (let i = 0; i < n; i++) {
		let nm = names[i];
		script += 'if ! mv -f ' + nm + '.tmp ' + nm + '; then ';
		for (let j = 0; j < n; j++) {
			let m = names[j];
			script += 'if [ -f ' + m + '.bak ]; then mv -f ' + m + '.bak ' + m + '; else rm -f ' + m + '; fi; rm -f ' + m + '.absent; ';
		}
		script += cleanArtifacts + 'exit 4; fi; ';
	}
	script += cleanMeta + cleanArtifacts + 'exit 0';
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d sh -c \'%s\' 2>/dev/null', ioTimeout, script));
	} catch (e) { p = null; }
	if (!p) { cleanupStageFiles(n); return false; }
	p.read('all');
	let rc = p.close();
	cleanupStageFiles(n);
	return rc == 0;
}

function cliUsage() {
	print('Usage: ucode phase5-engine.uc --out-dir DIR [--fallback-dir DIR] [--usb-mountpoint DIR] [--telemetry-dir DIR] [--records N] [--window N] [--min-samples N]\n');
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
	let normalized = normalizeOptions(options);
	let inputs = {
		source_label: 'router_files',
		telemetry_text: readBoundedTelemetry(telemetryDir, normalized.window_size + 20, 4),
		phase2_insights: parseJsonSafe(telemetryDir + '/insights-latest.json', 1024 * 1024, 4)
	};
	let result = runPhase5Engine(inputs, normalized);
	let names = [ 'phase5-report.json', 'phase5-report.html', 'phase5-forecasts.json' ];
	let data = [ result.outputs.report_json, result.outputs.report_html, result.outputs.forecasts_json ];
	let usedDir = null;
	let fallbackUsed = false;
	let primaryAllowed = !(usbMountpoint != null && !isMountedPath(usbMountpoint));
	if (primaryAllowed && writeOutputsBatch(outDir, names, data, 4)) {
		usedDir = outDir;
	} else if (fallbackDir != null && fallbackDir != outDir && writeOutputsBatch(fallbackDir, names, data, 4)) {
		usedDir = fallbackDir;
		fallbackUsed = true;
	} else {
		print('write failed: no safe output directory available\n');
		exit(1);
	}
	let s = result.report.summary;
	print(sprintf('phase5 forecast complete: records=%d metrics_ok=%d insufficient=%d data_quality=%d watch_crossings=%d out_dir=%s fallback=%s\n',
		s.records_processed, s.metrics_ok, s.metrics_insufficient, s.metrics_data_quality, s.emerging_watch_count,
		usedDir, fallbackUsed ? 'true' : 'false'));
}

if (length(ARGV) > 0) cliMain();

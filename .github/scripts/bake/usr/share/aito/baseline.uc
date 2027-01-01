// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 2 baseline/learning state: EWMA, rolling window, time-of-day buckets.

'use strict';

import { numOrNull, round2, median, mad, confidenceFromCount } from './stats.uc';

const NUMERIC_FIELDS = [
	'wan_down_bps', 'wan_up_bps',
	'ping_tm_avg_ms', 'ping_public_avg_ms',
	'ping_tm_loss_pct', 'ping_public_loss_pct',
	'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count',
	'wifi_2g_busy_pct', 'wifi_5g_busy_pct',
	'wifi_2g_noise_dbm', 'wifi_5g_noise_dbm',
	'wifi_2g_avg_signal_dbm', 'wifi_5g_avg_signal_dbm',
	'wifi_2g_tx_retries_delta', 'wifi_2g_tx_failed_delta',
	'wifi_5g_tx_retries_delta', 'wifi_5g_tx_failed_delta',
	'wifi_clients_2g', 'wifi_clients_5g', 'cabled_clients',
	'wifi_down_bps_total', 'wifi_up_bps_total',
	'cabled_down_bps_total', 'cabled_up_bps_total',
	'line_state', 'line_ping_ms', 'line_loss_pct'
];

const DERIVED_FIELDS = [
	'ping_tm_jitter_ms', 'ping_public_jitter_ms',
	'if_errors_delta', 'if_drops_delta'
];

export function createState() {
	return {
		version: 1,
		created_at: time(),
		last_ts: null,
		processed_records: 0,
		files: {},
		metrics: {},
		metric_nulls: {},
		last_if_errors: null,
		last_if_drops: null,
		invalid_lines: 0,
		gap_count: 0,
		max_gap_s: 0,
		latest_anomalies: [],
		latest_recommendations: [],
		events: []
	};
}

export function normalizeState(st) {
	if (type(st) != 'object') return createState();
	if (st.version == null) st.version = 1;
	if (st.files == null || type(st.files) != 'object') st.files = {};
	if (st.metrics == null || type(st.metrics) != 'object') st.metrics = {};
	if (st.metric_nulls == null || type(st.metric_nulls) != 'object') st.metric_nulls = {};
	if (st.events == null || type(st.events) != 'array') st.events = [];
	if (st.latest_anomalies == null || type(st.latest_anomalies) != 'array') st.latest_anomalies = [];
	if (st.latest_recommendations == null || type(st.latest_recommendations) != 'array') st.latest_recommendations = [];
	if (st.processed_records == null) st.processed_records = 0;
	if (st.invalid_lines == null) st.invalid_lines = 0;
	if (st.gap_count == null) st.gap_count = 0;
	if (st.max_gap_s == null) st.max_gap_s = 0;
	return st;
}

function markMissing(state, key) {
	if (state.metric_nulls[key] == null) state.metric_nulls[key] = 0;
	state.metric_nulls[key]++;
}

export function extractMetrics(state, rec) {
	let out = {};
	for (let k in NUMERIC_FIELDS) {
		let v = numOrNull(rec[k]);
		out[k] = v;
		if (v == null) markMissing(state, k);
	}
	let a = numOrNull(rec.ping_tm_min_ms), b = numOrNull(rec.ping_tm_max_ms);
	out.ping_tm_jitter_ms = (a != null && b != null && b >= a) ? round2(b - a) : null;
	if (out.ping_tm_jitter_ms == null) markMissing(state, 'ping_tm_jitter_ms');
	a = numOrNull(rec.ping_public_min_ms); b = numOrNull(rec.ping_public_max_ms);
	out.ping_public_jitter_ms = (a != null && b != null && b >= a) ? round2(b - a) : null;
	if (out.ping_public_jitter_ms == null) markMissing(state, 'ping_public_jitter_ms');

	let ie = numOrNull(rec.if_errors_total);
	let idd = numOrNull(rec.if_drops_total);
	out.if_errors_delta = (ie != null && state.last_if_errors != null && ie >= state.last_if_errors) ? ie - state.last_if_errors : null;
	out.if_drops_delta = (idd != null && state.last_if_drops != null && idd >= state.last_if_drops) ? idd - state.last_if_drops : null;
	if (out.if_errors_delta == null) markMissing(state, 'if_errors_delta');
	if (out.if_drops_delta == null) markMissing(state, 'if_drops_delta');
	return out;
}

function metricState(state, key) {
	if (state.metrics[key] == null) state.metrics[key] = { n: 0, ewma: null, recent: [], hours: {} };
	return state.metrics[key];
}

export function updateBaseline(state, rec, values, ts, cfg) {
	let hour = localtime(ts).hour;
	if (hour < 0) hour = 0;
	let hourKey = '' + hour;
	let alpha = cfg.ewma_alpha;
	if (alpha == null || alpha <= 0 || alpha >= 1) alpha = 0.2;
	let window = cfg.baseline_window || 120;
	let keys = [];
	for (let k in NUMERIC_FIELDS) push(keys, k);
	for (let k in DERIVED_FIELDS) push(keys, k);
	for (let key in keys) {
		let v = values[key];
		if (v == null) continue;
		let m = metricState(state, key);
		m.n++;
		m.ewma = m.ewma == null ? v : alpha * v + (1 - alpha) * m.ewma;
		push(m.recent, v);
		while (length(m.recent) > window) {
			let nr = [];
			for (let i = 1; i < length(m.recent); i++) push(nr, m.recent[i]);
			m.recent = nr;
		}
		if (m.hours[hourKey] == null) m.hours[hourKey] = { n: 0, mean: null };
		let h = m.hours[hourKey];
		h.n++;
		h.mean = h.mean == null ? v : h.mean + (v - h.mean) * 1.0 / h.n;
	}
	let ie = numOrNull(rec.if_errors_total), idd = numOrNull(rec.if_drops_total);
	if (ie != null) state.last_if_errors = ie;
	if (idd != null) state.last_if_drops = idd;
}

export function maturity(records, cfg) {
	let minN = cfg.min_baseline_samples || 8;
	let warm = cfg.warmup_records || 30;
	if (records < minN) return 'insufficient';
	if (records < warm) return 'warming';
	if (records < warm * 6) return 'usable';
	return 'mature';
}

export function baselineFor(state, key, ts, cfg) {
	let m = state.metrics[key];
	if (!m || length(m.recent) == 0) return null;
	let hourKey = '' + localtime(ts).hour;
	let h = m.hours[hourKey];
	let minHour = cfg.min_hour_samples || 5;
	let med = median(m.recent);
	let md = mad(m.recent, med);
	let source = 'rolling';
	let base = med;
	if (h && h.n >= minHour) {
		source = 'hour';
		base = h.mean;
	}
	return {
		metric: key,
		n: m.n,
		recent_n: length(m.recent),
		median: round2(med),
		mad: round2(md),
		ewma: round2(m.ewma),
		baseline: round2(base),
		source: source,
		hour_n: h ? h.n : 0,
		hour_mean: h && h.mean != null ? round2(h.mean) : null,
		confidence: confidenceFromCount(m.n, cfg.min_baseline_samples || 8, cfg.warmup_records || 30)
	};
}

export function summary(state, ts, cfg) {
	let out = {};
	let keys = [];
	for (let k in NUMERIC_FIELDS) push(keys, k);
	for (let k in DERIVED_FIELDS) push(keys, k);
	for (let key in keys) {
		let b = baselineFor(state, key, ts, cfg);
		if (b) out[key] = b;
	}
	return out;
}

export function timeOfDayReady(state, ts, cfg) {
	let minHour = cfg.min_hour_samples || 5;
	let keys = [ 'ping_tm_avg_ms', 'ping_public_avg_ms', 'wan_down_bps', 'wan_up_bps', 'cpu_busy_pct_avg' ];
	let hourKey = '' + localtime(ts).hour;
	for (let k in keys) {
		let m = state.metrics[k];
		if (m && m.hours[hourKey] && m.hours[hourKey].n >= minHour) return true;
	}
	return false;
}

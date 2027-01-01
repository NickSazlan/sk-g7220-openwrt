// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 2 explainable advisory recommendations (no automatic actions).

'use strict';

import { formatNumber, round2, confidenceLevel, clamp } from './stats.uc';

function fmtValue(metric, v) {
	if (v == null) return 'n/a';
	if (match(metric, /bps$/)) return formatNumber(v * 1.0 / 1000000, 2) + ' Mbps';
	if (match(metric, /_kb$/)) return formatNumber(v * 1.0 / 1024, 1) + ' MB';
	if (match(metric, /_pct$/)) return formatNumber(v, 1) + ' %';
	if (match(metric, /_ms$/)) return formatNumber(v, 2) + ' ms';
	if (match(metric, /dbm$/)) return formatNumber(v, 0) + ' dBm';
	return formatNumber(v, 2);
}

function categoryOf(metric) {
	if (match(metric, /^ping_|^line_ping_ms$|^line_loss_pct$/)) return 'latency';
	if (match(metric, /^wifi_(2g|5g)_/)) return 'wifi';
	if (match(metric, /^wifi_down_bps_total$|^wifi_up_bps_total$/)) return 'traffic';
	if (match(metric, /^cpu_|^load1$|^mem_available|^conntrack_|^if_errors_|^if_drops_/)) return 'resource';
	if (match(metric, /bps$/)) return 'traffic';
	return 'other';
}

function evidence(a) {
	return {
		metric: a.metric,
		current: a.value,
		baseline: a.baseline,
		baseline_source: a.baseline_source,
		mad: a.mad,
		z: a.z,
		confidence: a.confidence,
		summary: a.metric + ': current ' + fmtValue(a.metric, a.value) +
			', baseline ' + fmtValue(a.metric, a.baseline) +
			' (MAD ' + formatNumber(a.mad, 2) + ', Z ' + formatNumber(a.z, 2) + ')'
	};
}

function maxConfidence(list) {
	let conf = 0;
	for (let a in list) if (a.confidence > conf) conf = a.confidence;
	return round2(clamp(conf, 0, 0.95));
}

function makeRec(category, list, ts) {
	if (!length(list)) return null;
	let evidenceList = [];
	let names = [];
	for (let a in list) {
		push(evidenceList, evidence(a));
		push(names, a.metric);
	}
	let conf = maxConfidence(list);
	let condition, observation, impact, action;
	if (category == 'latency') {
		condition = 'latency_or_loss_degradation';
		observation = 'Latency/loss measurements moved outside the learned baseline: ' + names[0] + ' at ' + fmtValue(list[0].metric, list[0].value) + ' vs baseline ' + fmtValue(list[0].metric, list[0].baseline) + '.';
		impact = 'Responsiveness for gaming, calls and browsing can degrade when latency or packet loss rises.';
		action = 'Continue observing. If upload saturation correlates with latency, evaluate upload-side shaping only after a separate benchmark and explicit approval. For line loss, inspect fibre/ISP health. No changes applied.';
	} else if (category == 'wifi') {
		condition = 'wifi_congestion_or_retry_pressure';
		observation = 'Passive Wi-Fi telemetry changed outside baseline: ' + names[0] + ' at ' + fmtValue(list[0].metric, list[0].value) + ' vs baseline ' + fmtValue(list[0].metric, list[0].baseline) + '.';
		impact = 'Wi-Fi throughput, stability or latency may worsen during busy periods.';
		action = 'Coordinate with alphawrt.wifi/alphawrt-chanheal and observe longer. Do not switch channels automatically; any channel change requires separate approval. No changes applied.';
	} else if (category == 'resource') {
		condition = 'router_resource_pressure';
		observation = 'Router resource telemetry changed outside baseline: ' + names[0] + ' at ' + fmtValue(list[0].metric, list[0].value) + ' vs baseline ' + fmtValue(list[0].metric, list[0].baseline) + '.';
		impact = 'High CPU, memory, conntrack or interface pressure can reduce router responsiveness.';
		action = 'Review top processes, conntrack and client activity manually. No automatic service or network changes.';
	} else if (category == 'traffic') {
		condition = 'unusual_traffic_pattern';
		observation = 'Traffic rate moved outside the learned baseline: ' + names[0] + ' at ' + fmtValue(list[0].metric, list[0].value) + ' vs baseline ' + fmtValue(list[0].metric, list[0].baseline) + '.';
		impact = 'A client or service may be consuming unusual bandwidth; fairness and latency could be affected.';
		action = 'Inspect recent client/port activity manually. No shaping, blocking or policy changes applied.';
	} else {
		condition = 'metric_outside_baseline';
		observation = 'Metric ' + names[0] + ' moved outside the learned baseline (' + fmtValue(list[0].metric, list[0].value) + ' vs ' + fmtValue(list[0].metric, list[0].baseline) + ').';
		impact = 'May indicate a change in normal router behaviour; significance is not yet confirmed.';
		action = 'Collect more telemetry and review manually. No changes applied.';
	}
	return {
		id: sprintf('%s_%d_%s', condition, ts, names[0]),
		generated_at: ts,
		category: category,
		condition: condition,
		observation: observation,
		supporting_measurements: evidenceList,
		confidence: conf,
		confidence_level: confidenceLevel(conf),
		expected_impact: impact,
		risk: 'Low - advisory only; no router configuration or traffic handling changed.',
		suggested_action: action,
		human_approval_required: true,
		source_metrics: names
	};
}

export function generate(anomalies, ts) {
	let groups = { latency: [], wifi: [], resource: [], traffic: [], other: [] };
	for (let a in anomalies) {
		let cat = categoryOf(a.metric);
		push(groups[cat], a);
	}
	let recs = [];
	for (let cat in [ 'latency', 'wifi', 'resource', 'traffic', 'other' ]) {
		let r = makeRec(cat, groups[cat], ts);
		if (r) push(recs, r);
	}
	return recs;
}

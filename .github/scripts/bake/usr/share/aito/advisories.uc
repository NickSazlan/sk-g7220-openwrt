// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 3 - advisory lifecycle: dedup, update, rank, resolve.

'use strict';

import { clamp, round1, round2 } from './stats.uc';
import { confidenceLevel } from './correlation.uc';

const PUBLIC_FIELDS = [
	'id', 'category', 'condition', 'observation', 'evidence', 'correlated_metrics',
	'sample_count', 'confidence', 'severity', 'estimated_impact',
	'possible_causes', 'alternative_explanations', 'suggested_action', 'risk',
	'approval_required'
];

export function createStore() {
	return { active: {}, resolved: [] };
}

export function normalizeStore(st) {
	if (type(st) != 'object') return createStore();
	if (st.active == null || type(st.active) != 'object') st.active = {};
	if (st.resolved == null || type(st.resolved) != 'array') st.resolved = [];
	return st;
}

function severityWeight(sev) {
	if (sev == 'high') return 1.0;
	if (sev == 'medium') return 0.6;
	return 0.3;
}

function rankOf(a) {
	let conf = a.confidence == null ? 0 : a.confidence;
	let sevW = severityWeight(a.severity);
	let recW = clamp((a.occurrences || 1) * 1.0 / 5, 0, 1);
	let evW = clamp((a.sample_count || 0) * 1.0 / 30, 0, 1);
	let riskPenalty = 0;
	if (a.risk != null && match(a.risk, /^High/)) riskPenalty = 10;
	else if (a.risk != null && match(a.risk, /^Medium/)) riskPenalty = 4;
	let score = conf * 40 + sevW * 25 + recW * 15 + evW * 10 + sevW * 10 - riskPenalty;
	return round1(clamp(score, 0, 100));
}

function copyTrigger(a, t) {
	for (let f in PUBLIC_FIELDS) {
		if (t[f] != null) a[f] = t[f];
	}
	a.sample_count = t.sample_count == null ? 0 : t.sample_count;
	a.confidence = t.confidence == null ? 0 : t.confidence;
	a.confidence_level = confidenceLevel(a.confidence);
	a.approval_required = true;
	if (a.correlated_metrics == null) a.correlated_metrics = [];
	if (a.evidence == null) a.evidence = [];
}

function listContains(arr, v) {
	for (let x in arr) if (x == v) return true;
	return false;
}

export function applyEvaluation(store, result, ts, cfg) {
	store = normalizeStore(store);
	let trigMap = {};
	for (let t in result.triggers || []) trigMap[t.id] = t;

	// Update or create triggered advisories (duplicate suppression).
	for (let id in trigMap) {
		let t = trigMap[id];
		let a = store.active[id];
		if (a == null) {
			a = {};
			copyTrigger(a, t);
			a.first_seen = ts;
			a.last_seen = ts;
			a.occurrences = 1;
			a.status = 'active';
			a._healthy_streak = 0;
			store.active[id] = a;
		} else {
			copyTrigger(a, t);
			a.last_seen = ts;
			a.occurrences = (a.occurrences || 1) + 1;
			a.status = 'ongoing';
			a._healthy_streak = 0;
		}
		a.rank_score = rankOf(a);
	}

	// Recovery: only count evaluations where required metrics were available
	// and the rule was actually evaluable (missing data never fakes recovery).
	let need = cfg.resolve_healthy_evals || 3;
	let resolveIds = [];
	for (let id in store.active) {
		let a = store.active[id];
		if (trigMap[id] != null) continue;
		if ((result.evaluated || {})[id] !== true) continue;
		a._healthy_streak = (a._healthy_streak || 0) + 1;
		if (a._healthy_streak >= need) push(resolveIds, id);
	}

	for (let id in resolveIds) {
		let a = store.active[id];
		a.status = 'resolved';
		a.resolved_at = ts;
		a.resolution_note = 'Recovered: ' + a._healthy_streak + ' consecutive evaluations without trigger while required metrics remained available.';
		a.rank_score = rankOf(a);
		push(store.resolved, a);
	}

	if (length(resolveIds) > 0) {
		let na = {};
		for (let id in store.active) {
			if (!listContains(resolveIds, id)) na[id] = store.active[id];
		}
		store.active = na;
	}

	// Bounded resolved history (newest last).
	let maxResolved = cfg.max_resolved || 20;
	while (length(store.resolved) > maxResolved) {
		let nr = [];
		for (let i = 1; i < length(store.resolved); i++) push(nr, store.resolved[i]);
		store.resolved = nr;
	}

	// Bounded active advisories: drop lowest-ranked if over capacity.
	let maxActive = cfg.max_advisories || 30;
	while (length(keys(store.active)) > maxActive) {
		let victim = null, victimRank = 1e9;
		for (let id in store.active) {
			let r = store.active[id].rank_score == null ? rankOf(store.active[id]) : store.active[id].rank_score;
			if (r < victimRank) { victimRank = r; victim = id; }
		}
		if (victim == null) break;
		let na = {};
		for (let id in store.active) if (id != victim) na[id] = store.active[id];
		store.active = na;
	}
	return store;
}

export function publicView(a) {
	let out = {};
	for (let f in PUBLIC_FIELDS) out[f] = a[f] == null ? null : a[f];
	out.confidence_level = a.confidence_level == null ? confidenceLevel(a.confidence) : a.confidence_level;
	out.rank_score = a.rank_score == null ? rankOf(a) : a.rank_score;
	out.first_seen = a.first_seen;
	out.last_seen = a.last_seen;
	out.occurrences = a.occurrences;
	out.status = a.status;
	if (a.status == 'resolved') {
		out.resolved_at = a.resolved_at;
		out.resolution_note = a.resolution_note;
	}
	return out;
}

function sortByRankDesc(arr) {
	let a = [];
	for (let x in arr) push(a, x);
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0) {
			let left = a[j];
			let less = false;
			if (left.rank_score < x.rank_score) less = true;
			else if (left.rank_score == x.rank_score && left.id > x.id) less = true;
			if (!less) break;
			a[j + 1] = a[j];
			j--;
		}
		a[j + 1] = x;
	}
	return a;
}

function sortResolvedDesc(arr) {
	let a = [];
	for (let x in arr) push(a, x);
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0 && (a[j].resolved_at || 0) < (x.resolved_at || 0)) {
			a[j + 1] = a[j];
			j--;
		}
		a[j + 1] = x;
	}
	return a;
}

export function listAdvisories(store, includeResolved) {
	store = normalizeStore(store);
	let active = [];
	for (let id in store.active) push(active, publicView(store.active[id]));
	active = sortByRankDesc(active);
	let out = [];
	for (let a in active) push(out, a);
	if (includeResolved !== false) {
		let res = sortResolvedDesc(store.resolved);
		for (let a in res) push(out, publicView(a));
	}
	return out;
}

// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 3 - lightweight correlation and excursion statistics (ucode only).

'use strict';

import { sqrt } from 'math';
import { median, mad, clamp, round2, round1, numOrNull } from './stats.uc';

export function toNum(v) {
	return numOrNull(v);
}

export function medianMad(arr) {
	let a = [];
	if (type(arr) == 'array') {
		for (let i = 0; i < length(arr); i++) {
			let v = arr[i];
			if (v != null) push(a, v);
		}
	}
	if (length(a) == 0) return { n: 0, median: null, mad: null, scaled_mad: null };
	let med = median(a);
	let md = mad(a, med);
	return {
		n: length(a),
		median: round2(med),
		mad: round2(md),
		scaled_mad: round2(md * 1.4826)
	};
}

function numericRange(arr, from, to) {
	let out = [];
	if (type(arr) != 'array') return out;
	let s = from < 0 ? 0 : from;
	let e = to > length(arr) ? length(arr) : to;
	for (let i = s; i < e; i++) {
		if (arr[i] != null) push(out, arr[i]);
	}
	return out;
}

export function lastValid(arr) {
	if (type(arr) != 'array') return null;
	for (let i = length(arr) - 1; i >= 0; i--) if (arr[i] != null) return arr[i];
	return null;
}

function lastMean(arr, k) {
	let vals = [];
	if (type(arr) != 'array') return { mean: null, n: 0 };
	for (let i = length(arr) - 1; i >= 0 && length(vals) < k; i--) {
		if (arr[i] != null) push(vals, arr[i]);
	}
	if (length(vals) == 0) return { mean: null, n: 0 };
	let s = 0;
	for (let v in vals) s += v;
	return { mean: s * 1.0 / length(vals), n: length(vals) };
}

// Compare the mean of the last `lookback` valid samples against a
// median/MAD baseline built from the earlier samples in the window.
// Never treats null as zero.
export function excursion(win, key, opts) {
	opts = opts || {};
	let arr = win && win.values ? win.values[key] : null;
	if (type(arr) != 'array' || length(arr) == 0) return { evaluated: false, high: false, low: false };
	let look = opts.lookback || 3;
	let m = length(arr);
	let baseEnd = m - look;
	if (baseEnd < 1) baseEnd = 1;
	// If the base is too short, keep the oldest valid samples as baseline
	// and use the rest as recent values.
	let base = numericRange(arr, 0, baseEnd);
	let recentArr = arr;
	if (length(base) < 4) {
		let vals = [];
		for (let i = 0; i < m; i++) if (arr[i] != null) push(vals, arr[i]);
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
	let rec = lastMean(recentArr, look);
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
	// For low excursions require the recent value to be meaningfully below
	// and above any absolute floor semantics are handled by callers.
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

export function pearsonRange(xs, ys, lag, from, to) {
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
	return { r: r, n: n };
}

// Whole-window + older/recent half-window correlations. A condition needs
// repeated support across windows before it is treated as a relationship.
export function corrMulti(win, xKey, yKey, lag, minPaired, minR) {
	let empty = {
		ok: false, repeated: false,
		whole: { r: null, n: 0 }, older: { r: null, n: 0 }, recent: { r: null, n: 0 },
		support: 0, lag: lag
	};
	if (!win || !win.values) return empty;
	let xs = win.values[xKey], ys = win.values[yKey];
	if (type(xs) != 'array' || type(ys) != 'array') return empty;
	let m = length(win.ts);
	if (m < 4) return empty;
	let whole = pearsonRange(xs, ys, lag, 0, m);
	let mid = int(m * 0.5);
	let older = pearsonRange(xs, ys, lag, 0, mid);
	let recent = pearsonRange(xs, ys, lag, mid, m);
	let halfMin = int(minPaired * 0.5);
	if (halfMin < 4) halfMin = 4;
	let support = 0;
	if (whole.r != null && whole.n >= minPaired && whole.r >= minR) support++;
	if (older.r != null && older.n >= halfMin && older.r >= minR - 0.1) support++;
	if (recent.r != null && recent.n >= halfMin && recent.r >= minR - 0.1) support++;
	// Repeated requires the whole-window relationship plus at least one
	// half, or both halves agreeing (guards against a single spike).
	let repeated = false;
	if (whole.r != null && whole.n >= minPaired && whole.r >= minR) {
		let hs = 0;
		if (older.r != null && older.n >= halfMin && older.r >= minR - 0.1) hs++;
		if (recent.r != null && recent.n >= halfMin && recent.r >= minR - 0.1) hs++;
		if (hs >= 1) repeated = true;
	} else if (older.r != null && older.n >= halfMin && older.r >= minR - 0.1 &&
		recent.r != null && recent.n >= halfMin && recent.r >= minR - 0.1 &&
		whole.r != null && whole.n >= minPaired && whole.r >= minR - 0.15) {
		repeated = true;
	}
	return {
		ok: repeated,
		repeated: repeated,
		whole: { r: whole.r == null ? null : round2(whole.r), n: whole.n },
		older: { r: older.r == null ? null : round2(older.r), n: older.n },
		recent: { r: recent.r == null ? null : round2(recent.r), n: recent.n },
		support: support,
		lag: lag
	};
}

export function corrBestLag(win, xKey, yKey, maxLag, minPaired, minR) {
	let best = null;
	// Guard against phase-shifted artefacts: a lagged relationship is only
	// accepted when the same-time relationship is not opposing it.
	let base = corrMulti(win, xKey, yKey, 0, minPaired, minR);
	for (let lag = 0; lag <= maxLag; lag++) {
		let c = corrMulti(win, xKey, yKey, lag, minPaired, minR);
		if (!c.repeated) continue;
		if (lag > 0) {
			if (base.whole.r == null || base.whole.r < 0.2) continue;
		}
		let score = c.whole.r;
		if (best == null || score > best.score) {
			c.score = score;
			best = c;
		}
	}
	return best;
}

export function windowGapCount(win, gapThreshold) {
	let n = 0;
	if (!win || type(win.ts) != 'array') return 0;
	for (let i = 1; i < length(win.ts); i++) {
		let gap = win.ts[i] - win.ts[i - 1];
		if (gap > gapThreshold) n++;
	}
	return n;
}

export function confidenceFromEvidence(n, r, opts, cfg) {
	opts = opts || {};
	let minPaired = cfg.min_paired_samples || 8;
	let target = cfg.target_paired_samples || 30;
	if (n == null || n < minPaired) return 0;
	let span = target - minPaired;
	if (span < 1) span = 1;
	let frac = clamp((n - minPaired) * 1.0 / span, 0, 1);
	let base = 0.25 + 0.7 * frac;
	let rStrength = 0.5;
	if (r != null) rStrength = clamp((r - 0.4) * 1.0 / 0.6, 0, 1);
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

export function confidenceLevel(conf) {
	if (conf == null) return 'insufficient';
	if (conf >= 0.7) return 'high';
	if (conf >= 0.4) return 'medium';
	return 'low';
}

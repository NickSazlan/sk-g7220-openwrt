// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 2 shared statistical helpers (ucode, no external dependencies).

'use strict';

export function absNum(v) { return v < 0 ? -v : v; }

export function minNum(a, b) { return a < b ? a : b; }

export function maxNum(a, b) { return a > b ? a : b; }

export function clamp(v, lo, hi) {
	if (v < lo) return lo;
	if (v > hi) return hi;
	return v;
}

export function numOrNull(v) {
	if (v == null) return null;
	if (type(v) != 'int' && type(v) != 'double' && type(v) != 'string') return null;
	let s = trim('' + v);
	if (s == '' || s == '-' || !match(s, /^-?[0-9]+(\.[0-9]+)?$/)) return null;
	return +s;
}

export function round2(v) {
	if (v == null) return null;
	return int(v * 100 + (v >= 0 ? 0.5 : -0.5)) * 0.01;
}

export function round1(v) {
	if (v == null) return null;
	return int(v * 10 + (v >= 0 ? 0.5 : -0.5)) * 0.1;
}

function sortNums(arr) {
	let a = [];
	for (let v in arr) if (v != null && type(v) != 'null') push(a, v);
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
		a[j + 1] = x;
	}
	return a;
}

export function median(arr) {
	let a = sortNums(arr);
	if (length(a) == 0) return null;
	let n = length(a);
	return n % 2 ? a[(n - 1) / 2] : (a[n / 2 - 1] + a[n / 2]) * 0.5;
}

export function mad(arr, med) {
	let a = [];
	for (let v in arr) if (v != null && type(v) != 'null') push(a, absNum(v - med));
	return median(a);
}

export function sortStrings(arr) {
	let a = [];
	for (let v in arr) push(a, v);
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
		a[j + 1] = x;
	}
	return a;
}

export function formatNumber(v, digits) {
	if (v == null) return 'n/a';
	if (digits == null) digits = 2;
	let m = 1;
	for (let i = 0; i < digits; i++) m *= 10;
	return '' + (int(v * m + (v >= 0 ? 0.5 : -0.5)) / (m * 1.0));
}

export function formatBps(v) {
	if (v == null) return 'n/a';
	let mbps = v * 1.0 / 1000000.0;
	return formatNumber(mbps, 2) + ' Mbps';
}

export function confidenceFromCount(n, minSamples, targetSamples) {
	if (n == null || n < minSamples) return 0;
	let span = maxNum(1, targetSamples - minSamples);
	let frac = clamp((n - minSamples) * 1.0 / span, 0, 1);
	return round2(clamp(0.25 + 0.7 * frac, 0, 0.95));
}

export function confidenceLevel(conf) {
	if (conf == null) return 'insufficient';
	if (conf >= 0.75) return 'high';
	if (conf >= 0.5) return 'medium';
	return 'low';
}

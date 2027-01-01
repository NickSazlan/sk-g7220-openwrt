// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 3 - local correlation and advisory engine (observe only).
//
// Reads passive JSONL telemetry incrementally, maintains bounded rolling
// windows and hourly buckets, evaluates correlation-based hypotheses, and
// publishes explainable advisories. No network changes; no autonomous action.

'use strict';

import { readfile, writefile, lsdir, mkdir, lstat, popen } from 'fs';
import { cursor } from 'uci';
import { init as uloop_init, interval as uloop_interval, run as uloop_run } from 'uloop';
import { WINDOW_KEYS, extractValues, evaluateAll, accumulateHour, newHourBuckets } from './conditions.uc';
import { windowGapCount } from './correlation.uc';
import { createStore, normalizeStore, applyEvaluation, listAdvisories } from './advisories.uc';
import { numOrNull, round2, formatNumber, sortStrings } from './stats.uc';

const DEFAULTS = {
	mode: 'observe',
	learning_interval: 60,
	window_size: 60,
	min_paired_samples: 8,
	target_paired_samples: 30,
	min_r: 0.5,
	recent_lookback: 3,
	gap_threshold_s: 180,
	min_hour_samples: 8,
	min_hour_days: 2,
	resolve_healthy_evals: 3,
	max_advisories: 30,
	max_resolved: 20,
	state_dir: '',
	usb_mountpoint: '/mnt/usb',
	usb_state_dir: '/mnt/usb/.aito',
	fallback_state_dir: '/opt/aito/data',
	usb_fail_cooldown: 300,
	telemetry_dir: '/mnt/usb/.aito',
	fallback_telemetry_dir: '/opt/aito/data',
	io_timeout: 4
};

const STATE_FILE = 'advisory-state.json';
const OUTPUT_FILE = 'advisories-latest.json';
const STAGE_FILE = '/tmp/aito-advisory-stage.tmp';

let cfg = {};
let cli = {};
let usbFailUntil = 0;

function log(msg) {
	print('aito-advisory: ', msg, '\n');
}

function safePath(p) {
	return type(p) == 'string' && match(p, /^\/[A-Za-z0-9_./-]+$/) != null;
}

function parseCli(c) {
	let a = ARGV;
	if (type(a) != 'array') return;
	for (let i = 0; i < length(a); i++) {
		let k = a[i];
		switch (k) {
		case '--daemon': cli.daemon = true; break;
		case '--once': cli.once = true; break;
		case '--report': cli.report = true; break;
		case '--json': cli.json = true; break;
		case '--verbose': cli.verbose = true; break;
		case '--state-dir': i++; c.state_dir = a[i] == null ? '' : '' + a[i]; break;
		case '--usb-state-dir': i++; c.usb_state_dir = a[i]; break;
		case '--fallback-state-dir': i++; c.fallback_state_dir = a[i]; break;
		case '--usb-mountpoint': i++; c.usb_mountpoint = a[i]; break;
		case '--usb-fail-cooldown': i++; c.usb_fail_cooldown = a[i]; break;
		case '--telemetry-dir': i++; c.telemetry_dir = a[i]; break;
		case '--fallback-telemetry-dir': i++; c.fallback_telemetry_dir = a[i] == null ? '' : '' + a[i]; break;
		case '--learning-interval': i++; c.learning_interval = a[i]; break;
		case '--window-size': i++; c.window_size = a[i]; break;
		case '--min-paired-samples': i++; c.min_paired_samples = a[i]; break;
		case '--min-r': i++; c.min_r = a[i]; break;
		case '--gap-threshold-s': i++; c.gap_threshold_s = a[i]; break;
		case '--min-hour-samples': i++; c.min_hour_samples = a[i]; break;
		case '--min-hour-days': i++; c.min_hour_days = a[i]; break;
		case '--resolve-healthy-evals': i++; c.resolve_healthy_evals = a[i]; break;
		case '--io-timeout': i++; c.io_timeout = a[i]; break;
		default:
			log('unknown argument ' + k);
			break;
		}
	}
}

function readConfig() {
	let c = {};
	for (let k in DEFAULTS) c[k] = DEFAULTS[k];
	try {
		let cur = cursor();
		for (let k in DEFAULTS) {
			if (k == 'state_dir') continue;
			let v = cur.get('aito', 'main', k);
			if (v != null) c[k] = v;
		}
	} catch (e) {}
	parseCli(c);
	for (let k in [ 'learning_interval', 'window_size', 'min_paired_samples', 'target_paired_samples',
		'recent_lookback', 'gap_threshold_s', 'min_hour_samples', 'min_hour_days',
		'resolve_healthy_evals', 'max_advisories', 'max_resolved', 'usb_fail_cooldown', 'io_timeout' ])
		c[k] = int(c[k]);
	c.min_r = +c.min_r;
	if (c.learning_interval < 10) c.learning_interval = 10;
	if (c.window_size < 10) c.window_size = 10;
	if (c.window_size > 240) c.window_size = 240;
	if (c.min_paired_samples < 4) c.min_paired_samples = 4;
	if (c.target_paired_samples < c.min_paired_samples) c.target_paired_samples = c.min_paired_samples;
	if (c.min_r <= 0 || c.min_r >= 1) c.min_r = 0.5;
	if (c.recent_lookback < 1) c.recent_lookback = 1;
	if (c.recent_lookback > 10) c.recent_lookback = 10;
	if (c.gap_threshold_s < 60) c.gap_threshold_s = 60;
	if (c.min_hour_samples < 2) c.min_hour_samples = 2;
	if (c.min_hour_days < 1) c.min_hour_days = 1;
	if (c.resolve_healthy_evals < 2) c.resolve_healthy_evals = 2;
	if (c.max_advisories < 5) c.max_advisories = 5;
	if (c.max_resolved < 1) c.max_resolved = 1;
	if (c.usb_fail_cooldown < 30) c.usb_fail_cooldown = 30;
	if (c.io_timeout < 1) c.io_timeout = 1;
	if (type(c.state_dir) == 'string' && c.state_dir != '' && safePath(c.state_dir)) {
		c.fixed_state_dir = true;
	} else {
		c.state_dir = '';
		c.fixed_state_dir = false;
	}
	if (!safePath(c.telemetry_dir)) c.telemetry_dir = DEFAULTS.telemetry_dir;
	if (c.fallback_telemetry_dir != '' && !safePath(c.fallback_telemetry_dir)) c.fallback_telemetry_dir = '';
	if (!safePath(c.usb_mountpoint)) c.usb_mountpoint = DEFAULTS.usb_mountpoint;
	if (!safePath(c.usb_state_dir)) c.usb_state_dir = DEFAULTS.usb_state_dir;
	if (!safePath(c.fallback_state_dir)) c.fallback_state_dir = DEFAULTS.fallback_state_dir;
	return c;
}

function fileExists(path) {
	try { lstat(path); return true; } catch (e) { return false; }
}

function isUsbMounted() {
	if (!safePath(cfg.usb_mountpoint)) return false;
	let mounts = null;
	try { mounts = readfile('/proc/mounts'); } catch (e) { return false; }
	if (mounts == null) return false;
	return index(mounts, ' ' + cfg.usb_mountpoint + ' ') >= 0;
}

function readFileBounded(path) {
	if (!safePath(path)) return null;
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d cat %s 2>/dev/null', cfg.io_timeout, path));
	} catch (e) { return null; }
	if (!p) return null;
	let out = p.read('all');
	let rc = p.close();
	if (rc != 0) return null;
	return out == null ? '' : out;
}

function writeAtomic(path, data) {
	if (!safePath(path)) return false;
	try { writefile(STAGE_FILE, data); } catch (e) { return false; }
	let tmp = path + '.tmp';
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout %d sh -c \'cat %s > %s && mv -f %s %s; rc=$?; rm -f %s %s; exit $rc\' 2>/dev/null',
			cfg.io_timeout, STAGE_FILE, tmp, tmp, path, STAGE_FILE, tmp));
	} catch (e) { p = null; }
	let ok = false;
	if (p) {
		p.read('all');
		ok = (p.close() == 0);
	}
	return ok;
}

function stateDirs() {
	if (cfg.fixed_state_dir) return [ cfg.state_dir ];
	let dirs = [];
	let now = time();
	if (isUsbMounted() && now >= usbFailUntil) push(dirs, cfg.usb_state_dir);
	if (cfg.fallback_state_dir != cfg.usb_state_dir) push(dirs, cfg.fallback_state_dir);
	return dirs;
}

function createState() {
	return {
		version: 1,
		created_at: time(),
		last_ts: null,
		processed_records: 0,
		files: {},
		invalid_lines: 0,
		gap_count: 0,
		max_gap_s: 0,
		window: { ts: [], values: {} },
		hours: newHourBuckets(),
		advisories: createStore(),
		last_eval_ts: null
	};
}

function normalizeState(st) {
	if (type(st) != 'object') return createState();
	if (st.version == null) st.version = 1;
	if (st.files == null || type(st.files) != 'object') st.files = {};
	if (st.invalid_lines == null) st.invalid_lines = 0;
	if (st.gap_count == null) st.gap_count = 0;
	if (st.max_gap_s == null) st.max_gap_s = 0;
	if (st.processed_records == null) st.processed_records = 0;
	if (st.window == null || type(st.window) != 'object') st.window = { ts: [], values: {} };
	if (st.window.ts == null || type(st.window.ts) != 'array') st.window.ts = [];
	if (st.window.values == null || type(st.window.values) != 'object') st.window.values = {};
	let wl = length(st.window.ts);
	for (let k in WINDOW_KEYS) {
		let arr = st.window.values[k];
		if (type(arr) != 'array') arr = [];
		if (length(arr) < wl) {
			let na = [];
			for (let i = 0; i < wl; i++) push(na, i < length(arr) ? arr[i] : null);
			arr = na;
		} else if (length(arr) > wl) {
			let na = [];
			for (let i = 0; i < wl; i++) push(na, arr[i]);
			arr = na;
		}
		st.window.values[k] = arr;
	}
	if (st.hours == null || type(st.hours) != 'object') st.hours = {};
	st.advisories = normalizeStore(st.advisories);
	if (st.last_eval_ts == null) st.last_eval_ts = null;
	return st;
}

function loadState() {
	let dirs = cfg.fixed_state_dir ? [ cfg.state_dir ] : [ cfg.usb_state_dir, cfg.fallback_state_dir ];
	for (let d in dirs) {
		let raw = readFileBounded(d + '/' + STATE_FILE);
		if (raw == null || trim(raw) == '') continue;
		try {
			let st = json(raw);
			if (type(st) == 'object') return normalizeState(st);
		} catch (e) {}
		log('advisory state parse failed in ' + d + '; trying next source');
	}
	return createState();
}

function listTelemetryFiles() {
	let dirs = [];
	if (cfg.telemetry_dir) push(dirs, cfg.telemetry_dir);
	if (cfg.fallback_telemetry_dir && cfg.fallback_telemetry_dir != cfg.telemetry_dir) push(dirs, cfg.fallback_telemetry_dir);
	let files = [];
	for (let dir in dirs) {
		if (!safePath(dir)) continue;
		let names = null;
		try { names = lsdir(dir); } catch (e) { names = null; }
		if (!names || type(names) != 'array') continue;
		for (let n in names) {
			if (match(n, /^telemetry-[0-9]{8}\.jsonl$/)) push(files, dir + '/' + n);
		}
	}
	return sortStrings(files);
}

function appendWindow(win, ts, values) {
	if (!win.ts) win.ts = [];
	if (!win.values) win.values = {};
	for (let k in WINDOW_KEYS) {
		if (type(win.values[k]) != 'array') win.values[k] = [];
		while (length(win.values[k]) < length(win.ts)) push(win.values[k], null);
		push(win.values[k], values[k] == null ? null : values[k]);
	}
	push(win.ts, ts);
	let over = length(win.ts) - cfg.window_size;
	if (over > 0) {
		let nts = [];
		for (let i = over; i < length(win.ts); i++) push(nts, win.ts[i]);
		win.ts = nts;
		for (let k in WINDOW_KEYS) {
			let na = [];
			let arr = win.values[k];
			for (let i = over; i < length(arr); i++) push(na, arr[i]);
			win.values[k] = na;
		}
	}
}

function processTelemetry(state) {
	let files = listTelemetryFiles();
	let added = 0;
	let invalid = 0;
	for (let path in files) {
		let content = readFileBounded(path);
		if (content == null) continue;
		let off = numOrNull(state.files[path]);
		if (off == null || off < 0 || off > length(content)) off = 0;
		if (length(content) <= off) continue;
		let chunk = substr(content, off);
		let lines = split(chunk, '\n');
		let consumed = 0;
		for (let i = 0; i < length(lines); i++) {
			let line = lines[i];
			if (i == length(lines) - 1) break;
			consumed += length(line) + 1;
			if (line == '') continue;
			let rec = null;
			try { rec = json(line); } catch (e) { rec = null; }
			if (rec == null || type(rec) != 'object') { state.invalid_lines++; invalid++; continue; }
			let ts = numOrNull(rec.ts);
			if (ts == null) { state.invalid_lines++; invalid++; continue; }
			if (state.last_ts != null && ts <= state.last_ts) continue;
			if (state.last_ts != null) {
				let gap = ts - state.last_ts;
				if (gap > cfg.gap_threshold_s) {
					state.gap_count++;
					if (gap > state.max_gap_s) state.max_gap_s = gap;
				}
			}
			let values = extractValues(rec);
			appendWindow(state.window, ts, values);
			accumulateHour(state.hours, ts, state.window, cfg);
			let result = evaluateAll(state.window, state.hours, ts, cfg);
			applyEvaluation(state.advisories, result, ts, cfg);
			state.last_ts = ts;
			state.last_eval_ts = ts;
			state.processed_records++;
			added++;
		}
		if (consumed > 0) state.files[path] = off + consumed;
	}
	return { added: added, invalid: invalid };
}

function buildOutput(state) {
	let now = time();
	let wg = windowGapCount(state.window, cfg.gap_threshold_s);
	let mins = state.last_ts == null ? null : int((now - state.last_ts) * 1.0 / 60);
	let advisories = listAdvisories(state.advisories, true);
	let active = 0, resolved = 0;
	for (let a in advisories) {
		if (a.status == 'resolved') resolved++;
		else active++;
	}
	return {
		generated_at: now,
		mode: 'observe',
		phase: 3,
		records_processed: state.processed_records,
		window_samples: length(state.window.ts),
		data_quality: {
			records_processed: state.processed_records,
			last_record_ts: state.last_ts,
			minutes_since_last_record: mins,
			gaps: state.gap_count,
			max_gap_s: state.max_gap_s,
			invalid_lines: state.invalid_lines,
			window_gap_events: wg
		},
		active_count: active,
		resolved_count: resolved,
		advisories: advisories
	};
}

function saveStateAndOutput(state, added) {
	let out = buildOutput(state);
	let stateStr = sprintf('%J', state);
	let outStr = sprintf('%J\n', out);
	let dirs = stateDirs();
	let now = time();
	let saved = false;
	for (let d in dirs) {
		try { mkdir(d); } catch (e) {}
		if (writeAtomic(d + '/' + STATE_FILE, stateStr) && writeAtomic(d + '/' + OUTPUT_FILE, outStr)) {
			if (d == cfg.usb_state_dir) usbFailUntil = 0;
			saved = true;
			break;
		}
		if (!cfg.fixed_state_dir && d == cfg.usb_state_dir) {
			usbFailUntil = now + cfg.usb_fail_cooldown;
			log('USB state write failed; falling back to overlay');
		}
	}
	if (!saved) log('state write failed');
	return out;
}

function printHuman(out) {
	print('AITO Phase 3 correlation advisories\n');
	let q = out.data_quality || {};
	print('records=' + out.records_processed + ' window=' + out.window_samples +
		' active=' + out.active_count + ' resolved=' + out.resolved_count +
		' gaps=' + q.gaps + ' window_gaps=' + q.window_gap_events +
		' invalid=' + q.invalid_lines + '\n');
	for (let a in out.advisories || []) {
		print('[' + a.status + ' ' + a.severity + ' ' + a.confidence_level + ' ' + a.confidence + ' rank=' + a.rank_score + '] ' +
			a.id + ' (' + a.condition + '): ' + a.observation + '\n');
		print('  action: ' + a.suggested_action + '\n');
	}
}

function findOutputPath() {
	let dirs = cfg.fixed_state_dir ? [ cfg.state_dir ] : [ cfg.usb_state_dir, cfg.fallback_state_dir ];
	for (let d in dirs) {
		let p = d + '/' + OUTPUT_FILE;
		if (fileExists(p)) return p;
	}
	return null;
}

function main() {
	cfg = readConfig();
	if (cfg.mode != 'observe') {
		log('unsupported mode ' + cfg.mode + '; Phase 3 is advisory observe-only');
		return;
	}
	if (cli.report) {
		let p = findOutputPath();
		if (p == null) { log('no advisories output yet'); return; }
		let raw = readFileBounded(p);
		if (raw == null) { log('advisories read failed'); return; }
		if (cli.json) { print(raw); return; }
		printHuman(json(raw));
		return;
	}
	if (cli.daemon) {
		let state = loadState();
		let first = processTelemetry(state);
		saveStateAndOutput(state, first.added);
		if (cli.verbose) log('initial cycle records=' + first.added + ' total=' + state.processed_records);
		uloop_init();
		uloop_interval(cfg.learning_interval * 1000, () => {
			try {
				let r = processTelemetry(state);
				if (r.added > 0 || r.invalid > 0 || cli.verbose) {
					let out = saveStateAndOutput(state, r.added);
					if (cli.verbose) log('cycle records=' + r.added + ' invalid=' + r.invalid + ' total=' + state.processed_records + ' advisories=' + length(out.advisories));
				}
			} catch (e) {
				log('cycle error: ' + e);
			}
		});
		uloop_run();
		return;
	}
	let state = loadState();
	let r = processTelemetry(state);
	let out = saveStateAndOutput(state, r.added);
	if (cli.json) print(sprintf('%J', out) + '\n');
	else printHuman(out);
}

main();

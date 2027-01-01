// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 2 - local statistical learner and advisory engine (observe only).
//
// Reads the passive JSONL telemetry written by collector.uc, tracks baselines
// (EWMA, rolling median/MAD, time-of-day buckets), detects anomalies and emits
// explainable recommendations. No network changes and no autonomous actions.

'use strict';

import { readfile, writefile, lsdir, mkdir, lstat, popen } from 'fs';
import { cursor } from 'uci';
import { init as uloop_init, interval as uloop_interval, run as uloop_run } from 'uloop';
import { createState, normalizeState, extractMetrics, updateBaseline, maturity, summary, timeOfDayReady } from '/usr/share/aito/baseline.uc';
import { detect } from '/usr/share/aito/anomaly.uc';
import { generate } from '/usr/share/aito/recommend.uc';
import { numOrNull, round2, formatNumber, confidenceLevel, sortStrings } from '/usr/share/aito/stats.uc';

const DEFAULTS = {
	mode: 'observe',
	learning_interval: 60,
	baseline_window: 120,
	ewma_alpha: 0.2,
	min_baseline_samples: 8,
	warmup_records: 30,
	min_hour_samples: 5,
	gap_threshold_s: 180,
	state_dir: '',
	usb_mountpoint: '/mnt/usb',
	usb_state_dir: '/mnt/usb/.aito',
	fallback_state_dir: '/opt/aito/data',
	usb_fail_cooldown: 300,
	telemetry_dir: '/mnt/usb/.aito',
	fallback_telemetry_dir: '/opt/aito/data',
	io_timeout: 4
};

const STATE_FILE = 'learning-state.json';
const INSIGHTS_FILE = 'insights-latest.json';
const STAGE_FILE = '/tmp/aito-learner-stage.tmp';

let cfg = {};
let cli = {};
let usbFailUntil = 0;

function log(msg) {
	print('aito-learner: ', msg, '\n');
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
		case '--baseline-window': i++; c.baseline_window = a[i]; break;
		case '--ewma-alpha': i++; c.ewma_alpha = a[i]; break;
		case '--min-baseline-samples': i++; c.min_baseline_samples = a[i]; break;
		case '--warmup-records': i++; c.warmup_records = a[i]; break;
		case '--min-hour-samples': i++; c.min_hour_samples = a[i]; break;
		case '--learning-interval': i++; c.learning_interval = a[i]; break;
		case '--gap-threshold-s': i++; c.gap_threshold_s = a[i]; break;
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
			let v = cur.get('aito', 'main', k);
			if (v != null) c[k] = v;
		}
	} catch (e) {}
	parseCli(c);
	for (let k in [ 'learning_interval', 'baseline_window', 'min_baseline_samples', 'warmup_records', 'min_hour_samples', 'gap_threshold_s', 'usb_fail_cooldown', 'io_timeout' ])
		c[k] = int(c[k]);
	c.ewma_alpha = +c.ewma_alpha;
	if (c.learning_interval < 10) c.learning_interval = 10;
	if (c.baseline_window < 8) c.baseline_window = 8;
	if (c.baseline_window > 720) c.baseline_window = 720;
	if (c.ewma_alpha <= 0 || c.ewma_alpha >= 1) c.ewma_alpha = 0.2;
	if (c.min_baseline_samples < 3) c.min_baseline_samples = 3;
	if (c.warmup_records < c.min_baseline_samples) c.warmup_records = c.min_baseline_samples;
	if (c.min_hour_samples < 1) c.min_hour_samples = 1;
	if (c.gap_threshold_s < 60) c.gap_threshold_s = 60;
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

// Bounded read so a stalled USB device cannot block the learner.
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

// Stage in tmpfs, then install with a bounded copy + rename.
function writeAtomic(path, data) {
	if (!safePath(path)) return false;
	try {
		writefile(STAGE_FILE, data);
	} catch (e) {
		return false;
	}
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

function loadState() {
	let dirs = cfg.fixed_state_dir ? [ cfg.state_dir ] : [ cfg.usb_state_dir, cfg.fallback_state_dir ];
	for (let d in dirs) {
		let path = d + '/' + STATE_FILE;
		let raw = readFileBounded(path);
		if (raw == null || trim(raw) == '') continue;
		try {
			let st = json(raw);
			if (type(st) == 'object') return normalizeState(st);
		} catch (e) {}
		log('state parse failed in ' + d + '; trying next source');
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
			// The final split element is either the empty string after a
			// trailing newline or an incomplete record being appended.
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
			let values = extractMetrics(state, rec);
			let anomalies = detect(state, values, ts, cfg);
			let recs = generate(anomalies, ts);
			updateBaseline(state, rec, values, ts, cfg);
			state.last_ts = ts;
			state.processed_records++;
			state.latest_anomalies = anomalies;
			state.latest_recommendations = recs;
			for (let r in recs) {
				push(state.events, {
					ts: ts,
					category: r.category,
					condition: r.condition,
					confidence: r.confidence,
					confidence_level: r.confidence_level,
					observation: r.observation
				});
			}
			while (length(state.events) > 100) {
				let ev = [];
				for (let j = 1; j < length(state.events); j++) push(ev, state.events[j]);
				state.events = ev;
			}
			added++;
		}
		if (consumed > 0) state.files[path] = off + consumed;
	}
	return { added: added, invalid: invalid };
}

function buildQuality(state) {
	let missing = {};
	for (let k in state.metric_nulls) {
		if (state.metric_nulls[k] > 0) missing[k] = state.metric_nulls[k];
	}
	let now = time();
	let mins = state.last_ts == null ? null : int((now - state.last_ts) * 1.0 / 60);
	return {
		records_processed: state.processed_records,
		baseline_maturity: maturity(state.processed_records, cfg),
		warmup_target: cfg.warmup_records,
		min_baseline_samples: cfg.min_baseline_samples,
		time_of_day_ready: state.last_ts == null ? false : timeOfDayReady(state, state.last_ts, cfg),
		last_record_ts: state.last_ts,
		minutes_since_last_record: mins,
		gaps: state.gap_count,
		max_gap_s: state.max_gap_s,
		invalid_lines: state.invalid_lines,
		missing_metric_counts: missing
	};
}

function buildInsights(state, added) {
	let now = time();
	let ts = state.last_ts == null ? now : state.last_ts;
	return {
		generated_at: now,
		mode: 'observe',
		phase: 2,
		records_processed: state.processed_records,
		records_this_run: added,
		data_quality: buildQuality(state),
		baseline: summary(state, ts, cfg),
		anomalies: state.latest_anomalies,
		recommendations: state.latest_recommendations
	};
}

function saveStateAndInsights(state, added) {
	let ins = buildInsights(state, added);
	let stateStr = sprintf('%J', state);
	let insStr = sprintf('%J\n', ins);
	let dirs = stateDirs();
	let now = time();
	let saved = false;
	for (let d in dirs) {
		try { mkdir(d); } catch (e) {}
		if (writeAtomic(d + '/' + STATE_FILE, stateStr) && writeAtomic(d + '/' + INSIGHTS_FILE, insStr)) {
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
	return ins;
}

function printSummary(ins) {
	let q = ins.data_quality || {};
	print('AITO Phase 2 insights\n');
	print('records=' + ins.records_processed + ' (+' + ins.records_this_run + ') maturity=' + q.baseline_maturity +
		' warmup=' + q.warmup_target + ' time_of_day_ready=' + q.time_of_day_ready +
		' gaps=' + q.gaps + ' invalid=' + q.invalid_lines + '\n');
	let b = ins.baseline || {};
	let keys = [ 'wan_down_bps', 'wan_up_bps', 'ping_tm_avg_ms', 'ping_public_avg_ms', 'ping_tm_loss_pct', 'ping_public_loss_pct',
		'cpu_busy_pct_avg', 'load1', 'mem_available_kb', 'conntrack_count',
		'wifi_2g_busy_pct', 'wifi_5g_busy_pct', 'wifi_2g_avg_signal_dbm', 'wifi_5g_avg_signal_dbm',
		'wifi_2g_tx_retries_delta', 'wifi_5g_tx_retries_delta', 'line_state', 'line_ping_ms' ];
	for (let k in keys) {
		let m = b[k];
		if (m) print('baseline ' + k + ': n=' + m.n + ' median=' + formatNumber(m.median, 2) + ' mad=' + formatNumber(m.mad, 2) +
			' ewma=' + formatNumber(m.ewma, 2) + ' source=' + m.source + ' conf=' + m.confidence + '\n');
	}
	print('anomalies=' + length(ins.anomalies || []) + ' recommendations=' + length(ins.recommendations || []) + '\n');
	for (let r in ins.recommendations || []) {
		print('REC [' + r.confidence_level + ' ' + r.confidence + '] ' + r.condition + ': ' + r.observation + '\n');
		print('  action: ' + r.suggested_action + '\n');
	}
}

function findInsightsPath() {
	let dirs = cfg.fixed_state_dir ? [ cfg.state_dir ] : [ cfg.usb_state_dir, cfg.fallback_state_dir ];
	for (let d in dirs) {
		let p = d + '/' + INSIGHTS_FILE;
		if (fileExists(p)) return p;
	}
	return null;
}

function main() {
	cfg = readConfig();
	if (cfg.mode != 'observe') {
		log('unsupported mode ' + cfg.mode + '; Phase 2 is observe-only');
		return;
	}
	if (cli.report) {
		let ip = findInsightsPath();
		if (ip == null) { log('no insights file yet'); return; }
		let raw = readFileBounded(ip);
		if (raw == null) { log('insights read failed'); return; }
		if (cli.json) { print(raw); return; }
		printSummary(json(raw));
		return;
	}
	if (cli.daemon) {
		let state = loadState();
		let first = processTelemetry(state);
		saveStateAndInsights(state, first.added);
		if (cli.verbose) log('initial cycle records=' + first.added + ' total=' + state.processed_records);
		uloop_init();
		uloop_interval(cfg.learning_interval * 1000, () => {
			try {
				let r = processTelemetry(state);
				if (r.added > 0 || r.invalid > 0 || cli.verbose) {
					let x = saveStateAndInsights(state, r.added);
					if (cli.verbose) log('cycle records=' + r.added + ' invalid=' + r.invalid + ' total=' + state.processed_records + ' recs=' + length(x.recommendations));
				}
			} catch (e) {
				log('cycle error: ' + e);
			}
		});
		uloop_run();
		return;
	}
	// default: one-shot
	let state = loadState();
	let r = processTelemetry(state);
	let ins = saveStateAndInsights(state, r.added);
	if (cli.json) print(sprintf('%J', ins) + '\n');
	else printSummary(ins);
}

main();

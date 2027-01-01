// SPDX-License-Identifier: GPL-2.0-only
// AITO Phase 3.5 - standalone read-only learning-quality / visibility report.
// Reads existing AITO state/output files and /proc only. No writes unless
// --out is explicitly supplied by the operator. No network calls.

'use strict';

import { readfile, writefile, lsdir, lstat, popen } from 'fs';
import { cursor } from 'uci';

const DEFAULTS = {
	primary_dir: '/mnt/usb/.aito',
	fallback_dir: '/opt/aito/data',
	telemetry_name_re: /^telemetry-[0-9]{8}\.jsonl$/,
	sample_interval_default: 60,
	min_baseline_samples: 8,
	warmup_records: 30,
	mature_records: 180,
	min_hour_samples: 5,
	advisory_window_min: 8,
	advisory_window_target: 30,
	advisory_window_max: 60,
	stale_after_s: 300
};

let cli = {};
let cfg = {};
let now = time();

function parseCli() {
	let a = ARGV;
	if (type(a) != 'array') return;
	for (let i = 0; i < length(a); i++) {
		let k = a[i];
		switch (k) {
		case '--json': cli.json = true; break;
		case '--html': cli.html = true; break;
		case '--text': cli.text = true; break;
		case '--data-dir': i++; cli.primary_dir = a[i]; break;
		case '--fallback-dir': i++; cli.fallback_dir = a[i]; break;
		case '--out': i++; cli.out = a[i]; break;
		default: break;
		}
	}
}

function safePath(p) {
	return type(p) == 'string' && match(p, /^\/[A-Za-z0-9_./-]+$/) != null;
}

function fileInfo(path) {
	if (!safePath(path)) return { exists: false };
	try {
		let st = lstat(path);
		return { exists: true, path: path, size: st.size, mtime: st.mtime };
	} catch (e) {
		return { exists: false, path: path };
	}
}

function readFileBounded(path, maxBytes) {
	if (!safePath(path)) return null;
	try {
		let raw = readfile(path);
		if (raw == null) return null;
		if (maxBytes != null && length(raw) > maxBytes) return substr(raw, 0, maxBytes);
		return raw;
	} catch (e) {
		return null;
	}
}

function readJson(path) {
	let raw = readFileBounded(path, 1024 * 1024);
	if (raw == null || trim(raw) == '') return { ok: false, path: path, error: 'missing or empty' };
	try {
		let j = json(raw);
		if (type(j) != 'object') return { ok: false, path: path, error: 'not a JSON object' };
		return { ok: true, path: path, data: j };
	} catch (e) {
		return { ok: false, path: path, error: 'invalid JSON' };
	}
}

function nnum(v) {
	if (v == null) return null;
	if (type(v) != 'int' && type(v) != 'double' && type(v) != 'string') return null;
	let s = trim('' + v);
	if (s == '' || !match(s, /^-?[0-9]+(\.[0-9]+)?$/)) return null;
	return +s;
}

function round2(v) {
	if (v == null) return null;
	return int(v * 100 + (v >= 0 ? 0.5 : -0.5)) * 0.01;
}

function fmtTime(ts) {
	if (ts == null) return null;
	let lt = localtime(ts);
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d',
		lt.year, lt.mon, lt.mday, lt.hour, lt.min, lt.sec);
}

function sortStrings(arr) {
	let a = [];
	for (let v in arr) push(a, v);
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
		a[j + 1] = x;
	}
	return a;
}

function medianNums(arr) {
	let a = [];
	for (let v in arr) if (v != null) push(a, v);
	if (length(a) == 0) return null;
	for (let i = 1; i < length(a); i++) {
		let x = a[i], j = i - 1;
		while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
		a[j + 1] = x;
	}
	let n = length(a);
	return n % 2 ? a[(n - 1) / 2] : (a[n / 2 - 1] + a[n / 2]) * 0.5;
}

function readUci() {
	let out = { enabled: null, mode: null, sample_interval: null, aggregate_interval: null, config_error: null };
	try {
		let cur = cursor();
		out.enabled = cur.get('aito', 'main', 'enabled');
		out.mode = cur.get('aito', 'main', 'mode');
		let si = cur.get('aito', 'main', 'sample_interval');
		let ai = cur.get('aito', 'main', 'aggregate_interval');
		out.sample_interval = si == null ? null : int(si);
		out.aggregate_interval = ai == null ? null : int(ai);
	} catch (e) {
		out.config_error = '' + e;
	}
	return out;
}

function scanProcesses() {
	let res = {
		collector: [],
		learner: [],
		advisory: [],
		other_ucode: []
	};
	let pids = null;
	try { pids = lsdir('/proc'); } catch (e) { pids = []; }
	for (let pid in pids) {
		if (!match(pid, /^[0-9]+$/)) continue;
		let cmd = null;
		try { cmd = readfile('/proc/' + pid + '/cmdline'); } catch (e) { continue; }
		if (cmd == null) continue;
		let name = null;
		if (index(cmd, '/usr/share/aito/collector.uc') >= 0) name = 'collector';
		else if (index(cmd, '/usr/share/aito/learner.uc') >= 0) name = 'learner';
		else if (index(cmd, '/usr/share/aito/advisory-engine.uc') >= 0) name = 'advisory';
		if (name == null) continue;
		let rss = null, ticks = null;
		try {
			let st = readfile('/proc/' + pid + '/status');
			if (st != null) {
				let m = match(st, /VmRSS:\s*([0-9]+)\s*kB/);
				if (m) rss = int(m[1]);
			}
		} catch (e) {}
		try {
			let s = readfile('/proc/' + pid + '/stat');
			if (s != null) {
				let m = match(s, /\([^)]*\)\s+(.*)$/);
				if (m) {
					let parts = split(trim(m[1]), ' ');
					if (length(parts) >= 13) ticks = int(parts[11]) + int(parts[12]);
				}
			}
		} catch (e) {}
		push(res[name], { pid: int(pid), rss_kb: rss, cpu_ticks: ticks });
	}
	for (let n in [ 'collector', 'learner', 'advisory' ]) {
		if (length(res[n]) > 1) {
			for (let i = 0; i < length(res[n]); i++) {
				// keep all entries; health logic reports duplicates
			}
		}
	}
	return res;
}

function readSystemInfo(procs) {
	let info = {
		procs: procs,
		services: {},
		mem_available_kb: null,
		loadavg: null,
		mounts_ok_usb: false,
		ppe_mask: null,
		tc_available: false
	};
	for (let name in [ 'collector', 'learner', 'advisory' ]) {
		let list = [];
		for (let p in procs[name]) {
			push(list, {
				pid: p.pid, rss_kb: p.rss_kb, cpu_ticks: p.cpu_ticks
			});
		}
		let enabledPath = '/etc/rc.d/S99aito' + (name == 'collector' ? '' : (name == 'learner' ? '-learner' : '-advisory'));
		let pth = fileInfo('/usr/share/aito/' + (name == 'collector' ? 'collector.uc' : (name == 'learner' ? 'learner.uc' : 'advisory-engine.uc')));
		info.services[name] = {
			running_count: length(list),
			processes: list,
			enabled_symlink: fileInfo(enabledPath).exists,
			script_present: pth.exists,
			healthy: length(list) == 1
		};
	}
	let mem = readFileBounded('/proc/meminfo');
	if (mem != null) {
		let m = match(mem, /MemAvailable:\s*([0-9]+)\s*kB/);
		if (m) info.mem_available_kb = int(m[1]);
	}
	let la = readFileBounded('/proc/loadavg');
	if (la != null) info.loadavg = trim(la);
	let mounts = readFileBounded('/proc/mounts') || '';
	info.mounts_ok_usb = index(mounts, ' /mnt/usb ') >= 0;
	let ppe = readFileBounded('/sys/module/airoha_eth/parameters/en7523_offload');
	if (ppe != null) info.ppe_mask = nnum(trim(ppe));
	info.tc_available = fileInfo('/sbin/tc').exists || fileInfo('/usr/sbin/tc').exists || fileInfo('/usr/bin/tc').exists;
	return info;
}

function listTelemetry(dir) {
	let out = [];
	if (!safePath(dir)) return out;
	let names = null;
	try { names = lsdir(dir); } catch (e) { names = null; }
	if (!names || type(names) != 'array') return out;
	for (let n in names) {
		if (match(n, DEFAULTS.telemetry_name_re)) {
			let fi = fileInfo(dir + '/' + n);
			push(out, { name: n, path: dir + '/' + n, size: fi.exists ? fi.size : null, mtime: fi.exists ? fi.mtime : null });
		}
	}
	return out;
}

function firstTelemetryTs(files) {
	if (!length(files)) return null;
	let path = files[0].path;
	if (!safePath(path)) return null;
	let p = null;
	try {
		p = popen(sprintf('/usr/bin/timeout 4 head -n 1 %s 2>/dev/null', path));
	} catch (e) { return null; }
	if (!p) return null;
	let line = p.read('all');
	p.close();
	if (line == null) return null;
	let parts = split(trim(line), '\n');
	if (length(parts) == 0) return null;
	try {
		let j = json(parts[0]);
		return nnum(j.ts);
	} catch (e) { return null; }
}

function classifyMaturity(records, minN, warm, mature) {
	if (records == null) return 'insufficient';
	if (records < minN) return 'insufficient';
	if (records < warm) return 'warming';
	if (records < mature) return 'usable';
	return 'mature';
}

function distributionFromList(list, field) {
	let d = { insufficient: 0, low: 0, medium: 0, high: 0, total: 0 };
	for (let x in list) {
		let lvl = x[field] == null ? 'insufficient' : x[field];
		if (d[lvl] == null) lvl = 'insufficient';
		d[lvl]++;
		d.total++;
	}
	return d;
}

function findFile(primary, fallback, name) {
	let p = primary + '/' + name;
	let fi = fileInfo(p);
	if (fi.exists) return { path: p, exists: true, source: 'primary', size: fi.size, mtime: fi.mtime };
	p = fallback + '/' + name;
	fi = fileInfo(p);
	if (fi.exists) return { path: p, exists: true, source: 'fallback', size: fi.size, mtime: fi.mtime };
	return { path: primary + '/' + name, exists: false, source: null };
}

function buildReport() {
	let uci = readUci();
	let procs = scanProcesses();
	let sys = readSystemInfo(procs);
	let primary = safePath(cli.primary_dir) ? cli.primary_dir : DEFAULTS.primary_dir;
	let fallback = safePath(cli.fallback_dir) ? cli.fallback_dir : DEFAULTS.fallback_dir;
	let sampleInterval = uci.aggregate_interval != null && uci.aggregate_interval > 0 ? uci.aggregate_interval : DEFAULTS.sample_interval_default;

	let files = {
		learning_state: findFile(primary, fallback, 'learning-state.json'),
		insights: findFile(primary, fallback, 'insights-latest.json'),
		advisory_state: findFile(primary, fallback, 'advisory-state.json'),
		advisories: findFile(primary, fallback, 'advisories-latest.json')
	};
	let ls = readJson(files.learning_state.path);
	let ins = readJson(files.insights.path);
	let as = readJson(files.advisory_state.path);
	let ao = readJson(files.advisories.path);
	files.learning_state.ok = ls.ok;
	files.insights.ok = ins.ok;
	files.advisory_state.ok = as.ok;
	files.advisories.ok = ao.ok;
	for (let k in files) {
		if (files[k].exists == null) continue;
		files[k].size = fileInfo(files[k].path).size;
	}

	let primaryTele = listTelemetry(primary);
	let fallbackTele = listTelemetry(fallback);
	let allTele = [];
	for (let t in primaryTele) push(allTele, t);
	for (let t in fallbackTele) push(allTele, t);
	let firstTs = firstTelemetryTs(length(primaryTele) ? primaryTele : fallbackTele);

	let lstate = ls.ok ? ls.data : null;
	let lins = ins.ok ? ins.data : null;
	let astate = as.ok ? as.data : null;
	let aout = ao.ok ? ao.data : null;
	let dq = lins && lins.data_quality ? lins.data_quality : {};

	let recordsProcessed = lstate ? nnum(lstate.processed_records) : null;
	if (recordsProcessed == null && dq.records_processed != null) recordsProcessed = nnum(dq.records_processed);
	let latestTs = lstate && lstate.last_ts != null ? nnum(lstate.last_ts) : null;
	if (latestTs == null && dq.last_record_ts != null) latestTs = nnum(dq.last_record_ts);
	if (astate && astate.last_ts != null) {
		let at = nnum(astate.last_ts);
		if (latestTs == null || (at != null && at > latestTs)) latestTs = at;
	}
	let maturity = lins && dq.baseline_maturity ? dq.baseline_maturity : classifyMaturity(recordsProcessed,
		cfg.min_baseline_samples, cfg.warmup_records, cfg.mature_records);

	// Sampling regularity from advisory window timestamps (bounded window only).
	let sampling = {
		source: 'advisory-state.json rolling window timestamps (bounded)',
		expected_interval_s: sampleInterval,
		window_samples: 0,
		median_interval_s: null,
		min_interval_s: null,
		max_interval_s: null,
		irregular_intervals: 0,
		consistency_pct: null,
		span_s: null,
		status: 'insufficient'
	};
	if (astate && astate.window && type(astate.window.ts) == 'array') {
		let tsArr = astate.window.ts;
		sampling.window_samples = length(tsArr);
		if (length(tsArr) >= 2) {
			let deltas = [];
			let irregular = 0;
			for (let i = 1; i < length(tsArr); i++) {
				let d = tsArr[i] - tsArr[i - 1];
				push(deltas, d);
				let tol = sampleInterval * 0.25;
				if (tol < 5) tol = 5;
				let diff = d - sampleInterval;
				if (diff < 0) diff = -diff;
				if (diff > tol) irregular++;
			}
			let sorted = [];
			for (let d in deltas) push(sorted, d);
			for (let i = 1; i < length(sorted); i++) {
				let x = sorted[i], j = i - 1;
				while (j >= 0 && sorted[j] > x) { sorted[j + 1] = sorted[j]; j--; }
				sorted[j + 1] = x;
			}
			sampling.median_interval_s = medianNums(deltas);
			sampling.min_interval_s = sorted[0];
			sampling.max_interval_s = sorted[length(sorted) - 1];
			sampling.irregular_intervals = irregular;
			sampling.consistency_pct = round2((length(deltas) - irregular) * 100.0 / length(deltas));
			sampling.span_s = tsArr[length(tsArr) - 1] - tsArr[0];
			if (length(deltas) < 5) sampling.status = 'insufficient';
			else if (irregular > length(deltas) * 0.25) sampling.status = 'irregular';
			else sampling.status = 'consistent';
		}
	}

	// Per-metric learning details.
	let minN = DEFAULTS.min_baseline_samples;
	let warm = DEFAULTS.warmup_records;
	let mature = DEFAULTS.mature_records;
	let minHour = DEFAULTS.min_hour_samples;
	let metrics = {};
	let metricKeys = {};
	if (lstate) {
		if (type(lstate.metrics) == 'object') for (let k in lstate.metrics) metricKeys[k] = true;
		if (type(lstate.metric_nulls) == 'object') for (let k in lstate.metric_nulls) metricKeys[k] = true;
	}
	if (lins && type(lins.baseline) == 'object') for (let k in lins.baseline) metricKeys[k] = true;
	let missingData = [];
	let unavailable = [];
	let ewmaReady = 0, rollingReady = 0, hourReadyAny = 0;
	for (let k in metricKeys) {
		let ms = lstate && lstate.metrics && lstate.metrics[k] ? lstate.metrics[k] : null;
		let nulls = lstate && lstate.metric_nulls && lstate.metric_nulls[k] != null ? int(lstate.metric_nulls[k]) : 0;
		let samples = ms && ms.n != null ? int(ms.n) : 0;
		let hours = ms && type(ms.hours) == 'object' ? ms.hours : {};
		let hourReady = 0;
		for (let h in hours) if (hours[h] && hours[h].n != null && int(hours[h].n) >= minHour) hourReady++;
		if (hourReady > 0) hourReadyAny++;
		let ewma = ms && ms.ewma != null ? round2(ms.ewma) : null;
		if (ewma != null) ewmaReady++;
		if (samples >= minN) rollingReady++;
		let bas = lins && lins.baseline ? lins.baseline[k] : null;
		let readiness = classifyMaturity(samples, minN, warm, mature);
		let cls = 'ok';
		if (samples == 0 && nulls > 0) { cls = 'metric_unavailable'; push(unavailable, k); }
		else if (samples == 0) { cls = 'missing_data'; push(missingData, k); }
		else if (nulls > 0) { cls = 'missing_some_values'; push(missingData, k); }
		metrics[k] = {
			metric: k,
			samples: samples,
			missing_count: nulls,
			recent_n: ms && type(ms.recent) == 'array' ? length(ms.recent) : 0,
			ewma: ewma,
			ewma_available: ewma != null,
			rolling_ready: samples >= minN,
			readiness: readiness,
			median: bas && bas.median != null ? bas.median : null,
			mad: bas && bas.mad != null ? bas.mad : null,
			baseline_source: bas && bas.source ? bas.source : (samples > 0 ? 'rolling' : null),
			hour_n: bas && bas.hour_n != null ? bas.hour_n : null,
			hour_mean: bas && bas.hour_mean != null ? bas.hour_mean : null,
			hours_ready_5plus: hourReady,
			classification: cls
		};
	}

	// Anomaly confidence distribution: latest insights + learner compact event history.
	let latestAnomalies = lins && type(lins.anomalies) == 'array' ? lins.anomalies : [];
	let events = lstate && type(lstate.events) == 'array' ? lstate.events : [];
	let eventConf = { insufficient: 0, low: 0, medium: 0, high: 0, total: 0 };
	for (let e in events) {
		let lvl = e.confidence_level == null ? 'insufficient' : e.confidence_level;
		if (eventConf[lvl] == null) lvl = 'insufficient';
		eventConf[lvl]++;
		eventConf.total++;
	}

	// Time-of-day baseline health.
	let currentHour = localtime(now).hour;
	let todCurrentReady = false;
	if (lstate && lstate.metrics) {
		let k = 'ping_public_avg_ms';
		let m = lstate.metrics[k];
		if (m && m.hours && m.hours['' + currentHour] && int(m.hours['' + currentHour].n) >= minHour) todCurrentReady = true;
	}
	let tod = {
		ready: lins && dq.time_of_day_ready != null ? dq.time_of_day_ready : false,
		min_hour_samples: minHour,
		current_hour: currentHour,
		current_hour_ready_for_primary_metric: todCurrentReady,
		metrics_with_hour_baseline: hourReadyAny,
		total_metrics_tracked: length(keys(metrics)),
		note: 'ready requires at least ' + minHour + ' samples in the hour for interpreted hour baselines'
	};

	// Advisory engine data.
	let aWindow = astate && astate.window && type(astate.window.ts) == 'array' ? length(astate.window.ts) : 0;
	let advisoryWindowStatus = 'insufficient';
	if (aWindow >= DEFAULTS.advisory_window_target) advisoryWindowStatus = aWindow >= DEFAULTS.advisory_window_max ? 'mature' : 'usable';
	else if (aWindow >= DEFAULTS.advisory_window_min) advisoryWindowStatus = 'warming';
	let aHours = astate && type(astate.hours) == 'object' ? astate.hours : {};
	let recurringReadyHours = 0;
	for (let h in aHours) {
		let b = aHours[h];
		if (b && b.n != null && int(b.n) >= DEFAULTS.min_baseline_samples && b.day_count != null && int(b.day_count) >= 2) recurringReadyHours++;
	}
	let advisories = aout && type(aout.advisories) == 'array' ? aout.advisories : [];
	let activeAdv = [], resolvedAdv = [];
	for (let a in advisories) {
		let item = {};
		for (let k in a) item[k] = a[k];
		item.first_seen_local = fmtTime(item.first_seen);
		item.last_seen_local = fmtTime(item.last_seen);
		if (item.resolved_at != null) item.resolved_at_local = fmtTime(item.resolved_at);
		if (a.status == 'resolved') push(resolvedAdv, item); else push(activeAdv, item);
	}
	let advConf = distributionFromList(advisories, 'confidence_level');

	// Storage status.
	let storage = {
		usb_mounted: sys.mounts_ok_usb,
		primary_dir: primary,
		fallback_dir: fallback,
		active_store: 'unavailable',
		primary_files: {
			learning_state: files.learning_state.exists && files.learning_state.path == primary + '/learning-state.json',
			insights: files.insights.exists && files.insights.path == primary + '/insights-latest.json',
			advisory_state: files.advisory_state.exists && files.advisory_state.path == primary + '/advisory-state.json',
			advisories: files.advisories.exists && files.advisories.path == primary + '/advisories-latest.json',
			telemetry_file_count: length(primaryTele)
		},
		fallback_files: {
			learning_state: fileInfo(fallback + '/learning-state.json').exists,
			insights: fileInfo(fallback + '/insights-latest.json').exists,
			advisory_state: fileInfo(fallback + '/advisory-state.json').exists,
			advisories: fileInfo(fallback + '/advisories-latest.json').exists,
			telemetry_file_count: length(fallbackTele)
		},
		primary_telemetry_files: primaryTele,
		fallback_telemetry_files: fallbackTele,
		file_sizes: {}
	};
	for (let k in files) {
		if (files[k].exists) storage.file_sizes[k] = { path: files[k].path, size: files[k].size, source: files[k].source };
	}
	let fallbackAny = storage.fallback_files.learning_state || storage.fallback_files.insights ||
		storage.fallback_files.advisory_state || storage.fallback_files.advisories || length(fallbackTele) > 0;
	if (sys.mounts_ok_usb && storage.primary_files.learning_state && storage.primary_files.advisory_state) storage.active_store = 'usb';
	else if (fallbackAny) storage.active_store = 'overlay_fallback';
	else if (files.learning_state.exists || files.advisories.exists) storage.active_store = 'unknown';
	storage.status = storage.active_store == 'usb' ? 'ok' : (storage.active_store == 'overlay_fallback' ? 'fallback_active' : 'degraded');

	// Freshness / health issues.
	let ageSec = latestTs == null ? null : now - latestTs;
	if (ageSec != null && ageSec < 0) ageSec = 0;
	let issues = [];
	let warnings = [];
	for (let s in [ 'collector', 'learner', 'advisory' ]) {
		let svc = sys.services[s];
		if (svc.running_count == 0) push(issues, s + ' process is not running');
		else if (svc.running_count > 1) push(issues, s + ' has duplicate processes (' + svc.running_count + ')');
		if (!svc.enabled_symlink) push(warnings, s + ' rc.d startup symlink missing');
		if (!svc.script_present) push(issues, s + ' script missing');
	}
	if (uci.enabled != null && uci.enabled != '1' && uci.enabled != 1) push(issues, 'aito enabled is not 1');
	if (uci.mode != null && uci.mode != 'observe') push(issues, 'aito mode is not observe');
	if (sys.ppe_mask != null && sys.ppe_mask != 31) push(issues, 'PPE mask is not 31');
	if (ageSec == null) push(issues, 'no telemetry timestamp available');
	else if (ageSec > DEFAULTS.stale_after_s) push(issues, 'telemetry is stale (' + int(ageSec / 60) + ' min old)');
	if (!ls.ok) push(issues, 'learning-state.json unavailable: ' + (ls.error || 'missing'));
	if (!ins.ok) push(issues, 'insights-latest.json unavailable: ' + (ins.error || 'missing'));
	if (!as.ok) push(issues, 'advisory-state.json unavailable: ' + (as.error || 'missing'));
	if (!ao.ok) push(issues, 'advisories-latest.json unavailable: ' + (ao.error || 'missing'));
	if (storage.status == 'fallback_active') push(warnings, 'USB storage unavailable or failed; using overlay fallback');
	if (storage.status == 'degraded') push(issues, 'AITO storage unavailable');
	if (lstate && nnum(lstate.invalid_lines) > 0) push(warnings, 'invalid telemetry lines: ' + lstate.invalid_lines);
	if (lstate && nnum(lstate.gap_count) > 0) push(warnings, 'telemetry gaps: ' + lstate.gap_count);
	if (sampling.status == 'irregular') push(warnings, 'irregular sampling in recent window');
	let health = length(issues) == 0 ? (length(warnings) == 0 ? 'healthy' : 'healthy_with_warnings') : 'degraded';
	for (let s in [ 'collector', 'learner', 'advisory' ]) {
		if (sys.services[s].running_count != 1) health = 'degraded';
	}
	if (!ls.ok || !ins.ok || !as.ok || !ao.ok) health = 'unavailable';

	let overhead = {
		services: sys.services,
		total_aito_rss_kb: 0,
		mem_available_kb: sys.mem_available_kb,
		loadavg: sys.loadavg,
		cpu_ticks_note: 'cumulative process CPU ticks (utime+stime) from /proc/<pid>/stat; take repeated snapshots for trends'
	};
	for (let s in [ 'collector', 'learner', 'advisory' ]) {
		for (let p in sys.services[s].processes) if (p.rss_kb != null) overhead.total_aito_rss_kb += p.rss_kb;
	}

	let report = {
		schema: 1,
		generated_at: now,
		generated_at_local: fmtTime(now),
		mode: 'observe',
		phase: '3.5',
		health: {
			status: health,
			issues: issues,
			warnings: warnings
		},
		config: {
			enabled: uci.enabled,
			mode: uci.mode,
			sample_interval_s: uci.sample_interval,
			aggregate_interval_s: uci.aggregate_interval,
			ppe_offload_mask: sys.ppe_mask,
			tc_available: sys.tc_available
		},
		services: sys.services,
		telemetry: {
			total_records_processed: recordsProcessed,
			total_records_source: 'learner state processed_records (no archive rescan)',
			telemetry_files: allTele,
			first_sample_ts: firstTs,
			first_sample_local: fmtTime(firstTs),
			latest_sample_ts: latestTs,
			latest_sample_local: fmtTime(latestTs),
			latest_sample_age_s: ageSec,
			latest_sample_age_min: ageSec == null ? null : round2(ageSec / 60.0),
			sampling: sampling,
			gap_count: lstate ? nnum(lstate.gap_count) : (astate ? nnum(astate.gap_count) : null),
			max_gap_s: lstate ? nnum(lstate.max_gap_s) : (astate ? nnum(astate.max_gap_s) : null),
			invalid_records: lstate ? nnum(lstate.invalid_lines) : null,
			advisory_invalid_records: astate ? nnum(astate.invalid_lines) : null,
			missing_metric_counts: lstate && lstate.metric_nulls ? lstate.metric_nulls : (dq.missing_metric_counts || {}),
			missing_data_metrics: missingData,
			unavailable_metrics: unavailable
		},
		learning: {
			available: ls.ok && ins.ok,
			state_file: files.learning_state,
			insights_file: files.insights,
			records_processed: recordsProcessed,
			state_created_at: lstate ? lstate.created_at : null,
			maturity: maturity,
			maturity_rule: {
				insufficient_below: minN, warming_below: warm, usable_below: mature, mature_at_or_above: mature,
				explanation: 'insufficient < ' + minN + ' valid records; warming < ' + warm + '; usable < ' + mature + '; mature >= ' + mature
			},
			recent_timestamps: null,
			baseline_readiness: {
				total_metrics: length(keys(metrics)),
				ewma_available: ewmaReady,
				rolling_ready: rollingReady,
				ready_fraction: length(keys(metrics)) > 0 ? round2(rollingReady * 1.0 / length(keys(metrics))) : null,
				minimum_samples_per_metric: minN
			},
			time_of_day: tod,
			metrics: metrics,
			anomaly_confidence_distribution: {
				scope: 'latest evaluation (insights-latest anomalies) and recent learner event history',
				latest_anomalies: distributionFromList(latestAnomalies, 'confidence_level'),
				event_history: eventConf
			},
			anomalies_latest_count: length(latestAnomalies),
			recommendations_latest_count: lins && type(lins.recommendations) == 'array' ? length(lins.recommendations) : 0
		},
		advisory: {
			available: as.ok && ao.ok,
			state_file: files.advisory_state,
			output_file: files.advisories,
			records_processed: astate ? nnum(astate.processed_records) : (aout ? nnum(aout.records_processed) : null),
			window: {
				samples: aWindow,
				required_min: DEFAULTS.advisory_window_min,
				target: DEFAULTS.advisory_window_target,
				max_window: DEFAULTS.advisory_window_max,
				readiness: advisoryWindowStatus,
				window_gap_events: aout && aout.data_quality ? aout.data_quality.window_gap_events : null
			},
			correlation_sample_readiness: {
				window_samples: aWindow,
				min_paired_samples: DEFAULTS.advisory_window_min,
				target_paired_samples: DEFAULTS.advisory_window_target,
				readiness: advisoryWindowStatus
			},
			hours_tracked: length(keys(aHours)),
			hours_ready_for_recurring: recurringReadyHours,
			recurring_hour_min_samples: DEFAULTS.min_baseline_samples,
			recurring_min_days: 2,
			active_count: length(activeAdv),
			resolved_count: length(resolvedAdv),
			active_advisories: activeAdv,
			resolved_advisories: resolvedAdv,
			confidence_distribution: advConf
		},
		storage: storage,
		overhead: overhead,
		overhead_total_rss_kb: overhead.total_aito_rss_kb,
		safety: {
			ppe_offload_mask: sys.ppe_mask,
			ppe_mask_ok: sys.ppe_mask == 31,
			tc_available: sys.tc_available,
			mode: uci.mode,
			autonomous_actions_capable: false
		}
	};
	report.learning.recent_timestamps = astate && astate.window && astate.window.ts ? length(astate.window.ts) : null;
	return report;
}

function htmlEsc(s) {
	if (s == null) return '';
	let x = '' + s;
	x = join('&amp;', split(x, '&'));
	x = join('&lt;', split(x, '<'));
	x = join('&gt;', split(x, '>'));
	x = join('&quot;', split(x, '"'));
	return x;
}

function badge(text, kind) {
	return '<span class="badge ' + (kind || '') + '">' + htmlEsc(text) + '</span>';
}

function renderHtml(r) {
	let css = "body{font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;margin:0;background:#0f172a;color:#e2e8f0}" +
		"header{position:sticky;top:0;background:#111827;border-bottom:1px solid #334155;padding:14px 18px;z-index:2}" +
		"h1{font-size:18px;margin:0 0 4px}h2{font-size:15px;margin:0 0 10px;color:#93c5fd}" +
		".wrap{max-width:1100px;margin:0 auto;padding:16px 14px 80px}" +
		".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:12px;margin-bottom:14px}" +
		".card{background:#1e293b;border:1px solid #334155;border-radius:10px;padding:12px;overflow-wrap:anywhere}" +
		".muted{color:#94a3b8;font-size:12px}.big{font-size:22px;font-weight:700;margin:4px 0}" +
		".badge{display:inline-block;padding:2px 8px;border-radius:999px;font-size:12px;font-weight:600;background:#334155;color:#e2e8f0}" +
		".badge.ok{background:#14532d;color:#86efac}.badge.warn{background:#713f12;color:#fde68a}.badge.bad{background:#7f1d1d;color:#fecaca}" +
		".badge.info{background:#1e3a8a;color:#bfdbfe}" +
		"table{width:100%;border-collapse:collapse;font-size:12px}th,td{text-align:left;padding:6px 6px;border-bottom:1px solid #334155;vertical-align:top}" +
		"th{color:#94a3b8;font-weight:600}details summary{cursor:pointer;font-weight:600;margin:10px 0}" +
		"ul{margin:6px 0 0 18px;padding:0}li{margin:2px 0;font-size:13px}" +
		"code{background:#0b1220;padding:1px 5px;border-radius:4px;font-size:12px}" +
		"@media(max-width:600px){.wrap{padding:10px 8px 70px}.card{padding:10px}h1{font-size:16px}}";
	let h = [];
	push(h, '<!doctype html><html lang="en"><head><meta charset="utf-8">');
	push(h, '<meta name="viewport" content="width=device-width,initial-scale=1">');
	push(h, '<title>AITO Status</title><style>' + css + '</style></head><body>');
	push(h, '<header><h1>AITO Status <span class="muted">read-only snapshot</span></h1>');
	push(h, '<div class="muted">Generated ' + htmlEsc(r.generated_at_local) + ' · observe mode · phase 3.5 · no write controls</div></header>');
	push(h, '<div class="wrap">');

	// Overall health
	let hkind = r.health.status == 'healthy' ? 'ok' : (r.health.status == 'healthy_with_warnings' ? 'warn' : (r.health.status == 'degraded' ? 'bad' : 'bad'));
	push(h, '<div class="grid">');
	push(h, '<div class="card"><div class="muted">Overall health</div><div class="big">' + badge(r.health.status, hkind) + '</div>');
	if (length(r.health.issues)) {
		push(h, '<ul>');
		for (let x in r.health.issues) push(h, '<li>' + htmlEsc(x) + '</li>');
		push(h, '</ul>');
	}
	if (length(r.health.warnings)) {
		push(h, '<ul>');
		for (let x in r.health.warnings) push(h, '<li>' + htmlEsc(x) + '</li>');
		push(h, '</ul>');
	}
	push(h, '</div>');
	push(h, '<div class="card"><div class="muted">Telemetry records</div><div class="big">' + htmlEsc(r.telemetry.total_records_processed) + '</div>' +
		'<div class="muted">Latest: ' + htmlEsc(r.telemetry.latest_sample_local || 'n/a') + '</div>' +
		'<div class="muted">First: ' + htmlEsc(r.telemetry.first_sample_local || 'n/a') + '</div></div>');
	push(h, '<div class="card"><div class="muted">Learning maturity</div><div class="big">' + htmlEsc(r.learning.maturity) + '</div>' +
		'<div class="muted">' + htmlEsc(r.learning.maturity_rule.explanation) + '</div></div>');
	push(h, '<div class="card"><div class="muted">Active / resolved advisories</div><div class="big">' + htmlEsc(r.advisory.active_count) + ' / ' + htmlEsc(r.advisory.resolved_count) + '</div>' +
		'<div class="muted">Advisory window ' + htmlEsc(r.advisory.window.samples) + ' samples (' + htmlEsc(r.advisory.window.readiness) + ')</div></div>');
	push(h, '</div>');

	// Services
	push(h, '<div class="card" style="margin-bottom:14px"><h2>Services</h2><table><tr><th>Service</th><th>State</th><th>PID</th><th>RSS</th><th>CPU ticks</th><th>Enabled</th></tr>');
	for (let s in [ 'collector', 'learner', 'advisory' ]) {
		let svc = r.services[s];
		let p = length(svc.processes) ? svc.processes[0] : {};
		push(h, '<tr><td>' + htmlEsc(s) + '</td><td>' + badge(svc.running_count == 1 ? 'running' : (svc.running_count == 0 ? 'down' : 'duplicate'), svc.running_count == 1 ? 'ok' : 'bad') +
			'</td><td>' + htmlEsc(p.pid == null ? '-' : p.pid) + '</td><td>' + htmlEsc(p.rss_kb == null ? '-' : p.rss_kb + ' kB') +
			'</td><td>' + htmlEsc(p.cpu_ticks == null ? '-' : p.cpu_ticks) + '</td><td>' + htmlEsc(svc.enabled_symlink ? 'yes' : 'no') + '</td></tr>');
	}
	push(h, '</table><div class="muted">Total AITO RSS: ' + htmlEsc(r.overhead.total_aito_rss_kb) + ' kB · MemAvailable: ' + htmlEsc(r.overhead.mem_available_kb) + ' kB</div></div>');

	// Data quality
	push(h, '<div class="grid">');
	push(h, '<div class="card"><h2>Sampling &amp; gaps</h2><div class="muted">Expected interval: ' + htmlEsc(r.telemetry.sampling.expected_interval_s) + ' s</div>' +
		'<div class="muted">Recent window: ' + htmlEsc(r.telemetry.sampling.window_samples) + ' samples, consistency ' + htmlEsc(r.telemetry.sampling.consistency_pct == null ? 'n/a' : r.telemetry.sampling.consistency_pct + ' %') + '</div>' +
		'<div class="muted">Gaps: ' + htmlEsc(r.telemetry.gap_count) + ' (max ' + htmlEsc(r.telemetry.max_gap_s) + ' s) · invalid records: ' + htmlEsc(r.telemetry.invalid_records) + '</div></div>');
	push(h, '<div class="card"><h2>Storage</h2><div>' + badge(r.storage.status, r.storage.status == 'ok' ? 'ok' : 'warn') + '</div>' +
		'<div class="muted">Active store: ' + htmlEsc(r.storage.active_store) + '</div>' +
		'<div class="muted">USB mounted: ' + htmlEsc(r.storage.usb_mounted ? 'yes' : 'no') + ' · telemetry files: ' + htmlEsc(r.telemetry.telemetry_files.length) + '</div></div>');
	push(h, '<div class="card"><h2>Safety</h2><div class="muted">PPE mask: ' + htmlEsc(r.safety.ppe_offload_mask) + ' · mode: ' + htmlEsc(r.safety.mode) + '</div>' +
		'<div class="muted">tc present: ' + htmlEsc(r.safety.tc_available ? 'yes' : 'no') + '</div></div>');
	push(h, '</div>');

	// Baselines / missing
	push(h, '<div class="card" style="margin-bottom:14px"><h2>Learning baselines</h2>');
	push(h, '<div class="muted">EWMA available: ' + htmlEsc(r.learning.baseline_readiness.ewma_available) + '/' + htmlEsc(r.learning.baseline_readiness.total_metrics) +
		' · Rolling ready: ' + htmlEsc(r.learning.baseline_readiness.rolling_ready) + '/' + htmlEsc(r.learning.baseline_readiness.total_metrics) +
		' · Time-of-day ready: ' + htmlEsc(r.learning.time_of_day.ready ? 'yes' : 'no') + '</div>');
	if (length(r.telemetry.missing_data_metrics) || length(r.telemetry.unavailable_metrics)) {
		push(h, '<div class="muted">Missing: ' + htmlEsc(join(', ', r.telemetry.missing_data_metrics)) + ' · Unavailable: ' + htmlEsc(join(', ', r.telemetry.unavailable_metrics)) + '</div>');
	}
	push(h, '<details><summary>Per-metric baseline table (' + htmlEsc(r.learning.baseline_readiness.total_metrics) + ')</summary><table><tr><th>Metric</th><th>Samples</th><th>Missing</th><th>Readiness</th><th>EWMA</th><th>Median</th><th>MAD</th><th>Hour buckets ready</th></tr>');
	let metricNames = sortStrings(keys(r.learning.metrics));
	for (let k in metricNames) {
		let m = r.learning.metrics[k];
		push(h, '<tr><td>' + htmlEsc(k) + '</td><td>' + htmlEsc(m.samples) + '</td><td>' + htmlEsc(m.missing_count) + '</td><td>' + htmlEsc(m.readiness) +
			'</td><td>' + htmlEsc(m.ewma == null ? '-' : m.ewma) + '</td><td>' + htmlEsc(m.median == null ? '-' : m.median) + '</td><td>' + htmlEsc(m.mad == null ? '-' : m.mad) +
			'</td><td>' + htmlEsc(m.hours_ready_5plus) + '</td></tr>');
	}
	push(h, '</table></details></div>');

	// Advisories
	push(h, '<div class="card" style="margin-bottom:14px"><h2>Current advisories</h2>');
	if (!length(r.advisory.active_advisories)) push(h, '<div class="muted">No active advisories. Zero real advisories is acceptable while baselines are warming.</div>');
	for (let a in r.advisory.active_advisories) {
		push(h, '<div style="border-top:1px solid #334155;padding:10px 0">');
		push(h, '<div><strong>' + htmlEsc(a.id) + '</strong> ' + badge(a.severity || 'unknown', a.severity == 'high' ? 'bad' : (a.severity == 'medium' ? 'warn' : 'info')) +
			' ' + badge('confidence ' + a.confidence + ' (' + (a.confidence_level || 'n/a') + ')', 'info') + '</div>');
		push(h, '<div class="muted">' + htmlEsc(a.category) + ' · ' + htmlEsc(a.status) + ' · first ' + htmlEsc(a.first_seen_local) + ' · last ' + htmlEsc(a.last_seen_local) + ' · occurrences ' + htmlEsc(a.occurrences) + '</div>');
		push(h, '<div>' + htmlEsc(a.observation) + '</div>');
		push(h, '<div class="muted">Impact: ' + htmlEsc(a.estimated_impact) + '</div>');
		push(h, '<div class="muted">Possible causes: ' + htmlEsc(join('; ', a.possible_causes || [])) + '</div>');
		push(h, '<div class="muted">Alternatives: ' + htmlEsc(join('; ', a.alternative_explanations || [])) + '</div>');
		push(h, '<div class="muted">Suggested action: ' + htmlEsc(a.suggested_action) + '</div>');
		push(h, '<div class="muted">Approval required: ' + htmlEsc(a.approval_required === true ? 'yes' : 'no') + ' · risk: ' + htmlEsc(a.risk) + '</div>');
		push(h, '</div>');
	}
	push(h, '</div>');

	// Resolved history
	push(h, '<div class="card" style="margin-bottom:14px"><h2>Resolved advisory history</h2>');
	if (!length(r.advisory.resolved_advisories)) push(h, '<div class="muted">No resolved advisories yet.</div>');
	for (let a in r.advisory.resolved_advisories) {
		push(h, '<div style="border-top:1px solid #334155;padding:8px 0"><strong>' + htmlEsc(a.id) + '</strong> ' + badge('confidence ' + a.confidence, 'info') +
			' <span class="muted">resolved ' + htmlEsc(a.resolved_at_local || 'n/a') + ' · occurrences ' + htmlEsc(a.occurrences) + '</span>' +
			'<div>' + htmlEsc(a.observation) + '</div></div>');
	}
	push(h, '</div>');

	// Anomaly / advisory confidence
	push(h, '<div class="card"><h2>Confidence distribution</h2><div class="muted">Latest anomalies: ' +
		htmlEsc(sprintf('%J', r.learning.anomaly_confidence_distribution.latest_anomalies)) + '</div>' +
		'<div class="muted">Recent event history: ' + htmlEsc(sprintf('%J', r.learning.anomaly_confidence_distribution.event_history)) + '</div>' +
		'<div class="muted">Advisories: ' + htmlEsc(sprintf('%J', r.advisory.confidence_distribution)) + '</div></div>');

	push(h, '</div></body></html>');
	return join('\n', h);
}

function renderText(r) {
	let out = [];
	push(out, 'AITO Phase 3.5 status report');
	push(out, 'Generated: ' + r.generated_at_local + '  health: ' + r.health.status);
	push(out, 'Services: collector=' + r.services.collector.running_count + ' learner=' + r.services.learner.running_count + ' advisory=' + r.services.advisory.running_count);
	push(out, 'Config: enabled=' + r.config.enabled + ' mode=' + r.config.mode + ' PPE=' + r.config.ppe_offload_mask + ' tc=' + (r.config.tc_available ? 'present' : 'missing'));
	push(out, 'Telemetry: records=' + r.telemetry.total_records_processed + ' first=' + r.telemetry.first_sample_local + ' latest=' + r.telemetry.latest_sample_local +
		' age_min=' + r.telemetry.latest_sample_age_min + ' gaps=' + r.telemetry.gap_count + ' max_gap_s=' + r.telemetry.max_gap_s + ' invalid=' + r.telemetry.invalid_records);
	push(out, 'Sampling: expected=' + r.telemetry.sampling.expected_interval_s + 's window=' + r.telemetry.sampling.window_samples +
		' median=' + r.telemetry.sampling.median_interval_s + 's consistency=' + r.telemetry.sampling.consistency_pct + '% status=' + r.telemetry.sampling.status);
	push(out, 'Learning: maturity=' + r.learning.maturity + ' EWMA=' + r.learning.baseline_readiness.ewma_available + '/' + r.learning.baseline_readiness.total_metrics +
		' rolling_ready=' + r.learning.baseline_readiness.rolling_ready + '/' + r.learning.baseline_readiness.total_metrics +
		' time_of_day_ready=' + r.learning.time_of_day.ready);
	push(out, 'Missing data metrics: ' + (length(r.telemetry.missing_data_metrics) ? join(', ', r.telemetry.missing_data_metrics) : 'none') +
		'  Unavailable metrics: ' + (length(r.telemetry.unavailable_metrics) ? join(', ', r.telemetry.unavailable_metrics) : 'none'));
	push(out, 'Advisory: records=' + r.advisory.records_processed + ' window=' + r.advisory.window.samples + ' readiness=' + r.advisory.window.readiness +
		' active=' + r.advisory.active_count + ' resolved=' + r.advisory.resolved_count + ' recur_hours_ready=' + r.advisory.hours_ready_for_recurring);
	push(out, 'Storage: usb_mounted=' + r.storage.usb_mounted + ' active=' + r.storage.active_store + ' status=' + r.storage.status);
	push(out, 'Overhead: total_rss_kb=' + r.overhead.total_aito_rss_kb + ' mem_available_kb=' + r.overhead.mem_available_kb);
	if (length(r.health.issues)) push(out, 'Issues: ' + join('; ', r.health.issues));
	if (length(r.health.warnings)) push(out, 'Warnings: ' + join('; ', r.health.warnings));
	for (let a in r.advisory.active_advisories) {
		push(out, 'ADVISORY [' + a.severity + ' ' + a.confidence_level + ' ' + a.confidence + '] ' + a.id + ' (' + a.condition + '): ' + a.observation);
	}
	for (let a in r.advisory.resolved_advisories) {
		push(out, 'RESOLVED [' + a.confidence_level + ' ' + a.confidence + '] ' + a.id + ' resolved_at=' + a.resolved_at_local);
	}
	return join('\n', out) + '\n';
}

function main() {
	parseCli();
	cfg = DEFAULTS;
	let r = buildReport();
	let text;
	if (cli.html) text = renderHtml(r);
	else if (cli.json) text = sprintf('%J', r) + '\n';
	else text = renderText(r);
	if (cli.out != null) {
		if (!safePath(cli.out)) { print('invalid --out path\n'); exit(1); }
		let tmp = cli.out + '.tmp';
		try {
			writefile(tmp, text);
			popen(sprintf('/usr/bin/timeout 4 sh -c \'mv -f %s %s\'', tmp, cli.out)).close();
			print('wrote ' + cli.out + '\n');
		} catch (e) {
			print('write failed: ' + e + '\n');
			exit(1);
		}
	} else {
		print(text);
	}
}

main();

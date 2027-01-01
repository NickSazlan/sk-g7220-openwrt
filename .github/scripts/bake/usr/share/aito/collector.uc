// SPDX-License-Identifier: GPL-2.0-only
/*
 * AITO Phase 1 - passive Observe-only collector for AlphaWRT 0.7.0 / GN630V.
 *
 * Runs entirely on the router with ucode. It never captures payloads, stores
 * client MAC addresses, changes UCI/network/PPE/tc settings, or writes to
 * overlay every sample. Raw samples are taken in memory; one aggregate JSONL
 * record per aggregate interval is written to USB (primary) with a bounded
 * RAM buffer and carefully controlled overlay fallback.
 */

'use strict';

import { readfile, writefile, mkdir, popen } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';
import { init as uloop_init, interval as uloop_interval, run as uloop_run } from 'uloop';

const DEFAULTS = {
	mode: 'observe',
	sample_interval: 10,
	aggregate_interval: 60,
	retention_days: 14,
	max_buffer_records: 120,
	fallback_flush_records: 60,
	usb_fail_cooldown: 300,
	io_timeout: 4,
	ping_count: 3,
	ping_tm: '180.73.159.254',
	ping_public: '8.8.8.8',
	usb_mountpoint: '/mnt/usb',
	usb_data_dir: '/mnt/usb/.aito',
	fallback_data_dir: '/opt/aito/data',
	wifi_2g_iface: 'phy0-ap0',
	wifi_5g_iface: 'phy1-ap0',
	line_hist: '/tmp/alphawrt/line.hist'
};

const TMP_FILE = '/tmp/aito-collector-flush.tmp';
let cfg = {};
let cli = {};
let ubusConn = null;
let buffer = [];
let dropped = 0;
let usbFailUntil = 0;
let lastCleanupDay = null;
let lastUsbOk = null;

function log(msg) {
	print('aito: ', msg, '\n');
}

function safePath(p) {
	return type(p) == 'string' && match(p, /^\/[A-Za-z0-9_./-]+$/) != null;
}

function numOrNull(v) {
	if (v == null) return null;
	let s = trim('' + v);
	if (s == '' || s == '-' || !match(s, /^-?[0-9]+(\.[0-9]+)?$/)) return null;
	return +s;
}

function round1(v) {
	return int(v * 10 + (v >= 0 ? 0.5 : -0.5)) / 10;
}

function dayString(ts) {
	let d = localtime(ts);
	return sprintf('%04d%02d%02d', d.year, d.mon, d.mday);
}

function localTimeString(ts) {
	let d = localtime(ts);
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', d.year, d.mon, d.mday, d.hour, d.min, d.sec);
}

function parseCli(c) {
	let a = ARGV;
	if (type(a) != 'array') return;
	for (let i = 0; i < length(a); i++) {
		let k = a[i];
		switch (k) {
		case '--once': cli.once = true; break;
		case '--dry-run': cli.dry_run = true; break;
		case '--verbose': cli.verbose = true; break;
		case '--sample-interval': i++; c.sample_interval = a[i]; break;
		case '--aggregate-interval': i++; c.aggregate_interval = a[i]; break;
		case '--retention-days': i++; c.retention_days = a[i]; break;
		case '--max-buffer-records': i++; c.max_buffer_records = a[i]; break;
		case '--fallback-flush-records': i++; c.fallback_flush_records = a[i]; break;
		case '--usb-fail-cooldown': i++; c.usb_fail_cooldown = a[i]; break;
		case '--io-timeout': i++; c.io_timeout = a[i]; break;
		case '--ping-count': i++; c.ping_count = a[i]; break;
		case '--ping-tm': i++; c.ping_tm = a[i] == null ? '' : a[i]; break;
		case '--ping-public': i++; c.ping_public = a[i] == null ? '' : a[i]; break;
		case '--usb-mountpoint': i++; c.usb_mountpoint = a[i]; break;
		case '--usb-data-dir': i++; c.usb_data_dir = a[i]; break;
		case '--fallback-data-dir': i++; c.fallback_data_dir = a[i]; break;
		case '--wifi-2g-iface': i++; c.wifi_2g_iface = a[i]; break;
		case '--wifi-5g-iface': i++; c.wifi_5g_iface = a[i]; break;
		case '--line-hist': i++; c.line_hist = a[i]; break;
		default:
			log(sprintf('unknown argument %s', k));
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
	} catch (e) {
		log('config read failed, using defaults');
	}
	parseCli(c);
	for (let k in [ 'sample_interval', 'aggregate_interval', 'retention_days', 'max_buffer_records', 'fallback_flush_records', 'usb_fail_cooldown', 'io_timeout', 'ping_count' ])
		c[k] = int(c[k]);
	if (c.sample_interval < 1) c.sample_interval = 1;
	if (c.aggregate_interval < c.sample_interval) c.aggregate_interval = c.sample_interval;
	if (c.retention_days < 1) c.retention_days = 1;
	if (c.max_buffer_records < 1) c.max_buffer_records = 1;
	if (c.fallback_flush_records < 1) c.fallback_flush_records = 1;
	if (c.fallback_flush_records > c.max_buffer_records) c.fallback_flush_records = c.max_buffer_records;
	if (c.usb_fail_cooldown < 30) c.usb_fail_cooldown = 30;
	if (c.io_timeout < 1) c.io_timeout = 1;
	if (c.ping_count < 1) c.ping_count = 1;
	if (c.ping_count > 5) c.ping_count = 5;
	if (!safePath(c.usb_data_dir)) c.usb_data_dir = DEFAULTS.usb_data_dir;
	if (!safePath(c.fallback_data_dir)) c.fallback_data_dir = DEFAULTS.fallback_data_dir;
	if (!safePath(c.usb_mountpoint)) c.usb_mountpoint = DEFAULTS.usb_mountpoint;
	if (!safePath(c.line_hist)) c.line_hist = DEFAULTS.line_hist;
	return c;
}

function readCpu() {
	let txt = readfile('/proc/stat') || '';
	let line = split(txt, '\n')[0] || '';
	let m = match(line, /^cpu\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)/);
	if (!m) return null;
	let vals = [];
	for (let i = 1; i <= 8; i++) push(vals, int(m[i]));
	let idle = vals[3] + vals[4];
	let total = 0;
	for (let v in vals) total += v;
	return { total: total, busy: total - idle };
}

function readLoad() {
	let m = match(readfile('/proc/loadavg') || '', /^([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)/);
	if (!m) return [ null, null, null ];
	return [ numOrNull(m[1]), numOrNull(m[2]), numOrNull(m[3]) ];
}

function readMemAvailable() {
	let m = match(readfile('/proc/meminfo') || '', /MemAvailable:\s+(\d+)\s+kB/);
	return m ? int(m[1]) : null;
}

function readUptime() {
	let t = readfile('/proc/uptime') || '';
	let p = split(trim(t), ' ');
	return p && length(p) > 0 ? int(+p[0]) : null;
}

function readNumFile(path) {
	let m = match(trim(readfile(path) || ''), /^-?[0-9]+$/);
	return m ? int(m[0]) : null;
}

function readIfSum(kind) {
	let total = null;
	for (let dev in [ 'pppoe-wan', 'br-lan' ]) {
		for (let dir in [ 'rx', 'tx' ]) {
			let v = readNumFile(sprintf('/sys/class/net/%s/statistics/%s_%s', dev, dir, kind));
			if (v != null) total = (total == null ? 0 : total) + v;
		}
	}
	return total;
}

function ubusInit() {
	try {
		ubusConn = connect();
	} catch (e) {
		ubusConn = null;
	}
}

function ubusCall(obj, method) {
	try {
		if (!ubusConn) ubusInit();
		if (!ubusConn) return null;
		return ubusConn.call(obj, method);
	} catch (e) {
		log(sprintf('ubus %s.%s failed', obj, method));
		try { ubusConn = null; } catch (e2) {}
		return null;
	}
}

function sampleRaw(state) {
	let now = time();
	let cpu = readCpu();
	if (cpu) {
		if (state.cpuPrev) {
			let dt = cpu.total - state.cpuPrev.total;
			let db = cpu.busy - state.cpuPrev.busy;
			if (dt > 0 && db >= 0) {
				let pct = round1(db * 100 / dt);
				state.cpuSum += pct;
				state.cpuN++;
				if (state.cpuMax == null || pct > state.cpuMax) state.cpuMax = pct;
			}
		}
		state.cpuPrev = cpu;
	}
	let load = readLoad();
	state.raw = {
		ts: now,
		load1: load[0],
		load5: load[1],
		load15: load[2],
		mem_available_kb: readMemAvailable(),
		uptime_s: readUptime(),
		conntrack_count: readNumFile('/proc/sys/net/netfilter/nf_conntrack_count'),
		conntrack_max: readNumFile('/proc/sys/net/netfilter/nf_conntrack_max'),
		if_errors_total: readIfSum('errors'),
		if_drops_total: readIfSum('dropped')
	};
	state.sampleCount++;
}

function trafficSummary() {
	let out = {
		wan_down_bps: null, wan_up_bps: null, traffic_source: null,
		wifi_clients_2g: null, wifi_clients_5g: null,
		wifi_down_bps_total: null, wifi_up_bps_total: null,
		cabled_clients: null, cabled_down_bps_total: null, cabled_up_bps_total: null
	};
	let t = ubusCall('alphawrt.traffic', 'now');
	if (t && type(t) == 'object') {
		if (type(t.wan) == 'array' && length(t.wan) >= 2) {
			out.wan_down_bps = numOrNull(t.wan[0]);
			out.wan_up_bps = numOrNull(t.wan[1]);
			if (out.wan_down_bps != null || out.wan_up_bps != null) out.traffic_source = 'now';
		}
		if (type(t.wifi) == 'array') {
			let c2 = 0, c5 = 0, wd = 0, wu = 0;
			for (let c in t.wifi) {
				if (c.band == '2g') c2++;
				else if (c.band == '5g') c5++;
				if (type(c.rate) == 'array' && length(c.rate) >= 2) {
					let d = numOrNull(c.rate[0]), u = numOrNull(c.rate[1]);
					if (d != null) wd += d;
					if (u != null) wu += u;
				}
			}
			out.wifi_clients_2g = c2;
			out.wifi_clients_5g = c5;
			out.wifi_down_bps_total = wd;
			out.wifi_up_bps_total = wu;
		}
		if (type(t.ports) == 'array') {
			let cc = 0, cd = 0, cu = 0;
			for (let p in t.ports) {
				if (type(p.macs) == 'array') cc += length(p.macs);
				if (type(p.rate) == 'array' && length(p.rate) >= 2) {
					let d = numOrNull(p.rate[0]), u = numOrNull(p.rate[1]);
					if (d != null) cd += d;
					if (u != null) cu += u;
				}
			}
			out.cabled_clients = cc;
			out.cabled_down_bps_total = cd;
			out.cabled_up_bps_total = cu;
		}
	}
	if (out.wan_down_bps == null && out.wan_up_bps == null) {
		let h = ubusCall('alphawrt.traffic', 'history');
		if (h && type(h.points) == 'array' && length(h.points) > 0) {
			let p = h.points[length(h.points) - 1];
			if (type(p) == 'array' && length(p) >= 3 && (time() - int(p[0])) <= 180) {
				out.wan_down_bps = numOrNull(p[1]);
				out.wan_up_bps = numOrNull(p[2]);
				if (out.wan_down_bps != null || out.wan_up_bps != null) out.traffic_source = 'history';
			}
		}
	}
	return out;
}

function wifiAwSummary() {
	let out = { wifi_bands_configured: null, wifi_bands_enabled: null, wifi_guest_enabled: null };
	let w = ubusCall('alphawrt.wifi', 'status');
	if (w && type(w) == 'object' && type(w.bands) == 'array') {
		out.wifi_bands_configured = length(w.bands);
		let en = 0;
		for (let b in w.bands) {
			if (b.enabled === true || b.enabled === 1 || b.enabled === '1') en++;
		}
		out.wifi_bands_enabled = en;
	}
	if (w && type(w) == 'object' && w.guest && type(w.guest) == 'object' && w.guest.enabled != null) {
		let g = w.guest.enabled;
		out.wifi_guest_enabled = (g === true || g === 1 || g === '1');
	}
	return out;
}

function readIw(iface, action) {
	if (!iface || !match(iface, /^[A-Za-z0-9_.-]+$/)) return '';
	let p = popen(sprintf('/usr/bin/timeout %d /usr/sbin/iw dev %s %s 2>/dev/null', cfg.io_timeout, iface, action));
	if (!p) return '';
	let out = p.read('all');
	p.close();
	return out || '';
}

function surveyMetrics(iface) {
	let out = { busy_pct: null, noise_dbm: null };
	let txt = readIw(iface, 'survey dump');
	let blocks = split(txt, 'Survey data from');
	for (let b in blocks) {
		if (!match(b, /\[in use\]/)) continue;
		let nm = match(b, /noise:\s*(-?\d+)/);
		let am = match(b, /channel active time:\s*(\d+)/);
		let bm = match(b, /channel busy time:\s*(\d+)/);
		if (am && bm) {
			let active = int(am[1]), busy = int(bm[1]);
			out.busy_pct = active > 0 ? round1(busy * 100 / active) : null;
		}
		if (nm) out.noise_dbm = int(nm[1]);
		break;
	}
	return out;
}

function stationMetrics(iface) {
	let out = { count: 0, signal_dbm: null, retries: 0, failed: 0, rx_bytes: 0, tx_bytes: 0 };
	let txt = readIw(iface, 'station dump');
	let lines = split(txt, '\n');
	let sigSum = 0, sigN = 0;
	for (let line in lines) {
		if (match(line, /^Station /)) { out.count++; continue; }
		let m;
		if ((m = match(line, /^[ \t]*signal:\s*(-?\d+)/))) { sigSum += int(m[1]); sigN++; }
		if ((m = match(line, /^[ \t]*tx retries:\s*(\d+)/))) out.retries += int(m[1]);
		if ((m = match(line, /^[ \t]*tx failed:\s*(\d+)/))) out.failed += int(m[1]);
		if ((m = match(line, /^[ \t]*rx bytes:\s*(\d+)/))) out.rx_bytes += int(m[1]);
		if ((m = match(line, /^[ \t]*tx bytes:\s*(\d+)/))) out.tx_bytes += int(m[1]);
	}
	out.signal_dbm = sigN > 0 ? int(sigSum / sigN) : null;
	return out;
}

function wifiDelta(state, key, cur) {
	let prev = state.wifiPrev[key];
	let out = { retries_delta: null, failed_delta: null, rx_bytes_delta: null, tx_bytes_delta: null };
	if (prev) {
		if (cur.retries >= prev.retries) out.retries_delta = cur.retries - prev.retries;
		if (cur.failed >= prev.failed) out.failed_delta = cur.failed - prev.failed;
		if (cur.rx_bytes >= prev.rx_bytes) out.rx_bytes_delta = cur.rx_bytes - prev.rx_bytes;
		if (cur.tx_bytes >= prev.tx_bytes) out.tx_bytes_delta = cur.tx_bytes - prev.tx_bytes;
	}
	state.wifiPrev[key] = cur;
	return out;
}

function pingMetrics(target, count) {
	let out = { avg_ms: null, min_ms: null, max_ms: null, loss_pct: null };
	if (!target || !match(target, /^[A-Za-z0-9_.:-]+$/)) return out;
	let p = popen(sprintf('/usr/bin/timeout %d /bin/ping -c %d -W 1 -q %s 2>/dev/null', cfg.io_timeout, count, target));
	if (!p) return out;
	let txt = p.read('all');
	p.close();
	let m = match(txt, /([0-9]+)% packet loss/);
	if (m) out.loss_pct = int(m[1]);
	m = match(txt, /round-trip min\/avg\/max = ([0-9.]+)\/([0-9.]+)\/([0-9.]+) ms/);
	if (m) {
		out.min_ms = numOrNull(m[1]);
		out.avg_ms = numOrNull(m[2]);
		out.max_ms = numOrNull(m[3]);
	}
	return out;
}

function lineHistMetrics() {
	let out = { line_state: null, line_ping_ms: null, line_loss_pct: null };
	try {
		let txt = readfile(cfg.line_hist) || '';
		let lines = split(trim(txt), '\n');
		if (length(lines) < 1) return out;
		let last = lines[length(lines) - 1];
		let p = split(trim(last), ' ');
		if (length(p) >= 16) {
			out.line_state = numOrNull(p[1]);
			out.line_ping_ms = numOrNull(p[14]);
			out.line_loss_pct = numOrNull(p[15]);
		}
	} catch (e) {}
	return out;
}

function collectExtras(state) {
	let r = {};
	let traffic = trafficSummary();
	for (let k in traffic) r[k] = traffic[k];
	let wifi = wifiAwSummary();
	for (let k in wifi) r[k] = wifi[k];
	let s2 = surveyMetrics(cfg.wifi_2g_iface);
	let s5 = surveyMetrics(cfg.wifi_5g_iface);
	let t2 = stationMetrics(cfg.wifi_2g_iface);
	let t5 = stationMetrics(cfg.wifi_5g_iface);
	let d2 = wifiDelta(state, '2g', t2);
	let d5 = wifiDelta(state, '5g', t5);
	r.wifi_2g_busy_pct = s2.busy_pct;
	r.wifi_2g_noise_dbm = s2.noise_dbm;
	r.wifi_2g_clients = t2.count;
	r.wifi_2g_avg_signal_dbm = t2.signal_dbm;
	r.wifi_2g_tx_retries_delta = d2.retries_delta;
	r.wifi_2g_tx_failed_delta = d2.failed_delta;
	r.wifi_2g_rx_bytes_delta = d2.rx_bytes_delta;
	r.wifi_2g_tx_bytes_delta = d2.tx_bytes_delta;
	r.wifi_5g_busy_pct = s5.busy_pct;
	r.wifi_5g_noise_dbm = s5.noise_dbm;
	r.wifi_5g_clients = t5.count;
	r.wifi_5g_avg_signal_dbm = t5.signal_dbm;
	r.wifi_5g_tx_retries_delta = d5.retries_delta;
	r.wifi_5g_tx_failed_delta = d5.failed_delta;
	r.wifi_5g_rx_bytes_delta = d5.rx_bytes_delta;
	r.wifi_5g_tx_bytes_delta = d5.tx_bytes_delta;
	let ptm = pingMetrics(cfg.ping_tm, cfg.ping_count);
	r.ping_tm_avg_ms = ptm.avg_ms;
	r.ping_tm_min_ms = ptm.min_ms;
	r.ping_tm_max_ms = ptm.max_ms;
	r.ping_tm_loss_pct = ptm.loss_pct;
	let ppub = pingMetrics(cfg.ping_public, cfg.ping_count);
	r.ping_public_avg_ms = ppub.avg_ms;
	r.ping_public_min_ms = ppub.min_ms;
	r.ping_public_max_ms = ppub.max_ms;
	r.ping_public_loss_pct = ppub.loss_pct;
	let line = lineHistMetrics();
	for (let k in line) r[k] = line[k];
	return r;
}

function isUsbMounted() {
	if (!safePath(cfg.usb_mountpoint)) return false;
	let mounts = readfile('/proc/mounts') || '';
	return index(mounts, ' ' + cfg.usb_mountpoint + ' ') >= 0;
}

function appendToDir(dir, day, data) {
	let path = sprintf('%s/telemetry-%s.jsonl', dir, day);
	if (!safePath(path) || !safePath(TMP_FILE)) return false;
	try {
		writefile(TMP_FILE, data);
	} catch (e) {
		return false;
	}
	let cmd = sprintf('/usr/bin/timeout %d sh -c \'cat %s >> %s\'', cfg.io_timeout, TMP_FILE, path);
	let p = null;
	try {
		p = popen(cmd);
	} catch (e) {
		return false;
	}
	if (!p) return false;
	let rc = -1;
	try { rc = p.close(); } catch (e) {}
	return rc == 0;
}

function bufferRecord(day, line) {
	push(buffer, { day: day, line: line });
	while (length(buffer) > cfg.max_buffer_records) {
		let nb = [];
		for (let i = 1; i < length(buffer); i++) push(nb, buffer[i]);
		buffer = nb;
		dropped++;
	}
}

function flushBuffer(dir) {
	if (!length(buffer)) return true;
	let groups = {};
	let days = [];
	for (let rec in buffer) {
		let d = rec.day;
		if (groups[d] == null) { groups[d] = ''; push(days, d); }
		groups[d] += rec.line;
	}
	let allOk = true;
	for (let d in days) {
		if (!appendToDir(dir, d, groups[d])) { allOk = false; break; }
	}
	if (allOk) buffer = [];
	return allOk;
}

function cleanupDir(dir, checkMount) {
	if (!safePath(dir)) return;
	if (checkMount && !isUsbMounted()) return;
	let cmd = sprintf('/usr/bin/timeout %d find %s -maxdepth 1 -type f -name \'telemetry-*.jsonl\' -mtime +%d -exec rm -f {} \\; 2>/dev/null', cfg.io_timeout, dir, cfg.retention_days);
	let p = null;
	try { p = popen(cmd); } catch (e) { return; }
	if (p) p.close();
}

function cleanupAll() {
	cleanupDir(cfg.usb_data_dir, true);
	cleanupDir(cfg.fallback_data_dir, false);
	lastCleanupDay = dayString(time());
}

function initStorage() {
	if (safePath(cfg.fallback_data_dir)) {
		try { mkdir(cfg.fallback_data_dir); } catch (e) {}
	}
	cleanupAll();
}

function storeRecord(ts, line) {
	let day = dayString(ts);
	let now = time();
	let mounted = isUsbMounted();
	let stored = false;
	if (mounted && now >= usbFailUntil) {
		bufferRecord(day, line);
		if (flushBuffer(cfg.usb_data_dir)) {
			usbFailUntil = 0;
			lastUsbOk = true;
			stored = true;
		} else {
			usbFailUntil = now + cfg.usb_fail_cooldown;
			lastUsbOk = false;
			log('USB write failed or timed out; using RAM buffer');
		}
	} else {
		bufferRecord(day, line);
		lastUsbOk = false;
	}
	if (!stored && length(buffer) >= cfg.fallback_flush_records) {
		if (flushBuffer(cfg.fallback_data_dir)) {
			log('flushed buffered telemetry to overlay fallback');
		} else {
			log('fallback write failed; keeping RAM buffer');
		}
	}
}

function emitRecord(state) {
	let now = time();
	let raw = state.raw || {};
	let rec = {
		ts: now,
		local_time: localTimeString(now),
		mode: 'observe',
		uptime_s: raw.uptime_s,
		load1: raw.load1,
		load5: raw.load5,
		load15: raw.load15,
		cpu_busy_pct_avg: state.cpuN > 0 ? round1(state.cpuSum / state.cpuN) : null,
		cpu_busy_pct_max: state.cpuN > 0 ? state.cpuMax : null,
		cpu_samples: state.cpuN,
		mem_available_kb: raw.mem_available_kb,
		conntrack_count: raw.conntrack_count,
		conntrack_max: raw.conntrack_max,
		if_errors_total: raw.if_errors_total,
		if_drops_total: raw.if_drops_total
	};
	let extras = collectExtras(state);
	for (let k in extras) rec[k] = extras[k];
	rec.sample_count = state.sampleCount;
	rec.buffered_records = length(buffer);
	rec.dropped_records = dropped;
	rec.usb_ok = lastUsbOk;
	let line = sprintf('%J', rec) + '\n';
	if (cli.dry_run) {
		print(line);
		return;
	}
	if (cli.verbose) print(line);
	storeRecord(now, line);
}

function resetWindow(state) {
	state.cpuSum = 0;
	state.cpuN = 0;
	state.cpuMax = null;
	state.sampleCount = 0;
}

function startLoop() {
	initStorage();
	let state = {
		cpuPrev: null, cpuSum: 0, cpuN: 0, cpuMax: null, sampleCount: 0,
		raw: null, wifiPrev: {}
	};
	sampleRaw(state);
	let nextAgg = time() + cfg.aggregate_interval;
	let lastDay = dayString(time());
	uloop_init();
	uloop_interval(cfg.sample_interval * 1000, () => {
		try {
			sampleRaw(state);
			let now = time();
			if (now >= nextAgg) {
				emitRecord(state);
				resetWindow(state);
				nextAgg += cfg.aggregate_interval;
				if (nextAgg <= now) nextAgg = now + cfg.aggregate_interval;
				let d = dayString(now);
				if (d != lastDay) { lastDay = d; cleanupAll(); }
			}
		} catch (e) {
			log(sprintf('loop error: %s', e));
		}
	});
	uloop_run();
}

function runOnce() {
	initStorage();
	let state = {
		cpuPrev: null, cpuSum: 0, cpuN: 0, cpuMax: null, sampleCount: 0,
		raw: null, wifiPrev: {}
	};
	sampleRaw(state);
	let p = popen('/bin/sleep 1');
	if (p) p.close();
	sampleRaw(state);
	emitRecord(state);
}

function main() {
	cfg = readConfig();
	if (cfg.mode != 'observe') {
		log(sprintf('unsupported mode %s; Phase 1 only supports observe', cfg.mode));
		return;
	}
	if (cli.verbose || cli.once || cli.dry_run) log(sprintf('starting mode=observe interval=%ds aggregate=%ds', cfg.sample_interval, cfg.aggregate_interval));
	ubusInit();
	if (cli.once) {
		runOnce();
		return;
	}
	startLoop();
}

main();

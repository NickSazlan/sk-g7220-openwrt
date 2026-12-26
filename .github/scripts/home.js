// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Razman Zaidi
/*
 * Home: status first. One status block (the verdict), at most one notice
 * under it, three tiles (Internet, Wi-Fi, Devices) and a line of small
 * links. CPU, memory and box details live on System, fibre detail on Fibre.
 * Read-only; refreshed every 5 s.
 */
import { h, icon, badge, alert, rows, card, fmtTime, portName, MODES, toggle, modal, toast } from '../lib/ui.js';
import { call, maybe, uci, list, noPassword } from '../lib/rpc.js';
import { update } from '../lib/update.js';
import { save } from '../lib/apply.js';
import line from '../lib/line.js';
import { trafficChart, mbps } from '../lib/chart.js';
import { usage } from '../lib/stats.js';

const SETUP = '#/setup';
const setupLink = () => h('a', { href: SETUP, class: 'btn btn-sm btn-warning' }, 'Open Quick Setup');

/* combo mode's IPTV port: br-iptv = lan4 + pon0.<vlan> (Quick Setup) */
function iptv() {
	const br = uci.sections('network', 'device').find(d => d.name == 'br-iptv');
	const ports = list(br?.ports), pon = ports.find(p => /^pon\d\.\d+$/.test(p));
	return br && pon ? [ ports.find(p => /^lan\d$/.test(p)), pon.split('.')[1] ] : null;
}

const fmtDbm = nw => { const d = line.dbm(nw); return d == null ? 'No light' : `${d < 0 ? '−' : '+'}${Math.abs(d).toFixed(1)} dBm`; };


/* Home v3: scoped dashboard styling (uses the existing DaisyUI theme variables, no external assets) */
const HOME_CSS = `
.aw-space { position:fixed; inset:0; z-index:0; pointer-events:none; background:linear-gradient(180deg,#eef4ff 0%,#f7f2ff 42%,#f2f8ff 100%); }
main > .aw-space ~ * { position:relative; z-index:1; }
.aw-kicker { font-size:.64rem; letter-spacing:.14em; text-transform:uppercase; opacity:1; font-weight:600; margin-bottom:.15rem; color:#3b82f6; }
.aw-header-title { color:#0f2557 !important; text-shadow:none; }
.aw-widget-btn { color:#1d4ed8 !important; border:1px solid #bfdbfe !important; background:rgba(255,255,255,.88) !important; border-radius:999px !important; backdrop-filter:blur(8px); }
.aw-widget-btn:hover { background:#eff6ff !important; }
.aw-muted { opacity:1; color:#64748b; }
.aw-hero { position:relative; border:1px solid #bcd7ff; border-radius:1.55rem; overflow:hidden; background:linear-gradient(140deg,#dceeff 0%,#ebf6ff 45%,#c9e8ff 100%); box-shadow:0 18px 38px -24px rgba(37,99,235,.45); color:#0b2a66; }
.aw-hero-art { position:absolute; right:0; bottom:0; width:55%; height:100%; pointer-events:none; display:block; }
.aw-hero-content { position:relative; z-index:1; padding:1.05rem 1rem .85rem; max-width:67%; display:flex; flex-direction:column; gap:.35rem; }
@media (min-width:640px) { .aw-hero-content { padding:1.35rem 1.4rem 1rem; max-width:62%; } }
.aw-hero-eyebrow { font-size:.64rem; font-weight:700; letter-spacing:.06em; text-transform:uppercase; color:#2563eb; }
.aw-hero-title { font-size:clamp(1.25rem, 5.4vw, 1.8rem); line-height:1.13; font-weight:800; letter-spacing:-.025em; color:#0b2a66; }
.aw-hero-text { font-size:.8rem; line-height:1.35; color:#1e3a8a; opacity:.8; }
.aw-hero-strip { position:relative; z-index:1; display:flex; flex-wrap:wrap; gap:.35rem .45rem; padding:.55rem .75rem .65rem; background:rgba(255,255,255,.58); border-top:1px solid rgba(191,219,254,.85); backdrop-filter:blur(6px); }
.aw-pill { display:inline-flex; align-items:center; gap:.3rem; padding:.2rem .5rem; border-radius:999px; background:rgba(255,255,255,.82); border:1px solid rgba(191,219,254,.9); font-size:.66rem; font-weight:600; color:#1e3a8a; white-space:nowrap; }
.aw-pill b { font-weight:700; color:#0f2557; }
.aw-dot { width:.45rem; height:.45rem; border-radius:999px; display:inline-block; flex:none; }
.aw-dot-ok { background:#22c55e; color:#22c55e; }
.aw-dot-bad { background:#ef4444; color:#ef4444; }
.aw-dot-warn { background:#f59e0b; color:#f59e0b; }
.aw-dot-off { background:#94a3b8; color:#94a3b8; opacity:.6; }
.aw-cards { display:grid; grid-template-columns:repeat(6,minmax(0,1fr)); gap:.65rem; align-items:stretch; }
.aw-half { grid-column:span 3; }
.aw-third { grid-column:span 2; }
.aw-full { grid-column:span 6; }
.aw-cards > .card { grid-column:1 / -1; }
.aw-card { background:rgba(255,255,255,.94); border:1px solid #e2e8f0; border-radius:1.2rem; box-shadow:0 12px 28px -20px rgba(37,99,235,.4); display:flex; flex-direction:column; min-width:0; overflow:hidden; color:#0f2557; }
.aw-card a { color:#2563eb !important; }
.aw-card .text-primary { color:#2563eb !important; }
.aw-card .text-error { color:#dc2626 !important; }
.aw-card h2 { color:#0f2557; }
.aw-card-pad { padding:1rem; }
.aw-card-head { display:flex; align-items:center; gap:.5rem; padding:.7rem .7rem .1rem; }
.aw-icon-tile { width:2rem; height:2rem; border-radius:.7rem; display:grid; place-items:center; flex:none; color:#2563eb; background:#dbeafe; }
.aw-card-title { flex:1; font-size:.84rem; font-weight:700; letter-spacing:-.01em; color:#0f2557; }
.aw-card-body { padding:.35rem .7rem .65rem; flex:1; display:flex; flex-direction:column; gap:.4rem; }
.aw-card-foot { padding:0 .7rem .65rem; display:flex; justify-content:flex-end; margin-top:auto; }
.aw-card-foot a { font-size:.74rem !important; font-weight:600; }
.aw-card .progress { height:.42rem; border-radius:999px; background:#e2e8f0; }
.aw-card .progress-primary { color:#2563eb; }
.aw-tile-grid { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:.4rem; }
.aw-tile { background:rgba(255,255,255,.7); border-radius:.75rem; padding:.45rem .5rem; display:flex; flex-direction:column; gap:.1rem; min-width:0; }
.aw-tile-value { font-size:.88rem; font-weight:750; white-space:nowrap; color:#0f2557; }
.aw-metric-label { font-size:.58rem; text-transform:uppercase; letter-spacing:.06em; color:#64748b; font-weight:600; }
.aw-metric-row { display:flex; align-items:baseline; gap:.4rem; }
.aw-metric-big { font-size:1.55rem; line-height:1.05; font-weight:800; letter-spacing:-.03em; color:#0f2557; white-space:nowrap; }
.aw-stack { display:flex; flex-direction:column; gap:.35rem; }
.aw-card .aw-service-sub { color:#64748b; font-size:.66rem; }
.aw-meter { display:flex; flex-direction:column; gap:.18rem; }
.aw-meter-head { display:flex; justify-content:space-between; gap:.5rem; font-size:.7rem; color:#334155; }
.aw-meter-track { height:.42rem; border-radius:999px; background:#e2e8f0; overflow:hidden; }
.aw-meter-fill { height:100%; border-radius:999px; background:linear-gradient(90deg,#22c55e,#16a34a); }
.aw-chip-row { display:flex; flex-wrap:wrap; gap:.3rem; }
.aw-chip { display:inline-flex; align-items:center; gap:.28rem; padding:.2rem .45rem; border-radius:999px; background:#f1f5f9; font-size:.66rem; font-weight:500; white-space:nowrap; color:#334155; }
.aw-chip-on { background:#ecfdf5; color:#047857; }
.aw-band-list { display:flex; flex-direction:column; gap:.3rem; }
.aw-band-row { display:flex; align-items:center; gap:.45rem; padding:.35rem .45rem; border-radius:.65rem; background:rgba(255,255,255,.6); }
.aw-band-name { font-weight:600; font-size:.78rem; color:#0f2557; }
.aw-band-count { display:flex; align-items:baseline; gap:.2rem; white-space:nowrap; }
.aw-band-count strong { font-size:.95rem; color:#0f2557; }
.aw-device-list { display:flex; flex-direction:column; gap:.1rem; }
.aw-device-row { display:flex; align-items:center; gap:.4rem; padding:.3rem 0; border-top:1px solid #e2e8f0; font-size:.76rem; }
.aw-device-row:first-child { border-top:0; }
.aw-links { display:flex; flex-wrap:wrap; gap:.35rem .45rem; padding:.1rem .15rem 0; font-size:.74rem; }
.aw-links a { display:inline-flex; align-items:center; gap:.25rem; padding:.2rem .5rem; border-radius:999px; background:rgba(255,255,255,.85); color:#334155; border:1px solid #dbeafe; text-decoration:none; }
.aw-refresh-row { display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:.5rem; padding:.55rem .65rem; margin-bottom:.55rem; border:1px solid #dbeafe; border-radius:.9rem; background:#f8fbff; }
.aw-refresh-label { font-size:.7rem; color:#64748b; margin-top:.1rem; }
.aw-refresh-btns { display:flex; gap:.25rem; }
.aw-refresh-btns .btn { min-width:2.1rem; }
.aw-widget-list { display:flex; flex-direction:column; gap:0; max-height:48vh; overflow-y:auto; padding-right:.15rem; }
.aw-widget-row { display:flex; align-items:flex-start; justify-content:space-between; gap:.5rem; padding:.35rem 0; border-bottom:1px solid #e2e8f0; }
.aw-widget-row:last-child { border-bottom:0; }
.aw-widget-main { flex:1; min-width:0; }
.aw-widget-move { display:flex; flex-direction:column; gap:.15rem; flex:none; }
.aw-widget-move .btn { width:1.7rem; height:1.7rem; min-height:0; padding:0; }
.aw-up { transform:rotate(-90deg); }
.aw-down { transform:rotate(90deg); }
.aw-kv { display:flex; justify-content:space-between; align-items:baseline; gap:.5rem; font-size:.72rem; padding:.12rem 0; color:#0f2557; }
.aw-kv span:first-child { color:#64748b; flex:none; }
.aw-kv span:last-child { font-weight:600; text-align:right; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
.aw-cpu-row { display:flex; align-items:center; justify-content:space-between; gap:.4rem; }
.aw-spark { width:5.2rem; height:2.5rem; overflow:visible; flex:none; }
.aw-bars { display:flex; align-items:flex-end; gap:.16rem; height:2.2rem; flex:none; width:4.4rem; }
.aw-bars span { flex:1; border-radius:.2rem .2rem 0 0; background:linear-gradient(180deg,#c084fc,#7c3aed); min-height:12%; }
.aw-pihole-bars { width:100%; height:2rem; align-items:flex-end; display:flex; gap:.16rem; }
.aw-pihole-bars span { flex:1; border-radius:.2rem .2rem 0 0; background:linear-gradient(180deg,#60a5fa,#2563eb); min-height:10%; }
.aw-gauges { display:flex; justify-content:space-around; align-items:center; gap:.5rem; padding:.1rem 0 .25rem; }
.aw-speed-side { display:flex; flex-direction:column; align-items:center; gap:.08rem; flex:1; min-width:0; }
.aw-speed-val { font-size:1.85rem; line-height:1; font-weight:800; letter-spacing:-.03em; color:#0f2557; }
.aw-speed-unit { font-size:.68rem; color:#64748b; }
.aw-speed-label { font-size:.74rem; font-weight:700; margin-top:.15rem; }
.aw-speed-down .aw-speed-label { color:#2563eb; }
.aw-speed-up .aw-speed-label { color:#ea580c; }
.aw-go { width:4.9rem; height:4.9rem; border:0; padding:0; cursor:pointer; font-family:inherit; border-radius:50%; background:linear-gradient(135deg,#2563eb,#1d9bf0); color:#fff !important; display:grid; place-items:center; font-weight:800; font-size:1.05rem; letter-spacing:.04em; text-decoration:none; box-shadow:0 0 0 8px rgba(59,130,246,.16), 0 12px 24px -10px rgba(37,99,235,.8); flex:none; }
.aw-go:hover { filter:brightness(1.06); }
.aw-card dl { margin:0; }
.aw-cpu { background:linear-gradient(135deg,#f3f8ff,#dbeafe); border-color:#bfdbfe; }
.aw-mem { background:linear-gradient(135deg,#f4fdf6,#dcfce7); border-color:#bbf7d0; }
.aw-wifi { background:linear-gradient(135deg,#fcf7ff,#f3e8ff); border-color:#e9d5ff; }
.aw-dev { background:linear-gradient(135deg,#fff9f2,#ffedd5); border-color:#fed7aa; }
.aw-speed { background:linear-gradient(135deg,#eef4ff 0%,#f4efff 55%,#fff3df 100%); border-color:#dbeafe; }
.aw-fibre { background:linear-gradient(135deg,#f2fdf5,#dcfce7); border-color:#bbf7d0; }
.aw-storage { background:linear-gradient(135deg,#f3f8ff,#e0f2fe); border-color:#bae6fd; }
.aw-network { background:linear-gradient(135deg,#f5f7ff,#e0e7ff); border-color:#c7d2fe; }
.aw-pihole { background:linear-gradient(135deg,#f7fbff,#e0f2fe); border-color:#bae6fd; }
.aw-cpu .aw-icon-tile { color:#2563eb; background:#bfdbfe; }
.aw-mem .aw-icon-tile { color:#16a34a; background:#bbf7d0; }
.aw-wifi .aw-icon-tile { color:#7c3aed; background:#e9d5ff; }
.aw-dev .aw-icon-tile { color:#ea580c; background:#fed7aa; }
.aw-fibre .aw-icon-tile { color:#16a34a; background:#bbf7d0; }
.aw-storage .aw-icon-tile { color:#0284c7; background:#bae6fd; }
.aw-network .aw-icon-tile { color:#4f46e5; background:#c7d2fe; }
.aw-pihole .aw-icon-tile { color:#2563eb; background:#bfdbfe; }
.aw-speed .aw-icon-tile { color:#f97316; background:#ffedd5; }
.aw-third .aw-card-head { padding:.55rem .55rem .05rem; gap:.35rem; }
.aw-third .aw-card-title { font-size:.72rem; }
.aw-third .aw-icon-tile { width:1.65rem; height:1.65rem; border-radius:.55rem; }
.aw-third .aw-card-body { padding:.25rem .55rem .55rem; gap:.15rem; }
.aw-third .aw-service-sub { font-size:.58rem; }
.aw-compact-val { font-size:.78rem; font-weight:750; color:#0f2557; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; line-height:1.25; }
.aw-half .aw-card-body { padding:.3rem .65rem .6rem; }
.aw-card[role="link"] { cursor:pointer; transition:transform .12s ease, box-shadow .12s ease; }
.aw-card[role="link"]:hover { transform:translateY(-1px); box-shadow:0 16px 30px -20px rgba(37,99,235,.55); }
.aw-card[role="link"]:active { transform:scale(.99); }
.aw-card[role="link"]:focus-visible { outline:2px solid #3b82f6; outline-offset:2px; }
`;

function awCard(ic, title, status, body, link, extraClass = '', href = null) {
	const target = href || (link && link[1]);
	const attrs = { class: `aw-card ${extraClass}`.trim() };
	if (target) {
		attrs.role = 'link';
		attrs.tabindex = '0';
		attrs['aria-label'] = `${title} details`;
		attrs.onclick = e => { if (e.target.closest?.('a,button,input,select,textarea,label')) return; location.hash = target; };
		attrs.onkeydown = e => { if (e.key == 'Enter' || e.key == ' ') { e.preventDefault(); location.hash = target; } };
	}
	return h('section', attrs,
		h('div', { class: 'aw-card-head' },
			h('span', { class: 'aw-icon-tile' }, icon(ic, 'size-5')),
			h('h2', { class: 'aw-card-title' }, title),
			status),
		h('div', { class: 'aw-card-body' }, body),
		link && h('div', { class: 'aw-card-foot' },
			h('a', { href: link[1], class: 'link link-hover text-primary text-sm font-medium inline-flex items-center gap-1' }, link[0], icon('chevron', 'size-4'))));
}

const WIDGETS = [
	[ 'box', 'CPU & Memory', 'CPU usage, memory use, load and SoC temperature' ],
	[ 'wifi', 'Wi-Fi', 'Bands, clients, channel and width' ],
	[ 'devices', 'Connected', 'Connected device count and names' ],
	[ 'speed', 'Speed test', 'Last or running Speedtest.net result' ],
	[ 'network', 'Network details', 'WAN IPv4/IPv6, ISP and uptime' ],
	[ 'storage', 'Storage', 'Overlay flash, RAM tmpfs and swap' ],
	[ 'fibre', 'Fibre / Network status', 'GPON link, Rx/Tx, optics and Internet' ],
	[ 'pihole', 'Pi-hole', 'Blocking status, 24 h queries and blocked stats' ],
	[ 'firmware', 'Firmware', 'AlphaWRT version, kernel, boot bank and updates' ],
	[ 'vpn', 'VPN', 'WireGuard and Tailscale status' ],
	[ 'homelab', 'Services', 'Home lab services, SSH and NTP' ],
	[ 'mesh', 'Mesh', 'Mesh state, role and clients' ],
	[ 'cwmp', 'ISP / TR-069', 'Read-only ISP management client' ],
	[ 'security', 'Security', 'SYN proxy and hotspot guard' ]
];

function awKv(label, value) {
	return h('div', { class: 'aw-kv' }, h('span', {}, label), h('span', {}, value ?? '—'));
}

function awSpark(points, color = '#2563eb') {
	const vals = (points && points.length ? points : [ 0, 0 ]).map(v => Math.max(0, Math.min(100, Number(v) || 0)));
	const w = 110, h = 44, max = Math.max(10, ...vals) * 1.15;
	const coords = vals.map((v, i) => [ (i / Math.max(1, vals.length - 1)) * w, h - (v / max) * (h - 4) - 2 ]);
	const d = coords.map(([ x, y ], i) => `${i ? 'L' : 'M'}${x.toFixed(1)} ${y.toFixed(1)}`).join(' ');
	const last = coords[coords.length - 1];
	const t = document.createElement('template');
	t.innerHTML = `<svg class="aw-spark" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none" aria-hidden="true"><path d="${d}" fill="none" stroke="${color}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/><circle cx="${last[0].toFixed(1)}" cy="${last[1].toFixed(1)}" r="3" fill="${color}"/></svg>`;
	return t.content.firstElementChild;
}

function awBars(values, cls = 'aw-bars') {
	const vals = (values && values.length ? values : [ 30, 50, 70, 85, 100 ]).map(v => Math.max(0, Number(v) || 0));
	const max = Math.max(1, ...vals);
	return h('div', { class: cls }, vals.map(v => h('span', { style: `height:${Math.max(12, Math.round(v / max * 100))}%` })));
}


function awHeroArt() {
	const t = document.createElement('template');
	t.innerHTML = `<svg class="aw-hero-art" viewBox="0 0 220 150" preserveAspectRatio="xMidYMax slice" aria-hidden="true">
		<circle cx="184" cy="26" r="18" fill="#fef3c7" opacity=".9"/>
		<path d="M0 116 Q45 86 95 108 T220 98 L220 150 L0 150 Z" fill="#86efac"/>
		<path d="M0 132 Q60 112 120 126 T220 120 L220 150 L0 150 Z" fill="#4ade80"/>
		<rect x="112" y="70" width="84" height="58" rx="3" fill="#fff7ed" stroke="#dbeafe"/>
		<path d="M103 73 L154 34 L205 73 Z" fill="#3b4a8a"/>
		<rect x="126" y="86" width="18" height="18" rx="2" fill="#fde68a" stroke="#f59e0b"/>
		<rect x="162" y="86" width="18" height="18" rx="2" fill="#fde68a" stroke="#f59e0b"/>
		<rect x="146" y="106" width="16" height="22" rx="2" fill="#c2410c"/>
		<rect x="80" y="96" width="10" height="32" fill="#92400e"/>
		<circle cx="85" cy="84" r="20" fill="#22c55e"/>
		<circle cx="66" cy="96" r="13" fill="#16a34a"/>
		<circle cx="188" cy="94" r="16" fill="#16a34a"/>
		<path d="M20 148 Q70 132 120 142 T220 136 L220 150 L20 150 Z" fill="#22c55e" opacity=".7"/>
	</svg>`;
	return t.content.firstElementChild;
}

export default {
	title: 'Home',

	/*
	 * 34-alphawrt-lanclash moved the LAN because the internet router upstream
	 * (Starlink, a mobile router) uses the same addresses. Shown until dismissed.
	 */
	lanMoved() {
		const m = uci.get('alphawrt', 'lanmove', 'new');
		if (!m || this.lanSeen == m) return '';
		const old = uci.get('alphawrt', 'lanmove', 'old'), wan = uci.get('alphawrt', 'lanmove', 'wan');
		const ok = h('button', { class: 'btn btn-sm', onclick: async () => {
			if (await save([ [ 'remove', 'alphawrt', 'lanmove' ] ], { rollback: false, what: 'Saving' }).catch(() => false)) { this.lanSeen = m; ok.closest('[role]')?.remove(); }
		} }, 'OK');
		return alert('warn', `This box moved to ${m}`,
			`Your internet router uses ${old.replace(/\.\d+$/, '.x')} too (it gave this box ${wan}). Devices pick up new addresses by themselves.`, ok);
	},

	/* skipping Quick Setup leaves the box open to anyone near it */
	unsafe(open, wifi) {
		const go = (href, label) => h('a', { href, class: 'btn btn-sm btn-warning' }, label);
		if (open)
			return alert('warn', 'This box has no password', 'Anyone on your network can change its settings.', go('#/system', 'Set a password'));
		return wifi.some(w => w.key == '12345678' && w.disabled != '1')
			? alert('warn', 'Your Wi-Fi still has its first password', '12345678 is the same on every new box, so anyone nearby can join.', go('#/wifi', 'Change it')) : '';
	},

	async render(main) {
		const [ presets, board, open ] = await Promise.all([
			maybe('alphawrt', 'presets').then(r => r.presets || []),
			maybe('system', 'board'),
			noPassword(),
			uci.load('alphawrt', 'network', 'wireless', 'dhcp', 'dnsproxy')
		]);
		const isp = presets.find(p => p.id == uci.get('alphawrt', 'setup', 'isp'));
		let rx = null, fresh = null;
		update(board.release?.version).then(r => { fresh = r; });

		const savedOrder = String(uci.get('alphawrt', 'home', 'order') || '').split(/\s+/).filter(Boolean);
		const order = [ ...savedOrder.filter(k => WIDGETS.some(w => w[0] == k)), ...WIDGETS.map(w => w[0]).filter(k => !savedOrder.includes(k)) ];
		const prefs = Object.fromEntries(WIDGETS.map(([ k ]) => [ k, uci.get('alphawrt', 'home', k) != '0' ]));
		let cpuPrev = null, cpuPct = 0, cpuHist = [];
		let refresh = Math.min(5, Math.max(1, parseInt(uci.get('alphawrt', 'home', 'refresh'), 10) || 5));
		this._refresh = refresh;
		const toggles = WIDGETS.map(([ key, label, hint ]) => ({ key, label, hint, el: toggle(label, prefs[key], hint) }));
		const toggleByKey = Object.fromEntries(toggles.map(t => [ t.key, t ]));
		let saving = false;
		const widgetList = h('div', { class: 'aw-widget-list' });
		let renderWidgetList = () => {};
		const saveHome = async (oldOrder) => {
			if (saving) return false;
			saving = true;
			const values = Object.fromEntries(toggles.map(t => [ t.key, t.el.input.checked ? '1' : '0' ]));
			values.order = order.join(' ');
			values.refresh = String(refresh);
			try {
				const ok = await save([ [ 'set', 'alphawrt', 'home', values, 'home' ] ], { rollback: false, what: 'Saving Home layout' }).catch(e => { toast('bad', e.message); return null; });
				if (ok) {
					for (const t of toggles) prefs[t.key] = t.el.input.checked;
					this._refresh = refresh;
					if (typeof tick == 'function') tick.interval = refresh;
					toast('ok', 'Home layout saved.');
					await tick();
					return true;
				}
				if (oldOrder) {
					order.splice(0, order.length, ...oldOrder);
					renderWidgetList();
				}
				for (const t of toggles) t.el.input.checked = prefs[t.key];
				return false;
			} finally {
				saving = false;
			}
		};
		const moveWidget = async (idx, dir) => {
			if (saving || idx + dir < 0 || idx + dir >= order.length) return;
			const old = order.slice();
			[ order[idx], order[idx + dir] ] = [ order[idx + dir], order[idx] ];
			renderWidgetList();
			await saveHome(old);
		};
		const resetOrder = async () => {
			if (saving) return;
			const old = order.slice();
			order.splice(0, order.length, ...WIDGETS.map(w => w[0]));
			renderWidgetList();
			await saveHome(old);
		};
		renderWidgetList = () => {
			widgetList.replaceChildren(...order.map((key, idx) => {
				const t = toggleByKey[key];
				return h('div', { class: 'aw-widget-row' },
					h('div', { class: 'aw-widget-main' }, t.el),
					h('div', { class: 'aw-widget-move' },
						h('button', { type: 'button', class: 'btn btn-xs btn-ghost btn-square', 'aria-label': `Move ${t.label} up`, disabled: idx === 0, onclick: () => moveWidget(idx, -1) }, icon('chevron', 'size-4 aw-up')),
						h('button', { type: 'button', class: 'btn btn-xs btn-ghost btn-square', 'aria-label': `Move ${t.label} down`, disabled: idx === order.length - 1, onclick: () => moveWidget(idx, 1) }, icon('chevron', 'size-4 aw-down'))));
			}));
		};
		for (const t of toggles) t.el.input.addEventListener('change', () => saveHome());
		renderWidgetList();
		const refreshButtons = [ 1, 2, 3, 4, 5 ].map(n => h('button', { type: 'button', class: 'btn btn-xs', onclick: () => setRefresh(n) }, `${n}s`));
		const refreshHint = h('span', { class: 'aw-refresh-label' });
		const renderRefresh = () => {
			refreshButtons.forEach((b, i) => {
				const on = i + 1 === refresh;
				b.classList.toggle('btn-primary', on);
				b.classList.toggle('btn-ghost', !on);
				b.setAttribute('aria-pressed', String(on));
			});
			refreshHint.textContent = `Live update every ${refresh} second${refresh == 1 ? '' : 's'}`;
		};
		const setRefresh = async n => {
			if (saving || n === refresh) return;
			const old = refresh;
			refresh = n;
			this._refresh = refresh;
			renderRefresh();
			if (await saveHome()) {
				if (typeof tick == 'function') tick.interval = refresh;
			} else {
				refresh = old;
				this._refresh = old;
				renderRefresh();
			}
		};
		renderRefresh();
		const customize = h('button', { type: 'button', class: 'btn btn-sm aw-widget-btn', onclick: () => modal('Homepage widgets',
			h('div', {},
				h('p', { class: 'text-xs opacity-60 mb-2' }, 'Toggle widgets and use the arrows to sort their order. Changes save immediately.'),
				h('div', { class: 'aw-refresh-row' },
					h('div', {}, h('div', { class: 'font-medium text-sm' }, 'Live update'), refreshHint),
					h('div', { class: 'aw-refresh-btns' }, refreshButtons)),
				widgetList,
				h('div', { class: 'flex justify-end mt-3' }, h('button', { type: 'button', class: 'btn btn-xs btn-ghost', onclick: resetOrder }, 'Reset order'))),
			[ [ 'Done', 'btn-primary', true ] ]) }, icon('system'), 'Widgets');

		const banner = h('div', { class: 'space-y-3' }), traffic = this.traffic(), cards = h('div', { class: 'aw-cards' }), foot = h('div');
		main.append(
			h('style', {}, HOME_CSS),
			h('div', { class: 'aw-space', 'aria-hidden': 'true' }),
			h('header', { class: 'flex flex-wrap items-end justify-between gap-3 pb-1' },
				h('div', { class: 'min-w-0' },
					h('div', { class: 'aw-kicker' }, 'AlphaWRT · Network dashboard'),
					h('h1', { class: 'text-3xl font-bold aw-header-title' }, 'Home')),
				customize),
			banner, traffic.el, cards, foot);

		const built = (import.meta.url.match(/\/b\/([^/]+)\//) || [])[1];
		let buildPoll = 0;
		const tick = async () => {
			if (built && buildPoll++ % Math.max(1, Math.round(15 / refresh)) === 0)
				fetch('/alphawrt/build.txt', { cache: 'no-store' }).then(r => r.ok ? r.text() : '').then(id => { if (id.trim() && id.trim() !== built) location.reload(); }).catch(() => {});
			const [ mode, port ] = line.mode();
			const wifiIfaces = uci.sections('wireless', 'wifi-iface').filter(w => w.wds != '1' && w.ifname != 'bh0');
			const [ st, ln, ifaces, leases, wstatus, sys, pon, dev, pi, hb, piStats, banks, mesh, homelab, wg, ts, speed, cwmp, syn, anti, netdevs, tempRaw, cpuRaw ] = await Promise.all([
				maybe('alphawrt.fibre', 'status').then(r => r.status || {}),
				line.load(),
				maybe('network.interface', 'dump').then(r => r.interface || []),
				maybe('luci-rpc', 'getDHCPLeases', { family: 4 }).then(r => r.dhcp_leases || []),
				maybe('luci-rpc', 'getWirelessDevices'),
				maybe('system', 'info'),
				maybe('alphawrt', 'pon_info'),
				port ? maybe('network.device', 'status', { name: port }) : {},
				maybe('alphawrt-pihole', 'status', {}, null),
				mode == 'halfbridge' ? maybe('alphawrt', 'hb_clients', {}, null) : null,
				prefs.pihole ? maybe('alphawrt-pihole', 'stats', { top: 5 }, null) : null,
				prefs.firmware ? maybe('alphawrt', 'banks', {}, null) : null,
				prefs.mesh ? maybe('alphawrt.mesh', 'status', {}, null) : null,
				prefs.homelab ? maybe('alphawrt-homelab', 'status', {}, null) : null,
				prefs.vpn ? maybe('luci.wireguard', 'getWgInstances', {}, null) : null,
				prefs.vpn ? maybe('tailscale', 'get_status', {}, null) : null,
				prefs.speed ? maybe('alphawrt-speedtest', 'status', {}, null) : null,
				prefs.cwmp ? maybe('alphawrt.cwmp', 'status', {}, null) : null,
				prefs.security ? maybe('alphawrt-synproxy', 'status', {}, null) : null,
				prefs.security ? maybe('alphawrt-antitether', 'status', {}, null) : null,
				prefs.network ? maybe('luci-rpc', 'getNetworkDevices', {}, {}) : null,
				maybe('file', 'read', { path: '/sys/class/thermal/thermal_zone0/temp' }, null),
				maybe('alphawrt', 'cpu', {}, null)
			]);
			const tempC = tempRaw && typeof tempRaw.data === 'string' && !Number.isNaN(Number(tempRaw.data)) ? Math.round(Number(tempRaw.data) / 1000) : null;
			const cpuVals = Array.isArray(cpuRaw?.cpu) ? cpuRaw.cpu : [];
			if (cpuVals.length > 1 && cpuVals[0]?.length >= 2) {
				if (cpuPrev && cpuPrev.length == cpuVals.length && cpuPrev[0]?.length >= 2) {
					const [ b, t ] = cpuVals[0], [ pb, pt ] = cpuPrev[0];
					cpuPct = Math.max(0, Math.min(100, Math.round((b - pb) / ((t - pt) || 1) * 100)));
					cpuHist.push(cpuPct);
					if (cpuHist.length > 28) cpuHist.shift();
				}
				cpuPrev = cpuVals;
			}

			/* Wi-Fi clients per interface section, via the ifname netifd gave it */
			const ifname = {};
			for (const r of Object.values(wstatus))
				for (const i of r.interfaces || [])
					if (i.ifname) ifname[i.section] = i.ifname;
			const assoc = await Promise.all(wifiIfaces.map(w => ifname[w['.name']]
				? maybe('iwinfo', 'assoclist', { device: ifname[w['.name']] }).then(r => r.results || []) : []));
			const wifiMacs = new Set(assoc.flat().map(a => a.mac.toLowerCase()));

			/* telemetry can be missing in a single poll: keep the last reading */
			if (st.bosa_rx_power_nw != null) rx = st.bosa_rx_power_nw;
			st.bosa_rx_power_nw = rx;

			const wan = ifaces.find(i => i.interface == 'wan'), wanUp = !!wan?.up;
			/* a phone on the USB port (usbwan) carries the Internet while the WAN is down */
			const usb = ifaces.find(i => i.interface == 'usbwan'), phone = !wanUp && usb?.up ? usb : null;
			const v = line.verdict(st, ln, mode, wanUp);

			await traffic.tick(mode);
			if (mode == 'ap') {
				const ap = (await maybe('alphawrt.mesh', 'status', {}, {})).ap || {};
				banner.replaceChildren(this.apBanner(ap), this.unsafe(open, []));
				const apCards = [
					this.apCard(ap, ifaces.find(i => i.interface == 'lan')),
					wifiIfaces.length > 0 && this.wifi(mode, wifiIfaces, assoc),
					this.devices(mode, port, leases, wifiMacs)
				].filter(Boolean);
				apCards[0]?.classList.add('aw-span-2');
				cards.replaceChildren(...apCards);
				foot.replaceChildren(this.links(mode, board, sys, null, fresh));
				return;
			}
			/* one notice at most: a moved LAN first, then an open box, then the serial number (Fibre shows it too) */
			const sn = line.serialWarning(pon, mode);
			banner.replaceChildren(this.connection(v, mode, port, dev, ifaces, wan, wanUp, st, ln, isp, pon, phone, hb),
				this.lanMoved() || this.unsafe(open, wifiIfaces) || (v.level == 'ok' && sn ? alert('warn', sn.title, 'The ISP can block a box it doesn’t recognise.', setupLink()) : ''));
			const cardMap = {
				box: prefs.box ? [ this.cpuCard(cpuPct, Math.max(0, cpuVals.length - 1), board, cpuHist), this.memoryCard(sys) ] : null,
				fibre: prefs.fibre && mode != 'router' && this.fibreCard(st, wanUp),
				wifi: prefs.wifi && wifiIfaces.length > 0 && this.wifi(mode, wifiIfaces, assoc),
				devices: prefs.devices && this.devices(mode, port, leases, wifiMacs),
				storage: prefs.storage && this.storageCard(sys),
				pihole: prefs.pihole && this.piholeCard(pi, piStats),
				network: prefs.network && this.networkCard(mode, ifaces, wan, wanUp, netdevs, isp),
				firmware: prefs.firmware && this.firmwareCard(board, sys, banks, fresh),
				vpn: prefs.vpn && this.vpnCard(wg, ts),
				homelab: prefs.homelab && this.homelabCard(homelab),
				mesh: prefs.mesh && this.meshCard(mesh),
				cwmp: prefs.cwmp && this.cwmpCard(cwmp),
				security: prefs.security && this.securityCard(syn, anti),
				speed: prefs.speed && this.speedCard(speed)
			};
			cards.replaceChildren(...order.flatMap(key => {
				const v = cardMap[key];
				return Array.isArray(v) ? v : v ? [ v ] : [];
			}));
			foot.replaceChildren(this.links(mode, board, sys, pi, fresh));
		};
		tick.interval = refresh;
		await tick();
		return tick;
	},

	/*
	 * Internet traffic: 24 h (one point a minute from the box, drawn as
	 * 5-minute averages) or live (the 5 s refresh, last 5 minutes, kept in
	 * the page). Who uses it is on the Devices page.
	 */
	traffic() {
		const stepOf = () => Math.max(1, Math.min(5, Number(this._refresh) || 5));
		let view = '24h', hover = false, live = [], hist = { step: 61, points: [] }, n = 0, wan = null;
		const chart = h('div'), head = h('div', { class: 'flex flex-wrap items-center gap-x-4 gap-y-1' });
		const el = h('section', { class: 'aw-card aw-card-pad aw-wide hidden', role: 'link', tabindex: '0', 'aria-label': 'Network traffic details' }, h('div', { class: 'gap-1 flex flex-col flex-1' }, head, chart));
		el.addEventListener('click', e => { if (e.target.closest?.('a,button,input,select,textarea,label')) return; location.hash = '#/devices'; });
		el.addEventListener('keydown', e => { if (e.key == 'Enter' || e.key == ' ') { e.preventDefault(); location.hash = '#/devices'; } });
		chart.addEventListener('pointerenter', () => { hover = true; });
		chart.addEventListener('pointerleave', () => { hover = false; });
		const pick = (id, label) => h('button', { type: 'button', class: `btn btn-xs join-item ${view == id ? 'btn-active' : 'btn-ghost'}`,
			'aria-pressed': String(view == id), onclick: () => { view = id; draw(); } }, label);
		const draw = () => {
			const t = Date.now() / 1000, step = stepOf(), LIVE = Math.max(20, Math.round(300 / step));
			head.replaceChildren(
				h('h2', { class: 'font-bold' }, 'Network Traffic'),
				h('span', { class: 'flex gap-3 text-sm tabular-nums' },
					h('span', { class: 'text-primary font-medium' }, '↓ ', mbps(wan?.[0])), h('span', { class: 'opacity-70' }, '↑ ', mbps(wan?.[1]))),
				h('span', { class: 'flex-1' }),
				h('a', { href: '#/devices', class: 'link link-hover text-sm text-primary' }, 'Who’s using it'),
				h('div', { class: 'join' }, pick('24h', '24 h'), pick('live', 'Live')));
			chart.replaceChildren(view == 'live'
				? trafficChart(live, step, { from: t - LIVE * step, to: t })
				: hist.points.length < 2 ? h('p', { class: 'text-sm opacity-70 py-8 text-center' }, 'The 24 h graph fills in a point a minute from when the box started.')
				: trafficChart(hist.points, hist.step, { from: Math.max(hist.points[0][0], t - 86400), to: t, avg: 300 }));
		};
		const tick = async mode => {
			/* no internet of its own in bridge and AP modes (the main box's Mesh page has each AP's traffic) */
			if (mode == 'bridge' || mode == 'ap') return;
			const r = await maybe('alphawrt.traffic', 'now', {}, null);
			if (!r) return;
			const step = stepOf(), LIVE = Math.max(20, Math.round(300 / step));
			el.classList.remove('hidden');
			if (n++ % Math.max(1, Math.round(60 / step)) == 0) hist = await maybe('alphawrt.traffic', 'history', {}, hist);
			wan = r.wan;
			if (wan) live = [ ...live, [ Date.now() / 1000, ...wan ] ].slice(-LIVE);
			/* don't pull the chart from under the pointer */
			if (!hover) draw();
		};
		return { el, tick };
	},

	/* compact fibre summary; full details are on Fibre */
	fibreCard(st, wanUp) {
		const state = st.state != null ? `O${st.state}` : '—';
		const status = st.state == 5 ? badge('ok', 'O5') : st.los ? badge('bad', 'No light') : st.agent_operational ? badge('ok', state) : badge('warn', state);
		const body = h('div', { class: 'aw-stack' },
			awKv('GPON Link', st.state == 5 ? 'OK' : state),
			awKv('PON Signal', fmtDbm(st.bosa_rx_power_nw)),
			awKv('PON TX Power', fmtDbm(st.bosa_tx_power_nw)),
			awKv('Internet', wanUp ? 'Connected' : 'Not connected'));
		return awCard('fibre', 'Fibre', status, body, [ 'Fibre Details', '#/fibre' ], 'aw-half aw-fibre');
	},

	cpuCard(cpuPct, cores, board, cpuHist) {
		const body = h('div', { class: 'aw-cpu-row' },
			h('div', {},
				h('div', { class: 'aw-metric-big' }, `${cpuPct}%`),
				h('div', { class: 'aw-service-sub' }, `${cores || '—'} cores · ${board?.kernel || '—'}`)),
			awSpark(cpuHist.length ? cpuHist : [ cpuPct, cpuPct ], '#2563eb'));
		return awCard('system', 'CPU Usage', null, body, null, 'aw-half aw-cpu', '#/system');
	},

	memoryCard(sys) {
		const mem = sys?.memory || {};
		const total = mem.total || 0;
		const used = total - (mem.available ?? mem.free ?? 0);
		const pct = total ? Math.round(used / total * 100) : 0;
		const body = h('div', {},
			h('div', { class: 'aw-metric-big' }, `${Math.round(used / 1048576)} / ${Math.round(total / 1048576)} MB`),
			h('div', { class: 'aw-meter' },
				h('div', { class: 'aw-meter-head' }, h('span', { class: 'aw-service-sub' }, `${pct}% used`), h('span', { class: 'aw-muted' }, '')),
				h('div', { class: 'aw-meter-track' }, h('div', { class: 'aw-meter-fill', style: `width:${pct}%` }))));
		return awCard('box', 'Memory', null, body, null, 'aw-half aw-mem', '#/system');
	},

	/* the quiet line under the tiles: mode, ad blocking, firmware, address */
	links(mode, board, sys, pi, fresh) {
		const lan = String(uci.get('network', 'lan', 'ipaddr') || '').split('/')[0];
		const ad = !pi ? null : !pi.enabled ? 'Off' : pi.updating ? 'Updating lists' : pi.blocking == 'enabled' ? 'On'
			: pi.blocking == 'disabled' ? (pi.timer ? `Paused (${fmtTime(pi.timer)})` : 'Paused') : 'Not running';
		const item = (label, value, href) => h('a', { href, class: 'link link-hover whitespace-nowrap' }, h('span', { class: 'opacity-60' }, label, ' '), value);
		return h('p', { class: 'aw-links' },
			item('Mode', MODES[mode] || mode, '#/setup'),
			ad && item('Ad blocking', ad, '#/pihole'),
			item('Firmware', [ board.release?.description?.replace(/ r\d+.*$/, '') || '—', fresh && h('b', { class: 'text-primary' }, ` · ${fresh.version} is out`) ], '#/system'),
			sys.uptime && item('Up for', fmtTime(sys.uptime), '#/system'),
			mode != 'bridge' && lan && mode != 'ap' && item('Box address', lan, '#/network'));
	},

	/* AP mode: how the mesh agent is doing (alphawrt.mesh status .ap) */
	apBanner(ap) {
		const main = ap.main ? `${ap.main} (${ap.gw})` : ap.gw;
		switch (ap.state) {
		case 'ok': return alert('ok', 'Working as a mesh access point', `Wi-Fi and devices here reach the internet through ${main}, on ${portName(ap.port)}. Wi-Fi name and password come from that box.`);
		case 'pending': return alert('warn', 'Waiting to join', `On a cable this box joins by itself within a minute. If it doesn’t, open the Mesh page on ${ap.gw} and approve it there. Until then it keeps its own Wi-Fi settings.`, h('a', { href: `http://${ap.gw}/#/mesh`, class: 'btn btn-sm btn-warning mt-2' }, 'Open the main box'));
		case 'denied': return alert('bad', 'The main box doesn’t know this box any more', 'Forget it on the main box’s Mesh page, then approve it again.');
		case 'none': return alert('warn', 'No main AlphaWRT box above this one', `This box gets its internet from ${ap.gw}, which isn’t an AlphaWRT box running as the router. Wi-Fi still works, with this box’s own settings.`);
		case 'nogw': return alert('warn', 'Not connected to a router', 'Plug one of this box’s ports into your main router or another AlphaWRT box. This page stays at 192.168.254.1 for a computer on this box.');
		default: return alert('off', 'Starting the access point', 'Looking for the main router.');
		}
	},

	apCard(ap, lan) {
		const ip = lan?.['ipv4-address']?.[0]?.address;
		return card('mesh', 'Access point', ap.state == 'ok' ? badge('ok', 'Connected') : badge('warn', ap.state == 'pending' ? 'Waiting' : 'Not connected'),
			rows([
				[ 'Mode', MODES.ap ],
				[ 'Main box', ap.main ? `${ap.main} (${ap.gw})` : ap.gw || '—' ],
				[ 'Connected through', ap.port ? portName(ap.port) : '—' ],
				[ 'This box’s address', ip ? `${ip} (from your router)` : '—' ],
				[ 'Backup address', '192.168.254.1 (from this box’s own ports and Wi-Fi)' ]
			]), [ 'Mesh', '#/mesh' ]);
	},

	/*
	 * The connection panel, as the stock status page has it: a one-line
	 * verdict, one row per service on the fibre (Internet, Voice, ACS, IPTV:
	 * every interface on a pon0 VLAN, whatever the ISP), then the fibre reading.
	 */
	connection(v, mode, port, dev, ifaces, wan, wanUp, st, ln, isp, pon, phone, hb) {
		const LABEL = { wan: 'Internet', voice: 'Voice', tr069: 'ACS (TR-069)', iptv: 'IPTV', halfbridge: 'Your router' };
		const PROTO = { pppoe: 'PPPoE', dhcp: 'DHCP', static: 'Static' };
		const vlan = d => { const m = /^pon\d+(?:\.(\d+))?$/.exec(d || ''); return m ? (m[1] ? `VLAN ${m[1]}` : 'untagged') : null; };
		const pills = [];
		const pill = (name, value, ok = true) => h('span', { class: 'aw-pill' },
			h('span', { class: `aw-dot ${ok ? 'aw-dot-ok' : 'aw-dot-bad'}` }),
			h('span', {}, `${name} `), h('b', {}, value || '—'));
		if (mode == 'bridge') pills.push(pill('Internet', vlan(`pon0.${pon.vlan}`) || 'VLAN', dev.carrier));
		for (const i of ifaces) {
			if (i.interface == 'halfbridge') {
				const c = wanUp && hb?.address && hb.clients?.find(x => x.lease_until > 0);
				pills.push(pill(LABEL.halfbridge, !wanUp ? 'Waiting' : c ? hb.address : 'No lease', !!c));
				continue;
			}
			const d = i.device || i.l3_device, own = vlan(d), name = i.interface;
			if (name == 'loopback' || name == 'lan' || /6$/.test(name) || (!own && name != 'wan')) continue;
			const ip = i['ipv4-address']?.[0]?.address;
			const ok = !!i.up && (!!ip || i.proto == 'none');
			pills.push(pill(LABEL[name] || name, ip || (i.up ? 'Up' : 'Not connected'), ok));
		}
		if (phone && mode != 'bridge')
			pills.push(pill('Phone USB', phone['ipv4-address']?.[0]?.address || 'Up', true));
		const tv = iptv();
		if (tv && !ifaces.some(i => i.interface == 'iptv'))
			pills.push(pill('IPTV', `VLAN ${tv[1]}`, true));
		if (mode != 'router') {
			pills.push(pill('Rx', fmtDbm(st.bosa_rx_power_nw), line.dbm(st.bosa_rx_power_nw) != null));
			if (line.dbm(st.bosa_rx_power_nw) != null && st.bosa_tx_power_nw != null)
				pills.push(pill('Tx', fmtDbm(st.bosa_tx_power_nw), true));
			pills.push(pill('PON', st.state ? `O${st.state}` : '—', st.state == 5));
		}

		const said = !wanUp && line.ispMessage(ln);
		let level = v.level, title, text = null, action = null;
		if (phone && mode != 'bridge') { title = 'Internet through your phone'; text = level != 'ok' ? v.title : null; level = 'warn'; }
		else if (level != 'ok') { title = v.title; text = v.text; if (/login|serial|ISP has not accepted/i.test(v.title + v.text)) action = setupLink(); }
		else if (mode == 'bridge') { title = dev.carrier ? 'Your Fibre is Running Great!' : `No router on ${portName(port)}`; level = dev.carrier ? 'ok' : 'warn'; }
		else if (!wanUp) { level = 'warn'; title = 'Internet not connected'; text = said ? `Your ISP says “${said[1]}”.` : uci.get('network', 'wan', 'proto') == 'pppoe' ? 'Check the internet login in Quick Setup.' : 'Your provider hasn’t given this box an address yet.'; action = setupLink(); }
		else title = 'Your Network is Running Great!';
		const sub = phone && mode != 'bridge' ? `Connected for ${fmtTime(phone.uptime || 0)}` : [ isp?.name, wanUp && wan?.uptime && fmtTime(wan.uptime) ].filter(Boolean).join(' · ');
		const tone = level == 'ok' ? 'ok' : level == 'bad' ? 'bad' : 'warn';
		return h('section', { class: `aw-hero aw-hero-${tone}` },
			awHeroArt(),
			h('div', { class: 'aw-hero-content' },
				h('div', { class: 'aw-hero-eyebrow' }, sub || 'Connection status'),
				h('h2', { class: 'aw-hero-title' }, title),
				h('p', { class: 'aw-hero-text' }, text || (level == 'ok' ? 'Enjoy a faster and more stable connection.' : 'Check connection details')),
				action),
			pills.length > 0 && h('div', { class: 'aw-hero-strip' }, pills));
	},

	wifi(mode, ifaces, assoc) {
		const on = ifaces.map(w => w.disabled != '1' && uci.get('wireless', w.device, 'disabled') != '1');
		const n = on.filter(Boolean).length;
		const counts = ifaces.map((w, i) => `${(assoc[i]?.length || 0)}`).join(' + ');
		const body = h('div', { class: 'aw-cpu-row' },
			h('div', {},
				h('div', { class: 'aw-metric-big' }, `${n} Band${n == 1 ? '' : 's'}`),
				h('div', { class: 'aw-service-sub' }, `${counts || '0'} client${(counts.match(/\d+/g) || []).reduce((a, b) => a + Number(b), 0) == 1 ? '' : 's'}`)),
			awBars([ 35, 50, 68, 84, 100 ], 'aw-bars'));
		const bands = ifaces.map((w, i) => {
			const radio = uci.get('wireless', w.device) || {};
			return h('div', { class: 'aw-kv' },
				h('span', {}, `${radio.band == '5g' ? '5 GHz' : '2.4 GHz'} · Ch ${radio.channel || 'auto'}`),
				h('span', {}, on[i] ? `${assoc[i]?.length || 0} on` : 'Off'));
		});
		return awCard('wifi', 'Wi-Fi', null, h('div', { class: 'aw-stack' }, body, bands.length > 0 && h('div', {}, bands)), null, 'aw-half aw-wifi', '#/wifi');
	},

	devices(mode, port, leases, wifiMacs) {
		if (mode == 'bridge')
			return awCard('devices', 'Connected', null, h('p', { class: 'aw-service-sub' }, `Your devices are on your own router. Only the router on ${portName(port)} talks to this box.`), null, 'aw-half aw-dev');
		const total = mode == 'ap' ? wifiMacs.size : leases.length;
		const names = leases.slice(0, 3).map(l => l.hostname || 'Unnamed device').join(' · ');
		const body = h('div', {},
			h('div', { class: 'aw-metric-big tabular-nums' }, total),
			h('div', { class: 'aw-service-sub truncate' }, names || 'No devices'));
		return awCard('devices', 'Connected', null, body, [ 'All devices', '#/devices' ], 'aw-half aw-dev');
	},

	storageCard(sys) {
		const root = sys?.root || {}, tmp = sys?.tmp || {}, swap = sys?.swap || {};
		const pct = (used, total) => total ? Math.max(0, Math.min(100, Math.round(used / total * 100))) : 0;
		const mb = n => (n / 1024).toFixed(1);
		const rootUsed = root.used != null ? root.used : Math.max(0, (root.total || 0) - (root.avail || 0));
		const rootP = pct(rootUsed, root.total);
		const status = root.total ? badge(rootP < 85 ? 'ok' : rootP < 95 ? 'warn' : 'bad', `${rootP}%`) : null;
		const body = h('div', { class: 'aw-stack' },
			root.total && awKv('Overlay flash', `${mb(rootUsed)} / ${mb(root.total)} MB`),
			tmp.total && awKv('RAM tmpfs', `${mb(tmp.used || 0)} / ${mb(tmp.total)} MB`),
			awKv('Swap', swap.total ? `${mb(swap.total - swap.free)} / ${mb(swap.total)} MB` : 'Not configured'));
		return awCard('box', 'Storage', status, body, [ 'Manage', '#/system' ], 'aw-half aw-storage');
	},

	piholeCard(pi, piStats) {
		if (!pi)
			return awCard('block', 'Pi-hole', badge('off', 'Unavailable'), h('p', { class: 'aw-service-sub' }, 'Pi-hole status unavailable.'), [ 'Pi-hole', '#/pihole' ], 'aw-half aw-pihole');
		const status = !pi.enabled ? badge('off', 'Off') : pi.updating ? badge('warn', 'Updating') : pi.blocking == 'enabled' ? badge('ok', 'Active')
			: pi.blocking == 'disabled' ? badge('warn', pi.timer ? `Paused ${fmtTime(pi.timer)}` : 'Paused') : badge('warn', 'Not running');
		const top = (piStats?.top_blocked || []).slice(0, 12).map(x => x.count || 0);
		const body = h('div', { class: 'aw-stack' },
			awKv('Queries 24h', piStats ? Number(piStats.queries || 0).toLocaleString() : '—'),
			awKv('Blocked', piStats ? `${Number(piStats.blocked || 0).toLocaleString()} (${(piStats.percent || 0).toFixed(1)}%)` : '—'),
			top.length > 0 && awBars(top, 'aw-pihole-bars'));
		return awCard('block', 'Pi-hole', status, body, [ 'View Logs', '#/pihole' ], 'aw-half aw-pihole');
	},

	networkCard(mode, ifaces, wan, wanUp, netdevs, isp) {
		const wan4 = wan?.['ipv4-address']?.[0]?.address;
		const wan6 = ifaces.find(i => i.interface == 'wan6');
		const ip6 = wan6?.['ipv6-address']?.[0]?.address || wan6?.['ipv6-prefix']?.[0]?.address;
		const status = wanUp ? badge('ok', ip6 ? 'IPv6' : 'IPv4') : badge('warn', 'Down');
		const body = h('div', { class: 'aw-stack' },
			awKv('WAN IPv4', wan4 || '—'),
			awKv('WAN IPv6', ip6 || '—'),
			awKv('ISP', isp?.name || '—'),
			awKv('ISP Uptime', wan?.uptime ? fmtTime(wan.uptime) : '—'));
		return awCard('globe', 'Network', status, body, [ 'View Details', '#/network' ], 'aw-half aw-network');
	},

	firmwareCard(board, sys, banks, fresh) {
		const rel = board?.release || {};
		const status = fresh ? badge('warn', `${fresh.version} available`) : badge('ok', rel.version || 'Current');
		const bank = banks?.running && /^[ab]$/i.test(banks.running) ? banks.running.toUpperCase() : null;
		const body = h('div', { class: 'aw-stack' },
			h('div', { class: 'aw-metric-row' },
				h('span', { class: 'aw-metric-big' }, rel.version || '—'),
				h('span', { class: 'aw-muted text-sm' }, rel.distribution || 'AlphaWRT')),
			rows([
				[ 'Build', rel.revision || '—' ],
				[ 'Kernel', board?.kernel || '—' ],
				bank && [ 'Boot bank', `Bank ${bank}` ],
				sys?.uptime && [ 'Uptime', fmtTime(sys.uptime) ]
			]));
		return awCard('system', 'Firmware', status, body, [ 'System', '#/system' ], 'aw-half');
	},

	vpnCard(wg, ts) {
		const wgNames = wg && typeof wg == 'object' ? Object.keys(wg) : [];
		let wgPeers = 0;
		for (const k of wgNames) {
			const p = wg[k]?.peers;
			wgPeers += Array.isArray(p) ? p.length : p && typeof p == 'object' ? Object.keys(p).length : 0;
		}
		const tsIp = ts?.ipv4 && ts.ipv4 != 'Not running' ? ts.ipv4 : null;
		const tsOn = !!(tsIp || (ts?.status && !/stopped|not running/i.test(ts.status)));
		const tsPeers = ts?.peers ? Object.keys(ts.peers).length : 0;
		const any = wgNames.length > 0 || tsOn;
		const body = h('div', { class: 'aw-stack' }, rows([
			[ 'WireGuard', wgNames.length ? `${wgNames.length} interface${wgNames.length == 1 ? '' : 's'} · ${wgPeers} peer${wgPeers == 1 ? '' : 's'}` : 'Not configured' ],
			[ 'Tailscale', tsOn ? (tsIp || ts?.status || 'Running') : 'Not running' ],
			tsPeers > 0 && [ 'Tailscale peers', tsPeers ]
		]));
		return awCard('vpn', 'VPN', any ? badge('ok', 'Active') : badge('off', 'Off'), body, [ 'VPN', '#/vpn' ], 'aw-half');
	},

	homelabCard(hl) {
		const sv = hl?.services || {};
		const items = Object.entries(sv);
		const onCount = items.filter(([, s ]) => s.enabled || s.running).length;
		const ssh = hl?.ssh;
		const body = h('div', { class: 'aw-stack' },
			items.length > 0 && h('div', { class: 'aw-chip-row' }, items.map(([ name, s ]) => h('span', { class: `aw-chip${s.running ? ' aw-chip-on' : ''}`, title: s.running ? 'running' : s.enabled ? 'enabled, not running' : 'off' },
				h('span', { class: `aw-dot ${s.running ? 'aw-dot-ok' : s.enabled ? 'aw-dot-warn' : 'aw-dot-off'}` }), name))),
			h('p', { class: 'aw-service-sub' }, ssh ? `SSH keys: ${(ssh.keys || []).length} · password ${ssh.password_auth ? 'on' : 'off'}` : 'Home lab status unavailable.'));
		return awCard('box', 'Services', items.length ? badge(onCount ? 'ok' : 'off', `${onCount}/${items.length} on`) : badge('off', 'Unavailable'), body, [ 'Home lab', '#/homelab' ], 'aw-half');
	},

	meshCard(mesh) {
		if (!mesh)
			return awCard('mesh', 'Mesh', badge('off', 'Unavailable'), h('p', { class: 'aw-service-sub' }, 'Mesh status unavailable.'), [ 'Mesh', '#/mesh' ], 'aw-half');
		const on = !!mesh.enabled;
		const clients = Array.isArray(mesh.clients) ? mesh.clients.length : 0;
		const aps = Array.isArray(mesh.aps) ? mesh.aps.length : 0;
		const body = h('div', { class: 'aw-stack' },
			rows([
				[ 'Role', mesh.role || '—' ],
				[ 'Clients', clients ],
				[ 'Access points', aps ],
				mesh.pending?.length && [ 'Pending', mesh.pending.length ]
			]),
			h('p', { class: 'aw-service-sub' }, on ? 'Mesh backhaul active.' : 'Mesh is disabled.'));
		return awCard('mesh', 'Mesh', on ? badge('ok', 'On') : badge('off', 'Off'), body, [ 'Mesh', '#/mesh' ], 'aw-half');
	},

	cwmpCard(cwmp) {
		const st = cwmp?.status || {}, cfg = cwmp?.config || {};
		const ok = !!st.ok;
		let host = '';
		try { host = cfg.acs?.url ? new URL(cfg.acs.url).host : ''; } catch (e) {}
		const next = st.next ? Math.max(0, st.next - Date.now() / 1000) : null;
		const body = h('div', { class: 'aw-stack' },
			rows([
				[ 'TR-069', ok ? 'Last inform OK' : (st.error || 'Not reported yet') ],
				host && [ 'ACS', host ],
				next != null && [ 'Next report', fmtTime(next) ],
				cfg.periodic?.interval && [ 'Interval', `${Math.round(cfg.periodic.interval / 60)} min` ],
				cfg.mgmt?.vid && [ 'VLAN', cfg.mgmt.vid ]
			]),
			h('p', { class: 'aw-service-sub' }, 'Read-only client; changes refused.'));
		return awCard('globe', 'ISP management', ok ? badge('ok', 'Reporting') : badge('warn', 'Pending'), body, [ 'Fibre', '#/fibre' ], 'aw-half');
	},

	securityCard(syn, anti) {
		if (!syn && !anti)
			return awCard('key', 'Security', badge('off', 'Unavailable'), h('p', { class: 'aw-service-sub' }, 'Security status unavailable.'), [ 'Network', '#/network' ], 'aw-half');
		const ports = (syn?.ports || []).join(' ');
		const status = syn?.active ? badge('ok', 'Protected') : syn?.state == 'on' ? badge('ok', 'SYN proxy') : badge('off', 'Off');
		const body = h('div', { class: 'aw-stack' }, rows([
			[ 'SYN proxy', syn ? (syn.state || 'off') : 'Unavailable' ],
			ports && [ 'Ports', ports ],
			syn?.syns != null && [ 'SYNs seen', syn.syns ],
			anti && [ 'Hotspot guard', anti.enabled ? 'On' : 'Off' ]
		]));
		return awCard('key', 'Security', status, body, [ 'Network', '#/network' ], 'aw-half');
	},

	speedCard(speed) {
		const st = speed?.state || 'idle';
		const running = !!speed?.running;
		const status = running ? badge('warn', speed.state || 'Running') : st == 'done' ? badge('ok', 'Done') : st == 'error' ? badge('bad', 'Failed') : badge('off', 'Not run');
		const fmt = v => v == null || v < 0 ? '0' : String(v >= 100 ? Math.round(v) : Number(v).toFixed(1));
		const down = Number(speed?.download) > 0 ? Number(speed.download) : 0;
		const up = Number(speed?.upload) > 0 ? Number(speed.upload) : 0;
		const startTest = async e => {
			if (e) { e.preventDefault(); e.stopPropagation(); }
			if (running) { location.hash = '#/speedtest'; return; }
			try {
				const r = await call('alphawrt-speedtest', 'start', {});
				if (r?.error) {
					if (/already running/i.test(r.error)) { location.hash = '#/speedtest'; return; }
					toast('bad', r.error);
					return;
				}
				toast('ok', 'Speed test started');
				location.hash = '#/speedtest';
			} catch (err) {
				toast('bad', err?.message || 'Could not start speed test');
			}
		};
		const body = h('div', {},
			h('div', { class: 'aw-gauges' },
				h('div', { class: 'aw-speed-side aw-speed-down' },
					h('div', { class: 'aw-speed-val tabular-nums' }, fmt(down)),
					h('div', { class: 'aw-speed-unit' }, 'Mbps'),
					h('div', { class: 'aw-speed-label' }, '↓ Download')),
				h('button', { type: 'button', class: 'aw-go', title: 'Start speed test now', 'aria-label': 'Start speed test now', onclick: startTest }, 'GO'),
				h('div', { class: 'aw-speed-side aw-speed-up' },
					h('div', { class: 'aw-speed-val tabular-nums' }, fmt(up)),
					h('div', { class: 'aw-speed-unit' }, 'Mbps'),
					h('div', { class: 'aw-speed-label' }, '↑ Upload'))),
			!running && st == 'error' && h('p', { class: 'aw-service-sub text-error text-center' }, speed.error || 'Last test failed'),
			!running && st != 'done' && st != 'error' && h('p', { class: 'aw-service-sub text-center' }, 'Tap GO to start a speed test'),
			running && h('p', { class: 'aw-service-sub text-center' }, `Measuring ${speed.state || '…'}`));
		return awCard('speed', 'Speed Test', status, body, null, 'aw-full aw-speed', '#/speedtest');
	}

};

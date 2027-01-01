#!/usr/bin/env python3
"""Apply the all-in SK-G7220 build customizations to fresh v0.7.1 checkouts."""
from pathlib import Path
import json, re, shutil, sys

ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path('src')
SK = ROOT / 'alphawrt-sk-g7220'
GN = ROOT / 'alphawrt'

def sub(path, old, new, count=1):
    p = Path(path)
    s = p.read_text()
    if old not in s:
        raise SystemExit(f'needle not found in {p}: {old[:80]!r}')
    s2 = s.replace(old, new, count)
    p.write_text(s2)
    return s2

def write(path, data, mode=None):
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(data)
    if mode is not None:
        p.chmod(mode)

# ---- Gemtek voice package: allow building on SK-G7220 ----
mf = SK / 'black/extras/airoha-voice/Makefile'
s = mf.read_text()
s2 = re.sub(r'DEPENDS:=@TARGET_airoha_an7581_DEVICE_gemtek_xg2010g[^\n]*', 'DEPENDS:=@TARGET_airoha_an7581', s, count=1)
if s2 == s:
    raise SystemExit('Gemtek airoha-voice DEPENDS line not found')
mf.write_text(s2)

# ---- GN alphawrt package: fix Pi-hole gravity race at WAN ifup ----
ph = GN / 'package/alphawrt-pihole/root/etc/hotplug.d/iface/40-alphawrt-pihole'
sub(ph,
    '(/usr/local/bin/pihole ensure >/dev/null 2>&1 &)\n',
    '''(
	# WAN ifup can happen before the local resolver chain (dnsproxy/dnsmasq/
	# pihole-FTL) is ready. Wait until DNS actually answers, otherwise the
	# gravity download fails and the block list stays empty until cron.
	i=0
	while [ "$i" -lt 90 ]; do
		if nslookup raw.githubusercontent.com 127.0.0.1 >/dev/null 2>&1; then
			break
		fi
		sleep 2
		i=$((i + 1))
	done
	/usr/local/bin/pihole ensure >/dev/null 2>&1
) &
''')

# ---- GN alphawrt-speedtest: /proc/net/route regex needs multiline flag ----
sp = GN / 'package/alphawrt-speedtest/root/usr/share/rpcd/ucode/alphawrt-speedtest.uc'
sub(sp,
    "/^[^\\t]+\\t00000000\\t/",
    "/^[^\\t]+\\t00000000\\t/m")

# ---- v0.7.2 rpcd hotfix: reuse one ubus connection in the UI/mesh ucode ----
for rel in ('package/alphawrt-ui/root/usr/share/rpcd/ucode/alphawrt.traffic',
            'package/alphawrt-mesh/root/usr/share/rpcd/ucode/alphawrt.mesh'):
    p = GN / rel
    s = p.read_text()
    s2 = re.sub(r'connect\(\)([.)])', r'bus\1', s)
    s2 = re.sub(r'^const (HIST|DIR) =', r'const bus = connect(), \1 =', s2, count=1, flags=re.M)
    if s2 == s:
        raise SystemExit(f'rpcd hotfix needle not found in {p}')
    p.write_text(s2)

# ---- AlphaWRT Simple UI: Cyber Grid theme + custom Home and 1-5 s refresh ----
HELPER = Path(__file__).resolve().parent
ui = GN / 'package/alphawrt-ui/root/www/alphawrt'
for asset in ('index.html', 'cyber.css', 'chart.js', 'home.js'):
    if not (HELPER / asset).is_file():
        raise SystemExit(f'missing helper asset: {HELPER / asset}')
write(ui / 'index.html', (HELPER / 'index.html').read_text())
write(ui / 'cyber.css', (HELPER / 'cyber.css').read_text())
write(ui / 'lib/chart.js', (HELPER / 'chart.js').read_text())
write(ui / 'pages/home.js', (HELPER / 'home.js').read_text())
sub(ui / 'app.js',
    '\t\tawait sleep(5000);\n\t\tif (mine != shown) return;\n',
    '\t\tawait sleep(Math.min(60, Math.max(1, Number(tick.interval) || 5)) * 1000);\n'
    '\t\tif (mine != shown) return;\n')

# ---- Simple UI ACL: read-only thermal/AITO paths + getMountPoints ----
acl = GN / 'package/alphawrt-ui/root/usr/share/rpcd/acl.d/alphawrt-ui.json'
if not acl.is_file():
    raise SystemExit(f'missing Simple UI ACL: {acl}')
aj = json.loads(acl.read_text())
ar = aj['alphawrt-ui']['read']
al = ar.setdefault('ubus', {}).setdefault('luci', [])
for m in ('getTimezones', 'getMountPoints'):
    if m not in al:
        al.append(m)
af = ar.setdefault('file', {})
for p in (
    '/sys/class/thermal/thermal_zone0/temp',
    '/mnt/usb/.aito/insights-latest.json',
    '/mnt/usb/.aito/advisories-latest.json',
    '/mnt/usb/.aito/learning-state.json',
    '/mnt/usb/.aito/advisory-state.json',
    '/mnt/usb/.aito/phase5/phase5-report.json',
    '/opt/aito/data/phase5/phase5-report.json',
):
    af[p] = [ 'read' ]
acl.write_text(json.dumps(aj, indent='\t') + '\n')

# ---- LuCI AlphaWRT theme: make the Simple button work on mobile ----
# Point it straight at /alphawrt/ (avoids a stale cached / redirect) and add an
# explicit click handler as a fallback for touch browsers.
theme = GN / 'package/luci-theme-alphawrt'
sub(theme / 'ucode/template/themes/alphawrt/header.ut',
    '<a class="to-simple" href="/"><span>',
    '<a class="to-simple" href="/alphawrt/"><span>')
sub(theme / 'htdocs/luci-static/alphawrt/nav.js',
    "\t\tif (ev.target.closest('.theme-toggle')) {",
    "\t\tif (ev.target.closest('.to-simple')) {\n"
    "\t\t\tev.preventDefault();\n"
    "\t\t\twindow.location.assign('/alphawrt/');\n"
    "\t\t\treturn;\n"
    "\t\t}\n"
    "\t\tif (ev.target.closest('.theme-toggle')) {")

# ---- Bake live-overlay AITO / SQM / IRQ / PPE persistence into the image ----
# The payload is installed by 98_alphawrt_bake at first boot so it wins over
# package default files (notably sqm's /etc/init.d/sqm and /etc/config/sqm).
bake_src = HELPER / 'bake'
if not bake_src.is_dir():
    raise SystemExit(f'missing helper bake tree: {bake_src}')
bake_dst = SK / 'black/bake'
if bake_dst.exists():
    shutil.rmtree(bake_dst)
shutil.copytree(bake_src, bake_dst)

write(SK / 'black/98_alphawrt_bake', '''#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
SRC=/usr/share/alphawrt-bake/files
[ -d "$SRC" ] || exit 0
mkdir -p /etc/init.d /etc/rc.d /etc/config /etc/crontabs /etc/hotplug.d/iface \\
	/usr/local/bin /usr/share/aito /opt/aito/data/phase5
cp -a "$SRC/." /
chmod 755 /etc/init.d/aito /etc/init.d/aito-learner /etc/init.d/aito-advisory \\
	/etc/init.d/sqm /etc/hotplug.d/iface/12-sqm-tune /etc/rc.local \\
	/usr/local/bin/sqm-tune.sh /usr/local/bin/sqm-tune-check.sh \\
	/usr/local/bin/irq-affinity.sh /usr/local/bin/irq-affinity-watchdog.sh \\
	/usr/local/bin/ppe-hash-init.sh /usr/local/bin/ppe-boot-watchdog.sh
chmod 600 /etc/config/aito /etc/config/sqm /etc/crontabs/root
ln -sf ../init.d/aito /etc/rc.d/S99aito
ln -sf ../init.d/aito-learner /etc/rc.d/S99aito-learner
ln -sf ../init.d/aito-advisory /etc/rc.d/S99aito-advisory
ln -sf ../init.d/aito /etc/rc.d/K10aito
ln -sf ../init.d/aito-learner /etc/rc.d/K10aito-learner
ln -sf ../init.d/aito-advisory /etc/rc.d/K10aito-advisory
ln -sf ../init.d/sqm /etc/rc.d/S50sqm
if ! grep -q 'phase5-engine.uc' /etc/crontabs/root 2>/dev/null; then
	printf '%s\\n' '59 * * * * ( /usr/bin/ucode /usr/share/aito/aito-report.uc --html --out /mnt/usb/.aito/aito-report.html ; /usr/bin/ucode /usr/share/aito/phase5-engine.uc --out-dir /mnt/usb/.aito/phase5 --fallback-dir /opt/aito/data/phase5 --usb-mountpoint /mnt/usb --telemetry-dir /mnt/usb/.aito ) 2>&1 | logger -t aito-live' >> /etc/crontabs/root
fi
if ! grep -q 'sqm-tune-check.sh' /etc/crontabs/root 2>/dev/null; then
	printf '%s\\n' '* * * * * /usr/local/bin/sqm-tune-check.sh >/dev/null 2>&1' >> /etc/crontabs/root
fi
exit 0
''', 0o755)

# ---- SK build.sh: extra packages, 0021 bridger patch, new uci-defaults ----
bs = SK / 'black/build.sh'
sub(bs,
    'rm -rf package/alphawrt && cp -R "$ALPHAWRT/package" package/alphawrt\n',
    'rm -rf package/alphawrt && cp -R "$ALPHAWRT/package" package/alphawrt\n'
    'rm -rf package/kernel/airoha-voice && cp -R "$HERE/extras/airoha-voice" package/kernel/airoha-voice\n'
    'rm -rf package/filebrowser-quantum && cp -R "$HERE/extras/filebrowser-quantum" package/filebrowser-quantum\n')
sub(bs,
    'cp "$HERE/93_alphawrt_flow_offload" "$B/etc/uci-defaults/"\n',
    'cp "$HERE/93_alphawrt_flow_offload" "$B/etc/uci-defaults/"\n'
    'cp "$HERE/94_alphawrt_wifi_he80" "$B/etc/uci-defaults/"\n'
    'cp "$HERE/95_alphawrt_leds" "$B/etc/uci-defaults/"\n'
    'cp "$HERE/96_alphawrt_filebrowser" "$B/etc/uci-defaults/"\n'
    'cp "$HERE/97_alphawrt_board_usb" "$B/etc/uci-defaults/"\n'
    'cp "$HERE/98_alphawrt_bake" "$B/etc/uci-defaults/"\n'
    'mkdir -p "$B/usr/share/alphawrt-bake"\n'
    'cp -a "$HERE/bake" "$B/usr/share/alphawrt-bake/files"\n')
sub(bs,
    '0020-wifi-scripts-accept-a-null-rtnl-reply-in-wdev_set_up.patch\n0027-wifi-scripts-keep-the-reason-when-an-interface-can-t.patch"',
    '0020-wifi-scripts-accept-a-null-rtnl-reply-in-wdev_set_up.patch\n'
    '0021-bridger-keep-the-VLAN-tag-on-a-bridge-without-VLAN-f.patch\n'
    '0027-wifi-scripts-keep-the-reason-when-an-interface-can-t.patch"')
# Phone stack: carry GN630V's baresip feed patch and mbedtls/no-WAV build tweaks.
# Must run after feeds update/install, where SK build.sh copies the giflib patch.
sub(bs,
    'cp "$HERE/giflib-990-target-is-linux.patch" feeds/packages/libs/giflib/patches/\n'
    'cp "$HERE/config.seed" .config\n',
    'cp "$HERE/giflib-990-target-is-linux.patch" feeds/packages/libs/giflib/patches/\n'
    'mkdir -p feeds/telephony/net/baresip/patches\n'
    'cp "$ALPHAWRT/feed-patches/baresip-990-plain-contact-user.patch" feeds/telephony/net/baresip/patches/\n'
    '# Phone (TEL port) SIP stack: libre and baresip on mbedtls instead of OpenSSL,\n'
    '# and baresip without its WAV sounds (the SLIC makes the line tones).\n'
    'grep -q USE_MBEDTLS=ON feeds/telephony/libs/re/Makefile || sed -i \\\n'
    "\t-e 's/DEPENDS:=+libopenssl +zlib/DEPENDS:=+libmbedtls +zlib/' \\\n"
    '\t-e \'/^define Package\\/libre$/i CMAKE_OPTIONS += -DUSE_OPENSSL=OFF -DUSE_MBEDTLS=ON\' \\\n'
    '\t-e \'/^define Package\\/libre$/i TARGET_LDFLAGS += -lmbedcrypto\' feeds/telephony/libs/re/Makefile\n'
    'grep -q USE_MBEDTLS=ON feeds/telephony/net/baresip/Makefile || sed -i \\\n'
    "\t-e '/share\\/baresip/d' \\\n"
    '\t-e \'/^CMAKE_OPTIONS += -DMODULES/i CMAKE_OPTIONS += -DUSE_OPENSSL=OFF -DUSE_MBEDTLS=ON\' feeds/telephony/net/baresip/Makefile\n'
    'cp "$HERE/config.seed" .config\n')

# ---- config.seed additions ----
cs = SK / 'black/config.seed'
s = cs.read_text()
adds = [
    'CONFIG_PACKAGE_kmod-leds-gpio=y',
    'CONFIG_PACKAGE_kmod-gpio-button-hotplug=y',
    'CONFIG_PACKAGE_cgi-io=y',
    'CONFIG_PACKAGE_alphawrt-voice=y',
    'CONFIG_PACKAGE_baresip=y',
    'CONFIG_PACKAGE_baresip-mod-g711=y',
    'CONFIG_PACKAGE_baresip-mod-ctrl_tcp=y',
    'CONFIG_PACKAGE_kmod-airoha-en7581-pcm-spi=y',
    'CONFIG_PACKAGE_airoha-voice-ctl=y',
    'CONFIG_PACKAGE_kmod-usb-storage=y',
    'CONFIG_PACKAGE_kmod-usb-storage-uas=y',
    'CONFIG_PACKAGE_kmod-fs-vfat=y',
    'CONFIG_PACKAGE_kmod-fs-exfat=y',
    'CONFIG_PACKAGE_kmod-fs-ntfs3=y',
    'CONFIG_PACKAGE_block-mount=y',
    'CONFIG_PACKAGE_bridger=y',
    'CONFIG_PACKAGE_haproxy=y',
    'CONFIG_PACKAGE_acme-acmesh=y',
    'CONFIG_PACKAGE_openssl-util=y',
    'CONFIG_PACKAGE_socat=y',
    'CONFIG_PACKAGE_dufs=y',
    'CONFIG_PACKAGE_filebrowser-quantum=y',
    'CONFIG_PACKAGE_sqm-scripts=y',
    'CONFIG_PACKAGE_luci-app-sqm=y',
    'CONFIG_PACKAGE_tc-tiny=y',
]
for a in adds:
    if a not in s:
        s = s.rstrip() + '\n' + a + '\n'
# Drop Tailscale to keep the factory image inside the 60 MiB tclinux bank.
# tailscaled is ~27 MB uncompressed and was disabled on the live router;
# it can be installed later into the 160 MiB overlay if needed.
s = re.sub(r'^CONFIG_PACKAGE_(?:tailscale|luci-app-tailscale-community)=.*\n?', '', s, flags=re.M)
for opt in ('CONFIG_PACKAGE_tailscale', 'CONFIG_PACKAGE_luci-app-tailscale-community'):
    marker = f'# {opt} is not set'
    if marker not in s:
        s = s.rstrip() + '\n' + marker + '\n'
cs.write_text(s)

# ---- alphawrt-wan-mode: new 128 KiB others flag at offset 0 ----
wm = SK / 'black/alphawrt-wan-mode'
sub(wm, 'OFFSET=0x1e0000', 'OFFSET=0')

# ---- 79_alphawrt_ubi: wipe stale embedded UBI volumes ----
pre = SK / 'black/79_alphawrt_ubi'
sub(pre,
    '\talphawrt_ubi_node ubi0 || return 0\n\t# Note: rootfs_data is the only volume, so always ubi0_0\n',
    '\talphawrt_ubi_node ubi0 || return 0\n\n'
    '\t# If an older embedded UBI volume was found inside alphawrt_data\n'
    '\t# (e.g. stock "ubifs" after repartitioning or after a reflash), wipe\n'
    '\t# the whole partition and start clean.\n'
    '\tif [ -e /sys/class/ubi/ubi0_0 ] && [ "$(cat /sys/class/ubi/ubi0_0/name 2>/dev/null)" != "rootfs_data" ]; then\n'
    '\t\tubidetach -m "$mtdnum" >/dev/null 2>&1\n'
    '\t\tubiformat "/dev/mtd$mtdnum" -y -q || return 0\n'
    '\t\tubiattach -m "$mtdnum" -d 0 >/dev/null 2>&1 || return 0\n'
    '\t\talphawrt_ubi_node ubi0 || return 0\n'
    '\tfi\n\n'
    '\t# Note: rootfs_data is the only volume, so always ubi0_0\n')

# ---- board DTS: Option 3 160 MiB layout, I2C fix, LEDs, USB, voice ----
dts = SK / 'black/en7581-skyworth-sk-g7220.dts'
s = dts.read_text()

# Option 3 partition map
start = s.index('\t\tpartition@3c80000 {')
art = s.index('\t\tart: partition@dc80000 {', start)
newmid = ('\t\t/* 160 MiB overlay; shrunk art and 128 KiB WAN-flag partition at end of old art tail. */\n'
          '\t\tpartition@3c80000 {\n'
          '\t\t\tlabel = "alphawrt_data";\n'
          '\t\t\treg = <0x03c80000 0x0a000000>;\n'
          '\t\t};\n\n')
s = s[:start] + newmid + s[art:]
if '\t\t\treg = <0x0dc80000 0x00380000>;' not in s:
    raise SystemExit('art reg size needle missing')
s = s.replace('\t\t\treg = <0x0dc80000 0x00380000>;', '\t\t\treg = <0x0dc80000 0x00340000>;', 1)
marker = '\t\t/* Reserved for bad block management pool */\n\t\treserved_bmt@e000000 {'
if marker not in s:
    raise SystemExit('reserved_bmt marker missing')
s = s.replace(marker,
              '\t\tpartition@dfc0000 {\n'
              '\t\t\tlabel = "others";\n'
              '\t\t\treg = <0x0dfc0000 0x00020000>;\n'
              '\t\t};\n\n' + marker, 1)
for bad in ('tclinux_slave', 'kernel_slave', 'rootfs_slave', 'stock_data', 'alphawrt_old'):
    if bad in s:
        raise SystemExit(f'old partition label still present: {bad}')

# I2C fix for EN7571 optical frontend
i2c_old = '&i2c0 {\n\tstatus = "okay";\n'
if i2c_old not in s:
    raise SystemExit('&i2c0 block needle missing')
s = s.replace(i2c_old, '&i2c0 {\n\tcompatible = "airoha,en7523-i2c";\n\tstatus = "okay";\n', 1)

# LAN1 2.5G LED blue (matches hardware / LED naming)
e8811_old = ('\t\t\tled@0 {\n\t\t\t\treg = <0>;\n\t\t\t\tcolor = <LED_COLOR_ID_GREEN>;\n'
             '\t\t\t\tfunction = LED_FUNCTION_LAN;\n\t\t\t\tfunction-enumerator = <1>;')
e8811_new = ('\t\t\tled@0 {\n\t\t\t\treg = <0>;\n\t\t\t\tcolor = <LED_COLOR_ID_BLUE>;\n'
             '\t\t\t\tfunction = LED_FUNCTION_LAN;\n\t\t\t\tfunction-enumerator = <1>;')
if e8811_old not in s:
    raise SystemExit('en8811 led@0 block needle missing')
s = s.replace(e8811_old, e8811_new, 1)

# Append USB, voice, LAN2-4 LED overrides
extra = '''
/* SK-G7220 USB host PHY: restore USB3 SerDes properties for airoha-usb-phy. */
&usb0_phy {
	airoha,scu = <&scuclk>;
	airoha,serdes-port = <AIROHA_SCU_SERDES_USB1>;
};

/* Voice: Si32192 SLIC over ISI-SPI + PCM. */
/ {
	pcm0: pcm@1fbd0000 {
		compatible = "airoha,en7581-pcm";
		reg = <0x0 0x1fbd0000 0x0 0x1000>;
		reg-names = "pcm";
		interrupts = <GIC_SPI 27 IRQ_TYPE_LEVEL_HIGH>;
		airoha,pcm-interface-control = <0xf5051306>;
		airoha,tx-slot-config = <0x10101000 0x10301020 0x10501040 0x10701060>;
		airoha,rx-slot-config = <0x10101000 0x10301020 0x10501040 0x10701060>;
		airoha,dma-channel-mask = <0x01>;
		status = "okay";
	};

	isi0: spi@1fbd1000 {
		compatible = "airoha,en7581-isi-spi";
		reg = <0x0 0x1fbd1000 0x0 0x1000>;
		reg-names = "isi";
		airoha,scu = <&scuclk>;
		airoha,chip-scu = <&chip_scu>;
		pinctrl-names = "default";
		pinctrl-0 = <&pcm_spi_pins>;
		#address-cells = <1>;
		#size-cells = <0>;
		status = "okay";

		proslic@0 {
			compatible = "silabs,si32192";
			reg = <0>;
			spi-max-frequency = <10000000>;
			spi-cpha;
			spi-cpol;
			airoha,pcm = <&pcm0>;
			airoha,pcm-channel = <0>;
			silabs,pcm-slot-skew = <0>;
		};
	};
};

&en7581_pinctrl {
	pcm_spi_pins: pcm-spi-pins {
		mux {
			function = "pcm_spi";
			groups = "pcm_spi", "pcm_spi_cs1";
		};
	};
};

/* Front-panel LAN2/LAN3/LAN4 LEDs: internal switch PHYs, blue. */
&gsw_phy2_led0 {
	status = "okay";
	color = <LED_COLOR_ID_BLUE>;
	function = LED_FUNCTION_LAN;
	function-enumerator = <2>;
};
&gsw_phy3_led0 {
	status = "okay";
	color = <LED_COLOR_ID_BLUE>;
	function = LED_FUNCTION_LAN;
	function-enumerator = <3>;
};
&gsw_phy4_led0 {
	status = "okay";
	color = <LED_COLOR_ID_BLUE>;
	function = LED_FUNCTION_LAN;
	function-enumerator = <4>;
};

/* Apply the LAN2-4 LED pinmux with the Generic PHY driver too: the driver
 * core selects the "default" pinctrl state at probe. Keep "gbe-led" as the
 * second state for the Airoha PHY driver if it is ever enabled. */
&gsw_phy2 {
	pinctrl-names = "default", "gbe-led";
	pinctrl-0 = <&swp2_led0 &swp2_led1>;
	pinctrl-1 = <&swp2_led0 &swp2_led1>;
};
&gsw_phy3 {
	pinctrl-names = "default", "gbe-led";
	pinctrl-0 = <&swp3_led0 &swp3_led1>;
	pinctrl-1 = <&swp3_led0 &swp3_led1>;
};
&gsw_phy4 {
	pinctrl-names = "default", "gbe-led";
	pinctrl-0 = <&swp4_led0 &swp4_led1>;
	pinctrl-1 = <&swp4_led0 &swp4_led1>;
};
'''
if 'pcm0: pcm@1fbd0000' in s or '&usb0_phy {' in s:
    raise SystemExit('DTS already patched?')
s = s.rstrip() + '\n' + extra
dts.write_text(s)

# ---- black/01_leds: blue LAN1-4 LEDs ----
leds = SK / 'black/01_leds'
sub(leds,
    '\tucidef_set_led_netdev "lan1" "lan1" "mt7530-0:0f:green:lan-1" "lan1" "link tx rx"\n'
    '\tucidef_set_led_netdev "wan" "wan" "green:wan-online" "wan" "link tx rx"\n',
    '\tucidef_set_led_netdev "lan1" "lan1" "mt7530-0:0f:blue:lan-1" "lan1" "link tx rx"\n'
    '\tucidef_set_led_netdev "lan2" "lan2" "mt7530-0:0a:blue:lan-2" "lan2" "link tx rx"\n'
    '\tucidef_set_led_netdev "lan3" "lan3" "mt7530-0:0b:blue:lan-3" "lan3" "link tx rx"\n'
    '\tucidef_set_led_netdev "lan4" "lan4" "mt7530-0:0c:blue:lan-4" "lan4" "link tx rx"\n'
    '\tucidef_set_led_netdev "wan" "wan" "green:wan-online" "pppoe-wan" "link tx rx"\n')

# ---- new uci-defaults scripts ----
write(SK / 'black/94_alphawrt_wifi_he80', '''#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Default 5 GHz to 802.11ax HE80 while the MT7992 EHT80 hang is investigated.
for sec in $(uci -q show wireless | sed -n "s/^wireless\\.\\([^.]*\\)\\.band='5g'$/\\1/p"); do
	[ "$(uci -q get "wireless.$sec.htmode")" = "EHT80" ] || continue
	uci set "wireless.$sec.htmode=HE80"
	uci commit wireless
done
exit 0
''', 0o755)

write(SK / 'black/95_alphawrt_leds', '''#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Fix INT LED in fibre mode and migrate LAN LED config for existing overlays.
case "$(uci -q get network.wan.device)" in
pon*)
	uci -q set system.led_wan.dev='pppoe-wan'
	;;
esac

if [ "$(uci -q get system.led_lan1.sysfs)" = "mt7530-0:0f:green:lan-1" ]; then
	uci set system.led_lan1.sysfs='mt7530-0:0f:blue:lan-1'
fi

for spec in "lan2|mt7530-0:0a:blue:lan-2" "lan3|mt7530-0:0b:blue:lan-3" "lan4|mt7530-0:0c:blue:lan-4"; do
	name=${spec%%|*}
	sysfs=${spec#*|}
	uci -q get "system.led_$name" >/dev/null && continue
	uci set "system.led_$name=led"
	uci set "system.led_$name.name=$name"
	uci set "system.led_$name.sysfs=$sysfs"
	uci set "system.led_$name.trigger=netdev"
	uci set "system.led_$name.mode=link tx rx"
	uci set "system.led_$name.dev=$name"
done

[ -n "$(uci changes system)" ] && uci commit system
exit 0
''', 0o755)

write(SK / 'black/97_alphawrt_board_usb', '''#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Refresh alphawrt.board.usb (the Simple UI's Mobile page flag) after the USB
# host fix. 92_alphawrt_tether already ran once on the preserved SK overlay and
# stays deleted, so this needs a file name of its own.
flag=$(ls -d /sys/bus/usb/devices/usb* >/dev/null 2>&1 && echo 1 || echo 0)
[ "$(uci -q get alphawrt.board.usb)" = "$flag" ] && exit 0
uci -q set alphawrt.board=board
uci -q set alphawrt.board.usb="$flag"
uci -q commit alphawrt
exit 0
''', 0o755)

write(SK / 'black/96_alphawrt_filebrowser', '''#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Enable the packaged FileBrowser Quantum on :5000; leave dufs enabled for /dav/ WebDAV.
if [ -x /opt/filebrowser/filebrowser ]; then
	mkdir -p /mnt/usb
	/etc/init.d/filebrowser enable >/dev/null 2>&1 || true
fi
exit 0
''', 0o755)

# ---- FileBrowser Quantum package ----
fb = SK / 'black/extras/filebrowser-quantum'
write(fb / 'Makefile', '''# SPDX-License-Identifier: GPL-2.0-only
include $(TOPDIR)/rules.mk

PKG_NAME:=filebrowser-quantum
PKG_VERSION:=2.1.1
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/filebrowser-quantum
  SECTION:=net
  CATEGORY:=Network
  TITLE:=FileBrowser Quantum file manager for USB storage
endef

define Package/filebrowser-quantum/conffiles
/opt/filebrowser/config.yaml
endef

define Package/filebrowser-quantum/install
	$(INSTALL_DIR) $(1)/opt/filebrowser $(1)/etc/init.d $(1)/etc/hotplug.d/block $(1)/usr/local/bin $(1)/etc/config $(1)/mnt
	$(INSTALL_BIN) ./files/filebrowser $(1)/opt/filebrowser/filebrowser
	$(INSTALL_CONF) ./files/config.yaml $(1)/opt/filebrowser/config.yaml
	$(INSTALL_BIN) ./files/filebrowser.init $(1)/etc/init.d/filebrowser
	$(INSTALL_BIN) ./files/usb-mount.init $(1)/etc/init.d/usb-mount
	$(INSTALL_BIN) ./files/20-usb-mount $(1)/etc/hotplug.d/block/20-usb-mount
	$(INSTALL_BIN) ./files/usb-mount.sh $(1)/usr/local/bin/usb-mount.sh
endef

$(eval $(call BuildPackage,filebrowser-quantum))
''')

write(fb / 'files/config.yaml', '''http:
  port: 5000
  listen: "127.0.0.1"
  baseURL: "/"
  trustProxyHeaders: true
  trustedProxies:
    - "127.0.0.1"
server:
  database:
    path: /opt/filebrowser/filebrowser.sqlite
  cacheDir: /mnt/usb/.filebrowser-cache
  cacheDirCleanup: true
  numImageProcessors: 1
  maxArchiveSize: 512
  disableUpdateCheck: true
  indexSqlConfig:
    batchSize: 500
    cacheSizeMB: 8
    walMode: false
    startupIntegrityCheck: probe
  sources:
    - path: /mnt/usb
      name: usb
      config:
        defaultEnabled: true
        defaultPermissions:
          view: true
          download: true
          modify: true
          create: true
          delete: true
auth:
  methods:
    password:
      enabled: true
      adminUsername: nick
      minLength: 5
      signup: false
userDefaults:
  preview:
    image: true
    video: false
    audio: true
    models: false
    office: false
    highQuality: false
    popup: true
  account:
    permissions:
      share: true
''')

write(fb / 'files/filebrowser.init', '''#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

start_service() {
	if [ -b /dev/sda1 ]; then
		i=0
		while [ "$i" -lt 20 ] && ! grep -q ' /mnt/usb ' /proc/mounts; do
			sleep 1
			i=$((i + 1))
		done
	fi
	procd_open_instance
	procd_set_param command /opt/filebrowser/filebrowser -c /opt/filebrowser/config.yaml
	procd_set_param respawn 3600 5 0
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param limits nofile="4096 4096"
	procd_close_instance
}
''', 0o755)

write(fb / 'files/usb-mount.init', '''#!/bin/sh /etc/rc.common

START=95

start() {
	/usr/local/bin/usb-mount.sh /dev/sda1 >/dev/null 2>&1 &
}

boot() {
	start
}

stop() {
	sync
	umount /mnt/usb 2>/dev/null
}
''', 0o755)

write(fb / 'files/20-usb-mount', '''#!/bin/sh
# Auto-mount the first partition of a USB disk when it appears.
case "$ACTION" in
	add)
		case "$DEVNAME" in
			sd[a-z]1) /usr/local/bin/usb-mount.sh "/dev/$DEVNAME" >/dev/null 2>&1 & ;;
		esac
		;;
	remove)
		case "$DEVNAME" in
			sd[a-z]1)
				sync
				if grep -q " /mnt/usb " /proc/mounts; then
					umount /mnt/usb 2>/dev/null && logger -t usb-mount "unmounted /mnt/usb after removal of /dev/$DEVNAME"
				fi
				;;
		esac
		;;
esac
''', 0o755)

write(fb / 'files/usb-mount.sh', '''#!/bin/sh
# Mount a USB disk partition on /mnt/usb with ownership suitable for dufs (nobody).
# Usage: usb-mount.sh [device]   default: /dev/sda1
DEV=${1:-/dev/sda1}
MNT=/mnt/usb

log() { logger -t usb-mount "$*"; }

i=0
while [ ! -b "$DEV" ] && [ "$i" -lt 20 ]; do
	sleep 1
	i=$((i + 1))
done
[ -b "$DEV" ] || { log "$DEV not present"; exit 0; }

if grep -q " $MNT " /proc/mounts; then
	log "$MNT already mounted"
	exit 0
fi

mkdir /tmp/usb-mount.lock 2>/dev/null || exit 0
trap 'rmdir /tmp/usb-mount.lock 2>/dev/null' EXIT INT TERM HUP

mkdir -p "$MNT"

fs=""
head=$(dd if="$DEV" bs=1 count=128 2>/dev/null | hexdump -C 2>/dev/null)
case "$head" in
	*NTFS*) fs=ntfs3 ;;
	*EXFAT*) fs=exfat ;;
	*FAT*) fs=vfat ;;
	*)
		magic=$(dd if="$DEV" bs=1 skip=1080 count=2 2>/dev/null | hexdump -v -e '2/1 "%02x"' 2>/dev/null)
		[ "$magic" = "53ef" ] && fs=ext4
		;;
esac
if [ -z "$fs" ]; then
	log "$DEV unknown filesystem, not mounting"
	exit 1
fi

case "$fs" in
	ntfs3|exfat|vfat) opts="rw,uid=65534,gid=65534,umask=000,iocharset=utf8" ;;
	ext4) opts="rw" ;;
esac

if mount -t "$fs" -o "$opts" "$DEV" "$MNT"; then
	log "mounted $DEV ($fs) on $MNT"
else
	log "failed to mount $DEV ($fs) on $MNT"
	exit 1
fi
''', 0o755)

print('all-in patches applied')

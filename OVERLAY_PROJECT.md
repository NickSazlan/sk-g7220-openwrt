# Overlay Project — SK-G7220 Overlay, USB/Mobile + Phone Rebuild

**Date:** 2026-12-25  
**Project name:** *overlay project*  
**Status:** Build failed at final image assembly step; workflow fix prepared, rebuild pending.
**Devices:** Skyworth SK-G7220 Black (EN7581, 4×A53 1.3 GHz, 1 GiB RAM, Wi-Fi 7 MT7992) and main GN630V AX3000 (AN7529CT/EN7523, 2×A53 1.0 GHz 32-bit, 512 MB RAM, Wi-Fi 6 MT7916).

> Security note: passwords, tokens, keys, and the compiled default U-Boot password are deliberately omitted from this document. The flash backup contains raw bootloader data including vendor defaults and should be treated as sensitive.

---

## 1. What was achieved today

### 1.1 Correct SK-G7220 identification and official 0.7.1 flash

- Earlier source-bound checks were accidentally routed via `enp0s25` to the **main GN630V** because both routers use `192.168.1.1`.
- Binding to the Linux laptop USB Ethernet interface (`enx00e04c680038`, `SO_BINDTODEVICE` / `curl --interface`) confirmed the actual device:
  - `Skyworth SK-G7220 : 7581`
  - `board_name=skyworth,sk-g7220`, target `airoha/an7581`
  - MAC `0C:F0:7B:45:78:71`
  - Old pre-0.7.0 `OpenWrt SNAPSHOT r0+37288-f9bc9c7779` with early AlphaWRT UI
- Flashed official **`alphawrt-0.7.1-sk-g7220-tclinux-factory.bin`** (SHA256 `2f3ab0ea3b766fbc02f80fbb366d47e7156ad2d88c1c54e43345cdce753359a1`) using **AlphaWRT Rescue 0.1.0** multicast over `enx00e04c680038` with USB Ethernet static `192.168.1.2/24`.
- Bootloader returned `0C:F0:7B:45:78:71 (192.168.1.1): FLASHED: power it off and on`.
- After power-cycle, verified:
  - **AlphaWRT 0.7.1** `r39687+59-dad8b7a101`
  - Kernel `6.18.68`, build ID `a6c61a2c6268`
  - Root login works.

### 1.2 Bootloader/bank discovery

- `alphawrt.banks`/`alphawrt-bootbank` helper is **absent** on SK-G7220 0.7.1 (`banks` API returns empty strings).
- Original bank0 and bank1 both contained the same AlphaWRT 0.7.1 image (`HDRs`, `AlphaWRT-snapshot`, model `THN21`, length 33,135,007 B, CRC `e0761485`).
- **No stock firmware remains in either bank** on this unit.
- U-Boot serial console is accessible; the interactive U-Boot console has a login prompt (`UserName:`/`Password:`), unlike the older upstream doc claiming `ECNT>` with no login. Compiled-in vendor default credentials exist in the decompressed U-Boot default env; blank login fails; default login works. Credentials are not recorded here.
- U-Boot console command list captured in `/home/nick/alphawrt-skg7220-backup-20261225/uboot_help.txt`.

### 1.3 Storage analysis and custom 100 MiB overlay

- Original SK-G7220 0.7.1 layout: 2 MiB `ubifs` etc.; overlay was 45.1 MiB total / 42.7 MiB free.
- Built a custom DTB repack of the official 0.7.1 image:
  - removed `tclinux_slave`, `stock_data`, `ubifs` partitions
  - new **`alphawrt_data` = 0x03c80000–0x0a080000 (100 MiB)**
  - old 58 MiB region `0x0a280000–0x0dc80000` renamed **`alphawrt_old`**
  - kept `others` at `0x0a080000`, `art`, `reserved_bmt` unchanged
- Built with `mk_tclinux.py --version "AlphaWRT-0.7.1-repart"`, checked with `check_tclinux.py` (all checks passed):
  - `custom.bin` SHA256 `6fede37a6d567ddb5d8a5b4af116fcb1921aea3d591b199577b2ed87edf4db23`
  - 33,135,007 B, CRC `0x369eee37`
- Flashed via AlphaWRT Rescue multicast; bootloader replied `FLASHED`.
- First boot issue: UBI attached an old embedded `ubifs` volume inside new `mtd5`, so `rootfs_data` was missing and `mount_root` fell back to tmpfs.
  - Fixed live over temporary SSH: `ubidetach -d 0; ubiformat /dev/mtd5 -y; ubiattach -m 5 -d 0; ubimkvol /dev/ubi0 -N rootfs_data -m`.
  - Formatting created 800 good PEBs, 40 bad-block reserve, 756 LEBs = 95,993,856 B volume.
  - Rebooted; overlay mounted at `/overlay` on `/dev/ubi0_0`: **86,667,264 B total (~82.7 MiB), 82,120,704 B free (~78.3 MiB)**.
  - Restored original config from backup; removed temporary SSH key/backup tar; verified after reboot.
- Current MTD layout:
  ```text
  mtd0 bootloader 0x0–0x80000            512 KiB
  mtd1 tclinux 0x80000–0x3c80000          60 MiB
  mtd2 kernel 6 MiB (inside tclinux)
  mtd3 rootfs 54 MiB (inside tclinux)
  mtd4 rootfs_data 28.4 MiB (squashfs-split tail, unused)
  mtd5 alphawrt_data 0x3c80000–0xa080000 100 MiB
  mtd6 others 0xa080000–0xa280000           2 MiB
  mtd7 alphawrt_old 0xa280000–0xdc80000    58 MiB
  mtd8 art 0xdc80000–0xe000000            3.5 MiB
  mtd9 reserved_bmt 0xe000000–0x10000000  32 MiB
  ```
- Local artifacts on Linux_Laptop: `/tmp/alphawrt-repart/` (`custom.bin`, `official.bin`, `skg-backup.tar.gz`, `skg-backup-clean.tar.gz`, scripts, DTS files).
- Risks noted: no bank B fallback; future rescue reflash writes old bank1 area overlapping overlay start; preinit hardening added in workflow to auto-format if old embedded UBI volume found.

### 1.4 Side-by-side: SK-G7220 vs main GN630V

| Category | GN630V (main) | SK-G7220 |
|---|---|---|
| Firmware | AlphaWRT 0.7.0 `r38644+69-936a9a06c8` | AlphaWRT 0.7.1 `r39687+59-dad8b7a101` |
| Kernel | 6.18.64 | 6.18.68 |
| SoC/CPU | AN7529CT/EN7523, 2×A53, 32-bit | EN7581, 4×A53, aarch64 |
| RAM | 512 MB (~452 MB visible) | 1 GB (~819 MB visible) |
| Wi-Fi | MT7916 Wi-Fi 6 | MT7992 Wi-Fi 7 |
| Wired | 4× 1 GbE LAN | lan1 2.5G + lan2–5 1G; switchable GPON/2.5G Ethernet WAN |
| Overlay | 97.4 MB total, 48.8 MB free | 82.7 MB total, 78.3 MB free (after custom repartition) |
| Banks | Dual bank; bank A stock `7.3.267.700_v087`, bank B AlphaWRT 0.7.0; `alphawrt-bootbank` works | Single custom layout; no bank B; `alphawrt-bootbank` absent; both prior banks held 0.7.1 |
| Phone | Present: `board.voice=1`, `alphawrt-voice`, baresip/G.711/ctrl_tcp installed | Missing: no `alphawrt-voice`/baresip/EN7581 voice kmods; SLIC identified as **Si32192** |
| Mobile | Present: `board.usb=1`, USB host works (`usb1`, `usb2`) | Missing: `board.usb=0`, USB PHY/xHCI probe fails `-22` |
| USB storage | USB host works | Not detected; current image lacks storage kmods too |
| TR-069 | `alphawrt-cwmp` installed, `cwmp` enabled | `alphawrt-cwmp` installed, `cwmp` enabled, `cwmpd` running |
| Mesh | Capability present; currently `enabled=0` from earlier misrouted workaround | `enabled=1` (0.7.1 mesh security fix) |
| `bridger` | Included | Left out until ported (KIV) |
| Sysupgrade/in-place | Supported on GN630V | Only factory/rescue path; no sysupgrade image (KIV) |

### 1.5 Phone hardware identification (case opened)

- Photos of SK-G7220 board:
  - **U2 = Silicon Labs Si32192** (Si3219x family, ISI interface, no hardware DTMF) — supported by Gemtek XG2010G / `airoha_voip` precedent with firmware `si3219x_a_lcqc.fw` and proprietary ProSLIC API.
  - Photos 1–3 are Airoha EN8811H 2.5G Ethernet PHYs, not the SLIC.
- SK-G7220 Black has 1 FXS/TEL line, stock config `FxsNum '1'`, PCM block at `0x1fbd0000` (`pcm@bfbd0000` alias), GIC SPI 27, `pcm_spi` groups + `pcm_spi_cs1`; VoIP LED GPIO 23.
- Voice port plan from `docs/VOICE.md`:
  1. Identify SLIC (done: Si32192; BOM LCQC expectation)
  2. Build test kernel with voice/PCM kmods and DTS nodes; RAM-boot probe; requires serial UART (now working)
  3. Test `ProSLIC_Init`, hook/ring/audio
  4. Add DTS nodes + voice packages to seed, build, flash.
- Current workflow includes Gemtek `package/kernel/airoha-voice` (patched for SK), voice DTS block copied/adapted from XG2010G, `alphawrt-voice` + baresip packages.

### 1.6 UART / U-Boot access

- Adapter: **CP2102** USB-UART on Linux_Laptop `/dev/ttyUSB0`, 115200 8N1.
- J101 wiring (no solder; press-fit pins): adapter GND→board GND, adapter TXD→board RX, adapter RXD/RXI→board TX; **no VCC/3V3/+5V**. Case header J101 has 4 plated holes.
- UART verified bidirectionally multiple times:
  - clean boot log capture
  - newline probe opens BusyBox/AlphaWRT root console shell
  - U-Boot interactive login works; commands `version`, `reset`, `help` verified.
- One earlier test sent keys late and left U-Boot at `Password:`; recovered by power-cycle. `uboot_help.txt` captured.
- U-Boot environment: `others` has only bootflag byte; bootloader env lives in `mtd0` env area (default creds compiled in decompressed U-Boot; env in flash had no username/password).
- U-Boot has `flash erase/read/write`, `tftpboot`, `loady`, `mtd`, `bootflag`, `mw/mm/md`, etc. (see `uboot_help.txt`).

### 1.7 Full flash backup

- Dumped all non-overlapping partitions read-only via temporary device-bound SSH to Linux_Laptop:
  - Directory: `/home/nick/alphawrt-skg7220-backup-20261225/`
  - Files: `mtd0.bin` (512K), `mtd1.bin` (60M), `mtd5.bin` (100M), `mtd6.bin` (2M), `mtd7.bin` (58M), `mtd8.bin` (3.5M), `mtd9.bin` (32M)
  - Total 268,435,456 B = 256 MiB; sizes verified; `SHA256SUMS`, `mtd_info.txt`, `mtd_expected_sizes.txt`, `uboot_help.txt` saved.
  - Key hashes: mtd0 `02391f45…e91c6`, mtd1 `3fe300d2…0deeb`, mtd5 `ff76295d…d26b7`, mtd6 `9f25af19…7565b2`, mtd7 `f14c6500…d2d0e`, mtd8 `74c32fc4…701814`, mtd9 `d2640dc1…ace161`.
- Temporary SSH key removed each time; `/etc/dropbear` verified only host keys remain. No flash writes during backup.

### 1.8 Safe Option 3 experiment (invalid bootflag)

- Tested changing `mtd6` (`others`) byte 0 from ASCII `'0'` (0x30) to `'2'` (0x32) using UART root shell (`flash_erase` + `nandwrite` at offset 0), then reboot.
- U-Boot output:
  ```text
  flash_base:0x0; avalable_size:0xe000000, reservearea_size:0x40000,
  block size:14, IMG_BOOT_FLAG_OFFSET:0x340000
  (flag != 0 && flag != 1) --> boot from Master
  bootflag==0 --> booting from Main Image
  ...
  Starting kernel ...
  ```
- **Result: PASS** — U-Boot treats an invalid bootflag as Master/Main fallback; main image boots normally.
- Restored byte to `'0'`; verified `30 ff ff ff`; rebooted; router HTTP 200 build `a6c61a2c6268`.
- Implication for Option 3 (160 MiB merge): U-Boot bootflag behavior is not a blocker if `others` is absorbed into the merged UBI, **provided `bootflag swap` is never used** and WAN flag is relocated for Linux/DTS.

### 1.9 Option 3 study — full 160 MiB merged overlay

- What uses `others`: bootflag byte 0 (U-Boot), WAN flag at last 128 KiB block offset `0x1e0000` (kernel driver `airoha_eth.c` + `alphawrt-wan-mode` script via DTS `alphawrt,wan-flag-mtd="others"`). `others` actual dump: byte 0 `0x30`, all other bytes `0xFF`; currently fibre mode (no `wan=ethernet`).
- Proposed Option 3 layout:
  - `alphawrt_data` = `0x03c80000–0x0dc80000` = **160 MiB** (absorbs old `others` + `alphawrt_old`)
  - move WAN flag to a **128 KiB `others` partition in free art tail**: art data non-FF ends at offset `0x32038f`; free eraseblocks `0x340000–0x380000`; e.g. shrink `art` to `0x340000` and create `others` `0xdfc0000–0xdfe0000` (or 0xdfe0000–0xe000000 depending layout; verify alignment)
  - patch `alphawrt-wan-mode` offset from `0x1e0000` to `0`; kernel driver reads last 128 KiB block of new partition
  - preinit hardening already present
  - keep U-Boot untouched; avoid `bootflag swap`; expect invalid bootflag fallback to Master
- Expected gain: raw 160 MiB vs 100 MiB → roughly 125–130 MiB free overlay (about +50 MiB over current 78.3 MiB free).
- Risks: future rescue reflash writes old bank1 region (`0x3c80000`) inside merged overlay and preinit will reformat/wipe the whole overlay; no stock/bank B; U-Boot bootflag byte sits in UBI PEB 0 and must remain invalid (UBI EC header `'U'` = invalid → harmless); avoid U-Boot `flash`/`bootflag` commands touching 0xa080000; requires another full rebuild/reflash and config backup/restore.

### 1.10 GitHub Actions build pipeline

- Repo: `NickSazlan/sk-g7220-openwrt` (fork of RemixWrt; main untouched), branch **`alphawrt-usb-phone`**
- Workflow: `.github/workflows/alphawrt-skg7220-usb-phone.yml`
  - triggers: `workflow_dispatch` + `push` to `alphawrt-usb-phone`
  - clones:
    - `idiazraz/alphawrt-sk-g7220` `v0.7.1` → `src/alphawrt-sk-g7220`
    - `idiazraz/gn630v-alphawrt` `v0.7.1` → `src/alphawrt`
    - `naoki66/ImmortalWrt-for-Gemtek-brightspeed` sparse `package/kernel/airoha-voice` → `src/alphawrt-sk-g7220/black/extras/airoha-voice`
  - downloads official factory image, verifies SHA256, extracts first 0x2000 bytes → `black/stock-fmt/prefix-2000.bin`
  - patches:
    - Gemtek voice package Makefile DEPENDS → `@TARGET_airoha_an7581`
    - `black/build.sh`: copies extras/airoha-voice into `package/kernel/airoha-voice`
    - `black/config.seed` additions: `alphawrt-voice`, `baresip`, `baresip-mod-g711`, `baresip-mod-ctrl_tcp`, `kmod-airoha-en7581-pcm-spi`, `airoha-voice-ctl`, `kmod-usb-storage`, `kmod-usb-storage-uas`, `kmod-fs-vfat`, `kmod-fs-exfat`, `kmod-fs-ntfs3`, `block-mount`
    - DTS: 100 MiB overlay layout; USB PHY fix (`&usb0_phy { airoha,scu=<&scuclk>; airoha,serdes-port=<AIROHA_SCU_SERDES_USB1>; }`); Si32192 voice nodes (`pcm0@1fbd0000`, `isi0@1fbd1000`, `proslic@0`, `pcm_spi_pins`)
    - `black/79_alphawrt_ubi`: attach/check volume 0 name; if not `rootfs_data` (old embedded UBI e.g. `ubifs`), `ubidetach`, `ubiformat`, `ubiattach`, recreate rootfs_data
  - builds with `sh black/build.sh $GITHUB_WORKSPACE/src/openwrt`, uploads artifacts `alphawrt-skg7220-usb-phone`.
- GitHub token: fine-grained PAT created via browser sudo mode, scoped to `NickSazlan/sk-g7220-openwrt`, permissions Actions/Contents/Workflows read+write, Metadata read-only; expires Jan 24 2027; stored only in `C:\Users\NICK HP\AppData\Local\Temp\opencode\gh-token.txt` (not printed here; sensitive).

**Build run history**
1. `51769420417` — push/initial: failed (0 jobs; workflow YAML indentation error around multi-line Python strings).
2. `51769619733` — fixed YAML + push trigger: failed after ~26 min clone/rebase; `cp: cannot stat .../black/extras/airoha-voice`; fix path from repo-root `extras` to `black/extras`.
3. `51772969315` — path fix: **compile succeeded through packages/kernel/rootfs and generated** `bin/targets/airoha/an7581/alphawrt-airoha-an7581-skyworth_sk-g7220-black-initramfs-uImage.itb`, then failed only at final factory assembly:
   ```text
   FileNotFoundError: [Errno 2] No such file or directory:
   '.../src/alphawrt-sk-g7220/black/../backup/flash/sk-g7220-black-tclinux-factory.bin'
   ```
   Cause: `mk_tclinux.py` writes to `black/../backup/flash/`, directory missing on clean runner.
   **Fix needed:** add `mkdir -p src/alphawrt-sk-g7220/backup/flash` before build; rebuild will produce both initramfs and factory image.
   Logs saved locally: `C:\Users\NICK HP\AppData\Local\Temp\opencode\skg_run_51772969315.logs.zip`.

### 1.11 USB Ethernet flapping investigation

- Realtek RTL8153 (`0bda:8153`, driver `r8152`) on Linux laptop.
- Earlier **326** USB disconnect/reset events accumulated on USB port `4-4`; real disconnects every ~3–10s, device numbers climbing to 122; one `Failed to read 4 bytes at 0xc010/0x0100 (-110)`.
- Adapter was moved/replugged to port `4-3` (device 123); 60-second monitor: 12/12 link UP, event count unchanged 326→326, 1000 Mb/s; `power/control=on`, `runtime_status=active` (autosuspend not active).
- Conclusion: physical USB-side issue on port 4-4/cable, not driver/autosuspend; keep adapter in port 4-3; cable may still be sensitive.

### 1.12 User decisions (overlay project)

- **Phone/Mobile/USB storage:** waiting on build fix/rebuild.
- **Stock/bank switch:** no stock needed; use space to enlarge overlay if possible (current 100 MiB; Option 3 160 MiB if safe).
- **Sysupgrade/in-place update:** KIV.
- **`bridger`:** KIV.
- **Live Wi-Fi/GPON testing:** user will migrate/test soon.
- **Option 3 sequencing:** after current 100 MiB USB+Phone build is validated, then prepare Option 3 (160 MiB) as a second rebuild/flash.

---

## 2. Current status

- SK-G7220 is running custom 100 MiB AlphaWRT 0.7.1 image, overlay 82.7 MiB / 78.3 MiB free, bootflag restored to `'0'`, UART root console works, full 256 MiB flash backup saved. USB Ethernet on Linux laptop port `4-3`.
- GitHub build `51772969315` completed with **failure only at final factory image path**; initramfs compiled successfully but artifact upload was skipped because the step failed.
- Workflow needs a one-line fix and rebuild:
  - add `mkdir -p src/alphawrt-sk-g7220/backup/flash` in the Fetch step (or before `mk_flash_image`).

## 3. Next steps

1. **Fix workflow** (`mkdir -p backup/flash`) and push a single commit; rerun (build ~1h45m on clean runner; consider ccache/caching later).
2. Download artifacts; verify initramfs and factory image hashes/check_tclinux.
3. **RAM-boot initramfs via U-Boot/UART** (TFTP server on Linux_Laptop; U-Boot `tftpboot`/`bootm`; use `tools/tftp_chunk_boot.py` or lockstep TFTP; reference upstream `tools/run_ramboot.sh`; UART console verified).
4. Test USB PHY/Mobile/host, USB storage, voice Si32192; then flash 100 MiB factory image via AlphaWRT Rescue multicast; restore config backup; verify overlay 100 MiB and hardware.
5. **Then Option 3**: modify DTS to 160 MiB merged overlay + 128 KiB art-tail `others` + `alphawrt-wan-mode` offset 0; rebuild; RAM-boot test; rescue flash; restore config; note rescue reflash will wipe merged overlay; avoid U-Boot `bootflag swap`.
6. Rotate/delete sensitive temp token files when no longer needed; keep `gh-token.txt` out of docs/commits.

## 4. Open risks / not verified

- Build not yet successful; voice/USB changes untested on hardware.
- Modern proprietary Si3219x driver + SK-specific DTS pinmux settings are copied from Gemtek XG2010G precedent; may need tuning for SK board (audio levels, slot skew, reset timing).
- USB PHY DTS fix assumed sufficient; xHCI probe not yet tested on rebuilt kernel.
- USB storage modules included in next build but untested.
- Custom 100 MiB layout has no bank B/stock fallback; rescue reflash may wipe overlay.
- Option 3 bootflag experiment passed, but full 160 MiB merge untested; WAN-mode flag relocation and art-tail partition writing untested.
- `others` WAN flag currently fibre; make sure not to enable Ethernet WAN without relocating flag on Option 3.
- Main GN630V mesh remains `enabled=0` due earlier accidental workaround; update main GN630V to 0.7.1 before re-enabling (security fix).
- Full flash backup exists only on Linux_Laptop (`/home/nick/alphawrt-skg7220-backup-20261225/`) and contains sensitive bootloader data; no Windows copy made.
- USB Ethernet r8152 flapping earlier on port 4-4; keep port 4-3/cable secure; serial console is reliable recovery path.

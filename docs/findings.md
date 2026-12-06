# Debugging notes: the X1C Gen 14 camera on Ubuntu 26.04

Everything below was measured on one machine (21V7, Ubuntu 26.04) while
getting the camera reliable, and is written down so the next person can
skip the dead ends. Companion to the Arch-side write-up in
[ocewers/x1c14-camera-imx471](https://github.com/ocewers/x1c14-camera-imx471),
which covers the hardware identification story; this document covers
the Ubuntu-specific layers and adds independent confirmation of the
image-quality findings.

## Hardware

- Sensor: **Sony IMX471** behind ACPI HID `TBE20A0` (status `_STA=0xF`
  when healthy - check `/sys/bus/acpi/devices/TBE20A0:00/status`
  first). 1928x1088 mode, 4 CSI2 lanes, link freq 200 MHz.
- Capture: Intel **IPU7** (PCI 8086:b05d), staging driver since 6.17,
  firmware `intel/ipu/ipu7ptl_fw.bin`, 32 raw capture nodes.
- Userspace: libcamera **simple pipeline + soft ISP** (GPU debayer via
  EGL) -> PipeWire (portal apps) + v4l2-relayd (V4L2 apps). The
  hardware ISP (PSYS) is proprietary and not part of the open stack.

## The three boot races (all fixed by the boot service)

### 1. IPU7 firmware race (initrd)

Ubuntu 26.04 ships `ipu7ptl_fw.bin` only as `.zst`. The kernel's
compressed-firmware fallback fails for it **early in boot** (ENOENT),
and a failed PCI probe is final for the whole boot:

```
intel-ipu7 0000:00:05.0: Direct firmware load for intel/ipu/ipu7ptl_fw.bin failed with error -2
intel-ipu7 0000:00:05.0: probe with driver intel-ipu7 failed with error -2
```

Fix: keep a plain decompressed copy next to the `.zst`. The kernel
loads the plain file and everything works. (The failure is
boot-timing-dependent - a manually triggered `modprobe` after boot
loads the same file fine, which makes this race very confusing.)

### 2. Sensor endpoint race

`imx471` can autoload before `intel-ipu7` has connected the sensor in
ipu-bridge (which attaches the CSI2 endpoint fwnode). The probe fails:

```
imx471 i2c-TBE20A0:00: error -EINVAL: parsing endpoint failed
```

Fix: `softdep imx471 pre: intel_ipu7 intel_ipu7_isys ...` - and if it
still loses, reload after boot (the bridge is always up by then).

### 3. The clk leak that poisons a whole boot

The nasty one: after ANY failed `imx471` probe (e.g. race #2), a
`clk-i2c-TBE20A0:00` clock registration leaks into the live kernel:

```
imx471 i2c-TBE20A0:00: error -EEXIST: failed to register clk 'clk-i2c-TBE20A0:00'
```

Every later probe in that boot fails with -EEXIST, no matter how often
you reload. Nothing userspace can do; the boot is dead for the camera.
Fix: **blacklist** the autoload (the service's explicit `modprobe` by
name ignores the blacklist) so the first probe of every boot happens
only after the bridge is ready. If you ever see the EEXIST line,
reboot - and make sure the softdep/blacklist files are in place.

The installed `imx471-sensor-defaults.service` heals all three races
at boot: it reloads the IPU7 stack if `/dev/media0` is missing, then
rebinds the sensor if needed, applies exposure/gain defaults, and
restarts the relay.

## Userspace plumbing on Ubuntu

- **Chrome/Chromium (deb) do not use the camera portal.** They
  enumerate `/dev/video*` directly, so the raw IPU7 nodes (or nothing)
  is all they see. Hence the v4l2loopback relay: `v4l2-relayd` from the
  Ubuntu archive, fed by `libcamerasrc` (NV12 1920x1080).
- **`videorate drop-only=true skip-to-first=true` is required** in the
  relay source config. `v4l2-relayd` hardcodes `sync=TRUE` on its input
  appsink; libcamerasrc's raw sensor timestamps pace that to ~2-5 fps.
  `videorate` restamps onto a clean 30 fps grid. (Found by reading the
  daemon source: `backend_pipeline_create()` in `v4l2-relayd.c`.)
- **Two systemd drop-ins for the stock unit**: `sync=false` on the
  output `v4l2sink` (same symptom, other end - measured 30.00 fps
  after) and `DeviceAllow=char-dma_heap` (the unit's `DevicePolicy=
  closed` blocks the soft ISP's dma-buf allocator; without it the
  stream stalls after the splash frame).
- **WirePlumber exports the 32 raw IPU7 nodes** as broken cameras;
  a `monitor.v4l2.rules` fragment disables them by name pattern.
- Do not stack drop-ins that create ordering cycles with
  `After=multi-user.target` services - systemd silently deletes the
  job (cost an hour: relayd never started, "camera not detectable").

## Image quality: three findings (measured)

### 1. The grid was highlight clipping, not the CFA

Symptom: a 2x2 checkerboard "grid" plus a color cast in the picture.
Suspicion was a Bayer-phase mismatch (the flip controls of the driver
rotate the declared CFA order), and GRBG/GBRG candidate builds were
tested - they made the image **magenta/purple**, disproving the theory
and confirming the upstream `RGGB` declaration. The real cause:

`digital_gain=512` (2x, set earlier for brightness) multiplies the
10-bit raw **before** debayering. Bright scenes clip above half-scale;
blown Bayer data demosaics into exactly a 2x2 grid + cast.

Measured (same scene, only digital gain changed):

| digital gain | clipped pixels | checkerboard amplitude |
|---|---|---|
| 512 (2x) | 15.0% | ~22 (rows), ~50 (cols) |
| 256 (1x) | 0.0% | 0.3 / 0.1 |

Rule: **digital gain stays 1x**; brightness is traded with frame rate
(`vertical_blanking`) instead.

### 2. Raw-parity CFA analysis (the method, and the trap)

Read the raw stream (`cam --stream role=raw,width=1928,height=1088`),
then compute per-parity-class means `(y&1, x&1)` on an unsaturated
uniform target (a dimmed phone screen works; at full brightness the
green classes clip and *every* conclusion inverts - that trap cost a
day):

- classes (0,1) and (1,0) clip first on a white target ->
  they are the two greens -> greens on the **anti-diagonal** ->
  CFA is RGGB or BGGR, matching the driver's declaration.
- A GRBG-declared module on this truth puts green pixels into the R
  and B outputs -> R~B~green-response -> **magenta** (hue 320 measured
  on a live webcamtest). If your image is purple/magenta, the driver
  build is wrong, not the sensor.

### 3. The tuning file matters

libcamera's soft ISP without `imx471.yaml` renders green (measured
R/G=0.82, B/G=0.86 before tuning; ~neutral after). The file is
hand-calibrated per-module upstream - see the notes in it before
adjusting.

## -43 kernel audio regression

**Kernel 7.0.0-43-generic (Ubuntu 26.04, resolute-updates) kills all
audio on this laptop. 7.0.0-42-generic works.**

Boot-by-boot matrix (journal, all on the same machine):

| boot | kernel | sound card |
|---|---|---|
| Nov 8 (all) | 7.0.0-42 | created |
| Nov 10 onwards (every boot incl. cold boot) | 7.0.0-43 | never created |

Failure chain on -43 (from `journalctl -k`):

```
cs35l56 sdw:0:2:01fa:3563:01:0: Could not get spk-id-gpios package: -22
cs35l56 ... 01fa-spk-id-gpios-onchip not found in mipi-sdca-function-expansion-subproperties
cs35l56 ... DSP system name: '(null)'
cs35l56 ... Cirrus Logic CS35L63 Rev A1 OTP1 fw:2.3.1 (patched=0)
sof_sdw sof_sdw: ASoC: CODEC DAI cs35l56-ot25 not registered   [repeats forever]
```

The amps enumerate and answer on SoundWire (OTP reads fine), but the
SDCA function-expansion property lookup fails, so the codec DAI the SOF
function-topology expects (`cs35l56-ot25`) never registers and the
machine driver never creates the card -> PipeWire shows "Dummy Output".
Warm **and cold** boots fail identically (it is not chip state), and
unbinding/rebinding the amps or the whole audio PCI function reproduces
the same stall. The module sets in both kernels contain the same
strings; the behavioral difference is inside the kernel's SDCA property
handling.

Workaround: pin GRUB to the -42 kernel:

```
GRUB_DEFAULT="Advanced options for Ubuntu>Ubuntu, with Linux 7.0.0-42-generic"
```

(and do not `apt autoremove` until the fix lands - that removes -42).

## Measurement cheatsheet

```
# sensor state
v4l2-ctl -d /dev/v4l-subdevN --get-ctrl=exposure,vertical_blanking,analogue_gain,digital_gain

# raw frames (stride = 3904 bytes/line, u16 LE per pixel)
cam -c 1 -s role=raw,width=1928,height=1088 --capture=4 --file=raw-#.bin

# loopback sanity: 30 fps and real content?
v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=240

# grid metric on a captured NV12 frame (python):
# row/col means per parity class; |even-odd| > ~5 = grid artifact
```

## Open items

- IR camera (`TBE20A1`, ST VD55G1): see
  [jriff/x1c14-ir-vd55g1](https://github.com/jriff/x1c14-ir-vd55g1).
- The -43 audio regression: worth a proper Launchpad report with the
  boot matrix above; sound came back on -42 immediately.
- Once Ubuntu ships a kernel with in-tree `imx471` (>= 7.3 expected),
  drop the DKMS package and the modprobe files.
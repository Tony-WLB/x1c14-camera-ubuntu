# Ubuntu 26.04 support for the ThinkPad X1 Carbon Gen 14 camera (Sony IMX471 / Intel IPU7)

One-command enablement of the built-in MIPI camera on the ThinkPad X1
Carbon Gen 14 (Panther Lake) under Ubuntu 26.04, including the
boot-reliability fixes, userspace plumbing and image-quality tuning that
the stock distro does not have yet.

Sibling of [ocewers/x1c14-camera-imx471](https://github.com/ocewers/x1c14-camera-imx471)
(the Arch/Omarchy take) - this repo carries the same upstream driver
source and adds the Ubuntu packaging plus everything learned getting it
reliable on Ubuntu. Full debugging story in
[docs/findings.md](docs/findings.md).

Tested on: X1 Carbon Gen 14 (type 21V7), Ubuntu 26.04, kernels
7.0.0-42-generic and 7.0.0-43-generic.

## Quick start

```bash
git clone https://github.com/Tony-WLB/x1c14-camera-ubuntu.git
cd x1c14-camera-ubuntu
sudo bash scripts/install-ubuntu.sh
systemctl --user restart pipewire wireplumber
```

The camera then works in:

- **classic V4L2 apps** (Chrome .deb, Chromium, Zoom, ...) via a
  v4l2loopback device labelled **"Virtual Camera"** (NV12 1920x1080),
  fed by a relay from libcamera
- **PipeWire/portal apps** (Firefox snap, GNOME apps) as
  **"Internal front camera"**

## What gets installed

| Piece | Why it is needed |
|---|---|
| `imx471.ko` via DKMS (built for **all** installed kernels) | The sensor driver exists only in linux-next (mainline expected ~7.3); Ubuntu kernels have none. Building for every kernel prevents stale-module surprises after `apt upgrade` switches kernels. |
| plain `ipu7ptl_fw.bin` | 26.04 ships only the `.zst`; the kernel's compressed-firmware path fails for it **at boot**, which kills the IPU7 probe permanently for that boot. |
| modprobe `softdep` + `blacklist` | `imx471` can win the udev race against `ipu-bridge`, fail its probe (`-EINVAL`) **and leak a clock registration**, after which it can never bind again in that boot (`-EEXIST`). Autoload is therefore disabled; a systemd service loads it once the IPU7 stack is up. |
| `imx471-sensor-defaults.service` | Boot-time self-heal: reloads the IPU7 stack if the firmware race hit, rebinds the sensor if the race poisoned it, applies exposure/gain defaults, then restarts the relay. |
| v4l2-relayd + drop-ins (`sync=false`, `DeviceAllow=char-dma_heap`) | Chrome & co. still enumerate `/dev/video*` directly. The relay feeds the libcamera stream into a loopback device. The stock Ubuntu unit needs both drop-ins or you get ~3 fps (sink clock-sync) or a stalled stream (dma-buf sandbox). `videorate drop-only=true` in the source config is likewise mandatory - see findings. |
| WirePlumber rule | The 32 raw IPU7 capture nodes would otherwise show up in apps as 32 broken cameras. |
| `tuning/imx471.yaml` | Color-correction matrix for libcamera's soft ISP; without it the image renders green. |
| Sensor defaults (15.6 fps + analog gain 800, digital gain **1x**) | libcamera 0.7's soft ISP has no sensor helper for imx471, so its AE only controls exposure. **Digital gain must stay 1x** - 2x clips bright scenes *before* debayering and blown Bayer data demosaics into a visible grid + color cast (measured: 15% clipped pixels with grid amplitude ~50, 0% and ~0.1 at 1x). |

## Known issues

- **Kernel 7.0.0-43 regresses all audio on this laptop** (CS35L63
  SoundWire amps: `cs35l56` probe stalls, sound card never created,
  "Dummy Output"). 7.0.0-42 works. Pin GRUB to -42 until a fixed kernel
  lands - details and evidence in [docs/findings.md](docs/findings.md#43-kernel-audio-regression).
- Low light: the image gets dim and noisy (small sensor + no AE gain
  control). If it is too dark, raise `vertical_blanking` in
  `/usr/local/sbin/imx471-sensor-defaults.sh` (e.g. 5420 for ~10.6 fps
  and ~40% more light). Never raise `digital_gain`.
- libcamera logs harmless warnings for this driver (crop rectangle,
  missing sensor helper) - the ISP falls back to safe defaults.
- The IR camera (ACPI `TBE20A1`, ST VD55G1) is not covered here; see
  [jriff/x1c14-ir-vd55g1](https://github.com/jriff/x1c14-ir-vd55g1) for
  that work.

## When the driver lands in your kernel

The IMX471 series (Kate Hsuan) is expected mainline around 7.3. Once
`modinfo imx471` resolves to a path under `kernel/` on your running
kernel, the DKMS package becomes redundant: remove it with
`sudo dkms remove imx471/1.0 --all` and drop the modprobe files; the
userspace half of this repo (relay, service, tuning) still applies
until Ubuntu's camera stack catches up.

## Credits

- **Kate Hsuan (Red Hat)** - the upstream IMX471 driver + ipu-bridge
  enablement series (msg-id `20260629074026.35490-1-hpa@redhat.com`);
  the `patches/` directory carries it verbatim for provenance.
- **[ocewers/x1c14-camera-imx471](https://github.com/ocewers/x1c14-camera-imx471)**
  - the Arch/Omarchy implementation this repo started from: the
  `avdd` supply patch, the relayd tuning, the `videorate`/`sync`
  insights and the color tuning file all originate there. Read its
  README for the hardware identification story (TBE20A0 = IMX471, not
  OV08X40 as publicly documented).
- Everyone in the
  [Omarchy issue](https://github.com/omacom/omarchy/issues/6000) thread
  (ocewers, jriff, mrhpearson) for the community groundwork.

## License

- Kernel module source and patches: **GPL-2.0** (upstream authorship
  preserved - see file headers and `patches/`).
- Scripts and configs in this repo: **GPL-2.0**.
- `tuning/imx471.yaml`: **CC0** (from upstream).
- Documentation: **CC-BY-4.0**.
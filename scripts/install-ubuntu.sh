#!/usr/bin/env bash
# One-command installer: built-in MIPI camera on the ThinkPad X1 Carbon
# Gen 14 (Sony IMX471 / ACPI TBE20A0, Intel IPU7) on Ubuntu 26.04.
#
# Idempotent - safe to re-run and to run after kernel updates.
# Run with:  sudo bash scripts/install-ubuntu.sh
#
# Layers installed (each independently necessary - see docs/findings.md):
#   1. host packages (DKMS, loopback, relay daemon, PipeWire/GStreamer plugins)
#   2. plain IPU7 firmware (26.04's .zst copy is not loadable at boot)
#   3. imx471.ko via DKMS, built for EVERY installed kernel
#   4. modprobe policy: softdep (bind order) + blacklist (no autoload)
#   5. v4l2-relayd: feeds the camera into a v4l2loopback device for
#      classic-V4L2 apps (Chrome .deb, Zoom, ...), with the sync=false
#      and dma-buf drop-ins the stock Ubuntu unit needs
#   6. WirePlumber rule: hide the 32 raw IPU7 capture nodes from apps
#   7. libcamera soft-ISP color tuning file
#   8. boot self-heal service (fixes two boot races + applies exposure
#      defaults + restarts the relay)
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DKMS_NAME="imx471"
DKMS_VER="1.0"
SRC="/usr/src/${DKMS_NAME}-${DKMS_VER}"

echo "==> [1/8] Host packages"
export DEBIAN_FRONTEND=noninteractive
apt-get install -y --no-install-recommends \
    "linux-headers-$(uname -r)" \
    dkms v4l2loopback-dkms v4l2-relayd \
    libspa-0.2-libcamera gstreamer1.0-libcamera \
    >/dev/null

echo "==> [2/8] IPU7 firmware: plain file next to the .zst"
# Ubuntu 26.04 ships only ipu7ptl_fw.bin.zst; the kernel's compressed-
# firmware path fails for it at boot (ENOENT), which kills the IPU7 PCI
# probe permanently for that boot. A plain decompressed copy loads fine.
FW=/usr/lib/firmware/intel/ipu/ipu7ptl_fw.bin
if [ ! -f "$FW" ]; then
    zstd -d "${FW}.zst" -o "$FW"
fi

echo "==> [3/8] Driver: DKMS package (built for all installed kernels)"
install -d "$SRC"
install -m 0644 "$REPO/src/imx471.c" "$SRC/imx471.c"
cat > "$SRC/Makefile" <<'EOF'
obj-m += imx471.o
KVER ?= $(shell uname -r)
KDIR := /lib/modules/$(KVER)/build
all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules
EOF
cat > "$SRC/dkms.conf" <<EOF
PACKAGE_NAME="$DKMS_NAME"
PACKAGE_VERSION="$DKMS_VER"
BUILT_MODULE_NAME[0]="$DKMS_NAME"
DEST_MODULE_LOCATION[0]="/updates"
MAKE[0]="make"
AUTOINSTALL="yes"
EOF
# rebuild from scratch for every kernel so no stale build survives
dkms remove "$DKMS_NAME/$DKMS_VER" --all >/dev/null 2>&1 || true
dkms add    "$DKMS_NAME/$DKMS_VER" >/dev/null 2>&1 || true
for kdir in /lib/modules/*-generic; do
    k="$(basename "$kdir")"
    [ -e "$kdir/build/Makefile" ] || continue
    dkms build   "$DKMS_NAME/$DKMS_VER" -k "$k" >/dev/null 2>&1 || true
    dkms install "$DKMS_NAME/$DKMS_VER" -k "$k" >/dev/null 2>&1 || true
    echo "    built+installed for $k"
done

echo "==> [4/8] modprobe policy (bind order + no udev autoload)"
cat > /etc/modprobe.d/imx471-load-order.conf <<'EOF'
# imx471 must not probe before intel-ipu7 has connected the sensor in
# ipu-bridge (that attaches the CSI2 endpoint fwnode to TBE20A0:00).
# If it wins the udev race, endpoint parsing fails with -EINVAL AND
# leaks the clk-i2c-TBE20A0:00 clock registration into the kernel -
# after which every later probe fails with -EEXIST and the camera
# stays dead for the whole boot.
softdep imx471 pre: intel_ipu7 intel_ipu7_isys intel_skl_int3472_common intel_skl_int3472_discrete
EOF
cat > /etc/modprobe.d/imx471-no-autoload.conf <<'EOF'
# Never let udev autoload imx471 at boot (see imx471-load-order.conf
# for the race it loses). imx471-sensor-defaults.service loads it
# explicitly once the IPU7 stack is up; modprobe by name ignores the
# blacklist.
blacklist imx471
EOF

echo "==> [5/8] v4l2-relayd (loopback camera for classic V4L2 apps)"
install -d /etc/v4l2-relayd.d
install -m 0644 "$REPO/configs/relayd-x1c14.conf" /etc/v4l2-relayd.d/x1c14.conf
install -d /etc/systemd/system/v4l2-relayd@.service.d
install -m 0644 "$REPO/configs/relayd-98-sync.conf"  \
    /etc/systemd/system/v4l2-relayd@.service.d/98-sync.conf
install -m 0644 "$REPO/configs/relayd-99-dmabuf.conf" \
    /etc/systemd/system/v4l2-relayd@.service.d/99-dmabuf.conf
systemctl enable v4l2-relayd.service >/dev/null 2>&1 || true

echo "==> [6/8] WirePlumber rule (hide raw IPU7 capture nodes)"
install -d /etc/wireplumber/wireplumber.conf.d
install -m 0644 "$REPO/configs/wireplumber-51-hide-ipu7-isys.conf" \
    /etc/wireplumber/wireplumber.conf.d/51-imx471-hide-ipu7-isys.conf

echo "==> [7/8] libcamera soft-ISP tuning file (colors)"
install -D -m 0644 "$REPO/tuning/imx471.yaml" \
    /usr/share/libcamera/ipa/simple/imx471.yaml

echo "==> [8/8] Boot self-heal service"
install -m 0755 "$REPO/scripts/imx471-sensor-defaults.sh" \
    /usr/local/sbin/imx471-sensor-defaults.sh
install -m 0644 "$REPO/configs/imx471-sensor-defaults.service" \
    /etc/systemd/system/imx471-sensor-defaults.service
systemctl daemon-reload
systemctl enable imx471-sensor-defaults.service >/dev/null 2>&1

echo "==> Bringing the camera up now (no reboot needed)"
systemctl restart imx471-sensor-defaults.service
systemctl restart v4l2-relayd@x1c14.service

echo
echo "==> Sensor status:"
if ls /sys/bus/i2c/drivers/imx471/ 2>/dev/null | grep -q '^i2c-TBE20A0'; then
    echo "    bound OK"
else
    echo "    NOT BOUND - check: journalctl -k | grep imx471" >&2
fi
journalctl -k --no-pager 2>/dev/null | grep -iE "bind imx471" | tail -1 || true
echo
echo "Per-user step (no sudo):"
echo "    systemctl --user restart pipewire wireplumber"
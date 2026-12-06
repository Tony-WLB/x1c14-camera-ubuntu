#!/usr/bin/env bash
# Bind the IMX471 webcam sensor and apply usable defaults (at boot, or on demand).
#
# Three jobs, in order:
#
# 1. Self-heal the IPU7 stack: at boot, udev can autoload intel-ipu7 inside
#    the initrd, where the firmware files (/usr/lib/firmware/intel/ipu/)
#    do not exist. The probe then fails permanently with -ENOENT and the
#    kernel never retries - whole camera stack dead until module reload.
#    If /dev/media0 is missing, reload the IPU7 modules: the probe re-runs
#    on the real root filesystem where the firmware is present.
#    (Needs the plain ipu7ptl_fw.bin - this kernel fails to load the .zst
#    at boot. Keep both files.)
#
# 2. Self-heal the sensor bind: imx471 can win the udev race against
#    ipu-bridge and fail its probe with -EINVAL ("parsing endpoint failed")
#    - never retried. Reload it here once the bridge is up.
#
# 3. Defaults: libcamera 0.7's soft IPA has no sensor helper for imx471,
#    so its AE loop can only change exposure - not analogue gain.
#      vertical_blanking=3320 -> sensor ~15.6 fps, max exposure ~4390 lines
#                                (loopback still outputs 30 fps - videorate
#                                duplicates frames, apps see smooth video)
#      analogue_gain=800      -> max analog gain (AE compensates with shorter
#                                exposure in bright light)
#      digital_gain=256       -> MUST stay 1x. 2x (512) multiplies the 10-bit
#                                raw before debayering, so bright scenes clip
#                                pre-demosaic and blown Bayer shows as a 2x2
#                                grid + green cast. Measured: 512 => 15%
#                                clipped pixels and grid amp ~50; 256 => 0%
#                                and ~0.1.
#    Dim room too dark now? Raise vertical_blanking (e.g. 5420, ~10.6fps)
#    for more exposure - do NOT raise digital gain.
SENSOR_I2C_NAME="TBE20A0:00"

# --- 1. IPU7 stack self-heal ---------------------------------------------
if [ ! -e /dev/media0 ]; then
    echo "no /dev/media0 - reloading IPU7 stack (initrd firmware race)"
    modprobe -r imx471           2>/dev/null
    modprobe -r intel_ipu7_isys  2>/dev/null
    modprobe -r intel_ipu7       2>/dev/null
    modprobe intel_ipu7_isys >/dev/null 2>&1 || true
    # wait for the media device to appear after re-probe
    for _ in $(seq 1 30); do
        [ -e /dev/media0 ] && break
        sleep 1
    done
fi

# --- 2. sensor bind self-heal -------------------------------------------
if ! ls /sys/bus/i2c/drivers/imx471/ 2>/dev/null | grep -q "^i2c-${SENSOR_I2C_NAME}"; then
    echo "imx471 sensor not bound - reloading module"
    modprobe -r imx471 2>/dev/null || true
    modprobe imx471 >/dev/null 2>&1 || true
fi

# --- 3. wait for subdev node, apply defaults ----------------------------
for _ in $(seq 1 60); do
    for d in /dev/v4l-subdev*; do
        [ -e "$d" ] || continue
        n="${d#/dev/}"
        name=$(cat "/sys/class/video4linux/$n/device/name" 2>/dev/null) || continue
        if [ "$name" = "$SENSOR_I2C_NAME" ]; then
            if v4l2-ctl -d "$d" -c vertical_blanking=3320,analogue_gain=800,digital_gain=256 >/dev/null 2>&1; then
                echo "imx471 defaults applied to $d"
                # relayd may have started before the sensor existed; bounce
                # it so libcamerasrc re-enumerates and picks up the camera
                systemctl try-restart v4l2-relayd@x1c14.service 2>/dev/null || true
                exit 0
            fi
        fi
    done
    sleep 1
done
echo "imx471 sensor subdev not found; defaults not applied" >&2
exit 0
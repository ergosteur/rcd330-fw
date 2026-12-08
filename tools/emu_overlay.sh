#!/usr/bin/env bash
# Layer emulator-only tweaks on top of a staged rootfs without rebuilding it.
# The kernel unpacks concatenated initramfs archives in order, so appending a
# small cpio that carries just the changed files overrides the originals.
#
#   emu_overlay.sh --base rootfs.cpio.gz --out out.cpio.gz [options]
#     --fakesink        audio sink -> fakesink in etc/race_mp_config.xml (QEMU has
#                       no ALSA device, so every track otherwise dies at sink-open;
#                       with this the whole demux+decode chain runs)
#     --gst-logs        mirror ALL /tmp/gst_logs/*.log (per-track GStreamer logs
#                       too) to the serial console, not just hmi_/media_ ones
#     --add SRC:DEST    drop host file SRC into the rootfs at DEST (repeatable)
set -euo pipefail

BASE="" OUT="" FAKESINK=0 GSTLOGS=0 ADDS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --base) BASE="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --fakesink) FAKESINK=1; shift ;;
        --gst-logs) GSTLOGS=1; shift ;;
        --add) ADDS+=("$2"); shift 2 ;;
        *) echo "emu_overlay.sh: unknown option: $1" >&2; exit 1 ;;
    esac
done
[[ -f "$BASE" && -n "$OUT" ]] || { echo "usage: $0 --base <rootfs.cpio.gz> --out <out.cpio.gz> [--fakesink] [--gst-logs] [--add SRC:DEST]..." >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src" "$WORK/ov"

WANT=()
[[ "$FAKESINK" -eq 1 ]] && WANT+=(etc/race_mp_config.xml)
[[ "$GSTLOGS" -eq 1 ]] && WANT+=(opt/launch.sh)
if [[ ${#WANT[@]} -gt 0 ]]; then
    (cd "$WORK/src" && zcat "$BASE" | cpio -idu --quiet "${WANT[@]}" 2>/dev/null || true)
fi

if [[ "$FAKESINK" -eq 1 ]]; then
    f="$WORK/src/etc/race_mp_config.xml"
    [[ -f "$f" ]] || { echo "emu_overlay.sh: etc/race_mp_config.xml not in $BASE" >&2; exit 1; }
    mkdir -p "$WORK/ov/etc"
    sed -E 's#(<name>(alsasink|audiosink)</name><value>)[^<]*#\1fakesink#g' "$f" > "$WORK/ov/etc/race_mp_config.xml"
    n="$(grep -c '<value>fakesink' "$WORK/ov/etc/race_mp_config.xml" || true)"
    [[ "$n" -ge 1 ]] || { echo "emu_overlay.sh: no alsasink/audiosink role found to replace" >&2; exit 1; }
    echo "emu_overlay: audio sink -> fakesink ($n roles)"
fi

if [[ "$GSTLOGS" -eq 1 ]]; then
    f="$WORK/src/opt/launch.sh"
    [[ -f "$f" ]] || { echo "emu_overlay.sh: opt/launch.sh not in $BASE" >&2; exit 1; }
    if ! grep -q 'RCD330_EMU_LOG_MIRROR' "$f"; then
        echo "emu_overlay.sh: launch.sh has no RCD330_EMU_LOG_MIRROR block (firmware without libmedia_fixes.so?) -- nothing to widen" >&2
        exit 1
    fi
    mkdir -p "$WORK/ov/opt"
    sed 's#/tmp/gst_logs/hmi_\*\.log /tmp/gst_logs/media_\*\.log#/tmp/gst_logs/*.log#' "$f" > "$WORK/ov/opt/launch.sh"
    grep -q 'for f in /tmp/gst_logs/\*\.log; do' "$WORK/ov/opt/launch.sh" || { echo "emu_overlay.sh: could not widen the log-mirror glob" >&2; exit 1; }
    chmod 755 "$WORK/ov/opt/launch.sh"
    echo "emu_overlay: mirroring all /tmp/gst_logs/*.log to console"
fi

for spec in ${ADDS[@]+"${ADDS[@]}"}; do
    src="${spec%%:*}"; dest="${spec#*:}"; dest="${dest#/}"
    [[ -f "$src" && -n "$dest" && "$spec" == *:* ]] || { echo "emu_overlay.sh: bad --add '$spec' (want SRC:DEST, SRC must exist)" >&2; exit 1; }
    mkdir -p "$WORK/ov/$(dirname "$dest")"
    cp "$src" "$WORK/ov/$dest"
    chmod 755 "$WORK/ov/$dest"
    echo "emu_overlay: + $dest"
done

if [[ -z "$(find "$WORK/ov" -type f -print -quit)" ]]; then
    cp "$BASE" "$OUT"
    exit 0
fi
(cd "$WORK/ov" && find . -mindepth 1 | cpio -o -H newc --quiet -R 0:0 | gzip) > "$WORK/ov.cpio.gz"
cat "$BASE" "$WORK/ov.cpio.gz" > "$OUT"

#!/usr/bin/env bash
# setopt.sh [name=value ...] - set the core's OSD options without the OSD.
#
# MiSTer keeps a core's OSD state in /media/fat/config/<CORENAME>_v<N>.CFG,
# N being CONF_STR's config version (`v,1;` - plain <CORENAME>.CFG for v,0,
# which this core used up to build 50): sixteen bytes, the 128-bit `status` word, little-endian bit order (bit N is bit N%8 of
# byte N/8). It is read once when the core starts, so this writes the file and
# the caller relaunches.
#
# THIS EXISTS BECAUSE DRIVING THE OSD BLIND DOES NOT WORK WELL ENOUGH. The
# screenshot API does not capture the OSD, so a keystroke sequence cannot be
# verified, and a miscounted row silently changes the wrong option - which
# during bring-up is indistinguishable from the change having no effect. The
# CFG file is exact and it is checkable.
#
# Names match CONF_STR in sgiindy.sv. Keep them in step.
#
#   gfx=none|fitted      O[10]     Display: Serial console | Graphics
#   cache=on|off         O[11]     primary caches
#   mem=32|48|64|128|192 O[14:12]  memory size
#   viddbg=off|raw       O[28]     show the frame buffer index, no palette (was O[14])
#   uartdbg=off|sys|ser  O[16:15]  0x55 test pattern from clk_sys or sclk
#   (O[17] was scsicache=on|off, the SCSI block cache; reserved since build 52)
#   audio=on|off         O[18]     HAL2 and the sample path (docs/design/audio.md); off =
#                                  HAL2 reports itself absent, as before
#   lookahead=on|off     status[19], no OSD entry: the WD33C93B's DATA IN
#                                  look-ahead (rtl/scsi/wd33c93.sv), an instrument
#   dinstrict=on|off     status[20], no OSD entry: the DATA IN capture waits for
#                                  scsi.v's buffers to be current; off = build 44
#   ipf=on|off           status[21], no OSD entry: ram_arb's instruction prefetch
#                                  buffer (build 46); off = every instruction
#                                  fill one 4-word read, as before
#   dpf=on|off           status[22], no OSD entry: its data buffer (build 47)
#   swap=no|yes          O[23]     Swap Alt/Win keys (acts at once)
#   l2=on|off            status[27], no OSD entry: the second-level cache
#                                  (build 56, rtl/sgi/l2_cache.sv); off = the
#                                  two prefetch buffers, as build 48
#
# lookahead, dinstrict, ipf and dpf are rows on P9 Debug in a debug build
# (SGIINDY_DEBUG); a release build has no row for them, or for viddbg/uartdbg.
#
# Usage: bash scripts/setopt.sh gfx=none uartdbg=ser
#        bash scripts/setopt.sh            # all defaults
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
if [ -r scripts/local.env ]; then . scripts/local.env; fi
: "${MISTER_HOST:?set MISTER_HOST in scripts/local.env}"
: "${MISTER_SSH_KEY:?set MISTER_SSH_KEY in scripts/local.env}"
: "${MISTER_SSH_USER:=root}"
: "${MISTER_GAMES_DIR:=SGIIndy}"

export MSYS_NO_PATHCONV=1
TMP=$(mktemp)
python - "$@" > "$TMP" <<'PY'
import sys
FIELDS = {                       # name: (low bit, width, {value: code})
    "gfx":     (10, 1, {"fitted": 0, "none": 1}),
    "cache":   (11, 1, {"on": 0, "off": 1}),
    "mem":     (12, 3, {"32": 0, "48": 1, "64": 2, "128": 3, "192": 4}),
    "viddbg":  (28, 1, {"off": 0, "raw": 1}),
    "uartdbg": (15, 2, {"off": 0, "sys": 1, "ser": 2}),
    "audio":   (18, 1, {"on": 0, "off": 1}),
    # No OSD entry: the WD33C93B's DATA IN look-ahead, an instrument.
    "lookahead": (19, 1, {"on": 0, "off": 1}),
    # No OSD entry: the DATA IN capture waits for the target's buffers.
    "dinstrict": (20, 1, {"on": 0, "off": 1}),
    # No OSD entry: ram_arb's instruction prefetch buffer.
    "ipf":     (21, 1, {"on": 0, "off": 1}),
    "dpf":     (22, 1, {"on": 0, "off": 1}),
    "swap":    (23, 1, {"no": 0, "yes": 1}),
    # No OSD entry on a release build: the second-level cache (build 56).
    "l2":      (27, 1, {"on": 0, "off": 1}),
}
st = 0
for arg in sys.argv[1:]:
    if "=" not in arg:
        sys.exit(f"expected name=value, got {arg!r}")
    k, v = arg.split("=", 1)
    if k not in FIELDS:
        sys.exit(f"unknown option {k!r}; known: {', '.join(FIELDS)}")
    lo, w, vals = FIELDS[k]
    if v not in vals:
        sys.exit(f"{k}: expected one of {', '.join(vals)}, got {v!r}")
    st |= vals[v] << lo
sys.stderr.write(f"status = 0x{st:032x}\n")
sys.stdout.buffer.write(st.to_bytes(16, "little"))
PY
RC=$?
[ $RC -eq 0 ] || { rm -f "$TMP"; exit $RC; }

# The config version in sgiindy.sv's CONF_STR (`v,1;`). Keep them in step.
CFG_VER=1
CFG="/media/fat/config/$(echo "$MISTER_GAMES_DIR" | tr '[:lower:]' '[:upper:]')_v${CFG_VER}.CFG"
scp -q -o StrictHostKeyChecking=no -i "$MISTER_SSH_KEY" "$TMP" \
    "$MISTER_SSH_USER@$MISTER_HOST:$CFG"
rm -f "$TMP"
ssh -o StrictHostKeyChecking=no -i "$MISTER_SSH_KEY" \
    "$MISTER_SSH_USER@$MISTER_HOST" "od -An -tx1 '$CFG'"
echo "wrote $CFG - relaunch the core for it to take effect"

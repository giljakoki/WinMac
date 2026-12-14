#!/bin/sh
# PlayStation pads (Sony, vendor 054C) in a Wine prefix.
#
# For a DualShock 4 or DualSense, Wine's HID bus prefers the pad's raw HID
# device over SDL's (is_dualshock4_gamepad and is_dualsense_gamepad in
# dlls/winebus.sys/main.c). The raw device is no gamepad to XInput, so the
# title saw no pad, on the cable or over Bluetooth. The DWORD value Hidraw = 0
# in HKLM\System\CurrentControlSet\Services\winebus\Devices\054C tells the bus
# to leave every Sony device to SDL, which hands the pad to XInput as a
# gamepad. Devices of other vendors are not touched.
#
# Usage: tools/macos/pad-sony.sh <wine>        (WINEPREFIX names the prefix)
#
# winmac.sh runs this before the title. The value is written once a prefix;
# the file .winmac-pad-sony in the prefix says it was. The bus reads the value
# only when it starts, so a Wine server this script started is waited for
# before the title runs. A server that was running already (a title that is
# open, say) keeps its bus: the pad shows at the title's next start.
#
# WINMAC_PAD_SONY=0 leaves the prefix alone. To undo, set it and run
#   wine reg delete 'HKLM\System\CurrentControlSet\Services\winebus\Devices\054C' /f
# then remove the prefix's .winmac-pad-sony.
set -eu
[ "${WINMAC_PAD_SONY:-1}" != 0 ] || exit 0
wine="${1:?usage: pad-sony.sh <wine>}"
: "${WINEPREFIX:?pad-sony.sh: WINEPREFIX names the Wine prefix}"
stamp="$WINEPREFIX/.winmac-pad-sony"
[ ! -f "$stamp" ] || exit 0
server="$(dirname "$wine")/wineserver"
# Signal 0 kills nothing: the status says whether a server holds this prefix.
serving() { [ -x "$server" ] && "$server" -k0 2> /dev/null; }
was_serving=0
if serving; then was_serving=1; fi
if ! WINEDEBUG=-all "$wine" reg add 'HKLM\System\CurrentControlSet\Services\winebus\Devices\054C' \
        /v Hidraw /t REG_DWORD /d 0 /f > /dev/null 2>&1; then
    echo "pad-sony.sh: could not write the PlayStation pad setting; a DualShock 4 or DualSense may give the title no input (docs/macos.md, \"Game controllers\")" >&2
    exit 1
fi
if [ "$was_serving" = 0 ]; then
    # Our own server lingers a few seconds after reg.exe. Let it go, 30 s at
    # most, so the title's start loads the bus again.
    waited=0
    while serving && [ "$waited" -lt 30 ]; do
        sleep 1
        waited=$((waited + 1))
    done
fi
if serving; then
    echo "pad-sony.sh: PlayStation pad setting written; a title that is already running sees the pad at its next start" >&2
fi
[ ! -d "$WINEPREFIX" ] || : > "$stamp"

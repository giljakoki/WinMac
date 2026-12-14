#!/bin/sh
# Exercise the PlayStation pad setting without running Wine or Cargo.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-pad-sony.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
fail() { echo "$*" >&2; exit 1; }
wine_prefix="$fixture/target/wine-cx"
mkdir -p "$fixture/tools/macos" "$fixture/bin" "$wine_prefix/bin" \
    "$wine_prefix/lib/wine/x86_64-unix" "$wine_prefix/lib/external/D3DMetal.framework"
cp "$root/tools/macos/pad-sony.sh" "$fixture/tools/macos/pad-sony.sh"
# Keep the fixture's Cargo shim ahead of the system tools.
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/winmac.sh" > "$fixture/tools/macos/winmac.sh"

# Wine logs each call on one line and fails where WINE_FAILS says so.
cat > "$wine_prefix/bin/wine" <<'WINE'
#!/bin/sh
printf '%s\n' "$*" >> "$PAD_LOG"
# WINE_LEAVES_SERVER=<n>: a server stays behind for n more questions.
[ -z "${WINE_LEAVES_SERVER:-}" ] || echo "$WINE_LEAVES_SERVER" > "$SERVER_LEFT"
[ "${WINE_FAILS:-0}" = 0 ]
WINE
# The server: `-k0` says a server holds the prefix while SERVER_LEFT counts
# above zero, one less after each question.
cat > "$wine_prefix/bin/wineserver" <<'SERVER'
#!/bin/sh
[ "$1" = -k0 ] || { echo "unexpected wineserver $*" >&2; exit 2; }
printf 'k0\n' >> "$SERVER_LOG"
left=$(cat "$SERVER_LEFT")
[ "$left" -gt 0 ] || exit 1
[ "$left" -ge 1000 ] || echo $((left - 1)) > "$SERVER_LEFT"
SERVER
cat > "$fixture/bin/cargo" <<'CARGO'
#!/bin/sh
if [ "$1" = metadata ]; then
    printf '%s\n' '{"target_directory":"target"}'
fi
CARGO
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/codesign"
# The wait between questions is not what is tested.
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/sleep"
chmod +x "$wine_prefix/bin/wine" "$wine_prefix/bin/wineserver" "$fixture/bin/"*

export PAD_LOG="$fixture/wine.log" SERVER_LOG="$fixture/server.log" SERVER_LEFT="$fixture/server.left"
expected='reg add HKLM\System\CurrentControlSet\Services\winebus\Devices\054C /v Hidraw /t REG_DWORD /d 0 /f'

fresh() {
    rm -rf "$fixture/prefix"
    mkdir -p "$fixture/prefix"
    : > "$PAD_LOG"
    : > "$SERVER_LOG"
    echo "${1:-0}" > "$SERVER_LEFT"
}
pad() {
    WINEPREFIX="$fixture/prefix" PATH="$fixture/bin:/usr/bin:/bin" \
        sh "$fixture/tools/macos/pad-sony.sh" "$wine_prefix/bin/wine"
}
calls() { wc -l < "$1" | tr -d ' '; }
# A switch for one call is set in a subshell: sh keeps an assignment in front
# of a function call.

# A prefix without the setting gets it once, and the stamp.
fresh
pad
[ "$(cat "$PAD_LOG")" = "$expected" ] || fail "wrong registry call: $(cat "$PAD_LOG")"
[ -f "$fixture/prefix/.winmac-pad-sony" ] || fail "the prefix was not stamped"
pad
[ "$(calls "$PAD_LOG")" = 1 ] || fail "a stamped prefix was written again"

# The switch leaves a prefix alone.
fresh
(export WINMAC_PAD_SONY=0; pad)
[ ! -s "$PAD_LOG" ] || fail "WINMAC_PAD_SONY=0 still ran Wine"
[ ! -e "$fixture/prefix/.winmac-pad-sony" ] || fail "WINMAC_PAD_SONY=0 stamped the prefix"

# A failed write is reported and tried again at the next start.
fresh
if (export WINE_FAILS=1; pad) 2> "$fixture/err"; then fail "a failed write was accepted"; fi
grep -q 'could not write the PlayStation pad setting' "$fixture/err" || fail "a failed write was not reported"
[ ! -e "$fixture/prefix/.winmac-pad-sony" ] || fail "a failed write stamped the prefix"

# No server before the write: the one the write started is waited for. Five
# questions: none before the write, two while it lingers, gone, gone again
# for the report.
fresh
(export WINE_LEAVES_SERVER=2; pad) 2> "$fixture/err"
[ "$(calls "$SERVER_LOG")" = 5 ] || fail "the write's own server was not waited for: $(calls "$SERVER_LOG") questions"
[ ! -s "$fixture/err" ] || fail "a server that left was reported: $(cat "$fixture/err")"
[ -f "$fixture/prefix/.winmac-pad-sony" ] || fail "the prefix was not stamped after the wait"

# A server that was there before the write (a title that is open) is not
# waited for: the setting is written and the next start is named.
fresh 1000
pad 2> "$fixture/err"
[ "$(cat "$PAD_LOG")" = "$expected" ] || fail "no registry call beside a running server"
[ "$(calls "$SERVER_LOG")" = 2 ] || fail "a server that was already running was waited for"
grep -q 'at its next start' "$fixture/err" || fail "the next start was not named"
[ -f "$fixture/prefix/.winmac-pad-sony" ] || fail "the prefix was not stamped beside a running server"

# winmac.sh writes the setting before the title runs, and only for `run`.
launch() {
    WINE="$wine_prefix/bin/wine" WINEPREFIX="$fixture/prefix" PATH="$fixture/bin:/usr/bin:/bin" \
        WINMAC_GPU= WINMAC_SET= sh "$fixture/tools/macos/winmac.sh" "$@"
}
fresh
launch config
grep -q 'reg add' "$PAD_LOG" && fail "winmac.sh config wrote the pad setting"
fresh
launch run --execute title.exe
[ "$(sed -n 1p "$PAD_LOG")" = "$expected" ] || fail "winmac.sh run did not write the pad setting first: $(sed -n 1p "$PAD_LOG")"
sed -n 2p "$PAD_LOG" | grep -q 'winmac.exe run --execute title.exe' || fail "winmac.sh run did not start the title after the setting"
fresh
(export WINMAC_PAD_SONY=0; launch run --execute title.exe)
grep -q 'reg add' "$PAD_LOG" && fail "WINMAC_PAD_SONY=0 did not reach pad-sony.sh"
# A write that fails does not stop the title.
fresh
(export WINE_FAILS=1; launch run --execute title.exe) 2> "$fixture/err" || true
[ "$(calls "$PAD_LOG")" = 2 ] || fail "a failed pad setting stopped the title"
echo 'pad-sony: 7 checks passed'

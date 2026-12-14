#!/bin/sh
# Exercise the PlayStation 5 pad helper and its start in winmac.sh without a
# pad, Wine or Cargo. The first part builds the real helper (swiftc, some
# seconds); no datagram it is sent here names a motor, so a pad that happens
# to be connected is opened and not written to.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-pad-haptics.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
fail() { echo "$*" >&2; exit 1; }
unset WINMAC_PAD_HAPTICS WINMAC_PAD_HAPTICS_PORT
# Waits up to 10 s for a line in a file that another process writes.
seen() {
    tries=0
    until grep -q "$1" "$2" 2> /dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 100 ] || return 1
        /bin/sleep 0.1
    done
}

# The helper: the reports it builds, and its life beside the process it is given.
helper="$fixture/pad-haptics"
swiftc -swift-version 5 -O "$root/tools/macos/pad-haptics.swift" -o "$helper"
"$helper" check 2> "$fixture/check" || fail "the helper's own checks failed: $(cat "$fixture/check")"
grep -q 'checks passed' "$fixture/check" || fail "the helper's checks said nothing: $(cat "$fixture/check")"
for arguments in '' 'port 1' '0 1' '48631' '48631 1'; do
    # shellcheck disable=SC2086
    if "$helper" $arguments 2> /dev/null; then fail "the helper took the arguments '$arguments'"; fi
done
port=$((20000 + $$ % 20000))
/bin/sleep 4 &
beside=$!
"$helper" "$port" "$beside" 2> "$fixture/life" &
first=$!
seen 'taken on' "$fixture/life" || fail "the helper did not listen: $(cat "$fixture/life")"
if "$helper" "$port" "$beside" 2> "$fixture/second"; then fail "two helpers shared a port"; fi
grep -q 'cannot listen' "$fixture/second" || fail "a taken port was not reported: $(cat "$fixture/second")"
# A datagram that is not the title's is counted and moves nothing.
printf 'not the title' | nc -u -w0 127.0.0.1 "$port"
wait "$beside" || true
wait "$first" || fail "the helper did not end with its process: $(cat "$fixture/life")"
grep -q 'ending: 1 datagrams from the title, 0 reports to pads, 0 failed' "$fixture/life" ||
    fail "the helper's count is not one datagram and no report: $(cat "$fixture/life")"

# winmac.sh: the helper is built once, started beside the title with the
# title's process, and the title is told the port. Wine logs its process and
# the port it was given; the compiler counts its calls and leaves a helper that
# logs how it was started.
wine_prefix="$fixture/target/wine-cx"
mkdir -p "$fixture/tools/macos" "$fixture/bin" "$wine_prefix/bin" \
    "$wine_prefix/lib/wine/x86_64-unix" "$wine_prefix/lib/external/D3DMetal.framework"
cp "$root/tools/macos/pad-sony.sh" "$root/tools/macos/pad-haptics.swift" "$fixture/tools/macos/"
# Keep the fixture's Cargo shim ahead of the system tools.
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/winmac.sh" > "$fixture/tools/macos/winmac.sh"
cat > "$wine_prefix/bin/wine" <<'WINE'
#!/bin/sh
printf '%s %s\n' "$$" "${WINMAC_PAD_HAPTICS_PORT-unset}" >> "$WINE_LOG"
WINE
cat > "$fixture/bin/swiftc" <<'SWIFTC'
#!/bin/sh
echo build >> "$SWIFTC_LOG"
[ "${SWIFTC_FAILS:-0}" = 0 ] || exit 1
while [ "$1" != -o ]; do shift; done
printf '#!/bin/sh\necho "$*" >> "$HELPER_LOG"\n' > "$2"
chmod +x "$2"
SWIFTC
cat > "$fixture/bin/cargo" <<'CARGO'
#!/bin/sh
if [ "$1" = metadata ]; then
    printf '%s\n' '{"target_directory":"target"}'
fi
CARGO
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/codesign"
chmod +x "$wine_prefix/bin/wine" "$fixture/bin/"*
export WINE_LOG="$fixture/wine.log" SWIFTC_LOG="$fixture/swiftc.log" HELPER_LOG="$fixture/helper.log"
fresh() { : > "$WINE_LOG"; : > "$SWIFTC_LOG"; : > "$HELPER_LOG"; }
launch() {
    WINE="$wine_prefix/bin/wine" WINEPREFIX="$fixture/prefix" PATH="$fixture/bin:/usr/bin:/bin" \
        WINMAC_GPU= WINMAC_SET= WINMAC_PAD_SONY=0 sh "$fixture/tools/macos/winmac.sh" "$@"
}
calls() { wc -l < "$1" | tr -d ' '; }
# A switch for one call is set in a subshell: sh keeps an assignment in front
# of a function call.

# Off unless asked for: nothing is built, and the title is told no port.
fresh
launch run --execute title.exe
[ ! -s "$SWIFTC_LOG" ] || fail "the helper was built without WINMAC_PAD_HAPTICS=1"
[ "$(cut -d' ' -f2 "$WINE_LOG")" = unset ] || fail "the title was told a port without a helper: $(cat "$WINE_LOG")"

# Asked for: built, started with the default port and the title's own process.
fresh
(export WINMAC_PAD_HAPTICS=1; launch run --execute title.exe)
[ "$(calls "$SWIFTC_LOG")" = 1 ] || fail "the helper was not built once: $(calls "$SWIFTC_LOG") builds"
title=$(cut -d' ' -f1 "$WINE_LOG")
[ "$(cut -d' ' -f2 "$WINE_LOG")" = 48631 ] || fail "the title was not told the default port: $(cat "$WINE_LOG")"
seen "^48631 $title\$" "$HELPER_LOG" || fail "the helper did not get the port and the title's process ($title): $(cat "$HELPER_LOG")"

# A helper that is up to date is not built again; a newer source is.
fresh
(export WINMAC_PAD_HAPTICS=1; launch run --execute title.exe)
[ ! -s "$SWIFTC_LOG" ] || fail "an up to date helper was built again"
seen '^48631 ' "$HELPER_LOG" || fail "the kept helper was not started"
touch -t 203801010000 "$fixture/tools/macos/pad-haptics.swift"
fresh
(export WINMAC_PAD_HAPTICS=1; launch run --execute title.exe)
[ "$(calls "$SWIFTC_LOG")" = 1 ] || fail "a newer source did not build the helper again"
seen '^48631 ' "$HELPER_LOG" || fail "the rebuilt helper was not started"

# A port of one's own goes to both.
fresh
(export WINMAC_PAD_HAPTICS=1 WINMAC_PAD_HAPTICS_PORT=50001; launch run --execute title.exe)
[ "$(cut -d' ' -f2 "$WINE_LOG")" = 50001 ] || fail "the title was not told the chosen port: $(cat "$WINE_LOG")"
seen '^50001 ' "$HELPER_LOG" || fail "the helper did not get the chosen port: $(cat "$HELPER_LOG")"

# Only `run` starts it.
fresh
(export WINMAC_PAD_HAPTICS=1; launch config)
/bin/sleep 0.3
[ ! -s "$HELPER_LOG" ] || fail "winmac.sh config started the helper"

# A helper that does not build is reported, and the title starts without a port.
rm -f "$fixture/target/pad-haptics"
fresh
(export WINMAC_PAD_HAPTICS=1 SWIFTC_FAILS=1; launch run --execute title.exe) 2> "$fixture/err"
grep -q 'the pad helper did not build' "$fixture/err" || fail "a failed build was not reported: $(cat "$fixture/err")"
[ "$(cut -d' ' -f2 "$WINE_LOG")" = unset ] || fail "a failed build did not start the title without a port: $(cat "$WINE_LOG")"
/bin/sleep 0.3
[ ! -s "$HELPER_LOG" ] || fail "a helper was started after a failed build"
echo 'pad-haptics: 8 checks passed'

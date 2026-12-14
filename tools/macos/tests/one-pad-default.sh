#!/bin/sh
# Inspect the native launcher's pad switches without starting Wine.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-one-pad.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
dir="$fixture/tools/macos"
mkdir -p "$dir" "$fixture/shaders/replace"
ln -s "$root/shaders/replace/rt" "$fixture/shaders/replace/rt"
for name in repro-native play-main-mac rays rays-compute; do
    cp "$root/tools/macos/$name.sh" "$dir/"
done
cat >"$dir/winmac.sh" <<'STUB'
#!/bin/sh
printf '%s/%s\n' "${WINMAC_ONE_PAD-unset}" "${WINMAC_KEYS-unset}"
STUB
chmod +x "$dir/winmac.sh"

check() {
    expected=$1
    shift
    actual=$(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@" bash "$dir/repro-native.sh" test.exe)
    if [ "$actual" != "$expected" ]; then
        echo "Expected $expected for $*, got $actual" >&2
        exit 1
    fi
}
# The Enter presses on the first screens need a pad that stays: one pad is on with them.
check 1/20:Enter,30:Enter,40:Enter
check 0/20:Enter,30:Enter,40:Enter WINMAC_ONE_PAD=0
check 1/ WINMAC_KEYS=
echo 'one pad default: 3 checks passed'

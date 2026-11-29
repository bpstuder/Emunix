#!/bin/bash
# The test checkout's own checks on the library and the session: the rules are in AGENTS.md -
# self-contained, no network, no root, temp dir under the caller's TMPDIR.
set -uo pipefail

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   $*"; }

SCRIPT=${1:-configs/rootfs/usr/local/bin/emunix-retroarch}
[ -f "$SCRIPT" ] || fail "no $SCRIPT"

# A stub retroarch that records exactly what it was called with, then fails or succeeds on demand.
mkdir -p "$TMP/bin" "$TMP/storage" "$TMP/run"
cat >"$TMP/bin/retroarch" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"$TMP/calls"
exit \${STUB_RC:-0}
EOF
chmod +x "$TMP/bin/retroarch"

run() { # run <args...> -> writes $TMP/calls, returns the emulator's status
  rm -f "$TMP/calls"
  STORAGE="$TMP/storage" RETROARCH="$TMP/bin/retroarch" RUN_DIR="$TMP/run" \
    bash "$SCRIPT" "$@" >"$TMP/out" 2>&1
}

# 1. A Game Boy launch gets its own saves and states folders, mirroring /storage/roms/gb.
run gb /usr/lib/libretro/gambatte_libretro.so /storage/roms/gb/Tetris.gb ||
  { cat "$TMP/out"; fail "the launcher did not run"; }
[ -d "$TMP/storage/saves/gb" ] || fail "/storage/saves/gb was not created"
[ -d "$TMP/storage/states/gb" ] || fail "/storage/states/gb was not created"
[ -z "$(ls -A "$TMP/storage/saves")" ] || [ -d "$TMP/storage/saves/gb" ] ||
  fail "the launcher created folders outside the system's own"

cfg="$TMP/run/emunix-retroarch-gb.cfg"
[ -f "$cfg" ] || { cat "$TMP/out"; fail "no appendconfig was written"; }
grep -qxF "savefile_directory = \"$TMP/storage/saves/gb\"" "$cfg" ||
  { cat "$cfg"; fail "savefile_directory is not the system's own folder"; }
grep -qxF "savestate_directory = \"$TMP/storage/states/gb\"" "$cfg" ||
  { cat "$cfg"; fail "savestate_directory is not the system's own folder"; }
# RetroArch ignores the directory when the content-dir flags are on: they must be off.
grep -qxF 'savefiles_in_content_dir = "false"' "$cfg" || fail "savefiles_in_content_dir is not off"
grep -qxF 'savestates_in_content_dir = "false"' "$cfg" || fail "savestates_in_content_dir is not off"

# 2. The emulator gets the layered config, the core and the rom, in that order.
[ -f "$TMP/calls" ] || { cat "$TMP/out"; fail "retroarch was never executed"; }
mapfile -t calls <"$TMP/calls"
[ "${calls[0]}" = "--appendconfig=$cfg" ] || fail "first argument is '${calls[0]}', not the appendconfig"
[ "${calls[1]}" = "-L" ] || fail "second argument is '${calls[1]}', not -L"
[ "${calls[2]}" = "/usr/lib/libretro/gambatte_libretro.so" ] || fail "the core is not passed through"
[ "${calls[3]}" = "/storage/roms/gb/Tetris.gb" ] || fail "the rom is not passed through"

# 3. A second system gets its own folders, not the first one's.
run snes /usr/lib/libretro/bsnes_libretro.so /storage/roms/snes/Zelda.sfc ||
  fail "the launcher failed for a second system"
[ -d "$TMP/storage/saves/snes" ] && [ -d "$TMP/storage/states/snes" ] ||
  fail "snes did not get its own saves and states folders"

# 4. Extra arguments after the rom reach the emulator (ES-DE passes none today, but the launcher
#    must not silently eat them).
run psx /usr/lib/libretro/mednafen_psx_libretro.so /storage/roms/psx/game.chd --verbose ||
  fail "the launcher failed with extra arguments"
tail -1 "$TMP/calls" | grep -qx -- '--verbose' || fail "the extra argument was dropped"

# 5. A wrong invocation is refused instead of launching a core-less emulator.
if run gb /usr/lib/libretro/gambatte_libretro.so; then fail "a rom-less launch must exit non-zero"; fi
STUB_RC=7 run gb /usr/lib/libretro/gambatte_libretro.so /storage/roms/gb/x.gb
[ "$?" -eq 7 ] || fail "the emulator's exit status was not passed through"

echo "emunix-retroarch: per-system saves and states OK"

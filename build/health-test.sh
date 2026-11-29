#!/usr/bin/env bash
# Prove the boot health check on real boots. Slot b gets a unit that holds the boot before
# multi-user.target forever -- the stand-in for a slot that does not boot, which is what the counter
# is meant to see. A broken fstab is no longer usable for this: every mount but / is nofail, so a
# failed mount no longer stops a boot.
#   boot 1 records attempt 1, never reaches multi-user;
#   boot 2 records attempt 2 and emunix-boot-health fails, and nothing switches slots: the loader
#   still defaults to emunix-b and no slot is marked bad. A userspace counter cannot tell a failed
#   unit from a slot that does not boot, and rootfs_b is empty in a fresh image, so an automatic
#   rollback here would leave a device that does not boot at all;
#   boot 3 is the same disk with the loader pointed at slot a by hand -- what the operator does
#   after reading the count -- and comes up healthy, clearing the counter after the settle window.
#
# Requires root (loop mount), qemu-system-x86, edk2-ovmf, expect, socat, gptfdisk, e2fsprogs.
# Usage: health-test.sh <emunix.img> [evidence-dir]
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-qemu.sh
. "$SCRIPT_DIR/lib-qemu.sh"
require_qemu_allowed

IMG=${1:?usage: health-test.sh <emunix.img> [evidence-dir]}
OUT=${2:-$(dirname "$0")/../evidence}
[ -f "$IMG" ] || { echo "no image $IMG" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "health-test.sh must run as root (loop mount)" >&2; exit 1; }
OVMF=/usr/share/edk2/x64
[ -f "$OVMF/OVMF_CODE.4m.fd" ] || { echo "edk2-ovmf is not installed ($OVMF)" >&2; exit 1; }
command -v expect socat >/dev/null || { echo "expect and socat are required" >&2; exit 1; }

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-loop.sh
. "$SCRIPT_DIR/lib-loop.sh"

mkdir -p "$OUT"
LOG=$OUT/m2-health.log
WORK=$(mktemp -d)
DISK=$WORK/disk.img
LOOP=
ACCEL=tcg; [ -w /dev/kvm ] && ACCEL=kvm
SOCK=$WORK/qmp.sock
cleanup() {
  pkill -f "[q]emu-system-x86_64" 2>/dev/null || true
  umount -R -l "$WORK" 2>/dev/null || true
  losetup -d "$LOOP" 2>/dev/null || true
  for m in "$WORK/a" "$WORK/b" "$WORK/esp" "$WORK/var"; do rmdir "$m" 2>/dev/null || true; done
  # Never let rm -rf recurse into a partition that is still mounted: it would delete the
  # filesystem inside.
  if ! mountpoint -q "$WORK/a" 2>/dev/null && ! mountpoint -q "$WORK/b" 2>/dev/null &&
     ! mountpoint -q "$WORK/esp" 2>/dev/null && ! mountpoint -q "$WORK/var" 2>/dev/null; then
    rm -rf "$WORK"
  else
    printf 'warning: %s is still mounted; leaving it in place\n' "$WORK" >&2
  fi
}
trap cleanup EXIT
: >"$LOG"
echo "image $IMG, accel $ACCEL" | tee -a "$LOG"

# --- the disk under test: slot b is a copy of the good slot, with a broken fstab ------------
cp --sparse=always "$IMG" "$DISK"
LOOP=$(attach_image "$DISK")
mkdir -p "$WORK/a" "$WORK/b" "$WORK/esp" "$WORK/var"
mount "${LOOP}p2" "$WORK/a"
mount "${LOOP}p3" "$WORK/b"
cp -a "$WORK/a/." "$WORK/b/"
V1=$(cat "$WORK/a/etc/emunix-version")
# The stand-in for a slot that does not boot: boot straight to sysinit.target, so multi-user is
# never reached, no getty starts and nothing can log in. A broken fstab cannot do this any more
# (every mount but / is nofail), and a oneshot that hangs turned out not to be loaded reliably from
# a copied rootfs. A symlink on default.target depends on no unit parsing at all.
ln -sfn /usr/lib/systemd/system/sysinit.target "$WORK/b/etc/systemd/system/default.target"
mount "${LOOP}p4" "$WORK/var"
mkdir -p "$WORK/var/lib/emunix"
: >"$WORK/var/lib/emunix/initialized"   # firstboot (card 05) is not under test here
umount "$WORK/var"
mount "${LOOP}p1" "$WORK/esp"
printf 'default emunix-b.conf\ntimeout 3\n' >"$WORK/esp/loader/loader.conf"
umount "$WORK/esp"
umount "$WORK/a" "$WORK/b"
cp "$OVMF/OVMF_VARS.4m.fd" "$WORK/OVMF_VARS.fd"
losetup -d "$LOOP"
LOOP=

# --- one QEMU boot per mode -----------------------------------------------------------------
cat >"$WORK/boot.exp" <<'EXPECT'
set img   [lindex $argv 0]
set log   [lindex $argv 1]
set code  [lindex $argv 2]
set vars  [lindex $argv 3]
set accel [lindex $argv 4]
set sock  [lindex $argv 5]
set cmds  [lindex $argv 6]
set tag   [lindex $argv 7]
set mode  [lindex $argv 8]
set timeout 420
log_file -a $log
proc qmp {json} {
  global sock
  catch {exec socat -t 2 - UNIX-CONNECT:$sock << "{\"execute\":\"qmp_capabilities\"}\n$json\n"}
}
spawn qemu-system-x86_64 -machine q35 -accel $accel -m 3072 -smp 4 -vga none \
  -device bochs-display -display none \
  -qmp unix:$sock,server,nowait \
  -drive if=pflash,format=raw,readonly=on,file=$code \
  -drive if=pflash,format=raw,file=$vars \
  -drive file=$img,format=raw,if=virtio -no-reboot \
  -serial stdio
if {$mode eq "stalled"} {
  # The slot holds before multi-user, so no login prompt may ever appear. A healthy boot reaches one
  # in about 20 s, so two minutes is the separation.
  set timeout 120
  expect {
    -re {login: } { puts stderr "the stalled slot reached a login prompt: the blocker did not hold"; exit 1 }
    -re {Bailing out|Kernel panic|No bootable device} { puts stderr "panic before userspace"; exit 1 }
    timeout {}
  }
  # A held boot ignores the ACPI power button, so ask it and then make sure: the counter was flushed
  # by emunix-health, so ending QEMU loses nothing.
  after 2000
  qmp "{\"execute\":\"system_powerdown\"}"
  after 3000
  qmp "{\"execute\":\"quit\"}"
  expect { eof {} timeout { puts stderr "QEMU did not exit"; exit 1 } }
  exit 0
}
# shell: the healthy boot, where the loader and the counter must stay alone
expect {
  -re {login: } { send "retrogamer\r" }
  -re {Bailing out|Kernel panic|No bootable device} { puts stderr "boot failed before userspace"; exit 1 }
  timeout { puts stderr "no login prompt"; exit 1 }
}
expect -re {[Pp]assword: }
send "retrogamer\r"
expect {
  -re {\[retrogamer@[^]]*\]\$} {}
  -re {Login incorrect} { puts stderr "the shipped password was rejected"; exit 1 }
  timeout { puts stderr "no shell after login"; exit 1 }
}
send "sudo -v\r"
expect -re {[Pp]assword for [^:\r\n]*: |[Pp]assword: }
send "retrogamer\r"
expect -re {\[retrogamer@[^]]*\]\$}
set f [open $cmds]
set line [read $f]
close $f
send "$line\r"
expect {
  -re {[Pp]assword for [^:\r\n]*: } { send "retrogamer\r"; exp_continue }
  -re $tag {}
  timeout { puts stderr "the commands did not finish"; exit 1 }
}
after 2000
# The power key suspends (logind HandlePowerKey=suspend), so QEMU's system_powerdown - an ACPI power
# button - puts this guest to sleep and the test then waits for an eof that never comes. Ask the guest
# to power off instead: it is already logged in and sudo is warmed up.
send "sudo poweroff\r"
expect {
  -re {[Pp]assword for [^:\r\n]*: } { send "retrogamer\r"; exp_continue }
  eof {}
  timeout { puts stderr "the VM did not power off"; exit 1 }
}
exit 0
EXPECT

boot() { # <mode> <cmds file> <end marker>
  set +e
  expect "$WORK/boot.exp" "$DISK" "$LOG" "$OVMF/OVMF_CODE.4m.fd" "$WORK/OVMF_VARS.fd" \
    "$ACCEL" "$SOCK" "$2" "$3" "$1"
  local rc=$?
  set -e
  rm -f "$SOCK"
  [ "$rc" -eq 0 ] || { echo "FAIL: boot '$1' did not finish (expect rc=$rc)" >&2; echo "transcript: $LOG" >&2; exit 1; }
}

# The state straight off the disk after a boot: the counter, the bad marker, the loader default
# and the diagnostic log the card asks for. This is what a returned device is diagnosed from.
state() { # <label>
  LOOP=$(attach_image "$DISK")
  mkdir -p "$WORK/esp" "$WORK/var"
  mount -o ro "${LOOP}p1" "$WORK/esp"
  mount -o ro "${LOOP}p4" "$WORK/var"
  {
    echo "$1 counter: $(cat "$WORK/var/lib/emunix/boot-attempts" 2>/dev/null || echo missing)"
    echo "$1 reached: $(cat "$WORK/var/lib/emunix/reached" 2>/dev/null || echo none)"
    echo "$1 bad: $(cat "$WORK/var/lib/emunix/bad" 2>/dev/null || echo none)"
    echo "$1 loader: $(tr '\n' ' ' <"$WORK/esp/loader/loader.conf")"
    echo "$1 update log:"
    tail -n 6 "$WORK/var/log/emunix-update.log" 2>/dev/null || echo "(no update log)"
  } | tee -a "$LOG"
  umount "$WORK/esp" "$WORK/var"
  losetup -d "$LOOP"
  LOOP=
}

# --- boot 1: the stalled slot, first unfinished attempt --------------------------------------
echo "=== boot 1: the stalled slot, attempt 1" | tee -a "$LOG"
boot stalled "" ""
state AFTER-BOOT1

# --- boot 2: the stalled slot, second unfinished attempt -> counted, nothing switched ---------
echo "=== boot 2: the stalled slot, attempt 2, nothing switched" | tee -a "$LOG"
boot stalled "" ""
state AFTER-BOOT2

# --- the operator's decision: point the loader at slot a by hand -----------------------------
echo "=== switching the loader to slot a by hand" | tee -a "$LOG"
LOOP=$(attach_image "$DISK")
mkdir -p "$WORK/esp"
mount "${LOOP}p1" "$WORK/esp"
printf 'default emunix-a.conf\ntimeout 3\n' >"$WORK/esp/loader/loader.conf"
umount "$WORK/esp"
losetup -d "$LOOP"
LOOP=

# --- boot 3: the previous slot, healthy, no further rollback --------------------------------
echo "=== boot 3: slot a, healthy" | tee -a "$LOG"
cat >"$WORK/t3" <<'EOF'
echo "ROOT-B3: $(grep -o 'root=[^ ]*' /proc/cmdline)"
echo "VERSION-B3: $(cat /etc/emunix-version)"
echo "STATUS-B3: $(sudo emunix-slot status | tr '\n' ' ')"
echo "COUNTER-B3: $(cat /var/lib/emunix/boot-attempts)"
sleep 40
echo "COUNTER-CLEARED-B3: $(cat /var/lib/emunix/boot-attempts)"
echo "DEFAULT-B3: $(sudo sed -n 's/^default[[:space:]][[:space:]]*//p' /boot/loader/loader.conf)"
echo UPDATELOG-B3:
sudo tail -n 8 /var/log/emunix-update.log
echo HEALTH-B3-""END
EOF
tr '\n' ';' <"$WORK/t3" | sed 's/;$//' >"$WORK/cmds3"
boot shell "$WORK/cmds3" "HEALTH-B3-END"
state AFTER-BOOT3

# --- the claims, read back out of the transcript and the disk state --------------------------
fail() { echo "FAIL: $*" >&2; echo "transcript: $LOG" >&2; exit 1; }
grep -aq 'AFTER-BOOT1 reached: 0' "$LOG" || fail "boot 1 reached multi-user: the blocker did not hold"
grep -aq 'AFTER-BOOT1 counter: 1' "$LOG" || fail "boot 1 did not record attempt 1"
grep -aq 'AFTER-BOOT1 loader: default emunix-b.conf' "$LOG" ||
  fail "boot 1 rolled back: the loader moved on the first unfinished attempt"
grep -aq 'AFTER-BOOT1 bad: none' "$LOG" || fail "boot 1 marked a slot bad"

grep -aq 'AFTER-BOOT2 counter: 2' "$LOG" || fail "boot 2 did not record attempt 2"
grep -aq 'AFTER-BOOT2 bad: none' "$LOG" || fail "boot 2 marked a slot bad"
grep -aq 'AFTER-BOOT2 loader: default emunix-b.conf' "$LOG" ||
  fail "boot 2 switched slots: a userspace counter must never roll back on its own"
grep -aq 'leaving the loader alone' "$LOG" ||
  fail "emunix-boot-health did not log the failed attempt to /var/log/emunix-update.log"

grep -aq 'ROOT-B3: root=PARTLABEL=rootfs_a' "$LOG" || fail "boot 3 did not come up on slot a"
grep -aq "VERSION-B3: $V1" "$LOG" || fail "boot 3 changed /etc/emunix-version"
grep -aq 'STATUS-B3: active: a default: emunix-a.conf' "$LOG" ||
  fail "boot 3 did not report slot a as the active slot and default"
! grep -aq 'bad: b' "$LOG" || fail "a slot was marked bad without an operator asking for it"
grep -aq 'COUNTER-B3: 3' "$LOG" || fail "boot 3 did not start from the count the broken boots left"
grep -aq 'COUNTER-CLEARED-B3: 0' "$LOG" || fail "a healthy boot did not clear the counter"
grep -aq 'DEFAULT-B3: emunix-a.conf' "$LOG" || fail "a healthy boot changed the loader default"
# Nothing switched again on the healthy boot either.
grep -aq 'AFTER-BOOT3 loader: default emunix-a.conf' "$LOG" ||
  fail "a healthy boot moved the loader: something is still rolling back on its own"
grep -aq 'AFTER-BOOT3 bad: none' "$LOG" || fail "a healthy boot marked a slot bad"
grep -aq 'AFTER-BOOT3 counter: 0' "$LOG" || fail "the counter was not clear after the healthy boot"

echo "emunix boot health: failed boots are counted and nothing switches slots by itself"
echo "transcript: $LOG"

#!/usr/bin/env bash
# Prove the first boot of a flashed Emunix image: the last partition grows into the rest of the
# device, /storage gets its ROM tree owned by retrogamer, the shipped password is left alone (and
# `passwd` is what changes it), and a second boot does not run the unit again.
#
# The image copy is enlarged by GROW_SIZE before the first boot: that is what flashing a 13.5 GiB
# image onto a bigger device looks like. Requires root (loop mount), qemu-system-x86, edk2-ovmf,
# expect, socat, gptfdisk. Usage: firstboot-test.sh <emunix.img> [evidence-dir]
set -euo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-qemu.sh
. "$SCRIPT_DIR/lib-qemu.sh"
require_qemu_allowed

IMG=${1:?usage: firstboot-test.sh <emunix.img> [evidence-dir]}
OUT=${2:-$(dirname "$0")/../evidence}
GROW_SIZE=${GROW_SIZE:-8G}
[ -f "$IMG" ] || { echo "no image $IMG" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "firstboot-test.sh must run as root (loop mount)" >&2; exit 1; }
OVMF=/usr/share/edk2/x64
[ -f "$OVMF/OVMF_CODE.4m.fd" ] || { echo "edk2-ovmf is not installed ($OVMF)" >&2; exit 1; }
command -v expect socat sgdisk sfdisk >/dev/null || { echo "expect, socat, gptfdisk and util-linux are required" >&2; exit 1; }

mkdir -p "$OUT"
LOG=$OUT/m0-firstboot.log
WORK=$(mktemp -d)
DISK=$WORK/disk.img
trap 'pkill -f "[q]emu-system-x86_64" 2>/dev/null || true; rm -rf "$WORK"' EXIT
: >"$LOG"

# The disk the "device" turns out to be: bigger than the image, with a relocated backup GPT.
cp --sparse=always "$IMG" "$DISK"
truncate -s "+$GROW_SIZE" "$DISK"
sgdisk --move-second-header "$DISK" >/dev/null
part_size() { sfdisk -d "$1" | sed -n 's|^.*: start= *[0-9]*, size= *\([0-9]*\).*|\1|p' | tail -1; }
SIZE_BEFORE=$(part_size "$DISK")
echo "image $IMG, grown by $GROW_SIZE: last partition is $SIZE_BEFORE sectors before the first boot" | tee -a "$LOG"

VARS=$WORK/OVMF_VARS.fd
cp "$OVMF/OVMF_VARS.4m.fd" "$VARS"
ACCEL=tcg; [ -w /dev/kvm ] && ACCEL=kvm
SOCK=$WORK/qmp.sock

# --- Boot 1: no console input at all, the way a headless or keyboard-less device starts up.
set +e
expect -f - "$DISK" "$LOG" "$OVMF/OVMF_CODE.4m.fd" "$VARS" "$ACCEL" "$SOCK" <<'EXPECT'
set img   [lindex $argv 0]
set log   [lindex $argv 1]
set code  [lindex $argv 2]
set vars  [lindex $argv 3]
set accel [lindex $argv 4]
set sock  [lindex $argv 5]
set timeout 900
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
# No key is sent anywhere: the unit must finish on its own. Its progress lines go to the kernel log,
# where only warnings and errors reach a console, so the proof here is the login prompt: every target
# waits for the oneshot it wants, so nothing gets to a getty if firstboot hangs.
expect {
  -re {emunix login: } {}
  -re {Bailing out|Kernel panic|No bootable device} { puts stderr "boot failed before userspace"; exit 1 }
  timeout { puts stderr "the first boot never completed"; exit 1 }
}
after 4000
# The login prompt above is the proof: every target waits for the oneshot it wants, so nothing reaches
# a getty if firstboot hangs. This boot then has to end without an interactive login - the power key
# sleeps now, so QEMU's ACPI system_powerdown would put the guest to sleep, and a login here was seen
# to hang under the frontend's VT switch. So end it the way a power cut would: the guest is idle, its
# boot has converged, and the next thing this test does is boot the same disk and audit it, which is
# the proof that the cut cost nothing.
qmp "{\"execute\":\"quit\"}"
expect {
  eof {}
  timeout { puts stderr "the VM did not power off after boot 1"; exit 1 }
}
exit 0
EXPECT
RC=$?
set -e
[ "$RC" -eq 0 ] || { echo "FAIL: first boot did not finish on its own (expect rc=$RC)" >&2; exit 1; }

# The first boot must not generate, print or set a password any more.
if grep -q 'generated password' "$LOG"; then
  echo "FAIL: the first boot still generates a password" >&2
  exit 1
fi
if grep -q 'password for retrogamer' "$LOG"; then
  echo "FAIL: the first boot still reports a password change" >&2
  exit 1
fi

# The password `passwd` will set on the second boot. It must never reach the transcript.
NEWPW=EmunixCheck-9f3a
SIZE_AFTER=$(part_size "$DISK")
echo "last partition after the first boot: $SIZE_AFTER sectors" | tee -a "$LOG"
rm -f "$SOCK"

# --- Boot 2: the shipped password still works, `passwd` changes it, and the unit does not run.
set +e
expect -f - "$DISK" "$LOG" "$OVMF/OVMF_CODE.4m.fd" "$VARS" "$ACCEL" "$SOCK" "$NEWPW" <<'EXPECT'
set img   [lindex $argv 0]
set log   [lindex $argv 1]
set code  [lindex $argv 2]
set vars  [lindex $argv 3]
set accel [lindex $argv 4]
set sock  [lindex $argv 5]
set npw   [lindex $argv 6]
set timeout 900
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

# The shipped password is the one that logs in: the first boot did not touch it.
expect {
  -re {login: } { send "retrogamer\r" }
  timeout { puts stderr "no login prompt on the second boot"; exit 1 }
}
expect -re {[Pp]assword: }
send "retrogamer\r"
expect {
  -re {\[retrogamer@emunix[^]]*\]\$ } {}
  -re {Login incorrect} { puts stderr "the first boot changed the shipped password"; exit 1 }
  timeout { puts stderr "no shell with the shipped password"; exit 1 }
}

send "echo EMUNIX-FIRSTBOOT-EVIDENCE\r"
expect -re {EMUNIX-FIRSTBOOT-EVIDENCE}
send "echo \"PASSWD-STATUS: \$(passwd -S retrogamer)\"; test -f /var/lib/emunix/initialized && echo FIRSTBOOT-MARKER-OK; echo '--- firstboot unit on this boot:'; systemctl show -p ActiveState -p ConditionResult -p Result firstboot; journalctl -b -u firstboot --no-pager | tail -3; echo '--- disk:'; findmnt -no SOURCE,SIZE,TARGET /storage; df -h /storage | tail -1; echo '--- storage tree:'; ls -d /storage/*; ls /storage/roms | tr '\\\\n' ' '; echo; stat -c '%U:%G %a %n' /storage /storage/roms/nes; touch /storage/roms/nes/.write-test && echo STORAGE-WRITABLE-AS-RETROGAMER && rm /storage/roms/nes/.write-test; echo '--- root fs:'; findmnt -no OPTIONS /; echo '--- the shipped password against pam_unix (sudo):'; echo retrogamer | sudo -S -k id 2>&1; echo \"SHIPPED-SUDO-RC=\$?\"; echo EMUNIX-FIRSTBOOT-EVIDENCE-A-END\r"
expect {
  -re {EMUNIX-FIRSTBOOT-EVIDENCE-A-END} {}
  timeout { puts stderr "no evidence from the second boot"; exit 1 }
}

# `passwd` is what replaces the shipped password.
send "passwd\r"
expect -re {[Cc]urrent password: }
send "retrogamer\r"
expect -re {[Nn]ew password: }
send "$npw\r"
expect -re {[Rr]etype new password: }
send "$npw\r"
expect {
  -re {\[retrogamer@emunix[^]]*\]\$ } {}
  -re {Authentication token manipulation error|password unchanged} {
    puts stderr "passwd did not change the password"; exit 1
  }
  timeout { puts stderr "passwd never returned"; exit 1 }
}
send "echo \"PASSWD-STATUS-AFTER: \$(passwd -S retrogamer)\"; echo EMUNIX-FIRSTBOOT-EVIDENCE-B-END\r"
expect {
  -re {EMUNIX-FIRSTBOOT-EVIDENCE-B-END} {}
  timeout { puts stderr "no evidence after the password change"; exit 1 }
}

# The shipped password is dead now, and the chosen one is what logs in.
send "exit\r"
expect -re {login: }
send "retrogamer\r"
expect -re {[Pp]assword: }
send "retrogamer\r"
expect {
  -re {Login incorrect} {}
  -re {\[retrogamer@emunix[^]]*\]\$ } { puts stderr "the shipped password still logs in after passwd"; exit 1 }
  timeout { puts stderr "no verdict on the shipped password"; exit 1 }
}
expect -re {login: }
send "retrogamer\r"
expect -re {[Pp]assword: }
send "$npw\r"
expect {
  -re {\[retrogamer@emunix[^]]*\]\$ } {}
  -re {Login incorrect} { puts stderr "the new password does not log in"; exit 1 }
  timeout { puts stderr "no shell with the new password"; exit 1 }
}
send "echo CHOSEN-LOGIN-OK; echo EMUNIX-FIRSTBOOT-EVIDENCE-END\r"
expect -re {EMUNIX-FIRSTBOOT-EVIDENCE-END}
after 2000
# The power key suspends (logind HandlePowerKey=suspend), so QEMU's system_powerdown - an ACPI power
# button - puts this guest to sleep and the test then waits for an eof that never comes. Ask the guest
# to power off instead: it is already logged in.
send "sudo poweroff\r"
expect {
  # This boot changed the account's password, so sudo wants the new one. Expect does not echo what is
  # sent at a password prompt, which is why the transcript check below still holds.
  -re {[Pp]assword for [^:\r\n]*: } { send "$npw\r"; exp_continue }
  eof {}
  timeout { puts stderr "the VM did not power off after boot 2"; exit 1 }
}
exit 0
EXPECT
RC=$?
set -e
[ "$RC" -eq 0 ] || { echo "FAIL: the second boot did not verify (expect rc=$RC)" >&2; exit 1; }

# --- The claims, read back out of the transcript.
fail() { echo "FAIL: $*" >&2; echo "transcript: $LOG" >&2; exit 1; }
# firstboot narrates itself through the kernel log, where only warnings and errors reach a console,
# so the proof it ran is the marker it leaves and the partition it grew - not its own prose.
grep -q 'FIRSTBOOT-MARKER-OK' "$LOG" || fail "the first boot did not leave its completion marker"
[ "$SIZE_AFTER" -gt "$SIZE_BEFORE" ] ||
  fail "the last partition did not grow ($SIZE_BEFORE -> $SIZE_AFTER sectors)"
# The transcript carries the shell's escape sequences in front of the output lines, hence the
# unanchored markers.
grep -q 'PASSWD-STATUS: retrogamer P ' "$LOG" || fail "passwd -S retrogamer is not P on the second boot"
grep -q 'PASSWD-STATUS-AFTER: retrogamer P ' "$LOG" || fail "passwd -S retrogamer is not P after the change"
grep -q 'SHIPPED-SUDO-RC=0' "$LOG" || fail "sudo refused the shipped password before passwd"
grep -q 'Login incorrect' "$LOG" || fail "the shipped password was not rejected at the console after passwd"
grep -q 'CHOSEN-LOGIN-OK' "$LOG" || fail "the chosen password did not log in"
grep -q 'STORAGE-WRITABLE-AS-RETROGAMER' "$LOG" || fail "retrogamer cannot write the /storage tree"
grep -q 'ConditionResult=no' "$LOG" || fail "the unit's condition did not hold on the second boot"
grep -q 'skipped, unmet condition check' "$LOG" || fail "the second boot did not skip firstboot"
if grep -qF "$NEWPW" "$LOG"; then fail "the chosen password is in the transcript"; fi

echo "first boot: partition $SIZE_BEFORE -> $SIZE_AFTER sectors, /storage seeded, shipped password kept until passwd, second boot skipped the unit"
echo "transcript: $LOG"

#!/usr/bin/env bash
# Boot a built image under QEMU + OVMF and prove it reaches multi-user with a serial login.
# Requires root (loop mount), qemu-system-x86, edk2-ovmf, expect.
# Usage: boot-test.sh <emunix.img> [log]
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-qemu.sh
. "$SCRIPT_DIR/lib-qemu.sh"
require_qemu_allowed

IMG=${1:?usage: boot-test.sh <emunix.img> [log]}
LOG=${2:-$(dirname "$0")/../evidence/m0-boot.log}
OVMF=/usr/share/edk2/x64
[ -f "$IMG" ] || { echo "no image $IMG" >&2; exit 1; }
[ -f "$OVMF/OVMF_CODE.4m.fd" ] || { echo "edk2-ovmf is not installed ($OVMF)" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "boot-test.sh must run as root (loop mount)" >&2; exit 1; }

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-loop.sh
. "$SCRIPT_DIR/lib-loop.sh"
WORK=$(mktemp -d)
VARS=$WORK/OVMF_VARS.fd
MNT=$WORK/mnt
LOOP=
trap 'umount -R "$MNT" 2>/dev/null || true; losetup -d "${LOOP:-}" 2>/dev/null || true; rm -rf "$WORK"' EXIT

# firstboot.service grows the disk and seeds /storage, and this test asserts that work: the marker is
# NOT pre-seeded, so the copy runs a real first boot. The image itself is never touched.
cp --sparse=always "$IMG" "$WORK/disk.img"

cp "$OVMF/OVMF_VARS.4m.fd" "$VARS"
ACCEL=tcg; [ -w /dev/kvm ] && ACCEL=kvm
mkdir -p "$(dirname "$LOG")"
: >"$LOG" # each run is its own transcript

expect -f - "$WORK/disk.img" "$LOG" "$OVMF/OVMF_CODE.4m.fd" "$VARS" "$ACCEL" <<'EXPECT'
set img [lindex $argv 0]
set log [lindex $argv 1]
set code [lindex $argv 2]
set vars [lindex $argv 3]
set accel [lindex $argv 4]
set timeout 900
log_file $log
spawn qemu-system-x86_64 -machine q35 -accel $accel -m 2048 -smp 2 \
  -drive if=pflash,format=raw,readonly=on,file=$code \
  -drive if=pflash,format=raw,file=$vars \
  -drive file=$img,format=raw,if=virtio -snapshot \
  -display none -serial stdio -no-reboot
expect {
  -re {login: } { send "retrogamer\r" }
  -re {Bailing out|Kernel panic|No bootable device} { puts stderr "boot failed before userspace"; exit 1 }
  eof { puts stderr "qemu exited before the login prompt"; exit 1 }
  timeout { puts stderr "timeout waiting for a login prompt"; exit 1 }
}
expect -re {[Pp]assword: }
send "retrogamer\r"
# login() flushes pending tty input, so wait for the shell prompt before typing the block.
expect {
  -re {\[retrogamer@emunix[^]]*\]\$ } {}
  -re {login: } { puts stderr "retrogamer could not log in"; exit 1 }
  timeout { puts stderr "no shell prompt after login"; exit 1 }
}
# One marked block: these lines are the acceptance evidence.
send "id -un; cat /etc/emunix-version; systemctl is-system-running; systemctl get-default; findmnt -no OPTIONS /; for m in /boot /var /home /storage; do findmnt -no TARGET,FSTYPE \$m; done; systemctl --failed --no-legend; systemctl status emunix-tdp.service --no-pager; echo EMUNIX-EVIDENCE-END\r"
expect {
  -re {EMUNIX-EVIDENCE-END} {}
  -re {login: } { puts stderr "retrogamer could not log in"; exit 1 }
  timeout { puts stderr "no shell after login"; exit 1 }
}
# The network services and the saves tree: a device with no keyboard cannot be given roms at all
# without them. No $() anywhere in this line, so nothing here needs Tcl escaping. The sentinel is
# split ("EMUNIX-NET""-END", no space) so the tty echo of the command cannot match it: expect would
# fire before the commands had run and power the machine off on a blank answer. The login prompt
# beats firstboot to the console - getty@tty1 only orders against tty1, and this is ttyS0 - so wait
# for systemd to finish converging before reading state, then print the marker rather than assuming it.
send "systemctl is-system-running --wait; echo BOOT-CONVERGED; findmnt -no TARGET,SOURCE /storage; ls /storage; cat /var/lib/emunix/initialized; cat /etc/hostname; systemctl is-active sshd smb avahi-daemon; ss -ltn | grep -E ':22|:445'; smbclient -L //127.0.0.1 -U retrogamer%retrogamer -m SMB3 -g | grep -i storage; echo SHARE-DONE; ls /storage/saves; echo SAVES-DONE; grep -h HandlePowerKey /etc/systemd/logind.conf.d/*.conf; echo EMUNIX-NET\"\"-END\r"
expect {
  -re {EMUNIX-NET-END} {}
  -re {login: } { puts stderr "the shell was lost before the network evidence"; exit 1 }
  timeout { puts stderr "no network evidence"; exit 1 }
}
# The marker echoes before the commands run; the prompt proves the output is in the log.
expect -re {\[retrogamer@emunix[^]]*\]\$ }
send "sudo poweroff\r"
# Also proves the wheel+sudo grant: sudo prompts and then the machine goes down.
expect {
  -re {assword for} { send "retrogamer\r"; exp_continue }
  eof {}
  timeout { puts stderr "system did not power off"; exit 1 }
}
EXPECT
echo "boot test transcript: $LOG"

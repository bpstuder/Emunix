#!/usr/bin/env bash
# Assert a built Emunix disk image is what the build claims: GPT labels, systemd-boot on the
# ESP, the generated fstab, the user and machine-id. Needs root (loop device, mounts).
set -euo pipefail
IMG=${1:?usage: verify-image.sh <emunix.img>}
[ -f "$IMG" ] || { echo "FAIL: $IMG does not exist" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "FAIL: verify-image.sh must run as root (loop devices, mounts)" >&2; exit 1; }

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib-loop.sh
. "$SCRIPT_DIR/lib-loop.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
LOOP=$(attach_image "$IMG")
MNT=$(mktemp -d)
cleanup() {
  set +e
  umount -R "$MNT" 2>/dev/null
  losetup -d "$LOOP" 2>/dev/null
  rmdir "$MNT"
}
trap cleanup EXIT

# 1. Partition table.
for spec in 1:esp 2:rootfs_a 3:rootfs_b 4:var 5:home; do
  sgdisk --info="${spec%%:*}" "$IMG" | grep -q "Partition name: '${spec#*:}'" ||
    fail "partition ${spec%%:*} is not labelled ${spec#*:}"
done

# 1b. Media budget: a release must fit a 16 GB USB stick (15.02 GiB usable) and the layout must not
# grow back. Sizes are asserted in sectors because sgdisk aligns the partition start: 512 MiB is
# 1048576 sectors, 5 GiB is 10485760. var stays 2 GiB (the updater's cache), home is the rest and
# firstboot grows it to the device end.
[ "$(stat -c %s "$IMG")" -le $((14 * 1024 * 1024 * 1024)) ] ||
  fail "$IMG is $(stat -c %s "$IMG") bytes, over 14 GiB: it may not fit a 16 GB stick"
for spec in 1:esp:1048576 2:rootfs_a:10485760 3:rootfs_b:10485760; do
  idx=${spec%%:*}; rest=${spec#*:}; name=${rest%%:*}; want=${rest#*:}
  got=$(sgdisk --info="$idx" "$IMG" | sed -n 's/.*Partition size: \([0-9]*\) sectors.*/\1/p')
  [ "$got" = "$want" ] ||
    fail "partition $idx ($name) is $got sectors, not $want (esp 512 MiB, slots 5 GiB: configs/partition-layout.md)"
done

# 2. ESP: bootloader, entries, kernel, initramfs.
mount -o ro "${LOOP}p1" "$MNT"
for f in EFI/systemd/systemd-bootx64.efi loader/loader.conf vmlinuz-linux initramfs-linux.img \
  loader/entries/emunix-a.conf loader/entries/emunix-b.conf; do
  [ -f "$MNT/$f" ] || fail "/$f missing from the ESP"
done
# build-image.sh states COMPRESSION="zstd" in the image's mkinitcpio.conf; assert the shipped
# archive follows it (a lost line only survives today because mkinitcpio's own default is zstd).
# mkinitcpio puts pre-compressed files (.ko.zst, firmware) in an uncompressed early cpio and
# appends the compressed main archive, so the zstd frame starts after the first cpio trailer, not
# at byte 0.
INITRAMFS=$MNT/initramfs-linux.img
[ "$(stat -c %s "$INITRAMFS")" -lt $((120 * 1024 * 1024)) ] ||
  fail "/initramfs-linux.img is $(stat -c %s "$INITRAMFS") bytes: the ESP cannot hold a kernel and several generations"
cpio_end=$(grep -abo 'TRAILER!!!' "$INITRAMFS" | sed -n '1s/:.*//p')
[ -n "$cpio_end" ] || fail "/initramfs-linux.img has no cpio trailer: not an initramfs image"
# Skip the zero padding after the early cpio and require the zstd magic (28 b5 2f fd) there.
magic=$(od -An -v -tx1 -j "$((cpio_end + 10))" -N 16384 "$INITRAMFS" | tr -d ' \n' | sed 's/^\(00\)*//' | cut -c1-8)
[ "$magic" = 28b52ffd ] ||
  fail "/initramfs-linux.img's main archive is not zstd-compressed (found $magic after the early cpio)"
grep -q '^default emunix-a\.conf$' "$MNT/loader/loader.conf" || fail "loader.conf does not default to emunix-a.conf"
# CPU microcode must be in what the entries actually load. mkinitcpio's microcode hook writes the
# concatenated amd-ucode blobs into the uncompressed early cpio that leads this initramfs, so the
# kernel finds them before it unpacks anything. (The package's own /boot/amd-ucode.img is a legacy
# copy nothing references; mkinitcpio writes no separate image.) An image without the blob boots
# without the errata and Spectre fixes, and nothing on the device reports that.
ucode_off=$(grep -abo 'kernel/x86/microcode/AuthenticAMD.bin' "$INITRAMFS" | sed -n '1s/:.*//p' || true)
[ -n "$ucode_off" ] ||
  fail "/initramfs-linux.img has no kernel/x86/microcode/AuthenticAMD.bin: the image ships no CPU microcode"
[ "$ucode_off" -lt "$cpio_end" ] ||
  fail "AuthenticAMD.bin sits past the early cpio trailer: the kernel would not load it early"
# The name is preceded by the newc header, whose 7th 8-hex-digit field is the file size.
ucode_size=$(od -An -v -c -j "$((ucode_off - 110 + 54))" -N 8 "$INITRAMFS" | tr -d ' \n')
[ "$((16#$ucode_size))" -gt 100000 ] ||
  fail "the early AuthenticAMD.bin is $((16#$ucode_size)) bytes: not an amd-ucode blob"
for slot in a b; do
  grep -qx 'initrd  /initramfs-linux.img' "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf does not load /initramfs-linux.img, the file the microcode check covers"
  grep -q "root=PARTLABEL=rootfs_$slot ro" "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf does not boot rootfs_$slot read-only"
  # The debug cmdline: a silent or blanked console and a hung panic are what made the ROG Ally's
  # first boot unreadable, so neither may be dropped from one entry alone.
  grep -q 'consoleblank=0 panic=20' "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf is missing consoleblank=0 panic=20"
  # The last console= is /dev/console: it must be the panel. A trailing serial console sends every
  # systemd status line to a port nothing is attached to, which reads as a frozen screen.
  [ "$(grep -oE 'console=[^ ]+' "$MNT/loader/entries/emunix-$slot.conf" | tail -n1)" = console=tty0 ] ||
    fail "emunix-$slot.conf does not end its console= list with tty0: /dev/console would be the serial port"
  # systemd's messages stay on the journal: `journalctl -u <unit>` must keep finding them, which a
  # systemd.log_target=kmsg detour costs (measured 2026-11-28).
  ! grep -q 'systemd.log_target' "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf sends systemd's messages to kmsg: journalctl -u <unit> would stop finding them"
  # amd_pstate=* came from ROCKNIX and has never been measured on this device. The 0.25 s freeze
  # was mis-attributed to it on 2026-11-28, so the cmdline stays limited to what was tested here.
  ! grep -q 'amd_pstate' "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf carries amd_pstate=*, which has never been measured on the ROG Ally"
  ! grep -q 'quiet' "$MNT/loader/entries/emunix-$slot.conf" ||
    fail "emunix-$slot.conf boots with quiet: the console would hide the failure it is debugged for"
done
# One template writes both entries: nothing but the slot may differ between them.
[ "$(sed 's/rootfs_a/rootfs_X/; s/ (slot a)/ (slot X)/' "$MNT/loader/entries/emunix-a.conf")" = \
  "$(sed 's/rootfs_b/rootfs_X/; s/ (slot b)/ (slot X)/' "$MNT/loader/entries/emunix-b.conf")" ] ||
  fail "emunix-a.conf and emunix-b.conf differ by more than the slot"
umount "$MNT"

# 3. rootfs_a: the generated fstab, the user, machine-id, the frontend, the session.
mount -o ro "${LOOP}p2" "$MNT"
for f in etc/fstab etc/machine-id etc/emunix-version etc/hostname usr/bin/retroarch \
  etc/pacman.conf etc/sudoers.d/10-wheel \
  etc/systemd/system/multi-user.target.wants/NetworkManager.service \
  usr/bin/es-de usr/lib/libretro/nestopia_libretro.so usr/bin/gamescope \
  usr/lib/libfreeimage.so \
  usr/local/bin/emunix-session etc/systemd/user/emunix-session.service \
  usr/local/bin/emunix-firstboot etc/systemd/system/firstboot.service \
  etc/systemd/system/multi-user.target.wants/firstboot.service usr/bin/growpart \
  usr/local/bin/emunix-slot usr/local/bin/emunix-etc-overlay etc/systemd/system/emunix-etc-overlay.service \
  etc/systemd/system/sysinit.target.wants/emunix-etc-overlay.service \
  usr/bin/minisign usr/bin/zstd usr/bin/partx usr/bin/truncate usr/bin/mcopy \
  usr/share/pacman/keyrings/emunix.gpg usr/share/pacman/keyrings/emunix-trusted \
  usr/local/bin/emunix-os-updater usr/local/lib/emunix/lib-update.sh \
  etc/systemd/system/emunix-os-updater.service etc/systemd/system/emunix-os-updater.timer \
  etc/systemd/system/timers.target.wants/emunix-os-updater.timer \
  etc/systemd/system/getty@tty1.service.d/autologin.conf \
  etc/systemd/system/getty.target.wants/getty@tty1.service \
  etc/emulationstation/es_settings.xml etc/emulationstation/es_systems.xml \
  etc/udev/rules.d/70-emunix-gamepads.rules etc/udev/rules.d/80-emunix-ally-buttons.rules \
  usr/share/emunix/gamecontrollerdb.txt usr/local/bin/emunix-pad-order \
  usr/local/bin/emunix-tdp etc/systemd/system/emunix-tdp.service \
  etc/systemd/system/multi-user.target.wants/emunix-tdp.service \
  etc/sudoers.d/30-emunix-tdp \
  usr/share/emunix/power-profiles/quiet.sh usr/share/emunix/power-profiles/balanced.sh \
  usr/share/emunix/power-profiles/performance.sh \
  usr/bin/asusd usr/lib/systemd/system/asusd.service \
  usr/share/dbus-1/system.d/asusd.conf \
  usr/bin/ryzenadj; do
  # -L too: the enabled unit is a symlink to an absolute path in the image, not in this host.
  [ -e "$MNT/$f" ] || [ -L "$MNT/$f" ] || fail "/$f missing from rootfs_a"
done
# The firmware trim (profiles/base.txt) drops the intel/nvidia/atheros splits, so assert the parts
# this hardware does have survived: no image test can see a missing GPU blob, because QEMU has no
# amdgpu, and the first symptom would be a black screen on the handheld.
for f in usr/lib/firmware/amdgpu/psp_13_0_11_ta.bin.zst \
  usr/lib/firmware/mediatek/WIFI_RAM_CODE_MT7922_1.bin.zst \
  usr/lib/firmware/mediatek/BT_RAM_CODE_MT7922_1_1_hdr.bin.zst; do
  [ -e "$MNT/$f" ] || fail "/$f missing: the firmware trim dropped a device the handhelds need"
done
# The share, the shell and mDNS are the only way onto a device with no keyboard. Asserted here
# because a missing symlink or a config the unit cannot parse is invisible until someone tries.
[ -f "$MNT/etc/samba/smb.conf" ] || fail "no smb.conf: /storage cannot be shared"
grep -q '^\[storage\]' "$MNT/etc/samba/smb.conf" || fail "smb.conf has no [storage] share"
grep -q 'server min protocol = SMB2' "$MNT/etc/samba/smb.conf" || fail "smb.conf still allows SMB1"
for u in sshd smb avahi-daemon; do
  [ -L "$MNT/etc/systemd/system/multi-user.target.wants/$u.service" ] || fail "$u is not enabled"
done
for f in etc/samba/smb.conf usr/local/bin/emunix-retroarch etc/systemd/logind.conf.d/emunix-power.conf; do
  [ -e "$MNT/$f" ] || fail "/$f missing from rootfs_a"
done
# The power button sleeps; a clean shutdown lives in the frontend, not on the power key.
grep -qx 'HandlePowerKey=suspend' "$MNT/etc/systemd/logind.conf.d/emunix-power.conf" ||
  fail "the power key does not suspend"
grep -q 'name="ShowQuitMenu" value="true"' "$MNT/etc/emulationstation/es_settings.xml" ||
  fail "the frontend has no reboot/power off menu"
# Everything RetroArch launches goes through emunix-retroarch: a direct retroarch command would put
# saves and states back next to the roms.
! grep -q '<command>/usr/bin/retroarch ' "$MNT/etc/emulationstation/es_systems.xml" ||
  fail "a system calls retroarch directly: its saves would not land in /storage/saves"
grep -q '<command>/usr/local/bin/emunix-retroarch gb ' "$MNT/etc/emulationstation/es_systems.xml" ||
  fail "es_systems.xml does not route systems through emunix-retroarch"
grep -q -- '--autologin retrogamer' "$MNT/etc/systemd/system/getty@tty1.service.d/autologin.conf" ||
  fail "tty1 autologin is not configured for retrogamer"
grep -q 'ROMDirectory.*"/storage/roms"' "$MNT/etc/emulationstation/es_settings.xml" ||
  fail "es_settings.xml does not point ES-DE at /storage/roms"
grep -q 'SDL_GAMECONTROLLERCONFIG_FILE=/usr/share/emunix/gamecontrollerdb.txt' \
  "$MNT/etc/systemd/user/emunix-session.service" ||
  fail "the session unit does not point SDL at the shipped gamecontrollerdb"
grep -q 'SDL_JOYSTICK_HIDAPI=1' "$MNT/etc/systemd/user/emunix-session.service" ||
  fail "the session unit does not keep SDL HIDAPI on"
grep -q '<name>power</name>' "$MNT/etc/emulationstation/es_systems.xml" ||
  fail "es_systems.xml has no power system for the ES-DE menu"
grep -qx 'retrogamer ALL=(root) NOPASSWD: /usr/local/bin/emunix-tdp quiet' \
  "$MNT/etc/sudoers.d/30-emunix-tdp" || fail "the ES-DE sudoers grant is missing"
# power-profiles-daemon must not ship: it races asusd for the platform_profile interface.
[ ! -e "$MNT/usr/bin/powerprofilesctl" ] ||
  fail "power-profiles-daemon is installed: it races asusd for platform_profile"
[ "$(grep -c 'platform:Linux' "$MNT/usr/share/emunix/gamecontrollerdb.txt")" -gt 0 ] ||
  fail "the shipped gamecontrollerdb has no Linux entries"
if find "$MNT/etc/udev/rules.d" -name '*.rules' -print0 |
   xargs -0 -r grep -h -v '^[[:space:]]*#' | grep -q 'MODE="0666"'; then
  fail "a udev rule world-writes a device (MODE=\"0666\")"
fi
# The AUR build toolchain must not survive into the image.
for f in usr/bin/gcc usr/bin/cmake usr/bin/make build etc/sudoers.d/20-aurbuilder root/aur.txt; do
  [ ! -e "$MNT/$f" ] || fail "/$f is build residue: the image ships a compiler"
done

# Update trust anchor: the image must carry BP's published public half byte for byte, and it must
# parse as a minisign Ed25519 public key. An image without it can never verify an update.
ANCHOR=$SCRIPT_DIR/../configs/rootfs/etc/emunix/update.pub
[ -f "$ANCHOR" ] || fail "no update trust anchor at $ANCHOR (BP's public half is missing)"
[ "$(sha256sum "$ANCHOR" | cut -d' ' -f1)" = "$(sha256sum "$MNT/etc/emunix/update.pub" | cut -d' ' -f1)" ] ||
  fail "/etc/emunix/update.pub is not the repo's trust anchor ($ANCHOR)"
[ "$(wc -l <"$MNT/etc/emunix/update.pub")" -eq 2 ] ||
  fail "/etc/emunix/update.pub is not a two-line minisign public key"
awk 'NR==2' "$MNT/etc/emunix/update.pub" | base64 -d | od -An -tx1 | grep -q '^ *45 64' ||
  fail "/etc/emunix/update.pub is not a minisign Ed25519 public key"

# pacman.conf ships from the template in build-image.sh, not from the build host: anything the
# host had configured (a private repository, a host-only option) must not be published inside the
# release image. Allowed content: the template's options and repos, plus [emunix].
for repo in core extra; do
  grep -qx "\[$repo\]" "$MNT/etc/pacman.conf" || fail "pacman.conf has no [$repo] stanza"
done
unexpected=$(awk '
  /^\[/ { section = $0; if (section !~ /^\[(options|core|extra|emunix)\]$/) print section; next }
  section == "[options]" && $0 !~ /^[[:space:]]*(#|$)/ &&
    $1 !~ /^(HoldPkg|Architecture|CacheDir|SigLevel|LocalFileSigLevel)$/ { print "[options] " $1 }
' "$MNT/etc/pacman.conf")
[ -z "$unexpected" ] || fail "pacman.conf carries what the image template does not: $unexpected"

# [emunix] repo: the image trusts BP's committed public half and configures the repository
# with signature checking required, so an unsigned or foreign-signed repo cannot install.
grep -q '^\[emunix\]' "$MNT/etc/pacman.conf" || fail "pacman.conf has no [emunix] stanza"
grep -q '^SigLevel = Required DatabaseRequired$' "$MNT/etc/pacman.conf" ||
  fail "the [emunix] stanza does not require signatures"
awk '/^\[emunix\]/ {inrepo=1; next} /^\[/ {inrepo=0} inrepo && /^Server = / {found=1} END {exit !found}' \
  "$MNT/etc/pacman.conf" || fail "the [emunix] stanza has no Server line"
[ "$(sha256sum "$MNT/usr/share/pacman/keyrings/emunix.gpg" | cut -d' ' -f1)" = \
  "$(sha256sum "$SCRIPT_DIR/../packages/emunix-keyring/emunix.gpg" | cut -d' ' -f1)" ] ||
  fail "/usr/share/pacman/keyrings/emunix.gpg is not the committed public half"
[ "$(grep -c '^\[emunix\]' "$MNT/etc/pacman.conf")" -eq 1 ] ||
  fail "pacman.conf does not have exactly one [emunix] stanza"

grep -qiE '^PARTUUID=[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12} +/ +ext4 +ro' "$MNT/etc/fstab" ||
  fail "fstab has no read-only PARTUUID root"
grep -qiE '^PARTUUID=[0-9a-f-]{36} +/var +btrfs' "$MNT/etc/fstab" ||
  fail "fstab has no /var mount for the /etc overlay"
grep -qiE '^PARTUUID=[0-9a-f-]{36} +/storage +btrfs.*subvol=storage' "$MNT/etc/fstab" ||
  fail "fstab has no /storage subvolume"
# Devices must not be named by PARTLABEL: another OS can carry the same GPT name (SteamOS ships an
# `esp`), and then /boot, /var and /home resolve to whichever device udev probed last.
! grep -q '^PARTLABEL=' "$MNT/etc/fstab" ||
  fail "fstab resolves devices by PARTLABEL, which another OS can reuse"
# A failed mount sends systemd to emergency.target, and this image ships no root password: nofail
# is what keeps one broken mount from turning the console into a dead end.
grep -qiE '^PARTUUID=[0-9a-f-]{36} +/boot +vfat.*nofail' "$MNT/etc/fstab" ||
  fail "fstab mounts /boot without nofail: a broken ESP would stop the boot in emergency mode"
# udev names /dev/disk/by-partuuid/<guid> in lower case and systemd takes the fstab value verbatim,
# so an upper-case GUID orders the mount after a device unit that never appears - every mount fails.
! grep -qE '^PARTUUID=[^[:space:]]*[A-F]' "$MNT/etc/fstab" ||
  fail "fstab carries an upper-case PARTUUID: udev's by-partuuid names are lower case"
# Nothing may switch root slots on its own: the retry counter cannot see a slot whose kernel never
# starts, and the automatic rollback into the unpopulated rootfs_b left the Ally unable to boot.
! grep -rq 'OnFailure=emunix-rollback' "$MNT/etc/systemd/system" ||
  fail "a unit still rolls back to the other slot automatically"
[ ! -e "$MNT/etc/systemd/system/emunix-rescue.service" ] ||
  fail "the emergency-mode rescue unit is back"
grep -q '^retrogamer:' "$MNT/etc/passwd" || fail "user retrogamer missing"
grep -q '^wheel:.*retrogamer' "$MNT/etc/group" || fail "retrogamer is not in wheel"
[ -s "$MNT/etc/machine-id" ] || fail "machine-id is empty"
[ "$(readlink "$MNT/etc/systemd/system/default.target")" = /usr/lib/systemd/system/multi-user.target ] ||
  fail "default target is not multi-user.target"
umount "$MNT"

# 4. var: first boot has not run yet, so its unit must still fire on the flashed device.
mount -o ro "${LOOP}p4" "$MNT"
[ ! -e "$MNT/lib/emunix/initialized" ] ||
  fail "/var/lib/emunix/initialized is in the image: first boot would be skipped"
umount "$MNT"

# 5. home: the user's directory and the /storage subvolume live on their own partition.
mount -o ro "${LOOP}p5" "$MNT"
[ -d "$MNT/retrogamer" ] || fail "/home/retrogamer missing from the home partition"
grep -q 'emunix-session' "$MNT/retrogamer/.bash_profile" || fail "tty1 login does not start the session"
# Asset policy: no ROMs, BIOS or saves are baked into the image.
[ -d "$MNT/storage" ] || fail "/storage btrfs subvolume missing"
[ -z "$(ls -A "$MNT/storage")" ] || fail "/storage is not empty: the image ships content"

echo "verified $IMG: 5 labels, systemd-boot + 2 entries, kernel/initramfs, fstab + mounts, retrogamer, machine-id"

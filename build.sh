#!/usr/bin/env bash
set -euo pipefail
BASE=$PWD
W=$(mktemp -d)
mkdir -p output "$W"/{iso,ram,esp,data}
LOOP=
cleanup(){ for p in data esp iso; do sudo umount "$W/$p" 2>/dev/null || true; done; if [[ -n $LOOP ]]; then sudo losetup -d "$LOOP"; fi; }
trap cleanup EXIT
cd "$W"
rsync -L ftp.arm.slackware.com::slackwarearm/platform/aarch64/bootware/installer-aio/slackwareaarch64-current/efi_generic.iso .
rsync -L ftp.arm.slackware.com::slackwarearm/platform/aarch64/bootware/installer-aio/slackwareaarch64-current/efi_generic.iso.md5 .
md5sum -c efi_generic.iso.md5
sudo mount -o loop,ro efi_generic.iso iso
# Identify the actual installer initrd; refuse ambiguous layouts.
mapfile -t INIT < <(find iso -type f \( -iname '*initrd*' -o -iname '*initramfs*' \) | grep -viE 'osinitrd|\.txt$|\.asc$')
printf '%s\n' "${INIT[@]}"
[[ ${#INIT[@]} == 1 ]] || { echo 'Installer initrd layout requires inspection'; exit 1; }
git clone --depth 1 --branch asahi https://github.com/AsahiLinux/linux.git linux
git clone --depth 1 https://github.com/asahi-alarm/PKGBUILDs.git configs
cp configs/linux-asahi/config linux/.config
printf "linux %s\nconfig %s\n" "$(git -C linux rev-parse HEAD)" "$(git -C configs rev-parse HEAD)" > "$BASE/output/SOURCES.txt"
cd linux
scripts/config --disable MODULE_SIG_FORCE --disable LOCALVERSION_AUTO --enable BLK_DEV_INITRD --enable EFI --enable EFI_STUB --enable DEVTMPFS --enable DEVTMPFS_MOUNT --enable EXT4_FS --enable VFAT_FS --enable BLK_DEV_NVME --enable USB_STORAGE --enable USB_XHCI_HCD
scripts/config --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS ""
make olddefconfig
make -j"$(nproc)" Image modules dtbs
REL=$(make -s kernelrelease)
make INSTALL_MOD_PATH="$W/modules" modules_install
cd "$W"
case $(file -b "${INIT[0]}") in
 *gzip*) gzip -dc "${INIT[0]}";;
 *XZ*) xz -dc "${INIT[0]}";;
 *Zstandard*) zstd -dc "${INIT[0]}";;
 *cpio*) cat "${INIT[0]}";;
 *) echo 'Unsupported initrd format'; exit 1;;
esac | (cd ram; sudo cpio -idm --no-absolute-filenames)
sudo test -e ram/sbin/setup || sudo test -e ram/usr/lib/setup/setup || { echo 'Native setup not found'; exit 1; }
sudo rm -rf ram/lib/modules ram/usr/lib/modules
sudo mkdir -p ram/lib/modules
sudo cp -a modules/lib/modules/. ram/lib/modules/
sudo depmod -b "$W/ram" "$REL"
(cd ram; sudo find . -print0 | sudo cpio --null -o -H newc | gzip -1) > installer.gz
git clone --depth 1 --recursive https://github.com/AsahiLinux/m1n1.git
make -C m1n1 ARCH= RELEASE=1 -j"$(nproc)"
git clone --depth 1 --branch asahi-releng https://github.com/AsahiLinux/u-boot.git
make -C u-boot apple_m1_defconfig
make -C u-boot -j"$(nproc)"
git clone --depth 1 https://github.com/AsahiLinux/asahi-scripts.git
git clone --depth 1 https://github.com/AsahiLinux/asahi-installer.git
for repo in m1n1 u-boot asahi-scripts asahi-installer; do printf "%s %s\n" "$repo" "$(git -C "$repo" rev-parse HEAD)" >> "$BASE/output/SOURCES.txt"; done
cat m1n1/build/m1n1.bin linux/arch/arm64/boot/dts/apple/*.dtb u-boot/u-boot-nodtb.bin > boot.bin
# Package the kernel and boot assets for manual installation into Slackware.
mkdir -p pkg/{boot/asahi,lib/modules,install}
cp linux/arch/arm64/boot/Image pkg/boot/asahi/Image
cp boot.bin pkg/boot/asahi/
cp -a modules/lib/modules/. pkg/lib/modules/
cp linux/arch/arm64/boot/dts/apple/*.dtb pkg/boot/asahi/
printf 'kernel-asahi: Asahi kernel and stage-2 boot assets\n' > pkg/install/slack-desc
(cd pkg; tar --owner=0 --group=0 -cJf "$W/kernel-asahi-${REL//-/_}-aarch64-1.txz" .)
SIZE=$(du -sm iso | cut -f1)
IMG="$BASE/output/slackware-asahi.img"
truncate -s "$((SIZE+4096))M" "$IMG"
parted -s "$IMG" mklabel gpt mkpart ESP fat32 1MiB 1025MiB set 1 esp on mkpart slackware ext4 1025MiB 100%
LOOP=$(sudo losetup --find --show --partscan "$IMG")
sudo udevadm settle
sudo mkfs.vfat -F32 -n ASAHIBOOT "${LOOP}p1"
sudo mkfs.ext4 -F -L SLACKWARE "${LOOP}p2"
sudo mount "${LOOP}p1" esp
sudo mount "${LOOP}p2" data
sudo rsync -a iso/ data/
sudo mkdir -p esp/EFI/BOOT esp/boot data/asahi
sudo cp linux/arch/arm64/boot/Image esp/boot/Image
sudo cp installer.gz esp/boot/
sudo cp boot.bin kernel-asahi-*.txz data/asahi/
sudo mkdir -p data/asahi/sources
for repo in asahi-scripts asahi-installer; do git -C "$repo" archive --format=tar.gz --output="$W/$repo.tar.gz" HEAD; sudo cp "$W/$repo.tar.gz" data/asahi/sources/; done
cat > grub.cfg <<'GRUB'
search --no-floppy --label ASAHIBOOT --set=root
set timeout=5
menuentry 'Slackware AArch64 - Asahi installer' {
 linux /boot/Image rw root=/dev/ram0
 initrd /boot/installer.gz
}
GRUB
sudo grub-mkstandalone -O arm64-efi -o esp/EFI/BOOT/BOOTAA64.EFI "boot/grub/grub.cfg=$W/grub.cfg"
sync
cleanup
LOOP=
xz -T2 -1 "$IMG"
cd "$BASE/output"
sha256sum *.xz > SHA256SUMS

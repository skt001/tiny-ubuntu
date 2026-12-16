Tiny Ubuntu live ISO (UEFI)
==========================

This ISO is built from the final tiny-ubuntu.img in the usb/
directory of this project (read-only source). Layout:

  /esp.img                    FAT16 EFI boot image (El Torito UEFI)
                              EFI/BOOT/shim+GRUB, boot/vmlinuz,
                              boot/initrd.img (ISO9660-CD capable)
  /EFI/BOOT/, /EFI/ubuntu/    mirror of the ESP EFI tree (for tools
                              that copy it to a USB stick)
  /boot/vmlinuz               same kernel as in esp.img
  /boot/initrd.img            same initrd as in esp.img
  /boot/grub/grub.cfg         GRUB menu (FAT entries + ISO9660 fallback)
  /live/filesystem.squashfs   live root filesystem (same bytes as
                              in tiny-ubuntu.img /live/)

Boot flow (UEFI): firmware loads BOOTX64.EFI (shim) from the
El Torito FAT image, shim loads the signed GRUB, GRUB loads the
kernel and initrd. The initrd init mounts the CD as ISO9660,
loop-mounts /live/filesystem.squashfs, overlays tmpfs and starts
systemd. The ISO also carries a GPT with an EF00 partition over
the El Torito image, so writing the ISO to a USB stick with dd
gives a UEFI-bootable stick as well. BIOS boot is not provided.

Verification boundary: boot has been checked in virtual
machines (QEMU + OVMF, VirtualBox VM). Boot on real hardware,
disk installation on real hardware, and acceptance by a real
Secure Boot firmware are not verified. The signed shim/GRUB
chain is checked mechanically (digest and allow-list anchors);
that does not by itself prove real-firmware acceptance.

Note: fbx64.efi is intentionally absent from EFI/BOOT. Shim
loaded as BOOTX64.EFI tries fbx64.efi first; fbx looks for the
BOOTX64.CSV-named EFI/ubuntu/shimx64.efi (not in this layout)
and resets the machine, looping before GRUB runs. Without it
shim loads GRUB directly.

Volume label: TINYUBUNTUISO. FAT label inside esp.img: TINYUBUNTU.

Rights: the build scripts and configuration in this project are
MIT licensed (documentation CC BY 4.0); see LICENSE and NOTICE
in the project root (those two files are not contained in this
ISO). This ISO is an aggregate containing Ubuntu
packages (including signed shim/GRUB, kernel and firmware)
under their own licenses; per-package copyright notices are in
/usr/share/doc/*/copyright inside the live rootfs. The build
tools xorriso/mtools/dosfstools/cpio are not redistributed
with this project; obtain them from your distribution (see
iso/tools/README.md in the project).

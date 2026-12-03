#!/usr/bin/env bash
# Artix Linux LUKS2 (Argon2id) + Limine automated installer
# Run from Artix live ISO (base or graphical).
# THIS WILL WIPE THE TARGET DISK.
#
# Usage:
#   chmod +x artix-luks-limine-install.sh
#   ./artix-luks-limine-install.sh /dev/nvme0n1
#
# Validated against Artix wiki Installation + InstallationWithPartialDiskEncryption
# (Limine, OpenRC, unencrypted ESP/boot, encrypted root) as of Dec 2026.
# Strong LUKS2 options supported because Limine does not unlock the volume.

set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 /dev/disk"
  echo "Example: $0 /dev/nvme0n1"
  exit 1
fi

DISK="$1"

# Safety checks
if ! command -v basestrap >/dev/null || ! command -v artix-chroot >/dev/null; then
  echo "ERROR: This script must be run from an Artix live environment (basestrap/artix-chroot missing)."
  exit 1
fi

if [[ ! -b "$DISK" ]]; then
  echo "ERROR: $DISK is not a block device."
  exit 1
fi

echo "=== Artix LUKS2 + Limine Installer ==="
echo "Target disk: $DISK"
echo "WARNING: ALL DATA ON $DISK WILL BE DESTROYED."
read -rp "Type 'YES' to continue: " confirm
if [[ "$confirm" != "YES" ]]; then
  echo "Aborted."
  exit 1
fi

# Prompt for passphrase (twice for confirmation)
while true; do
  read -rsp "Enter LUKS passphrase: " PASSPHRASE
  echo
  read -rsp "Confirm LUKS passphrase: " PASSPHRASE2
  echo
  if [[ "$PASSPHRASE" == "$PASSPHRASE2" && -n "$PASSPHRASE" ]]; then
    break
  else
    echo "Passphrases do not match or empty. Try again."
  fi
done

HOSTNAME="artix"
TIMEZONE="America/Chicago"   # Change if desired
LOCALE="en_US.UTF-8"

echo "Using hostname: $HOSTNAME"
echo "Timezone: $TIMEZONE"

# Partition
echo "=== Partitioning ==="
sgdisk --zap-all "$DISK" || true
parted -s "$DISK" mklabel gpt
parted -s -a optimal "$DISK" mkpart primary fat32 1MiB 1GiB
parted -s "$DISK" set 1 esp on
parted -s -a optimal "$DISK" mkpart primary 1GiB 100%

# Detect partition names (handles nvme vs sd)
if [[ "$DISK" == *nvme* ]]; then
  ESP="${DISK}p1"
  ROOTPART="${DISK}p2"
else
  ESP="${DISK}1"
  ROOTPART="${DISK}2"
fi

echo "ESP: $ESP"
echo "Root partition: $ROOTPART"

# Format ESP
echo "=== Formatting ESP ==="
mkfs.fat -F32 -n ESP "$ESP"

# LUKS2 with strong parameters
echo "=== Creating strong LUKS2 volume ==="
echo -n "$PASSPHRASE" | cryptsetup luksFormat \
  --type luks2 \
  --cipher aes-xts-plain64 \
  --key-size 512 \
  --hash sha512 \
  --pbkdf argon2id \
  --iter-time 10000 \
  --pbkdf-memory 1048576 \
  --pbkdf-parallel 4 \
  --use-urandom \
  --batch-mode \
  "$ROOTPART"

# Open
echo -n "$PASSPHRASE" | cryptsetup open "$ROOTPART" cryptroot --batch-mode

# Format root
mkfs.ext4 -L ROOT /dev/mapper/cryptroot

# Mount
mount /dev/mapper/cryptroot /mnt
mkdir -p /mnt/boot
mount "$ESP" /mnt/boot

# Install packages (validated list)
echo "=== basestrap ==="
basestrap /mnt \
  base base-devel \
  openrc elogind-openrc \
  linux linux-firmware \
  intel-ucode \
  cryptsetup cryptsetup-openrc \
  networkmanager networkmanager-openrc \
  git neovim \
  dosfstools efibootmgr limine \
  man-db man-pages \
  sudo \
  gptfdisk

# fstab
fstabgen -U /mnt >> /mnt/etc/fstab

# Get LUKS UUID for cmdline
LUKS_UUID=$(blkid -s UUID -o value "$ROOTPART")
echo "LUKS UUID: $LUKS_UUID"

# Configuration via chroot script
echo "=== Configuring system (chroot) ==="
cat > /mnt/root/chroot-setup.sh << 'CHROOT_EOF'
#!/bin/bash
set -euo pipefail

# Locale
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

# Timezone
ln -sf "/usr/share/zoneinfo/TIMEZONE_PLACEHOLDER" /etc/localtime
hwclock --systohc

# Hostname
echo "HOSTNAME_PLACEHOLDER" > /etc/hostname
cat > /etc/hosts << EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   HOSTNAME_PLACEHOLDER.localdomain HOSTNAME_PLACEHOLDER
EOF
echo "hostname='HOSTNAME_PLACEHOLDER'" > /etc/conf.d/hostname

# mkinitcpio
sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block encrypt filesystems fsck)/' /etc/mkinitcpio.conf
mkinitcpio -P

# Limine
mkdir -p /boot/EFI/limine
cat > /boot/EFI/limine/limine.conf << EOF
timeout: 5

/Artix Linux
    protocol: linux
    path: boot():/vmlinuz-linux
    cmdline: cryptdevice=UUID=LUKS_UUID_PLACEHOLDER:cryptroot root=/dev/mapper/cryptroot rw
    module_path: boot():/initramfs-linux.img
    module_path: boot():/intel-ucode.img
EOF

cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/

# efibootmgr (DISK and part will be substituted)
efibootmgr --create \
  --disk "DISK_PLACEHOLDER" \
  --part 1 \
  --label "Artix Linux Limine" \
  --loader '\\EFI\\limine\\BOOTX64.EFI' \
  --unicode || true

# NetworkManager
rc-update add NetworkManager default

echo "=== Chroot configuration complete ==="
echo "Set root password now:"
passwd

echo "Optional: create user (recommended)"
read -rp "Create user 'user' with sudo? (y/N): " createuser
if [[ "$createuser" =~ ^[Yy]$ ]]; then
  useradd -m -G wheel -s /bin/bash user
  passwd user
  echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
  chmod 440 /etc/sudoers.d/wheel
fi
CHROOT_EOF

# Substitute placeholders
sed -i "s|TIMEZONE_PLACEHOLDER|$TIMEZONE|g" /mnt/root/chroot-setup.sh
sed -i "s|HOSTNAME_PLACEHOLDER|$HOSTNAME|g" /mnt/root/chroot-setup.sh
sed -i "s|LUKS_UUID_PLACEHOLDER|$LUKS_UUID|g" /mnt/root/chroot-setup.sh
sed -i "s|DISK_PLACEHOLDER|$DISK|g" /mnt/root/chroot-setup.sh

chmod +x /mnt/root/chroot-setup.sh

# Run chroot setup
artix-chroot /mnt /root/chroot-setup.sh

# Cleanup
rm -f /mnt/root/chroot-setup.sh

echo "=== Installation complete ==="
echo "Unmounting..."
umount -R /mnt || true
cryptsetup close cryptroot || true

echo ""
echo "Reboot now. You will be prompted ONCE for the LUKS passphrase."
echo "If Limine does not appear, check UEFI boot order or run efibootmgr from a live environment."
echo "Done."

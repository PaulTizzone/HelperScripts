#!/usr/bin/bash
# Auto-detect main disk (NVMe or SATA)
if ls /dev/nvme* &>/dev/null; then
    MAINDISK=$(ls /dev/nvme* | grep -E 'nvme[0-9]+$' | head -n1)
else
    MAINDISK=$(ls /dev/sd* | grep -E 'sd[a-z]$' | head -n1)
fi

if [ -z "$MAINDISK" ]; then
    echo "ERROR: No bootable disk detected. Aborting." >&2
    exit 1
fi

MOUNTDISK="$MAINDISK"p2
#MOUNTDISK=/dev/mapper/linux # FOR LUKS
SWAPSPACE=4G

# Verify UEFI boot mode (64-bit for most modern systems)
if [ -d /sys/firmware/efi ]; then
    BOOT_MODE=$(cat /sys/firmware/efi/fw_platform_size 2>/dev/null)
    if [ "$BOOT_MODE" = "64" ]; then
        echo "UEFI boot mode confirmed (64-bit)"
    else
        echo "WARNING: Unexpected UEFI boot mode size: $BOOT_MODE. Expecting 64." >&2
    fi
else
    echo "ERROR: Not running in UEFI mode. This script requires UEFI." >&2
    exit 1
fi


# Verify internet connection
echo "Checking network interfaces..."
ip link
ip addr
echo "Testing connectivity (3 pings, 5s timeout)..."
if ping -c 3 -W 5 google.com &>/dev/null; then
    echo "Internet connection verified."
else
    echo "ERROR: No internet connection. Please check your network setup." >&2
    exit 1
fi


# Synchronise system time and enable NTP
timedatectl set-ntp true


# List drives
lsblk


# Partition drives
# WARNING: This will DESTROY ALL DATA on $MAINDISK!
echo "Wiping partitions on $MAINDISK..."
sgdisk -Z $MAINDISK
if [ $? -ne 0 ]; then
    echo "ERROR: Failed to wipe disk. Aborting." >&2
    exit 1
fi

sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -N2 -t2:8304 -c2:LINUX $MAINDISK # FOR USE OF ENTIRE DISK
if [ $? -ne 0 ]; then
    echo "ERROR: Failed to create partitions. Aborting." >&2
    exit 1
fi
echo "Partition table created on $MAINDISK:"
lsblk "$MAINDISK"

#sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -n2:0:-1T -t2:8304 -c2:LINUX $MAINDISK # FOR LEAVING 1TB AT END

# Format first partition as FAT (for booting)
mkfs.fat -F32 -n EFI "$MAINDISK"p1
if [ $? -ne 0 ]; then
    echo "ERROR: Failed to format EFI partition. Aborting." >&2
    exit 1
fi


# Enable encryption (optional) and set password, then open encrypted drive and map it to /dev/mapper/linux
#cryptsetup luksFormat "$MAINDISK"p2 # FOR LUKS
#cryptsetup open "$MAINDISK"p2 linux # FOR LUKS


# Format second partition as BTRFS
mkfs.btrfs -f -L LINUX $MOUNTDISK
if [ $? -ne 0 ]; then
    echo "ERROR: Failed to format btrfs partition. Aborting." >&2
    exit 1
fi


# Create and mount btrfs subvolumes
echo "Creating btrfs subvolumes..."
mount $MOUNTDISK /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@log
btrfs subvolume create /mnt/@cache

umount /mnt

# Mount subvolumes with proper options
mount -o noatime,ssd,discard,compress=zstd,subvol=@ $MOUNTDISK /mnt
mkdir -p /mnt/{efi,home,var}
mount -o noatime,ssd,discard,compress=zstd,subvol=@home $MOUNTDISK /mnt/home
mkdir -p /mnt/var/log /mnt/var/cache
mount -o noatime,ssd,discard,compress=zstd,subvol=@log $MOUNTDISK /mnt/var/log
mount -o noatime,ssd,discard,compress=zstd,subvol=@cache $MOUNTDISK /mnt/var/cache
#btrfs filesystem mkswapfile --size $SWAPSPACE /mnt/swapfile
mount "$MAINDISK"p1 /mnt/efi

echo "Filesystem layout:"
lsblk -f


# Select local mirrors
reflector -c AU -a 24 --p http,https --sort rate --save /etc/pacman.d/mirrorlist


# Install required packages to new installation
pacstrap -K /mnt base linux linux-firmware pacman-contrib base-devel util-linux nano cryptsetup btrfs-progs git unzip sbctl networkmanager sudo openssh efibootmgr bluez bluez-utils
# include intel-ucode or amd-ucode for processor ucode
# include mesa for AMD graphics driver
#pacstrap -K /mnt base linux linux-firmware pacman-contrib base-devel util-linux nano cryptsetup btrfs-progs git unzip sbctl networkmanager sudo openssh efibootmgr bluez bluez-utils amd-ucode mesa

# Generate swap in zram
pacstrap /mnt zram-generator
cat > /mnt/etc/systemd/zram-generator.conf << 'EOF'
[zram0]
# Allocate half of total RAM for zram
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
EOF
systemctl enable systemd-zram-generator.service

# Generate fstab file
genfstab -U /mnt >> /mnt/etc/fstab


# Configure locale & time settings & hostname
# Enable en_AU.UTF-8 locale
sed -i 's/^#\?en_AU.UTF-8/en_AU.UTF-8/' /mnt/etc/locale.gen
systemd-firstboot --root /mnt --prompt


# Change root into new Arch installation
arch-chroot -S /mnt


# Generate locales & Synchronise time to EFI
locale-gen
hwclock --systohc


# Set root password, create new user and set password
passwd
USERNAME=paul
useradd -m $USERNAME
usermod -aG wheel,power,storage,users $USERNAME
passwd $USERNAME
EDITOR=nano visudo


# Boot Configuration
# Set default btrfs subvolume (dynamically find the @ subvolume ID)
ROOT_SUBVOL=$(btrfs subvolume list /mnt | awk '$NF == "@" {print $1; exit}')
if [ -z "$ROOT_SUBVOL" ]; then
    echo "ERROR: Could not find root subvolume '@'. Aborting." >&2
    exit 1
fi
btrfs subvolume set-default "$ROOT_SUBVOL" /mnt
mkdir /etc/cmdline.d
echo "rootflags=subvol=@ quiet rw" > /etc/cmdline.d/root.conf
#echo "quiet rw" > /etc/cmdline.d/root.conf
nano /etc/mkinitcpio.conf
	#MODULES=(zram)
	#HOOKS=(base systemd autodetect modconf kms keyboard sd-vconsole sd-encrypt block filesystems resume fsck)
	#	Only use sd-encrypt for a Luks encrypted drive
	#	Only use resume for hibernation (laptops)
nano /etc/mkinitcpio.d/linux.preset
	#	Uncomment ALL-config, default_uki, default_options, fallback_uki & fallback_options
	#	Comment default_config, default_image, fallback_config, fallback_image


# Modify pacman config
nano /etc/pacman.conf
pacman -Syu


# Sort out services
systemctl enable systemd-resolved systemd-timesyncd NetworkManager bluetooth.service
systemctl mask systemd-networkd
systemctl enable fstrim.timer #For SSDs only


# Regenerate entire boot loader
mkdir -p /efi/EFI/Linux
mkinitcpio -P
bootctl install --esp-path=/efi
nano /efi/loader/loader.conf
	#	Set Timeout to at least 3 seconds.


# Sync and reboot
sync
exit
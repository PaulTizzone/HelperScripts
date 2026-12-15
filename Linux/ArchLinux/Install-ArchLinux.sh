# INSTALLATION

# For convenience, you can use the following variables for automation:
MAINDISK=/dev/nvme0n1
MOUNTDISK="$MAINDISK"p2
#MOUNTDISK=/dev/mapper/linux # FOR LUKS
SWAPSPACE=4G

# Verify boot mode - should how 64 for 64-bit UEFI and 32 for 32-bit UEFI
cat /sys/firmware/efi/fw_platform_size


# Verify internet connection
ip link
ip a
ping google.com


# Synchronise system time
timedatectl


# List drives
lsblk


# Partition drives
sgdisk -Z $MAINDISK
sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -N2 -t2:8304 -c2:LINUX $MAINDISK # FOR USE OF ENTIRE DISK
#sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -n2:0:-1T -t2:8304 -c2:LINUX $MAINDISK # FOR LEAVING 1TB AT END

# Format first partition as FAT (for booting)
mkfs.fat -F32 -n EFI "$MAINDISK"p1


# Enable encryption (optional) and set password, then open encrypted drive and map it to /dev/mapper/linux
#cryptsetup luksFormat "$MAINDISK"p2 # FOR LUKS
#cryptsetup open "$MAINDISK"p2 linux # FOR LUKS


# Format second partition as BTRFS
mkfs.btrfs -f -L LINUX $MOUNTDISK


# Create btrfs subvolumes
mount $MOUNTDISK /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@root
#btrfs subvolume create /mnt/@var
btrfs subvolume create /mnt/@log
btrfs subvolume create /mnt/@cache
#btrfs subvolume create /mnt/@snapshots
#btrfs subvolume create /mnt/@swap
umount /mnt
mount -o noatime,ssd,compress=zstd,subvol=@ $MOUNTDISK /mnt
mkdir /mnt/{efi,home,root,var,.snapshots}
#mkdir /mnt/{efi,home,root,var,.snapshots,swap}
mount -o noatime,ssd,compress=zstd,subvol=@home $MOUNTDISK /mnt/home
mount -o noatime,ssd,compress=zstd,subvol=@root $MOUNTDISK /mnt/root
#mount -o noatime,ssd,compress=zstd,subvol=@var $MOUNTDISK /mnt/var
mkdir /mnt/var/log
mkdir /mnt/var/cache
mount -o noatime,ssd,compress=zstd,subvol=@log $MOUNTDISK /mnt/var/log
mount -o noatime,ssd,compress=zstd,subvol=@cache $MOUNTDISK /mnt/var/cache
#mount -o noatime,ssd,compress=zstd,subvol=@snapshots $MOUNTDISK /mnt/.snapshots
#mount -o noatime,ssd,compress=zstd,subvol=@swap $MOUNTDISK /mnt/swap
#btrfs filesystem mkswapfile --size $SWAPSPACE --uuid clear /mnt/swap/swapfile
mount "$MAINDISK"p1 /mnt/efi


# Select local mirrors
reflector -c AU -a 24 --p http,https --sort rate --save /etc/pacman.d/mirrorlist


# Install required packages to new installation
pacstrap -K /mnt base linux linux-firmware pacman-contrib base-devel util-linux nano cryptsetup btrfs-progs git unzip sbctl networkmanager sudo openssh efibootmgr bluez bluez-utils
# include intel-ucode or amd-ucode for processor ucode
# include mesa for AMD graphics driver
#pacstrap -K /mnt base linux linux-firmware pacman-contrib base-devel util-linux nano cryptsetup btrfs-progs git unzip sbctl networkmanager sudo openssh efibootmgr bluez bluez-utils amd-ucode mesa


# Generate fstab file with swap
#echo "" >> /mnt/etc/fstab
#echo "#Swap" >> /mnt/etc/fstab
#echo "/swap/swapfile none swap defaults 0 0" >> /mnt/etc/fstab
#swapon /mnt/swap/swapfile
genfstab -U /mnt >> /mnt/etc/fstab
echo "/dev/zram0 none swap defaults,discard,pri=100,x-systemd.makefs 0 0" >> /mnt/etc/fstab
#swapoff /mnt/swap/swapfile


# Configure locale & time settings & hostname
sed -i -e "/^#"en_AU.UTF-8"/s/^#//" /mnt/etc/locale.gen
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
btrfs subvolume set-default 256 /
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

# Configuring Zram:
echo "ACTION==\"add\", KERNEL==\"zram0\", ATTR{initstate}==\"0\", ATTR{comp_algorithm}=\"zstd\", ATTR{disksize}=\"$SWAPSPACE\", TAG+=\"systemd\"" >> /etc/udev/rules.d/99-zram.rules
echo "vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0" >> /etc/sysctl.d/99-vm-zram-parameters.conf


# For hibernation only
VARRESUME=$(findmnt -no UUID -T /swap/swapfile) #Swap UUID
VAROFFSET=$(btrfs inspect-internal map-swapfile -r /swap/swapfile) #Swap Offset
echo "resume=UUID=$VARRESUME resume_offset=$VAROFFSET" > /etc/cmdline.d/hibernate.conf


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
#sync
exit
systemctl reboot --firmware-setup





# POST INSTALL

# Check Secure Boot status - Setup Mode needs to be enabled.
sudo sbctl status


# Create and enroll keys
sudo sbctl create-keys
sudo sbctl enroll-keys -m


# Check which keys need to be signed.
sudo sbctl verify


# Sign with the following (typical ones listed below)
#sudo sbctl sign -s -o /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed /usr/lib/systemd/boot/efi/systemd-bootx64.efi
sudo sbctl sign -s /efi/EFI/systemd/systemd-bootx64.efi
sudo sbctl sign -s /efi/EFI/BOOT/BOOTX64.EFI
sudo sbctl sign -s /efi/EFI/Linux/arch-linux.efi
sudo sbctl sign -s /efi/EFI/Linux/arch-linux-fallback.efi
#sudo sbctl sign -s /efi/EFI/Microsoft/Boot/bootmgfw.efi
#sudo sbctl sign -s /efi/EFI/Microsoft/Boot/bootmgr.efi


# Re-install linux kernel to confirm automatic re-signing
sudo pacman -S linux
sudo sbctl verify
reboot


# Enroll key in TPM to auto decrypt on boot, after confirming Secure Boot. # FOR LUKS ONLY!
sudo sbctl status
sudo sbctl verify
sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7  /dev/gpt-auto-root-luks
reboot


# Resolve any sync write issues with LUKS. # FOR LUKS ONLY!
cryptsetup --perf-no_read_workqueue --perf-no_write_workqueue --persistent refresh root


# Install Plasma for Wayland
#sudo pacman -Sy xorg plasma plasma-wayland-session sddm konsole dolphin ark
sudo pacman -Sy plasma-meta sddm konsole dolphin ark kate kcalc print-manager sddm-kcm
sudo systemctl enable sddm.service


# Add some flavours to Arch -- add to shell
echo "alias diff='diff --color=auto'
alias grep='grep --color=auto'
alias ip='ip -color=auto'
export LESS='-R --use-color -Dd+r$Du+b$'
alias ls='ls --color=auto'" >> ~/.bashrc

sudo pacman -S noto-fonts noto-fonts-emoji libertinus-font ttf-dejavu ttf-droid gnu-free-fonts ttf-ibm-plex ttf-bitstream-vera ttf-croscore ttf-liberation nerd-fonts


# Security
sudo pacman -S ufw gufw

# Pacman cleanup schedule
sudo systemctl enable paccache.timer



# PRINTERS
sudo pacman -S cups cups-pdf nss-mdns system-config-printer
sudo systemctl enable avahi-daemon.service
sudo systemctl enable cups.service
#sudo nano /etc/nsswitch.conf


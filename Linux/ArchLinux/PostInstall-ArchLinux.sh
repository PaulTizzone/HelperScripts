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


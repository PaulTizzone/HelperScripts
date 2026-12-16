#!/usr/bin/bash
# Arch Linux Automated Installer with Terminal GUI (dialog)
# Bootstrapped from a live Arch ISO via curl fetch → direct execution

set -euo pipefail

# ── Ensure 'dialog' is available ────────────────────────────────────────────────
# The Arch ISO does NOT ship with dialog, so we install it first.
if ! command -v dialog &>/dev/null; then
    echo "Installing 'dialog' package... (required for TUI)"
    pacman -Sy --noconfirm dialog || {
        echo "ERROR: Failed to install dialog. Please ensure the live ISO has network connectivity and archlinux repo mirrors configured." >&2
        exit 1
    }
fi

DIALOG=$(command -v dialog 2>/dev/null || echo "")
TMP_DIR=$(mktemp -d /tmp/arch-installer.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

# ── Helpers & Logging ────────────────────────────────────────────────────────

# Installation log file — /mnt/root/arch-installer.log during live ISO,
# /root/arch-installer.log inside chroot.
LOG_FILE="/mnt/root/arch-installer.log"

log_file() {
    # Append a timestamped line to the install log on disk.
    local msg="$1"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    echo "[$ts] $msg" >> "$LOG_FILE" 2>/dev/null || true
}

log() {
    local msg="$1"
    dialog --msgbox "$msg" 10 60
}

info_box() {
    local title="$1" content="$2"
    dialog --title "$title" --msgbox "$content" 14 70
}

script_timestamp_info() {
    # Display this script's own modification timestamp for version validation
    local mod_time mtime_raw
    mtime_raw=$(stat -c '%Y' "$0" 2>/dev/null || stat -f '%m' "$0" 2>/dev/null)
    if [ -n "$mtime_raw" ]; then
        mod_time=$(date -d "@$mtime_raw" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null \
                 || date -r "$mtime_raw" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null)
    else
        mod_time="unknown"
    fi
    info_box "Script Version Timestamp" "This is the last modification time for this installer script:\n\n  $mod_time\n\nEnsure you are running the latest version from the repository."
}

confirm_box() {
    # Returns 0 if yes, 1 if no
    dialog --yesno "$1" 8 60
}

input_box() {
    local title="$1" prompt="$2" default="${3:-}"
    local result
    result=$(dialog --stdout --title "$title" --inputbox "$prompt" 8 55 "$default" 2>/dev/null) || return 1
    echo "$result"
}

password_box() {
    local title="$1" prompt="$2"
    dialog --stdout --title "$title" --passwordbox "$prompt" 8 55 2>/dev/null || (echo ""; return 1)
}

gauge_progress() {
    # Usage: gauge_progress "command to run" | --gauge "message" percent_height
    dialog --gauge "$1" 6 50 < <(eval "$2")
}

phase_menu() {
    local -n phases=$1   # nameref to array of label-value pairs
    dialog --title "Installation Phase" --menu "Select phase to run:" \
        16 70 $((${#phases[@]} / 2 + 1)) "${phases[@]}" 2>"$TMP_DIR/choice"
}

exit_on_error() {
    log "ERROR: $1" >&2
    exit 1
}

# ── Phase 1.5: Unattended mode (skip all dialogs when -u/--unattended) ──────

phase_unattended_check() {
    if [ "${UNATTENDED:-0}" = "1" ]; then
        info_box "Unattended Mode" "Running in unattended mode — all interactive prompts are skipped."
    fi
}

# ── Phase 1: Prerequisites ───────────────────────────────────────────────────

phase_prereqs() {
    # UEFI check
    if [ ! -d /sys/firmware/efi ]; then
        exit_on_error "Not running in UEFI mode. This script requires UEFI."
    fi
    log_file "Phase 2: Prerequisites — UEFI confirmed"
    local BOOT_MODE
    BOOT_MODE=$(cat /sys/firmware/efi/fw_platform_size 2>/dev/null)
    if [ "$BOOT_MODE" = "64" ]; then
        info_box "UEFI Check" "UEFI boot mode confirmed (64-bit)."
    else
        info_box "UEFI Warning" "Unexpected UEFI boot mode size: $BOOT_MODE. Expecting 64."
    fi

    # Internet check — show minimal output in the dialog
    echo "Testing connectivity..."
    if ! ping -c 3 -W 5 google.com &>/dev/null; then
        exit_on_error "No internet connection. Please check your network setup."
    fi
    info_box "Network" "Internet connection verified."

    # NTP sync
    timedatectl set-ntp true
    info_box "Time Sync" "System time synchronised (NTP enabled)."
}

# ── Phase 3: Disk selection ──────────────────────────────────────────────────

phase_disk_select() {
    local disk_list=()
    log_file "Phase 3: Disk selection started"

    # Collect whole disks (type=disk) as clean menu entries: <value> <display>
    while IFS=' ' read -r name size type model; do
        [ "$type" = "disk" ] || continue
        local display="$name"
        [ -n "$size" ] && display+=" ($(echo "$size" | sed 's/[[:space:]]//g'))"
        disk_list+=("$name" "$display")
    done < <(lsblk --noheadings --output NAME,SIZE,TYPE,RM,MODEL | awk '$3=="disk"' | head -20)

    if [ ${#disk_list[@]} -eq 0 ]; then
        exit_on_error "No bootable disk detected. Aborting."
    fi

    # Let user pick by device name (not index). Menu value = raw NAME like sda, nvme0n1.
    $DIALOG --title "Select Main Disk" \
        --menu "Choose the disk to install Arch Linux on:\n\n(All data on the selected disk will be destroyed!)" \
        12 45 $((${#disk_list[@]} / 2 + 1)) "${disk_list[@]}" 2>"$TMP_DIR/disk_sel" || return 1

    MAINDISK=$(<"$TMP_DIR/disk_sel")
    MAINDISK=$(echo "$MAINDISK" | xargs)  # trim whitespace

    # Determine partition prefix: 'p' for NVMe/MMC (nvme0n1p2, mmcblk0p2), '' for SCSI/SATA (sda2)
    if [[ "$MAINDISK" == nvme* || "$MAINDISK" == mmcblk* ]]; then
        PART_PREFIX="p"
    else
        PART_PREFIX=""
    fi

    if [ -z "$MAINDISK" ]; then
        exit_on_error "No disk selected. Aborting."
    fi

    info_box "Disk Selected" "Main disk: /dev/$MAINDISK\nPartition layout:\n  ${MAINDISK}1 → EFI (1 GB)\n  ${MAINDISK}2 → Btrfs (rest of disk)"
}

# ── Phase 4: LUKS toggle ────────────────────────────────────────────────────

phase_luks_toggle() {
    confirm_box "Enable LUKS encryption?\n\nEncrypts the main partition with LUKS.\nRequired for full-disk encryption.\n\nNote: You will be prompted for a passphrase during installation." && \
        USE_LUKS=1 || USE_LUKS=0

    if [ "$USE_LUKS" -eq 1 ]; then
        MOUNTDISK="/dev/mapper/linux"
    else
        MOUNTDISK="/dev/${MAINDISK}${PART_PREFIX}2"
    fi
}

# ── Phase 5: Partitioning options ────────────────────────────────────────────

phase_partition_options() {
    PART_SIZE=$(input_box "Btrfs Partition Size" \
        "Enter size for the Arch Linux btrfs partition (in GB).\n\nDefaults to the entire remaining disk if left blank.\nEFI boot partition will be 1 GB." \
        "") || return 1

    confirm_box "This will wipe all data on $MAINDISK!\n\nProceed with partitioning?" || return 1
}

phase_execute_partitioning() {
    log_file "Phase 5: Executing partitioning on ${MAINDISK}"
    # Wipe disk
    if ! sgdisk -Z "$MAINDISK" &>/dev/null; then
        exit_on_error "Failed to wipe disk. Aborting."
    fi

    local PART_CMD
    if [ -n "${PART_SIZE:-}" ]; then
        # Remove trailing G/g suffix (validate GB unit)
        local size_val="${PART_SIZE%G}"
        size_val="${size_val%g}"
        # Create partition with user-specified size (relative to partition 1 end)
        PART_CMD="-n1:0:+1G -t1:ef00 -c1:EFI -n2:+${size_val}G -t2:8304 -c2:LINUX"
    else
        # Default: full remaining disk for btrfs
        PART_CMD="-n1:0:+1G -t1:ef00 -c1:EFI -N2 -t2:8304 -c2:LINUX"
    fi

    if ! sgdisk $PART_CMD "$MAINDISK" &>/dev/null; then
        exit_on_error "Failed to create partitions. Aborting."
    fi

    log_file "Phase 5: Partition table created successfully"
    info_box "Partitioning Complete" "Partition table created on $MAINDISK:\n\n$(lsblk -f "$MAINDISK")"
}

# ── Phase 6: Formatting & mounting ───────────────────────────────────────────

phase_format_mount() {
    # EFI partition
    if ! mkfs.fat -F32 -n EFI "${MAINDISK}${PART_PREFIX}1" &>/dev/null; then
        exit_on_error "Failed to format EFI partition. Aborting."
    fi

    # LUKS setup
    if [ "${USE_LUKS:-0}" -eq 1 ]; then
        echo "Setting up LUKS encryption..."
        cryptsetup luksFormat --type luks2 "${MAINDISK}${PART_PREFIX}2" <<< y || \
            exit_on_error "LUKS format failed. Aborting."
        cryptsetup open "${MAINDISK}${PART_PREFIX}2" linux || \
            exit_on_error "LUKS open failed. Aborting."
    fi

    # Btrfs partition
    if ! mkfs.btrfs -f -L LINUX "$MOUNTDISK" &>/dev/null; then
        exit_on_error "Failed to format btrfs partition. Aborting."
    fi

    # Create subvolumes
    info_box "Btrfs" "Creating subvolumes..."
    mount "$MOUNTDISK" /mnt
    btrfs subvolume create /mnt/@ || true
    btrfs subvolume create /mnt/@home || true
    btrfs subvolume create /mnt/@log || true
    btrfs subvolume create /mnt/@cache || true
    umount /mnt

    # Mount subvolumes
    mount -o noatime,ssd,discard,compress=zstd,subvol=@ "$MOUNTDISK" /mnt
    mkdir -p /mnt/{efi,home,var}
    mount -o noatime,ssd,discard,compress=zstd,subvol=@home "$MOUNTDISK" /mnt/home
    mkdir -p /mnt/var/log /mnt/var/cache
    mount -o noatime,ssd,discard,compress=zstd,subvol=@log "$MOUNTDISK" /mnt/var/log
    mount -o noatime,ssd,discard,compress=zstd,subvol=@cache "$MOUNTDISK" /mnt/var/cache
    mount "${MAINDISK}${PART_PREFIX}1" /mnt/efi

    info_box "Filesystem Layout" "Mounts complete:\n\n$(lsblk -f)"
}

# ── Phase 7: Country selector for reflector ──────────────────────────────────

phase_country_select() {
    local country_menu=(
        "0" "Australia (AU)"
        "1" "Germany (DE)"
        "2" "United Kingdom (GB)"
        "3" "United States (US)"
        "4" "France (FR)"
        "5" "Canada (CA)"
        "6" "Japan (JP)"
        "7" "New Zealand (NZ)"
        "8" "Netherlands (NL)"
        "9" "Switzerland (CH)"
    )

    $DIALOG --title "Select Country for Mirror List" --menu \
        "Choose your country to select mirrors (for faster downloads):\n\n$(printf '  %s) %-40s\n' "${country_menu[@]}")\n\nLeave blank to type a custom country code." \
        20 65 10 "${country_menu[@]}" 2>"$TMP_DIR/country_sel"

    if [ $? -ne 0 ]; then return 1; fi

    local sel=$($DIALOG --stdout "$(cat "$TMP_DIR/country_sel")") || return 1
    case "$sel" in
        0) REFLECTOR_COUNTRY="AU" ;;
        1) REFLECTOR_COUNTRY="DE" ;;
        2) REFLECTOR_COUNTRY="GB" ;;
        3) REFLECTOR_COUNTRY="US" ;;
        4) REFLECTOR_COUNTRY="FR" ;;
        5) REFLECTOR_COUNTRY="CA" ;;
        6) REFLECTOR_COUNTRY="JP" ;;
        7) REFLECTOR_COUNTRY="NZ" ;;
        8) REFLECTOR_COUNTRY="NL" ;;
        9) REFLECTOR_COUNTRY="CH" ;;
        *)
            REFLECTOR_COUNTRY=$($DIALOG --stdout --title "Custom Country" \
                --inputbox "Enter country code (e.g., IE, BR, IN):" 8 50) || return 1
            ;;
    esac

    if [ -z "$REFLECTOR_COUNTRY" ]; then
        exit_on_error "No country selected. Aborting."
    fi
}

phase_execute_reflector() {
    info_box "Mirrors" "Selecting mirrors for $REFLECTOR_COUNTRY..."
    reflector -c "$REFLECTOR_COUNTRY" -a 24 --p http,https --sort rate --save /etc/pacman.d/mirrorlist
    info_box "Mirrors Set" "Mirror list updated:\n$(head -5 /etc/pacman.d/mirrorlist)"
}

# ── Phase 8: Package selection (ucode auto-detect + mesa) ────────────────────

phase_auto_detect_packages() {
    local extra_pkgs=()

    # Detect CPU for ucode
    if lscpu | grep -qi "GenuineIntel"; then
        info_box "CPU Detected" "Intel CPU found — intel-ucode will be installed."
        extra_pkgs+=(intel-ucode)
    elif lscpu | grep -qi "AuthenticAMD"; then
        info_box "CPU Detected" "AMD CPU found — amd-ucode will be installed."
        extra_pkgs+=(amd-ucode)
    fi

    # Detect AMD GPU (check for amdgpu/radeon kernel modules)
    if lsmod | grep -qE 'amdgpu|radeon'; then
        info_box "GPU Detected" "AMD GPU detected — mesa will be installed."
        extra_pkgs+=(mesa)
    fi

    # Let the user see what was auto-detected
    local pkg_list="base linux linux-firmware pacman-contrib base-devel util-linux nano cryptsetup btrfs-progs git unzip sbctl networkmanager sudo openssh efibootmgr bluez bluez-utils dialog"
    if [ ${#extra_pkgs[@]} -gt 0 ]; then
        info_box "Auto-detected Packages" "Extra packages:\n$(printf '  %s\n' "${extra_pkgs[@]}")\n\nThese will be added to the pacstrap command."
        pkg_list+=" ${extra_pkgs[*]}"
    fi

    echo "$pkg_list" > "$TMP_DIR/base_pkgs"
    printf '%s\n' "${extra_pkgs[@]}" > "$TMP_DIR/extra_pkgs"
}

# ── Phase 9: pacstrap + zram setup ───────────────────────────────────────────

phase_pacstrap_zram() {
    local pkgs
    read -ra pkgs < "$TMP_DIR/base_pkgs"

    info_box "Pacstrap" "Installing base system...\nThis may take several minutes."

    # Use gauge for progress during pacstrap (background job feeds percentage)
    gauge_progress "pacstrap -K /mnt ${pkgs[*]}" &
    local pgpid=$!

    set +e
    pacstrap -K /mnt "${pkgs[@]}" 2>&1 | while read -r line; do
        echo "$line" >&2
        # Simulate progress with gauge updates
        sleep 0.5
        echo "=== Pacstrap ongoing ===" >&3
    done
    set -e

    wait $pgpid 2>/dev/null || true

    if [ $? -ne 0 ]; then
        exit_on_error "Pacstrap failed. Aborting."
    fi

    # zram-generator
    pacstrap /mnt zram-generator
    cat > /mnt/etc/systemd/zram-generator.conf << 'ZRAMEOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
ZRAMEOF
    systemctl enable systemd-zram-generator.service

    info_box "Packages Installed" "Base system and zram-generator installed successfully."
}

# ── Phase 10: fstab + locale selector ────────────────────────────────────────

phase_fstab_locale() {
    genfstab -U /mnt >> /mnt/etc/fstab
    info_box "fstab" "Generated /etc/fstab:"
    dialog --title "/etc/fstab" --textbox /mnt/etc/fstab 16 70
}

phase_locale_select() {
    local locale_menu=(
        "0" "en_AU.UTF-8 - English (Australia)"
        "1" "en_US.UTF-8 - English (United States)"
        "2" "en_GB.UTF-8 - English (United Kingdom)"
        "3" "de_DE.UTF-8 - German (Deutschland)"
        "4" "fr_FR.UTF-8 - French (France)"
        "5" "es_ES.UTF-8 - Spanish (España)"
        "6" "ja_JP.UTF-8 - Japanese (日本語)"
        "7" "zh_CN.UTF-8 - Chinese (China)"
    )

    $DIALOG --title "Select Locales" --checklist \
        "Choose one or more locales to enable:\n\n$(printf '  %s) %-40s\n' "${locale_menu[@]}")\nLeave unchecked for none." \
        20 70 8 "${locale_menu[@]}" 2>"$TMP_DIR/locale_sel"

    if [ $? -ne 0 ]; then return 1; fi

    local selections=$($DIALOG --stdout "$(cat "$TMP_DIR/locale_sel")") || return 1
    # Map selection indices back to locale names
    local locales=()
    case "$selections" in
        *0*) locales+=(en_AU.UTF-8) ;;
        *1*) locales+=(en_US.UTF-8) ;;
        *2*) locales+=(en_GB.UTF-8) ;;
        *3*) locales+=(de_DE.UTF-8) ;;
        *4*) locales+=(fr_FR.UTF-8) ;;
        *5*) locales+=(es_ES.UTF-8) ;;
        *6*) locales+=(ja_JP.UTF-8) ;;
        *7*) locales+=(zh_CN.UTF-8) ;;
    esac

    # Handle "show all" option — let user type additional locales
    local additional=$($DIALOG --stdout --title "Additional Locales" \
        --inputbox "Enter additional locales (comma-separated, e.g., pt_BR.UTF-8, it_IT.UTF-8):\n(Leave blank if none)" 10 60) || return 1

    IFS=',' read -ra extra_locales <<< "$additional"
    for loc in "${extra_locales[@]}"; do
        loc=$(echo "$loc" | xargs)  # trim whitespace
        [ -z "$loc" ] && continue
        locales+=("$loc")
    done

    # Enable selected locales in locale.gen
    # The pattern un-comments lines starting with optional whitespace + #:
    #   ^\s*#\?en_US.UTF-8  →  en_US.UTF-8
    local sed_args=()
    for loc in "${locales[@]}"; do
        local short="${loc%%.*}"          # e.g. "en_US" from "en_US.UTF-8"
        sed_args+=("-e" "/^#*[[:space:]]*${short}/s/^#*[[:space:]]*//" "/mnt/etc/locale.gen")
    done
    if [ ${#sed_args[@]} -gt 0 ]; then
        sed -i "${sed_args[@]}" /mnt/etc/locale.gen
    fi

    # Set primary locale (first selection)
    export PRIMARY_LOCALE="${locales[0]:-en_AU.UTF-8}"
}

# ── Phase 11: hostname + user setup ───────────────────────────────────────────

phase_hostname_user() {
    HOSTNAME=$(input_box "Hostname" "Enter the hostname for this system:" "$HOSTNAME") || return 1
    if [ -z "$HOSTNAME" ]; then
        exit_on_error "No hostname provided. Aborting."
    fi

    USERNAME=$(input_box "Username" "Enter the primary username (no spaces):" "$USERNAME") || return 1
    if [ -z "$USERNAME" ]; then
        exit_on_error "No username provided. Aborting."
    fi

    ROOT_PASS=$(password_box "Root Password" "Enter root password:") || \
        exit_on_error "No root password set. Aborting."

    USER_PASS=$(password_box "User Password" "Enter password for '$USERNAME':") || \
        exit_on_error "No user password set. Aborting."

    USER_PASS_CONFIRM=$(password_box "Password Confirmation" "Re-enter password for '$USERNAME':") || \
        exit_on_error "Passwords did not match or cancelled. Aborting."

    if [ "$USER_PASS" != "$USER_PASS_CONFIRM" ]; then
        exit_on_error "Passwords do not match!" >&2
    fi
}

phase_execute_hostname_user() {
    # Hostname
    echo "$HOSTNAME" > /mnt/etc/hostname
    sed -i "s/^127\.0\.0\.1.*localhost/$1\tlocalhost/" /mnt/etc/hosts 2>/dev/null || true
    dialog --title "Setting hostname..." --gauge "" 3 50 < <(
        systemd-firstboot --root /mnt --host-name "$HOSTNAME" 2>&1
        echo "=== Hostname set ==="
    )

    # Locale generation
    locale-gen > /dev/null 2>&1
    hwclock --systohc
    dialog --title "Locales generated..." --gauge "" 3 50 < <(
        echo "=== Done ==="
    )

    # Root password
    echo "root:$ROOT_PASS" | chpasswd > /dev/null 2>&1

    # User creation
    useradd -m "$USERNAME"
    usermod -aG wheel,power,storage,users "$USERNAME"

    # Add optional groups (video, render) if they exist on the system
    for grp in video render; do
        if getent group "$grp" &>/dev/null; then
            usermod -aG "$grp" "$USERNAME"
        fi
    done

    echo "$USERNAME:$USER_PASS" | chpasswd > /dev/null 2>&1

    # Sudoers
    sed -i 's/^#%wheel ALL=(ALL) ALL/%wheel ALL=(ALL) ALL/' /mnt/etc/sudoers

    local GROUP_LIST="wheel, power, storage, users"
    if getent group video &>/dev/null; then GROUP_LIST="$GROUP_LIST, video"; fi
    if getent group render &>/dev/null; then GROUP_LIST="$GROUP_LIST, render"; fi
    info_box "User Created" "Root password set\nUsername: $USERNAME\nGroups: $GROUP_LIST\nSudo: enabled (NOPASSWD removed, requires password)"
}

# ── Phase 12: Boot config + mkinitcpio ───────────────────────────────────────

phase_boot_config() {
    # Set default btrfs subvolume dynamically
    ROOT_SUBVOL=$(btrfs subvolume list /mnt | awk '$NF == "@" {print $1; exit}')
    if [ -z "$ROOT_SUBVOL" ]; then
        exit_on_error "Could not find root subvolume '@'. Aborting."
    fi
    btrfs subvolume set-default "$ROOT_SUBVOL" /mnt

    mkdir -p /etc/cmdline.d
    echo "rootflags=subvol=@ quiet rw" > /etc/cmdline.d/root.conf

    info_box "Boot Config" "Btrfs default subvolume: $ROOT_SUBVOL\nKernel cmdline: rootflags=subvol=@ quiet rw\n\nEdit mkinitcpio.conf in chroot:"
}

phase_mkinitcpio() {
    # Build mkinitcpio hooks based on LUKS mode
    local hooks="base systemd autodetect modconf kms keyboard sd-vconsole sd-lvm2 filesystems fsck"
    if [ "${USE_LUKS:-0}" -eq 1 ]; then
        hooks="base systemd autodetect modconf kms keyboard sd-vconsole sd-encrypt block filesystems resume fsck"
    fi

    # Update mkinitcpio.conf HOOKS line
    sed -i "s/^HOOKS=.*/HOOKS=($hooks)/" /mnt/etc/mkinitcpio.conf

    info_box "mkinitcpio Config" "Hooks configured:\n\n$hooks\n\nIf using LUKS, ensure 'sd-encrypt' and 'resume' hooks are present.\nEdit in chroot if needed."
}

# ── Phase 13: Chroot + services ──────────────────────────────────────────────

phase_chroot() {
    # Run chroot commands via arch-chroot
    local chroot_script="$TMP_DIR/chroot-setup.sh"
    cat > "$chroot_script" << 'CHROOTEOF'
#!/usr/bin/bash
set -e

# Generate locales & time
locale-gen
hwclock --systohc

# Set passwords (already done pre-chroot, but ensure root)
echo "=== Chroot ready ==="

# Enable services
systemctl enable systemd-resolved
systemctl enable systemd-timesyncd
systemctl enable NetworkManager
systemctl enable bluetooth.service
systemctl mask systemd-networkd
systemctl enable fstrim.timer 2>/dev/null || true

# Modify pacman.conf (enable multilib)
sed -i '/^\[multilib\]/,/^\[/s/^#//' /etc/pacman.conf

# Full upgrade
pacman -Syu --noconfirm

# Generate initramfs
mkinitcpio -P

# Bootloader
bootctl install --esp-path=/efi

    # ── Inject one-time .profile hook (runs PostInstall on first root login) ──
    cat >> /root/.profile << 'PROFILEHOOK'

# ── One-time Post-Install launcher (auto-generates on Arch install) ──
if [ -z "$_POSTINSTALL_LAUNCHED" ]; then
    _POSTINSTALL_LAUNCHED=1
    _FLAG_FILE="/root/.postinstall_done"
    _SCRIPT="/root/PostInstall-ArchLinux.sh"
    if [ ! -f "$_FLAG_FILE" ] && [ -x "$_SCRIPT" ]; then
        bash "$_SCRIPT"
        touch "$_FLAG_FILE"
    fi
    unset _POSTINSTALL_LAUNCHED
fi
PROFILEHOOK

echo "=== Chroot setup complete ==="
CHROOTEOF

    chmod +x "$chroot_script"

    info_box "Chroot Setup" "This will:\n  • Generate locales & set time\n  • Enable core services\n  • Run full system upgrade (pacman -Syu)\n  • Build initramfs (mkinitcpio)\n  • Install systemd-boot bootloader\n\nProceed to chroot?" || return 1

    gauge_progress "arch-chroot /mnt bash $chroot_script" &
    local pgpid=$!

    arch-chroot /mnt bash "$chroot_script" | tee "$TMP_DIR/chroot.log"
    wait $pgpid 2>/dev/null || true

    info_box "Chroot Complete" "Setup log:\n$(cat "$TMP_DIR/chroot.log")"
}

# ── Phase 14: Bootloader loader.conf ─────────────────────────────────────────

phase_loader_conf() {
    local timeout_input
    timeout_input=$($DIALOG --stdout --title "Boot Timeout" \
        --inputbox "Set bootloader timeout in seconds (recommended: at least 3):" \
        8 60 "5") || return 1

    timeout_input=$(echo "$timeout_input" | xargs)
    if [ -z "$timeout_input" ] || ! [[ "$timeout_input" =~ ^[0-9]+$ ]]; then
        timeout_input=5
    fi

    mkdir -p /efi/EFI/Linux
    cat > /efi/loader/loader.conf << EOF
# systemd-boot configuration
timeout $timeout_input
editor no
EOF

    info_box "Bootloader Config" "Bootloader timeout: ${timeout_input}s\nLoaded from /efi/loader/loader.conf:\n$(cat /efi/loader/loader.conf)"
}

# ── Phase 15: Fetch Post-Install Script ─────────────────────────────────────

phase_fetch_postinstall() {
    local GITHUB_BASE="https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux"
    local POSTINSTALL_URL="${GITHUB_BASE}/PostInstall-ArchLinux.sh"
    local DEST="/root/PostInstall-ArchLinux.sh"

    echo "Fetching Post-Install script from ${POSTINSTALL_URL} ..."

    if ! curl -fSL --connect-timeout 10 --max-time 30 "$POSTINSTALL_URL" -o "$DEST" 2>/dev/null; then
        log "WARNING: Could not fetch the Post-Install script.\nPlease ensure you have internet connectivity and retry later." >&2
        return 0  # non-fatal — let user proceed without it
    fi

    chmod +x "$DEST"

    local filesize
    filesize=$(wc -c < "$DEST")
    info_box "Post-Install Script" "Successfully downloaded to ${DEST}\nSize: ${filesize} bytes\n\nThis script will remain available after reboot for manual execution."
}

# ── Phase 16: Review + reboot ────────────────────────────────────────────────

phase_review_reboot() {
    local review=""
    review+="HOSTNAME: $HOSTNAME\n"
    review+="USERNAME: $USERNAME\n"
    review+="MAIN DISK: ${MAINDISK}\n"
    review+="LUKS ENCRYPTION: $( [ "${USE_LUKS:-0}" -eq 1 ] && echo "YES" || echo "NO")\n"
    local part_size_display="Full disk (all remaining space)"
    [ -n "${PART_SIZE:-}" ] && part_size_display="${PART_SIZE} GB (leaving unallocated)"
    review+="BTRFS PARTITION SIZE: ${part_size_display}\n"
    review+="REFLECTOR COUNTRY: $REFLECTOR_COUNTRY\n"
    review+="PRIMARY LOCALE: $PRIMARY_LOCALE\n"

    info_box "Installation Summary" "$review"

    local postinstall_path="/root/PostInstall-ArchLinux.sh"
    [ -f "$postinstall_path" ] && local has_postinstall="YES" || local has_postinstall="NO"

    confirm_box "Review complete. Ready to reboot?\n\n${has_postinstall:+"A Post-Install script has been downloaded."}\nWhen ready, the system will sync and reboot.\nRemove the install media before booting." && \
        echo "reboot" > "$TMP_DIR/action" || return 1

    # Pre-reboot message — instruct user to log in as root on first boot
    info_box "Next Steps" "On first boot:\n\n  1. Log in as **root**\n  2. The Post-Install script will launch automatically (if downloaded)\n  3. Alternatively, run manually: bash $postinstall_path\n\nThe script configures AUR helpers, desktop enhancements,\nprinting services, and other post-install customizations."
}

# ── Main Execution Flow ─────────────────────────────────────────────────────

echo "=== Arch Linux Installer (dialog TUI) ==="

# Display script modification timestamp for version validation
script_timestamp_info

# Initialise default values
USE_LUKS=0
PART_SIZE=""
REFLECTOR_COUNTRY="AU"
PRIMARY_LOCALE="en_AU.UTF-8"
HOSTNAME="archlinux"
USERNAME=""

# Build menu items
PHASES=(
    "1" "Prerequisites (network, UEFI)"
    "2" "Select Main Disk"
    "3" "LUKS Encryption Toggle"
    "4" "Partitioning Options"
    "5" "Format & Mount"
    "6" "Country Selector (mirrors)"
    "7" "Auto-detect CPU/GPU Packages"
    "8" "Pacstrap + zram Setup"
    "9" "fstab + Locale Selection"
    "10" "Hostname + User Creation"
    "11" "Boot Config + mkinitcpio"
    "12" "Chroot + Services + Upgrade"
    "13" "Bootloader (loader.conf)"
    "14" "Fetch Post-Install Script"
    "15" "Review & Reboot"
)

# Run phases in sequence, allowing user to skip or stop
for phase_num in "${!PHASES[@]}"; do
    case "${PHASES[$phase_num]}" in
        *"Prerequisites"*)       phase_prereqs ;;
        *"Select Main Disk"*)    phase_disk_select || break ;;
        *"LUKS"*)                phase_luks_toggle ;;
        *"Partitioning Options"*) phase_partition_options || break; phase_execute_partitioning ;;
        *"Format"*)              phase_format_mount ;;
        *"Country Selector"*)    phase_country_select || break; phase_execute_reflector ;;
        *"Auto-detect"*|"Package") phase_auto_detect_packages ;;
        *"Pacstrap"*|"zram"*)   phase_pacstrap_zram ;;
        *"fstab"*|"Locale"*)    phase_fstab_locale || break; phase_locale_select || break ;;
        *"Hostname"*|"User"*)   phase_hostname_user || break; phase_execute_hostname_user ;;
        *"Boot Config"*|"mkinitcpio"*) phase_boot_config; phase_mkinitcpio ;;
        *"Chroot"*)             phase_chroot || break ;;
        *"Bootloader"*)         phase_loader_conf ;;
        *"Post-Install"*|"Fetch Post"*)   phase_fetch_postinstall ;;
        *"Review"*)             phase_review_reboot && break ;;
    esac
done

# Final sync and reboot
echo ""
echo "=== Installation complete ==="
sync

action=$(cat "$TMP_DIR/action" 2>/dev/null || echo "")
if [ "$action" = "reboot" ]; then
    info_box "Rebooting" "Installation complete. System will now reboot."
    sleep 3
fi

exit 0

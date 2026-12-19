#!/usr/bin/bash
# Arch Linux Automated Installer with Terminal GUI (dialog)
# Docs: docs/Linux/ArchLinux/Install-ArchLinux.md
# Bootstrapped from a live Arch ISO via curl fetch → direct execution
#
# Layout:  ESP (1G, FAT32) mounted at /efi  +  root filesystem, optionally inside LUKS2:
#            btrfs (default): subvolumes @, @home, @log, @cache
#            ext4:            a single partition mounted as / (nothing else)
#          Boot: systemd-boot + Unified Kernel Image (built by mkinitcpio).
#
# NOTE: 'set -e' is intentionally NOT used. dialog returns non-zero when the user
# presses Back/Esc, which is normal flow here. Failures are checked explicitly.

set -uo pipefail

# ── Configuration (tweak here) ───────────────────────────────────────────────
DLG_H=35            # height of every dialog window
DLG_W=120            # width of every dialog window
DLG_LIST_H=10       # visible rows inside menus / checklists (must fit in DLG_H)
BACKTITLE="Arch Linux Installer"

DEFAULT_HOSTNAME="archlinux"
DEFAULT_COUNTRY="AU"
DEFAULT_TIMEZONE="Australia/Sydney"
KEYMAP="us"
BTRFS_OPTS="noatime,compress=zstd"
EXT4_OPTS="noatime"
LUKS_NAME="linux"
POSTINSTALL_URL="https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/PostInstall-ArchLinux.sh"
LOG_FILE="/tmp/arch-installer.log"   # copied to /mnt/root at the end

# ── Bootstrap ────────────────────────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: run as root (from the Arch live ISO)." >&2
    exit 1
fi

if ! command -v dialog &>/dev/null; then
    echo "Installing 'dialog' package... (required for TUI)"
    pacman -Sy --noconfirm dialog || {
        echo "ERROR: Failed to install dialog. Check network connectivity and mirrors." >&2
        exit 1
    }
fi

TMP_DIR=$(mktemp -d /tmp/arch-installer.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

# ── Dialog wrappers (all windows use DLG_H x DLG_W) ──────────────────────────

_dialog() {
    dialog --backtitle "$BACKTITLE" --cr-wrap --no-collapse --cancel-label "Back" "$@"
}

msg()      { _dialog --title "$1" --msgbox "$2" "$DLG_H" "$DLG_W"; }
yesno()    { _dialog --title "$1" --yesno "$2" "$DLG_H" "$DLG_W"; }
input()    { _dialog --stdout --title "$1" --inputbox "$2" "$DLG_H" "$DLG_W" "${3:-}"; }
password() { _dialog --stdout --title "$1" --insecure --passwordbox "$2\n\n(each typed character shows as *)" "$DLG_H" "$DLG_W"; }
# menu TITLE TEXT DEFAULT_TAG tag item tag item ...
menu()     { _dialog --stdout --title "$1" --default-item "$3" --menu "$2" "$DLG_H" "$DLG_W" "$DLG_LIST_H" "${@:4}"; }
# checklist TITLE TEXT tag item on|off ...   (prints one selected tag per line)
checklist() { _dialog --stdout --separate-output --title "$1" --checklist "$2" "$DLG_H" "$DLG_W" "$DLG_LIST_H" "${@:3}"; }

# show_text TITLE CONTENT — scrollable viewer for long output
show_text() {
    printf '%s\n' "$2" > "$TMP_DIR/view.txt"
    _dialog --title "$1" --textbox "$TMP_DIR/view.txt" "$DLG_H" "$DLG_W"
}

# run_logged TITLE cmd args... — run a command, stream output into a dialog
# programbox and the log, and return the command's real exit status.
run_logged() {
    local title="$1"; shift
    rm -f "$TMP_DIR/rc"
    {
        if "$@" 2>&1; then echo 0 > "$TMP_DIR/rc"; else echo $? > "$TMP_DIR/rc"; fi
    } | tee -a "$LOG_FILE" | _dialog --title "$title" --programbox "$DLG_H" "$DLG_W"
    local rc
    rc=$(cat "$TMP_DIR/rc" 2>/dev/null || echo 1)
    return "$rc"
}

# quiet cmd args... — run silently, logging output
quiet() { "$@" >>"$LOG_FILE" 2>&1; }

log_file() { echo "[$(date '+%F %T')] $*" >> "$LOG_FILE"; }

# mount_logged mount-args... — mount with errors logged. Waits for udev first and
# retries a few times: right after partitioning/formatting, udev may still be
# re-creating the device nodes, which makes the first mount attempt fail.
mount_logged() {
    local try
    for try in 1 2 3 4 5; do
        quiet udevadm settle
        mount "$@" >>"$LOG_FILE" 2>&1 && return 0
        log_file "mount $* failed (attempt $try), retrying"
        sleep 1
    done
    return 1
}

# fail MSG — show an error and log it. Caller then does 'return 1' (goes back to menu).
fail() {
    log_file "ERROR: $1"
    msg "Error" "$1"
    return 1
}

# ── Device helpers ───────────────────────────────────────────────────────────

part_path() {  # part_path N
    if [[ "$MAINDISK" == nvme* || "$MAINDISK" == mmcblk* ]]; then
        echo "/dev/${MAINDISK}p$1"
    else
        echo "/dev/${MAINDISK}$1"
    fi
}
efi_part()  { part_path 1; }
root_part() { part_path 2; }
mount_dev() {
    if [ "$USE_LUKS" -eq 1 ]; then echo "/dev/mapper/$LUKS_NAME"; else root_part; fi
}

cleanup_mounts() {
    mountpoint -q /mnt && umount -R /mnt >>"$LOG_FILE" 2>&1
    [ -e "/dev/mapper/$LUKS_NAME" ] && cryptsetup close "$LUKS_NAME" >>"$LOG_FILE" 2>&1
    return 0
}

require_disk() {
    [ -n "$MAINDISK" ] || { fail "No disk selected yet. Go back to 'Select Main Disk'."; return 1; }
}

require_target() {
    mountpoint -q /mnt && [ -d /mnt/etc ] || {
        fail "The target system isn't installed in /mnt yet. Complete the earlier phases first."
        return 1
    }
}

# Ask for a secret twice until both match. Result in $SECRET. Returns 1 on Back.
ask_secret() {  # ask_secret TITLE LABEL
    local a b
    while true; do
        a=$(password "$1" "Enter $2:") || return 1
        b=$(password "$1" "Re-enter $2:") || return 1
        if [ -z "$a" ]; then
            msg "$1" "The value cannot be empty."
        elif [ "$a" != "$b" ]; then
            msg "$1" "Entries do not match. Try again."
        else
            SECRET="$a"
            return 0
        fi
    done
}

# ── Phase 1: Prerequisites ───────────────────────────────────────────────────

phase_prereqs() {
    log_file "Phase: prerequisites"
    local report=""

    if [ ! -d /sys/firmware/efi ]; then
        fail "Not booted in UEFI mode. This installer requires UEFI."; return 1
    fi
    local bits
    bits=$(cat /sys/firmware/efi/fw_platform_size 2>/dev/null || echo "?")
    report+="UEFI: yes (${bits}-bit)\n"
    [ "$bits" = "64" ] || report+="WARNING: expected 64-bit UEFI.\n"

    if ! ping -c 2 -W 5 archlinux.org &>/dev/null; then
        fail "No internet connection. Check your network setup and retry."; return 1
    fi
    report+="Network: OK\n"

    timedatectl set-ntp true >>"$LOG_FILE" 2>&1
    report+="Clock: NTP enabled\n"

    msg "Prerequisites" "$report"
}

# ── Phase 2: Disk selection ──────────────────────────────────────────────────

phase_disk_select() {
    log_file "Phase: disk select"
    local items=() name size type model
    while read -r name size type model; do
        [ "$type" = "disk" ] || continue
        items+=("$name" "$size ${model:-}")
    done < <(lsblk -dn -o NAME,SIZE,TYPE,MODEL)

    if [ ${#items[@]} -eq 0 ]; then
        fail "No disks detected."; return 1
    fi

    local sel
    sel=$(menu "Select Main Disk" \
        "Disk to install Arch Linux on.\n\nALL DATA ON IT WILL BE DESTROYED." \
        "${MAINDISK:-${items[0]}}" "${items[@]}") || return 1
    [ -n "$sel" ] || return 1

    MAINDISK="$sel"
    msg "Disk Selected" "Main disk: /dev/$MAINDISK\n\nLayout:\n  $(efi_part)  EFI   (1 GB)\n  $(root_part)  root filesystem (rest, or size you choose)"
}

# ── Phase 3: LUKS ────────────────────────────────────────────────────────────

phase_luks_toggle() {
    local sel default="no"
    [ "$USE_LUKS" -eq 1 ] && default="yes"
    sel=$(menu "LUKS Encryption" \
        "Encrypt the root partition with LUKS2?\n\nYou will set a passphrase that is asked at every boot." \
        "$default" \
        "yes" "Enable LUKS2 encryption" \
        "no"  "No encryption") || return 1

    if [ "$sel" = "yes" ]; then
        ask_secret "LUKS Passphrase" "the LUKS passphrase" || return 1
        LUKS_PASS="$SECRET"
        USE_LUKS=1
    else
        USE_LUKS=0
        LUKS_PASS=""
    fi
}

# ── Phase 3b: Filesystem ─────────────────────────────────────────────────────

phase_fs_select() {
    local sel
    sel=$(menu "Root Filesystem" \
        "Filesystem for the root partition.\n\nbtrfs: subvolumes @, @home, @log, @cache (zstd compression)\next4:  one single partition mounted as / (no subvolumes)" \
        "$FS_TYPE" \
        "btrfs" "btrfs with subvolumes (default)" \
        "ext4"  "ext4, single root partition") || return 1
    FS_TYPE="$sel"
}

# ── Phase 4: Partitioning ────────────────────────────────────────────────────

phase_partition() {
    require_disk || return 1

    local disk_gb
    disk_gb=$(( $(lsblk -bdno SIZE "/dev/$MAINDISK") / 1024 / 1024 / 1024 ))

    local size
    while true; do
        size=$(input "Root Partition Size" \
            "Size of the root ($FS_TYPE) partition in GB (disk is ${disk_gb} GB).\n\nLeave blank to use all remaining space.\nThe EFI partition is 1 GB." \
            "$PART_SIZE") || return 1
        size="${size//[[:space:]]/}"; size="${size%[Gg]}"
        if [ -z "$size" ]; then break; fi
        if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -ge 1 ] && [ $((size + 1)) -le "$disk_gb" ]; then break; fi
        msg "Invalid size" "Enter a whole number of GB between 1 and $((disk_gb - 1)), or leave blank."
    done
    PART_SIZE="$size"

    yesno "Confirm Wipe" "This will ERASE ALL DATA on /dev/$MAINDISK!\n\nProceed with partitioning?" || return 1

    log_file "Partitioning /dev/$MAINDISK (size='${PART_SIZE:-rest}')"
    invalidate_after 4
    cleanup_mounts

    local end="0"
    [ -n "$PART_SIZE" ] && end="+${PART_SIZE}G"

    quiet wipefs -af "/dev/$MAINDISK"
    quiet sgdisk -Z "/dev/$MAINDISK" || { fail "Failed to wipe /dev/$MAINDISK."; return 1; }
    quiet sgdisk \
        -n "1:0:+1G" -t 1:ef00 -c 1:EFI \
        -n "2:0:${end}" -t 2:8304 -c 2:LINUX \
        "/dev/$MAINDISK" || { fail "Failed to create partitions."; return 1; }
    quiet partprobe "/dev/$MAINDISK"
    quiet udevadm settle

}

# ── Phase 5: Format & mount ──────────────────────────────────────────────────

phase_format_mount() {
    require_disk || return 1
    if [ "$USE_LUKS" -eq 1 ] && [ -z "$LUKS_PASS" ]; then
        fail "LUKS is enabled but no passphrase is set. Re-run 'LUKS Encryption'."; return 1
    fi
    [ -b "$(root_part)" ] || { fail "$(root_part) not found. Run 'Partitioning' first."; return 1; }

    invalidate_after 5
    cleanup_mounts

    quiet mkfs.fat -F32 -n EFI "$(efi_part)" || { fail "Failed to format the EFI partition."; return 1; }

    if [ "$USE_LUKS" -eq 1 ]; then
        printf '%s' "$LUKS_PASS" | cryptsetup luksFormat --type luks2 --batch-mode --key-file=- "$(root_part)" \
            >>"$LOG_FILE" 2>&1 || { fail "LUKS format failed."; return 1; }
        printf '%s' "$LUKS_PASS" | cryptsetup open --key-file=- "$(root_part)" "$LUKS_NAME" \
            >>"$LOG_FILE" 2>&1 || { fail "LUKS open failed."; return 1; }
    fi

    local dev
    dev=$(mount_dev)
    if [ "$FS_TYPE" = "ext4" ]; then
        quiet mkfs.ext4 -F -L LINUX "$dev" || { fail "Failed to format the ext4 partition."; return 1; }
        mount_logged -o "$EXT4_OPTS" "$dev" /mnt || { fail "Could not mount $dev.\n\nSee $LOG_FILE for details."; return 1; }
        mkdir -p /mnt/efi
    else
        quiet mkfs.btrfs -f -L LINUX "$dev" || { fail "Failed to format the btrfs partition."; return 1; }

        mount_logged "$dev" /mnt || { fail "Could not mount $dev.\n\nSee $LOG_FILE for details."; return 1; }
        local sv
        for sv in @ @home @log @cache; do
            btrfs subvolume create "/mnt/$sv" >>"$LOG_FILE" 2>&1 || { fail "Failed to create subvolume $sv."; return 1; }
        done
        quiet umount /mnt || { fail "Could not unmount /mnt after creating subvolumes."; return 1; }

        mount_logged -o "$BTRFS_OPTS,subvol=@" "$dev" /mnt || { fail "Failed to mount subvolume @."; return 1; }
        mkdir -p /mnt/efi /mnt/home /mnt/var/log /mnt/var/cache
        mount_logged -o "$BTRFS_OPTS,subvol=@home"  "$dev" /mnt/home      || { fail "Failed to mount @home.";  return 1; }
        mount_logged -o "$BTRFS_OPTS,subvol=@log"   "$dev" /mnt/var/log   || { fail "Failed to mount @log.";   return 1; }
        mount_logged -o "$BTRFS_OPTS,subvol=@cache" "$dev" /mnt/var/cache || { fail "Failed to mount @cache."; return 1; }
    fi
    mount_logged -o fmask=0077,dmask=0077 "$(efi_part)" /mnt/efi || { fail "Failed to mount the EFI partition.\n\nSee $LOG_FILE for details."; return 1; }

    show_text "Filesystem Layout" "$(lsblk -f "/dev/$MAINDISK")"
}

# ── Phase 6: Mirrors ─────────────────────────────────────────────────────────

phase_mirrors() {
    local sel
    sel=$(menu "Mirror Country" "Country to pick fast mirrors from:" "$REFLECTOR_COUNTRY" \
        "AU" "Australia" \
        "DE" "Germany" \
        "GB" "United Kingdom" \
        "US" "United States" \
        "FR" "France" \
        "CA" "Canada" \
        "JP" "Japan" \
        "NZ" "New Zealand" \
        "NL" "Netherlands" \
        "CH" "Switzerland" \
        "OTHER" "Type a country code...") || return 1

    if [ "$sel" = "OTHER" ]; then
        while true; do
            sel=$(input "Custom Country" "Enter a 2-letter country code (e.g. IE, BR, IN):") || return 1
            sel=$(echo "$sel" | tr '[:lower:]' '[:upper:]' | xargs)
            [[ "$sel" =~ ^[A-Z]{2}$ ]] && break
            msg "Invalid" "Country code must be two letters."
        done
    fi
    REFLECTOR_COUNTRY="$sel"

    # Rate into a temp file first so a failure never clobbers the working mirrorlist
    local out="$TMP_DIR/mirrorlist"
    if run_logged "Mirrors ($REFLECTOR_COUNTRY)" \
            reflector --verbose --country "$REFLECTOR_COUNTRY" --latest 20 --protocol https \
                      --sort rate --download-timeout 15 --threads 4 --save "$out" \
        && [ -s "$out" ]; then
        cp "$out" /etc/pacman.d/mirrorlist
    else
        yesno "Mirrors" "Rating mirrors failed (see $LOG_FILE).\n\nKeep the live ISO's existing mirrorlist and continue?" || return 1
    fi
}

# ── Phase 7: Pacstrap (+ ucode/mesa auto-detect, zram) ───────────────────────

phase_pacstrap() {
    mountpoint -q /mnt || { fail "Nothing is mounted at /mnt. Complete 'Format & Mount' first."; return 1; }

    local pkgs=(base linux linux-firmware cryptsetup base-devel pacman-contrib
                nano git unzip sbctl systemd-ukify networkmanager sudo openssh
                bluez bluez-utils dialog zram-generator reflector fwupd)
    local notes=""
    [ "$FS_TYPE" = "btrfs" ] && pkgs+=(btrfs-progs)

    local cpu_vendor
    cpu_vendor=$(awk -F': *' '/^vendor_id/ {print $2; exit}' /proc/cpuinfo)
    case "$cpu_vendor" in
        GenuineIntel) pkgs+=(intel-ucode); notes+="  intel-ucode (Intel CPU)\n" ;;
        AuthenticAMD) pkgs+=(amd-ucode);   notes+="  amd-ucode (AMD CPU)\n" ;;
    esac
    # AMD GPU: display-class PCI device (03xx) with AMD/ATI vendor ID 1002
    if lspci -nn 2>/dev/null | grep -E '\[03[0-9a-f]{2}\]' | grep -q '\[1002:'; then
        pkgs+=(mesa);                      notes+="  mesa (AMD GPU)\n"
    fi

    yesno "Pacstrap" "Install the base system into /mnt.\n\nAuto-detected extras:\n${notes:-  (none)\n}\nThis can take several minutes. Continue?" || return 1

    log_file "pacstrap: ${pkgs[*]}"
    run_logged "Pacstrap" pacstrap -K /mnt "${pkgs[@]}" \
        || { fail "pacstrap failed. See $LOG_FILE."; return 1; }

    cat > /mnt/etc/systemd/zram-generator.conf << 'ZRAMEOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
ZRAMEOF
    # zram-generator is a systemd generator: the config above is all it needs.
}

# ── Phase 8: fstab ───────────────────────────────────────────────────────────

phase_fstab() {
    require_target || return 1
    genfstab -U /mnt > /mnt/etc/fstab || { fail "genfstab failed."; return 1; }
    log_file "fstab generated"
    show_text "/etc/fstab" "$(fold -s -w $((DLG_W - 6)) /mnt/etc/fstab)"
}

# ── Phase 9: Locale, timezone, keymap ────────────────────────────────────────

phase_locale() {
    require_target || return 1

    local out
    out=$(checklist "Select Locales" "Locales to enable (Space to toggle).\nThe first one selected becomes the system language." \
        "en_AU.UTF-8" "English (Australia)"      on \
        "en_US.UTF-8" "English (United States)"  off \
        "en_GB.UTF-8" "English (United Kingdom)" off \
        "de_DE.UTF-8" "German"                   off \
        "fr_FR.UTF-8" "French"                   off \
        "es_ES.UTF-8" "Spanish"                  off \
        "ja_JP.UTF-8" "Japanese"                 off \
        "zh_CN.UTF-8" "Chinese (China)"          off) || return 1

    local locales=() loc
    while IFS= read -r loc; do [ -n "$loc" ] && locales+=("$loc"); done <<< "$out"

    local extra
    extra=$(input "Additional Locales" "Extra locales, comma-separated\n(e.g. pt_BR.UTF-8, it_IT.UTF-8).\nLeave blank for none.") || return 1
    local -a extras
    IFS=',' read -ra extras <<< "$extra"
    for loc in "${extras[@]}"; do
        loc=$(echo "$loc" | xargs)
        [ -n "$loc" ] && locales+=("$loc")
    done

    if [ ${#locales[@]} -eq 0 ]; then
        msg "No locale" "Select at least one locale."; return 1
    fi

    local tz
    while true; do
        tz=$(input "Timezone" "Timezone (Region/City, e.g. Australia/Sydney):" "$TIMEZONE") || return 1
        [ -f "/usr/share/zoneinfo/$tz" ] && break
        msg "Invalid timezone" "'$tz' not found in /usr/share/zoneinfo."
    done
    TIMEZONE="$tz"

    # Enable locales: lines look like '#en_AU.UTF-8 UTF-8'
    local missing=""
    for loc in "${locales[@]}"; do
        local esc="${loc//./\\.}"
        if grep -q "^#\?${esc} " /mnt/etc/locale.gen; then
            sed -i "s/^#\(${esc} \)/\1/" /mnt/etc/locale.gen
        else
            missing+="  $loc\n"
        fi
    done
    [ -z "$missing" ] || msg "Unknown locales" "Not found in locale.gen (skipped):\n$missing"

    PRIMARY_LOCALE="${locales[0]}"
    echo "LANG=$PRIMARY_LOCALE" > /mnt/etc/locale.conf
    echo "KEYMAP=$KEYMAP"       > /mnt/etc/vconsole.conf
    ln -sf "../usr/share/zoneinfo/$TIMEZONE" /mnt/etc/localtime

    run_logged "Generating locales" arch-chroot /mnt locale-gen \
        || { fail "locale-gen failed."; return 1; }
}

# ── Phase 10: Hostname + user ────────────────────────────────────────────────

phase_hostname_user() {
    require_target || return 1

    local host user
    while true; do
        host=$(input "Hostname" "Hostname for this system:" "$HOST_NAME") || return 1
        [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] && break
        msg "Invalid hostname" "Use letters, digits and hyphens only."
    done
    ask_secret "Root Password" "the root password" || return 1
    local root_pass="$SECRET"

    while true; do
        user=$(input "Username" "Primary username (lowercase, no spaces):" "$USER_NAME") || return 1
        [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$user" != "root" ] && break
        msg "Invalid username" "Start with a lowercase letter or _, then lowercase letters, digits, - or _."
    done

    ask_secret "User Password" "the password for '$user'" || return 1
    local user_pass="$SECRET"

    HOST_NAME="$host"
    USER_NAME="$user"

    echo "$HOST_NAME" > /mnt/etc/hostname
    cat > /mnt/etc/hosts << EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST_NAME.localdomain $HOST_NAME
EOF

    echo "root:$root_pass" | arch-chroot /mnt chpasswd || { fail "Failed to set the root password."; return 1; }

    # Only use groups that exist on the new system
    local grp groups=()
    for grp in wheel users storage power video audio render; do
        arch-chroot /mnt getent group "$grp" &>/dev/null && groups+=("$grp")
    done
    local grp_csv
    grp_csv=$(IFS=,; echo "${groups[*]}")

    if arch-chroot /mnt id "$USER_NAME" &>/dev/null; then
        arch-chroot /mnt usermod -aG "$grp_csv" "$USER_NAME" || { fail "usermod failed."; return 1; }
    else
        arch-chroot /mnt useradd -m -G "$grp_csv" "$USER_NAME" || { fail "useradd failed."; return 1; }
    fi
    echo "$USER_NAME:$user_pass" | arch-chroot /mnt chpasswd || { fail "Failed to set the user password."; return 1; }

    mkdir -p /mnt/etc/sudoers.d
    echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/10-wheel
    chmod 440 /mnt/etc/sudoers.d/10-wheel

    msg "User Created" "Hostname: $HOST_NAME\nUser: $USER_NAME\nGroups: ${grp_csv//,/, }\n\nRoot password set.\nSudo: members of 'wheel' (password required)."
}

# ── Phase 11: mkinitcpio hooks, UKI preset, kernel cmdline ───────────────────

phase_boot_config() {
    require_target || return 1
    require_disk || return 1

    local uuid
    uuid=$(blkid -s UUID -o value "$(root_part)")
    [ -n "$uuid" ] || { fail "Could not read the UUID of $(root_part)."; return 1; }

    local hooks cmdline rootflags=""
    [ "$FS_TYPE" = "btrfs" ] && rootflags="rootflags=subvol=@ "
    if [ "$USE_LUKS" -eq 1 ]; then
        hooks="base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck"
        cmdline="rd.luks.name=${uuid}=${LUKS_NAME} root=/dev/mapper/${LUKS_NAME} ${rootflags}rw quiet"
    else
        hooks="base systemd autodetect microcode modconf kms keyboard sd-vconsole block filesystems fsck"
        cmdline="root=UUID=${uuid} ${rootflags}rw quiet"
    fi

    sed -i "s|^HOOKS=.*|HOOKS=($hooks)|" /mnt/etc/mkinitcpio.conf
    grep -q "^HOOKS=($hooks)" /mnt/etc/mkinitcpio.conf || { fail "Could not update HOOKS in mkinitcpio.conf."; return 1; }

    mkdir -p /mnt/etc/cmdline.d
    echo "$cmdline" > /mnt/etc/cmdline.d/root.conf

    # Build Unified Kernel Images straight onto the ESP (systemd-boot auto-detects them)
    cat > /mnt/etc/mkinitcpio.d/linux.preset << 'PRESETEOF'
# mkinitcpio preset for the 'linux' kernel — Unified Kernel Image output
ALL_config="/etc/mkinitcpio.conf"
ALL_kver="/boot/vmlinuz-linux"

PRESETS=('default' 'fallback')

default_uki="/efi/EFI/Linux/arch-linux.efi"

fallback_uki="/efi/EFI/Linux/arch-linux-fallback.efi"
fallback_options="-S autodetect"
PRESETEOF

    msg "Boot Config" "mkinitcpio HOOKS:\n$hooks\n\nKernel cmdline:\n$cmdline\n\nUKI output: /efi/EFI/Linux/"
}

# ── Phase 12: Chroot setup (services, upgrade, initramfs, bootloader) ────────

phase_chroot() {
    require_target || return 1

    yesno "Chroot Setup" "This will:\n  - Set clock, enable core services\n  - Enable [multilib]\n  - Full upgrade (pacman -Syu)\n  - Build the UKI (mkinitcpio)\n  - Install systemd-boot\n\nProceed?" || return 1

    cat > /mnt/root/chroot-setup.sh << 'CHROOTEOF'
#!/usr/bin/bash
set -e

hwclock --systohc || echo "WARNING: hwclock failed (continuing)"

systemctl enable NetworkManager.service
systemctl enable systemd-timesyncd.service
systemctl enable bluetooth.service
systemctl enable fstrim.timer

# Enable [multilib]
sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf

pacman -Syu --noconfirm

# Remove classic initramfs images generated by pacstrap (we boot a UKI)
rm -f /boot/initramfs-linux.img /boot/initramfs-linux-fallback.img

mkdir -p /efi/EFI/Linux
mkinitcpio -P

bootctl install --esp-path=/efi

echo "=== Chroot setup complete ==="
CHROOTEOF

    run_logged "Chroot Setup" arch-chroot /mnt bash /root/chroot-setup.sh
    local rc=$?
    rm -f /mnt/root/chroot-setup.sh
    [ $rc -eq 0 ] || { fail "Chroot setup failed (exit $rc). See $LOG_FILE."; return 1; }
}

# ── Phase 13: loader.conf ────────────────────────────────────────────────────

phase_loader_conf() {
    require_target || return 1

    local t
    while true; do
        t=$(input "Boot Timeout" "Bootloader menu timeout in seconds (recommended: at least 3):" "$BOOT_TIMEOUT") || return 1
        [[ "$t" =~ ^[0-9]+$ ]] && break
        msg "Invalid" "Enter a whole number."
    done
    BOOT_TIMEOUT="$t"

    mkdir -p /mnt/efi/loader
    cat > /mnt/efi/loader/loader.conf << EOF
# systemd-boot configuration
timeout $BOOT_TIMEOUT
editor no
EOF

    msg "Bootloader Config" "/efi/loader/loader.conf:\n\n$(cat /mnt/efi/loader/loader.conf)\n\nUKIs found:\n$(ls /mnt/efi/EFI/Linux 2>/dev/null)"
}

# ── Phase 14: Fetch post-install script ──────────────────────────────────────

phase_fetch_postinstall() {
    require_target || return 1
    local dest="/mnt/root/PostInstall-ArchLinux.sh"

    if ! curl -fSL --connect-timeout 10 --max-time 60 "$POSTINSTALL_URL" -o "$dest" 2>>"$LOG_FILE"; then
        msg "Post-Install" "WARNING: Could not download the Post-Install script.\nContinuing without it; you can fetch it later from:\n$POSTINSTALL_URL"
        return 0   # non-fatal
    fi
    chmod +x "$dest"

    # One-time launcher on first interactive root login (added only once)
    if ! grep -q "ARCH-INSTALLER POSTINSTALL HOOK" /mnt/root/.profile 2>/dev/null; then
        cat >> /mnt/root/.profile << 'PROFILEHOOK'

# ARCH-INSTALLER POSTINSTALL HOOK — runs PostInstall once on first root login
case $- in
    *i*)
        if [ -t 0 ] && [ ! -f /root/.postinstall_done ] && [ -x /root/PostInstall-ArchLinux.sh ]; then
            bash /root/PostInstall-ArchLinux.sh && touch /root/.postinstall_done
        fi
        ;;
esac
PROFILEHOOK
    fi

    msg "Post-Install Script" "Downloaded to /root/PostInstall-ArchLinux.sh ($(wc -c < "$dest") bytes).\n\nIt will launch automatically on your first root login."
}

# ── Phase 15: Review + reboot ────────────────────────────────────────────────

phase_review_reboot() {
    local review=""
    review+="Hostname:      $HOST_NAME\n"
    review+="Username:      $USER_NAME\n"
    review+="Main disk:     /dev/$MAINDISK\n"
    review+="LUKS:          $([ "$USE_LUKS" -eq 1 ] && echo YES || echo NO)\n"
    review+="Filesystem:    $FS_TYPE\n"
    review+="Root size:     $([ -n "$PART_SIZE" ] && echo "${PART_SIZE} GB" || echo "rest of disk")\n"
    review+="Mirrors:       $REFLECTOR_COUNTRY\n"
    review+="Locale:        $PRIMARY_LOCALE\n"
    review+="Timezone:      $TIMEZONE\n"
    review+="Post-Install:  $([ -x /mnt/root/PostInstall-ArchLinux.sh ] && echo downloaded || echo "not downloaded")\n"

    yesno "Installation Summary" "${review}\nReboot now?\n(Choose No to go back to the phase menu.)\nRemove the install media before booting." || return 1

    cp "$LOG_FILE" /mnt/root/arch-installer.log 2>/dev/null
    sync
    msg "Next Steps" "After reboot:\n\n  1. Log in as root\n  2. The Post-Install script launches automatically\n     (or run: bash /root/PostInstall-ArchLinux.sh)"
    cleanup_mounts
    reboot
    exit 0
}

# ── Phase table & state ──────────────────────────────────────────────────────

PHASE_NAMES=(
    "Prerequisites (network, UEFI)"
    "Select Main Disk"
    "LUKS Encryption"
    "Filesystem (btrfs / ext4)"
    "Partitioning"
    "Format & Mount"
    "Mirrors (country)"
    "Pacstrap + zram"
    "fstab"
    "Locale / Timezone"
    "Hostname + User"
    "Initramfs + Kernel cmdline"
    "Chroot: services + upgrade + boot"
    "Bootloader timeout"
    "Fetch Post-Install Script"
    "Review & Reboot"
)
PHASE_FUNCS=(
    phase_prereqs phase_disk_select phase_luks_toggle phase_fs_select phase_partition phase_format_mount
    phase_mirrors phase_pacstrap phase_fstab phase_locale phase_hostname_user
    phase_boot_config phase_chroot phase_loader_conf phase_fetch_postinstall phase_review_reboot
)
N_PHASES=${#PHASE_FUNCS[@]}
PHASE_DONE=()
for ((i = 0; i < N_PHASES; i++)); do PHASE_DONE[i]=0; done

# State defaults
MAINDISK=""
USE_LUKS=0
LUKS_PASS=""
FS_TYPE="btrfs"
PART_SIZE=""
REFLECTOR_COUNTRY="$DEFAULT_COUNTRY"
PRIMARY_LOCALE="en_AU.UTF-8"
TIMEZONE="$DEFAULT_TIMEZONE"
HOST_NAME="$DEFAULT_HOSTNAME"
USER_NAME=""
BOOT_TIMEOUT="5"
SECRET=""

# Mark every phase after $1 as not done (their results are stale/destroyed)
invalidate_after() {
    local j
    for ((j = $1 + 1; j < N_PHASES; j++)); do PHASE_DONE[j]=0; done
}

first_incomplete() {
    local j
    for ((j = 0; j < N_PHASES; j++)); do
        [ "${PHASE_DONE[j]}" -eq 1 ] || { echo "$j"; return; }
    done
    echo $((N_PHASES - 1))
}

# Run phases starting at index $1. Stops at the first Back/failure (returns 1),
# or when the next phase is already completed (returns 0, back to the menu).
run_from() {
    local i=$1
    while [ "$i" -lt "$N_PHASES" ]; do
        log_file "== ${PHASE_NAMES[i]} =="
        "${PHASE_FUNCS[i]}" || return 1
        PHASE_DONE[i]=1
        # Changing disk/LUKS/filesystem choice makes later disk work stale
        { [ "$i" -eq 1 ] || [ "$i" -eq 2 ] || [ "$i" -eq 3 ]; } && invalidate_after "$i"
        i=$((i + 1))
        [ "$i" -lt "$N_PHASES" ] && [ "${PHASE_DONE[i]}" -eq 1 ] && return 0
    done
    return 0
}

phase_menu() {
    local first items=() i mark sel
    while true; do
        first=$(first_incomplete)
        items=()
        for ((i = 0; i < N_PHASES; i++)); do
            if   [ "${PHASE_DONE[i]}" -eq 1 ]; then mark="[x]"
            elif [ "$i" -eq "$first" ];  then mark="[>]"
            else                              mark="[ ]"
            fi
            items+=("$((i + 1))" "$mark ${PHASE_NAMES[i]}")
        done

        sel=$(menu "Installation Phases" \
            "[x] done   [>] next   Pick a phase to run or redo." \
            "$((first + 1))" "${items[@]}") || {
            yesno "Exit" "Exit the installer?\n\nNothing further will be changed." && return 0
            continue
        }

        i=$((sel - 1))
        if [ "$i" -gt "$first" ]; then
            msg "Locked" "Complete '${PHASE_NAMES[first]}' (and earlier phases) first."
            continue
        fi
        run_from "$i"
    done
}

# ── Main ─────────────────────────────────────────────────────────────────────

: > "$LOG_FILE"
log_file "Installer started"

run_from 0      # walk through the phases in order; Back/failure drops to the menu
phase_menu

echo "Installer exited."
exit 0

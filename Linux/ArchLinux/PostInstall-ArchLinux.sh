#!/usr/bin/bash
# ============================================================================
# Post-Install Configuration Script for Arch Linux
# ============================================================================
# Runs after first boot to configure Secure Boot, desktop environment,
# optional services, and shell customisations.
# Uses dialog terminal GUI for interactive configuration throughout.
#
# This script is fetched by Install-ArchLinux.sh during installation and
# placed in /root/PostInstall-ArchLinux.sh for manual execution after reboot.
# ============================================================================

set -euo pipefail

# ── Globals ──────────────────────────────────────────────────────────────────

DIALOG=$(command -v dialog 2>/dev/null || echo "")
TMP_DIR=$(mktemp -d /tmp/arch-postinstall.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

# User-facing choices (set by interactive prompts below)
INSTALL_PARU=0
INSTALL_YAY=0
INSTALL_ZSH=0
ZSH_PLUGINS=(false false false false false false)  # autosuggest, syntax, z, history-substring, command-history, powerlevel10k
INSTALL_UFW=0
INSTALL_GUFW=0
INSTALL_CUPS=0

# Auto-detected values
LUKS_ENABLED=0
SECBOOT_STATUS=""     # "enabled", "disabled-setup-mode", "disabled-unconfigured", "unknown"
SBCTL_CONTROLLING=0

# ── Helpers ──────────────────────────────────────────────────────────────────

log() {
    local msg="$1"
    dialog --msgbox "$msg" 10 60
}

info_box() {
    local title="$1" content="$2"
    dialog --title "$title" --msgbox "$content" 14 70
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
    # Usage: gauge_progress "display message" "shell command"
    dialog --gauge "$1" 6 50 < <(eval "$2")
}

phase_menu() {
    local -n phases=$1
    dialog --title "Post-Install Configuration" \
        --menu "Select phase to run:" \
        16 70 $((${#phases[@]} / 2 + 1)) "${phases[@]}" 2>"$TMP_DIR/choice"
}

exit_on_error() {
    log "ERROR: $1" >&2
    exit 1
}

run_sudo() {
    # Wrapper that logs output and returns the last line (useful for sbctl status)
    local output
    output=$(sudo "$@" 2>&1) || true
    echo "$output"
}

# ============================================================================
# PHASE 1: Secure Boot Detection & Setup
# ============================================================================

phase_secureboot_check() {
    info_box "Phase 1: Secure Boot Check" \
        "This phase will:\n\n  • Detect current Secure Boot status\n  • Check if sbctl is managing keys\n  • Guide key creation and enrollment if needed\n  • Offer to reboot into UEFI Setup Mode if required"

    # Attempt to read sbctl status
    info_box "Checking sbctl..." "Running: sudo sbctl status"
    SECBOOT_STATUS=$(run_sudo sbctl status 2>/dev/null | head -1) || true
    SECBOOT_STATUS=$(echo "$SECBOOT_STATUS" | xargs)  # trim

    if [ -z "$SECBOOT_STATUS" ]; then
        SECBOOT_STATUS="unknown"
    fi

    info_box "Secure Boot Status" "Detected status:\n$SECBOOT_STATUS"

    case "$SECBOOT_STATUS" in
        *"enabled"*)
            # SecureBoot is enabled — check if sbctl is controlling
            if run_sudo sbctl verify 2>/dev/null | grep -qi "verified"; then
                SBCTL_CONTROLLING=1
                info_box "Secure Boot" \
                    "Secure Boot is enabled and sbctl appears to be managing keys.\n\nSystem is already properly configured for Secure Boot."
                return 0
            fi

            # Enabled but not via sbctl — offer setup
            local answer
            confirm_box "Secure Boot is enabled but sbctl is not managing keys.\n\nWould you like to set up sbctl key management now?" && \
                answer=0 || answer=1

            if [ "$answer" -eq 0 ]; then
                phase_secureboot_setup_sbctl
            else
                info_box "Skipped" "Secure Boot setup was skipped. You can run this phase later."
            fi
            ;;

        *"Setup Mode"*|"setup mode"*)
            # In Setup Mode — need to create and enroll keys
            info_box "Secure Boot Setup Mode" \
                "Secure Boot is in Setup Mode.\n\nKeys need to be created and enrolled before Secure Boot can be enabled."

            confirm_box "Would you like to create keys and enroll them now?" && \
                answer=0 || answer=1

            if [ "$answer" -eq 0 ]; then
                phase_secureboot_create_keys
            fi
            ;;

        *"disabled"*|"Disabled"*)
            # Secure Boot is disabled — check SB status more precisely
            local sb_enabled=false
            if [ -f /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 ]; then
                local setup_mode_val=""
                # Read SetupMode EFI variable (last byte)
                setup_mode_val=$(xxd -s -1 -l 1 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 2>/dev/null | awk '{print $2}') || true
                if [ "$setup_mode_val" = "01" ]; then
                    SECBOOT_STATUS="disabled-setup-mode"
                else
                    SECBOOT_STATUS="disabled-unconfigured"
                fi
            fi

            info_box "Secure Boot Status" \
                "Secure Boot is currently DISABLED.\n\nCurrent status: $SECBOOT_STATUS\n\nWould you like to set it up?"

            confirm_box "Set up Secure Boot with sbctl keys?" && \
                answer=0 || answer=1

            if [ "$answer" -eq 0 ]; then
                phase_secureboot_create_keys
            fi
            ;;

        *)
            # Unknown state — offer diagnostic + setup path
            info_box "Secure Boot Status" \
                "Could not determine Secure Boot status reliably.\n\nDetected: $SECBOOT_STATUS"

            confirm_box "Would you like to set up sbctl anyway? (This will create and enroll keys)" && \
                answer=0 || answer=1

            if [ "$answer" -eq 0 ]; then
                phase_secureboot_create_keys
            fi
            ;;
    esac
}

phase_secureboot_setup_sbctl() {
    info_box "Setting up sbctl..." "Creating key database and enrolling keys...\nPlease wait."

    run_sudo sbctl create-keys 2>&1 | tee "$TMP_DIR/sbctl-create.log"
    run_sudo sbctl enroll-keys -m 2>&1 | tee "$TMP_DIR/sbctl-enroll.log"

    # Re-check status
    SECBOOT_STATUS=$(run_sudo sbctl status 2>/dev/null | head -1) || true
    SECBOOT_STATUS=$(echo "$SECBOOT_STATUS" | xargs)

    info_box "sbctl Setup Complete" \
        "New status: $SECBOOT_STATUS\n\nNext, keys for EFI binaries should be signed.\nProceeding to key signing phase..."

    SECBOOT_STATUS="enabled-sbctl-configured"
}

phase_secureboot_create_keys() {
    info_box "Creating Secure Boot Keys" \
        "This will:\n  • Create a new SBCTL key database\n  • Generate PK, KEK, db keys\n  • Enroll them to Secure Boot\n\nPlease wait..."

    local create_log="$TMP_DIR/sbctl-create.log"
    local enroll_log="$TMP_DIR/sbctl-enroll.log"

    if ! run_sudo sbctl create-keys > "$create_log" 2>&1; then
        info_box "Key Creation Warning" \
            "Key creation may have partially failed.\n\nLog:\n$(cat "$create_log")\n\nContinuing anyway — the next step will try to enroll."
    fi

    if ! run_sudo sbctl enroll-keys -m > "$enroll_log" 2>&1; then
        # Might fail if not in Setup Mode — that's actually OK for some scenarios
        info_box "Enrollment Warning" \
            "Key enrollment had issues. This may be normal if keys were already partially enrolled.\n\nLog:\n$(cat "$enroll_log")\n\nIf you see a reboot prompt later, please follow it."
    else
        SBCTL_CONTROLLING=1
        SECBOOT_STATUS="enabled-sbctl-configured"
    fi

    # Ask about Setup Mode reboot if needed
    local sb_mode="01"
    if [ -f /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 ]; then
        sb_mode=$(xxd -s -1 -l 1 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 2>/dev/null | awk '{print $2}') || true
    fi

    if [ "$sb_mode" = "01" ]; then
        confirm_box \
            "Your system is still in UEFI Setup Mode.\n\nWould you like to reboot now and enter the firmware setup screen to finalize Secure Boot?" && \
            answer=0 || answer=1

        if [ "$answer" -eq 0 ]; then
            info_box "Rebooting..." "System will reboot into UEFI firmware setup.\nPlease enable Secure Boot in your BIOS/UEFI settings."
            sudo reboot
            exit 0
        fi
    fi

    # Ask about signing EFI binaries even if Setup Mode is cleared
    confirm_box \
        "Keys have been created and/or enrolled.\n\nWould you like to sign EFI binaries now?" && \
        answer=0 || answer=1

    if [ "$answer" -eq 0 ]; then
        phase_secureboot_sign_keys
    fi
}

phase_secureboot_sign_keys() {
    info_box "Signing EFI Binaries" \
        "This will sign the following EFI binaries with your Secure Boot key:\n\n  • systemd-bootx64.efi (bootloader)\n  • BOOTX64.EFI (fallback bootloader)\n  • arch-linux.efi (arch kernel loader)\n  • arch-linux-fallback.efi (fallback kernel loader)\n\nPlease wait..."

    # Define EFI paths to sign
    local efi_paths=(
        "/efi/EFI/systemd/systemd-bootx64.efi"
        "/efi/EFI/BOOT/BOOTX64.EFI"
        "/efi/EFI/Linux/arch-linux.efi"
        "/efi/EFI/Linux/arch-linux-fallback.efi"
    )

    local signed=0 failed=0
    for efi in "${efi_paths[@]}"; do
        if [ -f "$efi" ]; then
            info_box "Signing" "Signing: $efi"
            if sudo sbctl sign -s "$efi" -o "${efi}.signed" 2>&1 | tee -a "$TMP_DIR/sign.log"; then
                ((signed++)) || true
            else
                ((failed++)) || true
                info_box "Sign Warning" \
                    "Failed to sign: $efi\n\nThis may be expected if the file is already signed or sbctl keys are not yet established."
            fi
        else
            info_box "Not Found" "EFI file not found — skipping: $efi"
        fi
    done

    info_box "Signing Complete" \
        "Signed: $signed\nFailed/skipped: $failed\n\nRe-installing linux kernel to trigger auto-re-signing..."

    # Re-install linux to trigger mkinitcpio post_install hook that auto-signs the new kernel
    run_sudo pacman -S --noconfirm linux 2>&1 | tee "$TMP_DIR/reinstall.log"

    # Final verification
    if sudo sbctl verify 2>&1 | tee "$TMP_DIR/verify.log"; then
        info_box "sbctl Verify" \
            "Verification complete. Review the log above.\n\n$(cat "$TMP_DIR/verify.log" | tail -20)"
    fi

    # Final reboot prompt for Secure Boot finalisation
    local sb_mode="01"
    if [ -f /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 ]; then
        sb_mode=$(xxd -s -1 -l 1 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e07c027f31 2>/dev/null | awk '{print $2}') || true
    fi

    if [ "$sb_mode" = "01" ]; then
        confirm_box \
            "Secure Boot is still in Setup Mode.\n\nPlease reboot and enable Secure Boot in your firmware setup screen." && \
            answer=0 || answer=1
        if [ "$answer" -eq 0 ]; then
            sudo reboot
            exit 0
        fi

        confirm_box "Skip the reboot and continue with other configuration?" && \
            info_box "Skipped" "Reboot skipped. You will need to enable Secure Boot manually." || true
    else
        info_box "Secure Boot" \
            "Secure Boot setup complete!\n\nKeys created, enrolled, and EFI binaries signed.\nThe system should boot securely once sbctl verify passes."
    fi

    SECBOOT_STATUS="enabled-signed"
}

# ============================================================================
# PHASE 2: LUKS + TPM Auto-Enrollment
# ============================================================================

phase_luks_tpm_check() {
    # Check if LUKS is enabled by looking at /etc/crypttab, /proc/mounts, or lsblk
    LUKS_ENABLED=0

    # Method 1: Check crypttab for dm-crypt entries
    if [ -f /etc/crypttab ]; then
        if grep -qE '(luks|crypt|encrypted)' /etc/crypttab 2>/dev/null; then
            LUKS_ENABLED=1
        fi
    fi

    # Method 2: Check /proc/mounts for encrypted root
    if [ "$LUKS_ENABLED" -eq 0 ]; then
        if mount | grep -qE 'mapper/' || lsblk -o NAME,FSTYPE | grep -qi 'crypto_LUKS'; then
            LUKS_ENABLED=1
        fi
    fi

    # Method 3: Check cryptsetup.service existence
    if [ "$LUKS_ENABLED" -eq 0 ]; then
        if sudo systemctl list-unit-files 'cryptsetup*' 2>/dev/null | grep -q 'enabled'; then
            LUKS_ENABLED=1
        fi
    fi

    if [ "$LUKS_ENABLED" -eq 0 ]; then
        info_box "LUKS Status" "No LUKS encryption detected.\n\nThis system appears to have an unencrypted disk. Skipping TPM enrollment."
        return 0
    fi

    # LUKS is enabled — prompt for TPM enrollment
    local tpm_present=false
    if [ -d /sys/class/tpm ] || command -v tpmstatus &>/dev/null; then
        tpm_present=true
    elif [ -e /dev/tpm0 ] || [ -e /dev/tpmrm0 ]; then
        tpm_present=true
    fi

    local tpm_msg="LUKS encryption detected.\n\nTPM chip present: $tpm_present"
    if [ "$tpm_present" = "true" ]; then
        tpm_msg+="\n\nWould you like to enroll your LUKS key in TPM for auto-decrypt on boot?"
    else
        tpm_msg+="\n\nNo TPM chip detected. TPM-based auto-decrypt is not available."
    fi

    confirm_box "$tpm_msg" && \
        answer=0 || answer=1

    if [ "$answer" -eq 0 ]; then
        phase_luks_tpm_enroll
    fi
}

phase_luks_tpm_enroll() {
    if ! command -v systemd-cryptenroll &>/dev/null; then
        info_box "Warning" \
            "systemd-cryptenroll not found. Installing systemd package that contains it...\n\nPlease wait."
        run_sudo pacman -S --noconfirm systemd 2>&1 | tee "$TMP_DIR/tpm-install.log"
    fi

    # Find the LUKS root device — check multiple sources
    local luks_root=""

    # Try crypttab first
    if [ -f /etc/crypttab ]; then
        local crypt_name
        crypt_name=$(grep -E 'luks|crypt' /etc/crypttab 2>/dev/null | head -1 | awk '{print $1}') || true
        if [ -n "$crypt_name" ]; then
            luks_root="/dev/mapper/$crypt_name"
        fi
    fi

    # Try lsblk for crypto_LUKS type
    if [ -z "$luks_root" ]; then
        local crypt_parent
        crypt_parent=$(lsblk -no NAME,FSTYPE 2>/dev/null | grep 'crypto_LUKS' | head -1 | awk '{print $1}') || true
        if [ -n "$crypt_parent" ]; then
            luks_root="/dev/mapper/${crypt_parent}"
        fi
    fi

    # Try mount info for crypt mapper
    if [ -z "$luks_root" ]; then
        local mapper_mount
        mapper_mount=$(mount | grep 'mapper/' | head -1 | awk '{print $1}') || true
        if [ -n "$mapper_mount" ]; then
            luks_root="$mapper_mount"
        fi
    fi

    # Fallback: ask user
    if [ -z "$luks_root" ] || [ ! -e "$luks_root" ]; then
        luks_root=$(input_box "LUKS Device" \
            "Could not auto-detect the LUKS root device.\n\nPlease enter it manually (e.g., /dev/mapper/linux-root or /dev/nvme0n1p3):") || \
            { info_box "Skipped" "TPM enrollment skipped — no device specified."; return 0; }
    fi

    if [ ! -e "$luks_root" ]; then
        info_box "Error" "Device not found: $luks_root\n\nSkipping TPM enrollment."
        return 0
    fi

    info_box "TPM Enrollment" \
        "Enrolling LUKS key in TPM for device:\n  $luks_root\n\nThis will allow auto-decrypt on boot.\nPlease wait..."

    # Build PCR list — use 0+7 for full hardware integrity check
    local pcrs="0+7"
    if confirm_box "Use extended PCR protection (0+7)?\n\nThis adds CPU microcode measurement to the TPM binding.\nRequires boot-restart after kernel/ucode updates." && \
        answer=0 || answer=1
    then
        pcrs="0+2+4+5+7"
    fi

    # Prompt for LUKS passphrase (needed for initial key slot operation)
    local luks_pass
    luks_pass=$(password_box "LUKS Passphrase" \
        "Enter your LUKS partition passphrase to authorize TPM enrollment:") || {
        info_box "Skipped" "TPM enrollment skipped — no passphrase provided."
        return 0
    }

    if [ -z "$luks_pass" ]; then
        info_box "Skipped" "No passphrase provided. TPM enrollment cancelled."
        return 0
    fi

    # Perform enrollment via expect-like approach with --unlock-key and fd=0
    local enroll_log="$TMP_DIR/tpm-enroll.log"
    {
        echo "$luks_pass"
        sleep 1
        echo ""  # confirm with empty (accept first slot)
    } | sudo systemd-cryptenroll \
        --tpm2-device=auto \
        --tpm2-pcrs="$pcrs" \
        --fido2-device=off \
        --yubikey-token-path=/dev/null 2>&1 \
        "$luks_root" > "$enroll_log" 2>&1 || true

    if grep -qiE 'enrolled|success|done' "$enroll_log" 2>/dev/null; then
        info_box "TPM Enrollment Success" \
            "LUKS key successfully enrolled in TPM!\n\nDevice: $luks_root\nPCR configuration: $pcrs\n\nYour system will now auto-decrypt on boot."
    else
        info_box "TPM Enrollment Warning" \
            "TPM enrollment may not have completed successfully.\n\nLog contents:\n$(cat "$enroll_log")\n\nYou can try again later with:\n  sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=$pcrs $luks_root"
    fi

    # Also verify TPM can be set/enrolled if it wasn't already
    confirm_box "Would you like to verify and prepare the TPM for future use?" && \
        tpm_answer=0 || tpm_answer=1

    if [ "$tpm_answer" -eq 0 ]; then
        info_box "TPM Preparation" "Running: sudo tpm2_nvreadpublic or equivalent...\n\nPlease wait."
        run_sudo tpm2_getcap 2>&1 | tee "$TMP_DIR/tpm-cap.log" || true
        if [ -s "$TMP_DIR/tpm-cap.log" ]; then
            info_box "TPM Capabilities" \
                "TPM capabilities detected. See output above.\n\nYour TPM is ready for further configuration."
        else
            info_box "TPM Status" \
                "Could not read TPM capabilities directly.\n\nThe TPM may be available through systemd-cryptenroll (which already worked)."
        fi
    fi
}

# ============================================================================
# PHASE 3: Install Plasma Desktop Environment
# ============================================================================

phase_plasma_install() {
    local plasma_packages=(
        "plasma-meta"          # Main Plasma meta-package
        "sddm"                 # Display manager (SDDM for Wayland/X11)
        "konsole"             # Terminal emulator
        "dolphin"             # File manager
        "ark"                 # Archive manager
        "kate"                # Text editor
        "kcalc"               # Calculator
        "print-manager"       # Print management (KDE)
        "sddm-kcm"           # SDDM configuration module
    )

    local extra_picks=()
    local package_menu=(
        "0" "plasma-meta — Main Plasma Desktop meta-package"
        "1" "sddm — Display Manager (login screen)"
        "2" "konsole — Terminal Emulator"
        "3" "dolphin — File Manager"
        "4" "ark — Archive Manager"
        "5" "kate — Advanced Text Editor"
        "6" "kcalc — Scientific Calculator"
        "7" "print-manager — KDE Print Management"
        "8" "sddm-kcm — SDDM Configuration Module"
    )

    info_box "Plasma Desktop Install" \
        "Select which Plasma desktop packages to install:\n\n(Use spacebar to select, Tab to OK)"

    local selected_indices
    selected_indices=$($DIALOG --title "Plasma Packages" --checklist \
        "Choose packages to install:" \
        18 70 ${#package_menu[@]} "${package_menu[@]}" 2>"$TMP_DIR/plasma_sel") || return $?

    # Map indices back to package names
    local IFS=$'\n'
    for idx in $selected_indices; do
        extra_picks+=("${package_menu[$((idx * 2 + 1))]}")
    done

    if [ ${#extra_picks[@]} -eq 0 ]; then
        # Default: install all
        extra_picks=("${plasma_packages[@]}")
        info_box "Plasma Packages" \
            "No packages selected — installing all recommended Plasma packages:\n\n${plasma_packages[*]}"
    else
        info_box "Selected Packages" \
            "Packages to install:\n\n${extra_picks[*]}"
    fi

    info_box "Installing Plasma..." "This may take several minutes.\nPlease wait..."

    gauge_progress "Installing Plasma desktop environment..." \
        "run_sudo pacman -S --noconfirm ${extra_picks[*]}"

    # Enable SDDM
    run_sudo systemctl enable sddm.service 2>&1 | tee "$TMP_DIR/sddm-enable.log"
    info_box "Display Manager" \
        "SDDM has been enabled.\n\nReboot to log in via the graphical desktop."
}

# ============================================================================
# PHASE 4: Install paru or yay (AUR helper)
# ============================================================================

phase_aur_helper() {
    local choice
    choice=$($DIALOG --title "AUR Helper" --menu \
        "Select an AUR helper to install:\n\n(Choose none to skip)" \
        10 50 3 \
        "paru"   "Paru — Fast parallel AUR helper (recommended)" \
        "yay"    "YAY — Yet Another Yaourt (well-known AUR helper)" \
        "none"   "Skip — no AUR helper" 2>"$TMP_DIR/aur_choice") || return $?

    choice=$(cat "$TMP_DIR/aur_choice" | xargs)

    case "$choice" in
        paru)
            info_box "Installing paru" "Cloning paru from GitHub and building...\nPlease wait."
            if run_sudo pacman -S --noconfirm paru 2>/dev/null; then
                info_box "Success" "paru installed via pacman (extra repository)."
            elif command -v git &>/dev/null; then
                local tmp_dir="$TMP_DIR/aur-build"
                mkdir -p "$tmp_dir"
                if run_sudo git clone https://aur.archlinux.org/paru.git "$tmp_dir" 2>&1 | tee "$TMP_DIR/paru-clone.log"; then
                    info_box "Building paru" "Running makepkg inside the paru source directory...\nThis may take a few minutes."
                    (cd "$tmp_dir" && run_sudo makepkg -si --noconfirm) 2>&1 | tee "$TMP_DIR/paru-build.log"
                fi
            else
                info_box "Error" "git is not installed. Install git first, then re-run this phase.\n\nOr install paru manually from the AUR."
            fi
            ;;
        yay)
            info_box "Installing yay" "Cloning yay from GitHub and building...\nPlease wait."
            if run_sudo pacman -S --noconfirm yay 2>/dev/null; then
                info_box "Success" "yay installed via pacman (extra repository)."
            elif command -v git &>/dev/null; then
                local tmp_dir="$TMP_DIR/aur-build"
                mkdir -p "$tmp_dir"
                if run_sudo git clone https://aur.archlinux.org/yay.git "$tmp_dir" 2>&1 | tee "$TMP_DIR/yay-clone.log"; then
                    info_box "Building yay" "Running makepkg inside the yay source directory...\nThis may take a few minutes."
                    (cd "$tmp_dir" && run_sudo makepkg -si --noconfirm) 2>&1 | tee "$TMP_DIR/yay-build.log"
                fi
            else
                info_box "Error" "git is not installed. Install git first, then re-run this phase.\n\nOr install yay manually from the AUR."
            fi
            ;;
        *)
            info_box "Skipped" "No AUR helper will be installed."
            ;;
    esac
}

# ============================================================================
# PHASE 5: Install zsh with Oh My Zsh plugins
# ============================================================================

phase_zsh_install() {
    confirm_box "Would you like to install zsh and Oh My Zsh?" && \
        answer=0 || answer=1

    if [ "$answer" -ne 0 ]; then
        info_box "Skipped" "zsh installation skipped."
        return 0
    fi

    # First, ensure zsh is installed
    info_box "Installing zsh" "Downloading and installing zsh...\nPlease wait."
    run_sudo pacman -S --noconfirm zsh 2>&1 | tee "$TMP_DIR/zsh-install.log"

    # Install Oh My Zsh
    local current_user
    current_user=$(whoami)
    local user_home
    user_home=$(eval echo ~"$current_user")

    info_box "Installing Oh My Zsh" "Cloning Oh My Zsh into $user_home/.oh-my-zsh...\nPlease wait."
    if run_sudo git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$user_home/.oh-my-zsh" 2>&1 | tee "$TMP_DIR/omz-clone.log"; then
        # Set zsh as default shell for the user
        if grep -q "zsh$" /etc/shells 2>/dev/null; then
            chsh -s "$(which zsh)" "$current_user" 2>&1 | tee "$TMP_DIR/chsh.log" || true
            info_box "Default Shell" "zsh set as the default shell for '$current_user'."
        fi

        # Copy config template if .zshrc doesn't exist
        if [ ! -f "$user_home/.zshrc" ]; then
            run_sudo cp "$user_home/.oh-my-zsh/templates/zshrc.zsh-template" "$user_home/.zshrc" 2>/dev/null || true
            run_sudo chown "$current_user:$current_user" "$user_home/.zshrc" 2>/dev/null || true
        fi
    fi

    # Oh My Zsh plugin selection
    local plugin_menu=(
        "0" "zsh-autosuggestions — Show command suggestions as you type"
        "1" "zsh-syntax-highlighting — Syntax highlighting for zsh"
        "2" "z — Fast directory jumping (cd -a, -b shortcuts)"
        "3" "history-substring-search — Search history with arrow keys"
        "4" "comman-history — Extended command history (fzf-based)"
        "5" "powerlevel10k — Modern, fast theme for zsh"
    )

    info_box "Oh My Zsh Plugins" \
        "Select Oh My Zsh plugins to install:\n\n(Use spacebar to toggle selection, Tab to OK)\n\nLeave all unchecked to use the default."

    $DIALOG --title "ZSH Plugins" --checklist \
        "Choose plugins (space to select):" \
        18 70 ${#plugin_menu[@]} "${plugin_menu[@]}" 2>"$TMP_DIR/zsh_plugins" || return $?

    local selected=()
    local IFS=$'\n'
    for idx in $(cat "$TMP_DIR/zsh_plugins" 2>/dev/null); do
        [ -z "$idx" ] && continue
        selected+=("${plugin_menu[$((idx * 2 + 1))]}")
    done

    if [ ${#selected[@]} -gt 0 ]; then
        info_box "Selected Plugins" \
            "Plugins to install:\n\n${selected[*]}"
    fi

    # Install plugins (Oh My Zsh handles most; some need separate git cloning)
    local omz_plugins=()
    for plugin in "${selected[@]}"; do
        case "$plugin" in
            *"autosuggestions"*)
                if [ ! -d "$user_home/.oh-my-zsh/custom/plugins/zsh-autosuggestions" ]; then
                    run_sudo git clone https://github.com/zsh-users/zsh-autosuggestions \
                        "$user_home/.oh-my-zsh/custom/plugins/zsh-autosuggestions" 2>&1 | tee -a "$TMP_DIR/plugin-install.log" || true
                fi
                omz_plugins+=("zsh-autosuggestions")
                ;;
            *"syntax-highlighting"*)
                if [ ! -d "$user_home/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting" ]; then
                    run_sudo git clone https://github.com/zsh-users/zsh-syntax-highlighting.git \
                        "$user_home/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting" 2>&1 | tee -a "$TMP_DIR/plugin-install.log" || true
                fi
                omz_plugins+=("zsh-syntax-highlighting")
                ;;
            *"powerlevel10k"*)
                if [ ! -d "$user_home/.oh-my-zsh/custom/themes/powerlevel10k" ]; then
                    run_sudo git clone --depth=1 https://github.com/romkatv/powerlevel10k.git \
                        "$user_home/.oh-my-zsh/custom/themes/powerlevel10k" 2>&1 | tee -a "$TMP_DIR/plugin-install.log" || true
                fi
                ;;
            *"z "*)
                omz_plugins+=("z")  # Built-in to Oh My Zsh
                ;;
            *"history-substring"*)
                if [ ! -d "$user_home/.oh-my-zsh/custom/plugins/zsh-history-substring-search" ]; then
                    run_sudo git clone https://github.com/zsh-users/zsh-history-substring-search \
                        "$user_home/.oh-my-zsh/custom/plugins/zsh-history-substring-search" 2>&1 | tee -a "$TMP_DIR/plugin-install.log" || true
                fi
                omz_plugins+=("zsh-history-substring-search")
                ;;
            *)
                # Try adding as built-in Oh My Zsh plugin
                omz_plugins+=("$plugin")
                ;;
        esac
    done

    # Update .zshrc ZSH_PLUGINS array if plugins were selected
    if [ ${#omz_plugins[@]} -gt 0 ]; then
        local plugins_str
        plugins_str=$(printf '"%s" ' "${omz_plugins[@]}")
        # Check if ZSH_PLUGINS line exists, update or append it
        if grep -q "^ZSH_PLUGINS=" "$user_home/.zshrc" 2>/dev/null; then
            sed -i "s|^ZSH_PLUGINS=.*|ZSH_PLUGINS=($plugins_str)|" "$user_home/.zshrc"
        else
            echo "ZSH_PLUGINS=($plugins_str)" >> "$user_home/.zshrc"
        fi
    fi

    info_box "zsh + Oh My Zsh" \
        "Installation complete!\n\n  • zsh installed\n  • Oh My Zsh cloned to ~/.oh-my-zsh\n  • Default shell set to zsh${#selected[@]}+ plugin(s) installed"

    # Prompt for p10k config wizard
    if [[ " ${selected[*]:-} " =~ "powerlevel10k" ]]; then
        confirm_box "Powerlevel10k theme is installed.\n\nWould you like to run the configuration wizard now?" && \
            answer=0 || answer=1
        if [ "$answer" -eq 0 ]; then
            info_box "Running p10k config" "Launching p10k configure wizard...\n\nThis will open an interactive theme customiser."
            run_sudo -u "$current_user" zsh -c "p10k configure" 2>&1 | tee "$TMP_DIR/p10k.log" || true
        fi
    fi
}

# ============================================================================
# PHASE 6: Firewall (UFW / GUFW)
# ============================================================================

phase_firewall() {
    local firewall_menu=(
        "none"   "Skip — no firewall"
        "ufw"    "UFW — Uncomplicated Firewall (CLI)"
        "gufw"   "GUFW — GUI Firewall for KDE Plasma"
    )

    local choice
    choice=$($DIALOG --title "Firewall" --menu \
        "Select a firewall to install:\n\n(Choose none to skip)" \
        10 50 3 "${firewall_menu[@]}" 2>"$TMP_DIR/firewall_choice") || return $?

    choice=$(cat "$TMP_DIR/firewall_choice" | xargs)

    case "$choice" in
        ufw)
            info_box "Installing UFW" "Installing UFW firewall...\nPlease wait."
            run_sudo pacman -S --noconfirm ufw 2>&1 | tee "$TMP_DIR/ufw-install.log"
            run_sudo systemctl enable ufw.service 2>&1 | tee "$TMP_DIR/ufw-enable.log" || true
            run_sudo systemctl start ufw.service 2>&1 | tee -a "$TMP_DIR/ufw-enable.log" || true
            info_box "UFW Installed" \n                "UFW has been installed and enabled.\n\nTo configure rules, run: sudo ufw allow ssh\nSee 'man ufw' for more."

            # Offer to set defaults
            confirm_box "Set UFW defaults (deny incoming, allow outgoing)?" && \
                answer=0 || answer=1
            if [ "$answer" -eq 0 ]; then
                run_sudo ufw default deny incoming 2>&1 | tee -a "$TMP_DIR/ufw-default.log" || true
                run_sudo ufw default allow outgoing 2>&1 | tee -a "$TMP_DIR/ufw-default.log" || true
                info_box "UFW Defaults" "Defaults set:\nDeny incoming\nAllow outgoing"
            fi
            ;;

        gufw)
            info_box "Installing GUFW" "Installing GUFW (KDE GUI firewall)...\nPlease wait."
            run_sudo pacman -S --noconfirm gufw 2>&1 | tee "$TMP_DIR/gufw-install.log"
            run_sudo systemctl enable ufw.service 2>&1 | tee "$TMP_DIR/gufw-enable.log" || true
            info_box "GUFW Installed" \
                "GUFW has been installed!\n\nOpen it from the application menu to manage firewall rules graphically."
            ;;

        *)
            info_box "Skipped" "No firewall will be installed.\n\nConsider configuring a firewall later with:\n  sudo pacman -S ufw\nThen: sudo ufw enable"
            ;;
    esac
}

# ============================================================================
# PHASE 7: Print Services (CUPS)
# ============================================================================

phase_printing() {
    # Check for printer hardware auto-detection
    local usb_printers=0
    if lsusb 2>/dev/null | grep -qiE 'printer|Canon|Epson|HP|Brother'; then
        usb_printers=1
    fi

    local cups_menu=(
        "cups-core"     "CUPS Core — Base printing system"
        "cups-pdf"      "CUPS PDF — Virtual PDF printer"
        "nss-mdns"      "mDNS/DNS-SD — Network printer discovery (Bonjour)"
        "system-config-printer" \
                        "System Config Printer — GTK print configuration GUI"
    )

    local detected_msg=""
    if [ "$usb_printers" -eq 1 ]; then
        detected_msg="Detected: USB printer(s) found via lsusb.\n\n"
    fi

    info_box "Print Services" \
        "${detected_msg}Select print-related packages to install:\n\n(Use spacebar to toggle selection, Tab to OK)"

    $DIALOG --title "Printing Packages" --checklist \
        "Choose print packages:" \
        16 70 ${#cups_menu[@]} "${cups_menu[@]}" 2>"$TMP_DIR/cups_sel" || return $?

    local selected=()
    local IFS=$'\n'
    for idx in $(cat "$TMP_DIR/cups_sel" 2>/dev/null); do
        [ -z "$idx" ] && continue
        selected+=("${cups_menu[$((idx * 2 + 1))]}")
    done

    if [ ${#selected[@]} -eq 0 ]; then
        info_box "Skipped" "No print packages selected."
        return 0
    fi

    # Map selections to package names
    local pkg_list=()
    for sel in "${selected[@]}"; do
        case "$sel" in
            "cups-core") pkg_list+=(cups) ;;
            "cups-pdf") pkg_list+=(cups-pdf) ;;
            "nss-mdns") pkg_list+=(nss-mdns) ;;
            "system-config-printer") pkg_list+=(system-config-printer) ;;
        esac
    done

    info_box "Installing Print Packages" \
        "Installing:\n\n${pkg_list[*]}\n\nPlease wait..."

    gauge_progress "Installing print packages..." \
        "run_sudo pacman -S --noconfirm ${pkg_list[*]}"

    # Enable CUPS and avahi-daemon (mDNS for network printer discovery)
    run_sudo systemctl enable cups.service 2>&1 | tee "$TMP_DIR/cups-enable.log" || true
    if [[ "${selected[*]:-}" =~ "nss-mdns" ]]; then
        run_sudo systemctl enable avahi-daemon.service 2>&1 | tee -a "$TMP_DIR/cups-enable.log" || true
    fi

    info_box "Print Services Ready" \
        "Print packages installed and CUPS enabled.\n\nTo add a printer:\n  • Run 'system-config-printer' for GUI setup\n  • Visit http://localhost:631/ for browser-based setup"
}

# ============================================================================
# PHASE 8: paccache Timer + Shell Flavour (bashrc aliases)
# ============================================================================

phase_shell_setup() {
    local shell_menu=(
        "0" "Enable paccache.timer — Automatic pacman cache cleanup"
        "1" "Add Arch Shell flavours — Color aliases to .bashrc"
        "2" "Add Arch Shell flavours — Color aliases to .zshrc (if zsh installed)"
    )

    local selected=()
    $DIALOG --title "Shell Configuration" --checklist \
        "Select shell features to enable:\n\n(spacebar = select, Tab = OK)" \
        12 70 ${#shell_menu[@]} "${shell_menu[@]}" 2>"$TMP_DIR/shell_sel" || return $?

    local IFS=$'\n'
    for idx in $(cat "$TMP_DIR/shell_sel" 2>/dev/null); do
        [ -z "$idx" ] && continue
        selected+=("$((10#$idx))")  # force base-10
    done

    # Check if an array contains a specific value
    _array_contains() {
        local arr_name="$1" val="$2"
        eval "local arr=(\"\${${arr_name}[@]}\")"
        for item in "${arr[@]}"; do
            [ "$item" = "$val" ] && return 0
        done
        return 1
    }

    # Enable paccache.timer
    if _array_contains selected "0"; then
        info_box "Enabling paccache.timer" "Running: sudo systemctl enable --now paccache-helper.timer\nPlease wait."
        run_sudo systemctl enable paccache.timer 2>&1 | tee "$TMP_DIR/paccache.log" || true
        run_sudo systemctl start paccache.timer 2>&1 | tee -a "$TMP_DIR/paccache.log" || true
        info_box "paccache.timer Enabled" \
            "Automatic pacman cache cleanup is now active.\n\nThe timer removes cached package files older than the default retention period."
    fi

    # Add bash flavour aliases to .bashrc
    if _array_contains selected "1"; then
        local bashrc="/root/.bashrc"
        local flavor_block="
# === Arch Shell Flavours ===
alias diff='diff --color=auto'
alias grep='grep --color=auto'
alias ip='ip -color=auto'
export LESS='-R --use-color -Dd+r\$Du+b\$'
alias ls='ls --color=auto'
# === End Arch Shell Flavours ==="

        if grep -q "Arch Shell Flavours" "$bashrc" 2>/dev/null; then
            info_box "Shell Flavours" "Arch Shell flavours already found in $bashrc. Skipping."
        else
            echo "" >> "$bashrc"
            echo "$flavor_block" >> "$bashrc"
            info_box "Bash Flavours Added" \
                "Arch Shell flavours added to /root/.bashrc:\n$flavor_block\n\nNew sessions will have these colour aliases enabled."
        fi

        # Also add to current user's .bashrc if different from root
        local current_user
        current_user=$(whoami)
        if [ "$current_user" != "root" ]; then
            local user_bashrc="$HOME/.bashrc"
            if [ -f "$user_bashrc" ] && ! grep -q "Arch Shell Flavours" "$user_bashrc" 2>/dev/null; then
                echo "" >> "$user_bashrc"
                echo "$flavor_block" >> "$user_bashrc"
                info_box "User Bash Flavours Added" "Also added to $user_bashrc"
            fi
        fi
    fi

    # Add zsh flavour aliases to .zshrc
    if [[ "${selected[@]:-}" =~ "2" ]] && command -v zsh &>/dev/null; then
        local current_user
        current_user=$(whoami)
        local user_home
        user_home=$(eval echo ~"$current_user")
        local zshrc="$user_home/.zshrc"

        if [ -f "$zshrc" ]; then
            local zsh_flavor="
# === Arch Shell Flavours (zsh) ===
alias diff='diff --color=auto'
alias grep='grep --color=auto'
alias ls='ls --color=auto'
export LESS='-R --use-color -Dd+r\$Du+b\$'
# === End Arch Shell Flavours (zsh) ==="

            if ! grep -q "Arch Shell Flavours" "$zshrc" 2>/dev/null; then
                echo "" >> "$zshrc"
                echo "$zsh_flavor" >> "$zshrc"
                info_box "ZSH Flavours Added" "Arch Shell flavours added to $zshrc."
            else
                info_box "ZSH Flavours" "Already present in $zshrc. Skipping."
            fi
        fi
    fi

    if [ ${#selected[@]} -eq 0 ]; then
        info_box "Skipped" "No shell configuration changes applied."
    fi
}

# ============================================================================
# PHASE 9: Summary & Reboot Prompt
# ============================================================================

phase_summary() {
    local summary=""

    # Build summary from user choices and auto-detection results
    summary+="=== Post-Install Configuration Summary ===\n\n"

    summary+="Secure Boot: $SECBOOT_STATUS"
    if [ "$SBCTL_CONTROLLING" -eq 1 ]; then
        summary+=" (sbctl managing keys)"
    fi
    summary+=$'\n'

    summary+="LUKS Enabled: $([ "$LUKS_ENABLED" -eq 1 ] && echo 'Yes' || echo 'No')\n"

    if command -v paru &>/dev/null; then
        summary+="AUR Helper: paru\n"
    elif command -v yay &>/dev/null; then
        summary+="AUR Helper: yay\n"
    fi

    if command -v zsh &>/dev/null; then
        summary+="zsh + Oh My Zsh: Yes\n"
    fi

    if command -v ufw &>/dev/null || command -v gufw &>/dev/null; then
        local fw="UFW"
        command -v gufw &>/dev/null && fw="GUFW"
        summary+="Firewall: $fw\n"
    fi

    if systemctl list-unit-files 'cups.service' 2>/dev/null | grep -q 'enabled'; then
        summary+="CUPS/Printing: Enabled\n"
    fi

    if systemctl list-unit-files 'paccache.timer' 2>/dev/null | grep -q 'enabled'; then
        summary+="paccache.timer: Enabled\n"
    fi

    info_box "Configuration Summary" "$summary"

    # Final reboot prompt
    confirm_box \
        "Post-Install Configuration Complete!\n\nSummary:\n$summary\n\nWould you like to reboot now?" && \
        answer=0 || answer=1

    if [ "$answer" -eq 0 ]; then
        info_box "Rebooting" "System will reboot shortly...\n\nThank you for using the Arch Post-Install Configuration!"
        sudo reboot
    else
        info_box "Done" \
            "You can re-run any phase later by executing this script again.\n\nManual execution of individual phases:\n  bash $0 --phase <phase-number>\n\nEnjoy your Arch Linux system!"
    fi
}

# ============================================================================
# PHASE MENU & EXECUTION
# ============================================================================

PHASES=(
    "1" "Secure Boot Check & Setup"
    "2" "LUKS + TPM Enrollment"
    "3" "Install Plasma Desktop"
    "4" "AUR Helper (paru / yay)"
    "5" "zsh + Oh My Zsh"
    "6" "Firewall (UFW / GUFW)"
    "7" "Print Services (CUPS)"
    "8" "Shell Flavour & paccache.timer"
    "9" "Summary & Reboot"
)

# ── Argument handling ────────────────────────────────────────────────────────

# Allow direct phase execution via --phase <number> or run all phases interactively
if [ $# -gt 0 ]; then
    case "$1" in
        --phase|-p)
            if [ -z "${2:-}" ]; then
                echo "Usage: $0 --phase <phase-number>" >&2
                exit 1
            fi
            phase_num="$2"
            case "$phase_num" in
                "1") phase_secureboot_check ;;
                "2") phase_luks_tpm_check ;;
                "3") phase_plasma_install ;;
                "4") phase_aur_helper ;;
                "5") phase_zsh_install ;;
                "6") phase_firewall ;;
                "7") phase_printing ;;
                "8") phase_shell_setup ;;
                "9") phase_summary ;;
                *) echo "Unknown phase: $phase_num" >&2; exit 1 ;;
            esac
            exit 0
            ;;
        --help|-h)
            echo "Usage: $0 [--phase <number> | --all]"
            echo ""
            echo "Options:"
            echo "  --phase <n>  Run a single phase"
            echo "  --all        Run all phases in sequence interactively (default)"
            echo "  --help       Show this help message"
            echo ""
            echo "Phases:"
            for i in "${!PHASES[@]}"; do
                printf "  %s) %s\n" "${PHASES[$i]}" "${PHASES[$((i+1))]:-}"
                ((i++)) || true
            done
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Use --help for usage information." >&2
            exit 1
            ;;
    esac
fi

# ── Interactive mode: show phase menu or run all ─────────────────────────────

info_box "Welcome" \
    "Arch Linux Post-Install Configuration Script\n\nThis script will configure your new Arch system interactively using a terminal GUI.\n\nYou can:\n  • Select individual phases from the menu below\n  • Run all phases in sequence\n\nWhat would you like to do?"

# Ask user: menu mode or run-all
choice_mode=$($DIALOG --title "Welcome" --menu \
    "Choose a mode:" \
    10 50 2 \
    "menu"   "Select individual phases from a menu" \
    "all"    "Run all phases in sequence" 2>"$TMP_DIR/mode_choice") || exit 0

choice_mode=$(cat "$TMP_DIR/mode_choice" | xargs)

if [ "$choice_mode" = "all" ]; then
    info_box "Running All Phases" \
        "All phases will run in sequence.\n\nYou can skip any phase by pressing ESC at the confirmation prompt.\n\nPress OK to begin."

    for phase_num in "${!PHASES[@]}"; do
        phase_label="${PHASES[$((phase_num + 1))]}"

        info_box "Phase ${PHASES[$phase_num]}: $phase_label" \
            "About to run:\n$phase_label\n\nPress OK to begin, or ESC to skip." || continue

        case "${PHASES[$((phase_num + 1))]:-}" in
            *"Secure Boot"*)    phase_secureboot_check ;;
            *"LUKS"*)           phase_luks_tpm_check ;;
            *"Plasma"*)         phase_plasma_install ;;
            *"AUR"*)            phase_aur_helper ;;
            *"zsh"*)            phase_zsh_install ;;
            *"Firewall"*)       phase_firewall ;;
            *"Print"*)          phase_printing ;;
            *"Shell"*|"paccache"*) phase_shell_setup ;;
            *"Summary"*)        phase_summary ;;
            *)                 info_box "Unknown Phase" "No handler for: $phase_label";;
        esac

        # Ask to continue after each phase
        if [ "$phase_num" -lt $((${#PHASES[@]} - 2)) ]; then
            confirm_box "Phase '${PHASES[$((phase_num + 1))]:-}' complete.\n\nContinue to the next phase?" && \
                answer=0 || answer=1
            [ "$answer" -ne 0 ] && break
        fi
    done

elif [ "$choice_mode" = "menu" ]; then
    while true; do
        phase_menu PHASES || break
        selected_phase=$(cat "$TMP_DIR/choice" | xargs)
        [ -z "$selected_phase" ] && break

        case "$selected_phase" in
            "1") phase_secureboot_check ;;
            "2") phase_luks_tpm_check ;;
            "3") phase_plasma_install ;;
            "4") phase_aur_helper ;;
            "5") phase_zsh_install ;;
            "6") phase_firewall ;;
            "7") phase_printing ;;
            "8") phase_shell_setup ;;
            "9") phase_summary ; break ;;
        esac
    done
else
    info_box "Invalid Mode" "Unrecognized mode. Exiting."
fi

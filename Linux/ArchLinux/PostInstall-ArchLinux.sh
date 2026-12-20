#!/usr/bin/bash
# ============================================================================
# Post-Install Configuration Script for Arch Linux
# Docs: docs/Linux/ArchLinux/PostInstall-ArchLinux.md
# ============================================================================
# Runs after first boot (as root) on a system built by Install-ArchLinux.sh:
#   systemd-boot + mkinitcpio Unified Kernel Images on /efi, btrfs or ext4,
#   optionally LUKS2 (sd-encrypt, kernel cmdline in /etc/cmdline.d/root.conf),
#   with sbctl, git, base-devel, pacman-contrib and sudo already installed.
#
# Phases: Secure Boot (+ LUKS/TPM2 once Secure Boot is verified), Plasma,
#         AUR helper, zsh, firewall, printing, shell tweaks, auto-updater,
#         summary.
#
# NOTE: 'set -e' is intentionally NOT used. dialog returns non-zero when the user
# presses Back/Esc, which is normal flow here. Failures are checked explicitly.

set -uo pipefail

# ── Configuration (tweak here) ───────────────────────────────────────────────
DLG_H=35            # height of every dialog window
DLG_W=120           # width of every dialog window
DLG_LIST_H=12       # visible rows inside menus / checklists (must fit in DLG_H)
BACKTITLE="Arch Linux Post-Install"

LOG_FILE="/root/arch-postinstall.log"
DONE_FILE="/root/.postinstall_done"           # checked by the installer's login hook
SCRIPT_DEST="/root/PostInstall-ArchLinux.sh"  # what the login hook launches
HOOK_TAG="ARCH-INSTALLER POSTINSTALL HOOK"
UPDATER_URL="https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh"
UPDATER_MARKER="# HelperScripts:Update-ArchLinux"     # line 2 of the updater
UPDATER_BIN="/usr/local/bin/update-archlinux"
UPDATER_DESKTOP="/usr/share/applications/full-system-update.desktop"
SUDOERS_TMP="/etc/sudoers.d/99-postinstall-tmp"
EFI_GUID="8be4df61-93ca-11d2-aa0d-00e098032b8c"   # EFI_GLOBAL_VARIABLE
SBCTL_DIR="/var/lib/sbctl/keys"
CMDLINE_FILE="/etc/cmdline.d/root.conf"
PACMAN_CONF="/etc/pacman.conf"
P11K_PKG="powerlevel11k"    # AUR package; "powerlevel11k-git" follows the latest fixes

PHASES=(
    "1" "Secure Boot (sbctl) + LUKS/TPM2 auto-unlock"
    "2" "KDE Plasma desktop"
    "3" "AUR helper (paru / yay)"
    "4" "zsh + Oh My Zsh"
    "5" "Firewall (UFW / GUFW)"
    "6" "Printing (CUPS)"
    "7" "Shell tweaks & paccache.timer"
    "8" "Auto-updater ('update-archlinux' command + KDE menu entry)"
    "9" "Summary & reboot"
)

usage() {
    echo "Usage: $0 [--phase <n> | --all | --help]"
    echo ""
    echo "  --phase, -p <n>   Run a single phase"
    echo "  --all, -a         Run every phase in order"
    echo "  (no option)       Show the phase menu"
    echo ""
    echo "Phases:"
    local i
    for ((i = 0; i < ${#PHASES[@]}; i += 2)); do
        printf "  %s) %s\n" "${PHASES[i]}" "${PHASES[i+1]}"
    done
}

case "${1:-}" in
    --help|-h) usage; exit 0 ;;
esac

# ── Bootstrap ────────────────────────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: run as root." >&2
    exit 1
fi

if ! command -v dialog &>/dev/null; then
    echo "Installing 'dialog' package... (required for TUI)"
    pacman -S --needed --noconfirm dialog || {
        echo "ERROR: Failed to install dialog." >&2
        exit 1
    }
fi

TMP_DIR=$(mktemp -d /tmp/arch-postinstall.XXXXXX)
cleanup() {
    rm -f "$SUDOERS_TMP"
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

SYSTEM_SYNCED=0
TARGET_USER=""
TARGET_HOME=""

# ── Dialog wrappers (all windows use DLG_H x DLG_W) ──────────────────────────

_dialog() {
    dialog --backtitle "$BACKTITLE" --cr-wrap --no-collapse --cancel-label "Back" "$@"
}

msg()      { _dialog --title "$1" --msgbox "$2" "$DLG_H" "$DLG_W"; }
yesno()    { _dialog --title "$1" --yesno "$2" "$DLG_H" "$DLG_W"; }
input()    { _dialog --stdout --title "$1" --inputbox "$2" "$DLG_H" "$DLG_W" "${3:-}"; }
password() { _dialog --stdout --title "$1" --insecure --passwordbox "$2" "$DLG_H" "$DLG_W"; }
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
        if "$@" 2>&1 < /dev/null; then echo 0 > "$TMP_DIR/rc"; else echo $? > "$TMP_DIR/rc"; fi
    } | tee -a "$LOG_FILE" | _dialog --title "$title" --programbox "$DLG_H" "$DLG_W"
    local rc
    rc=$(cat "$TMP_DIR/rc" 2>/dev/null || echo 1)
    return "$rc"
}

log_file() { echo "[$(date '+%F %T')] $*" >> "$LOG_FILE"; }

# fail MSG — show an error and log it. Caller then does 'return 1'.
fail() {
    log_file "ERROR: $1"
    msg "Error" "$1"
    return 1
}

# ── Helpers ──────────────────────────────────────────────────────────────────

# Bring the system up to date once per run, then install packages.
sync_system() {
    [ "$SYSTEM_SYNCED" -eq 1 ] && return 0
    run_logged "Updating system" pacman -Syu --noconfirm || return 1
    SYSTEM_SYNCED=1
}

# pac PKG... — install packages (skips ones already installed)
pac() {
    sync_system || { fail "System update failed. See $LOG_FILE."; return 1; }
    run_logged "Installing: $*" pacman -S --needed --noconfirm "$@" \
        || { fail "Failed to install: $*\n\nSee $LOG_FILE."; return 1; }
}

# Pick the normal (non-root) user that user-level changes are applied to.
pick_user() {
    [ -n "$TARGET_USER" ] && return 0
    local users=() name uid home
    while IFS=: read -r name _ uid _ _ home _; do
        [ "$uid" -ge 1000 ] && [ "$uid" -lt 60000 ] && [ -d "$home" ] && users+=("$name")
    done < <(getent passwd)

    case ${#users[@]} in
        0) fail "No normal user account found. Create one first (useradd -m -G wheel NAME)."; return 1 ;;
        1) TARGET_USER="${users[0]}" ;;
        *)
            local items=() u
            for u in "${users[@]}"; do items+=("$u" "$u"); done
            TARGET_USER=$(menu "Target User" "Which user should be configured?" "${users[0]}" "${items[@]}") \
                || { TARGET_USER=""; return 1; }
            ;;
    esac
    TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
}

# as_user CMD... — run a command as the target user with a correct environment
as_user() {
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" "$@"
}

# Temporary passwordless sudo so makepkg can install deps non-interactively.
# Temporary passwordless sudo for the target user. verifypw=any matters: the
# user's normal wheel rule still needs a password, and with the default
# (verifypw=all) 'sudo -v' would then prompt on the terminal, drawing over the
# dialog window (AUR helpers and the updater both call it).
grant_nopasswd() {
    printf '%s\n' "Defaults:$TARGET_USER verifypw=any" \
        "$TARGET_USER ALL=(ALL:ALL) NOPASSWD: ALL" > "$SUDOERS_TMP"
    chmod 440 "$SUDOERS_TMP"
    visudo -cf "$SUDOERS_TMP" &>/dev/null || { rm -f "$SUDOERS_TMP"; return 1; }
}
revoke_nopasswd() { rm -f "$SUDOERS_TMP"; }

# efi_flag SecureBoot|SetupMode — prints 1, 0 or "unknown"
efi_flag() {
    local f="/sys/firmware/efi/efivars/$1-$EFI_GUID"
    [ -r "$f" ] || { echo unknown; return; }
    od -An -tu1 -j4 -N1 "$f" | tr -d ' \n'
}
flag_text() { case "$1" in 1) echo Yes ;; 0) echo No ;; *) echo unknown ;; esac; }

# Make sure this script launches again on the next interactive root login:
#   - keep a copy at $SCRIPT_DEST (the path the hook runs)
#   - remove $DONE_FILE (the hook only runs while it is absent)
#   - put the hook in the file a bash login shell actually reads: only the
#     FIRST existing of .bash_profile / .bash_login / .profile is read
#     (plus .zprofile if root's shell is zsh)
# Keep an up-to-date copy of this script at $SCRIPT_DEST.
ensure_script_copy() {
    local self
    self=$(realpath "$0" 2>/dev/null || echo "$0")
    if [ "$self" != "$SCRIPT_DEST" ] && [ -f "$self" ]; then
        cp -f "$self" "$SCRIPT_DEST"
    fi
    chmod +x "$SCRIPT_DEST" 2>/dev/null
}

ensure_autorun() {
    local f files=()
    ensure_script_copy
    rm -f "$DONE_FILE"

    for f in /root/.bash_profile /root/.bash_login /root/.profile; do
        [ -f "$f" ] && { files+=("$f"); break; }
    done
    [ ${#files[@]} -gt 0 ] || files+=(/root/.profile)
    case "$(getent passwd root | cut -d: -f7)" in */zsh) files+=(/root/.zprofile) ;; esac

    for f in "${files[@]}"; do
        grep -qF "$HOOK_TAG" "$f" 2>/dev/null && continue
        cat >> "$f" << HOOK

# $HOOK_TAG — runs PostInstall on root login until it finishes
case \$- in
    *i*)
        if [ -t 0 ] && [ ! -f $DONE_FILE ] && [ -x $SCRIPT_DEST ]; then
            bash $SCRIPT_DEST && touch $DONE_FILE
        fi
        ;;
esac
HOOK
    done
    log_file "autorun ensured (${files[*]})"
}

# Called after anything that makes the machine need a reboot that interrupts
# the run. Exit non-zero so the login hook re-launches us next time.
reboot_and_exit() {
    ensure_autorun
    sync
    "$@"
    exit 1
}

# ============================================================================
# PHASE 1: Secure Boot (sbctl)
# ============================================================================

# Sign every boot binary sbctl knows about (idempotent, uses -s so sbctl's
# pacman hook re-signs them on future updates).
sb_sign_all() {
    [ -f "$SBCTL_DIR/db/db.key" ] || return 1
    local files=() f
    for f in /efi/EFI/systemd/systemd-bootx64.efi /efi/EFI/BOOT/BOOTX64.EFI /efi/EFI/Linux/*.efi; do
        [ -f "$f" ] && files+=("$f")
    done
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        printf '%s\n' "${files[@]}" | grep -qxF -- "$f" || files+=("$f")
    done < <(sbctl verify 2>&1 | sed -n 's/^.*✗ \(\/[^ ]*\) is not signed.*/\1/p')

    [ ${#files[@]} -gt 0 ] || return 0
    run_logged "Signing EFI binaries" bash -c '
        rc=0
        for f in "$@"; do echo "Signing $f"; sbctl sign -s "$f" || rc=1; done
        exit $rc' _ "${files[@]}"
}

# sbctl_line LABEL — the value part of "LABEL: ..." from plain 'sbctl status'
# (colour codes stripped; tick/cross glyphs left in, they are ignored).
sbctl_line() {
    sbctl status 2>/dev/null \
        | sed 's/\x1b\[[0-9;]*m//g' \
        | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -1
}

# sbctl_field installed|setup_mode|secure_boot — prints 1, 0 or "unknown",
# parsed from the text of 'sbctl status'. Only these three lines are checked:
#   Installed:   must contain "sbctl is installed"
#   Setup Mode:  "Enabled" / "Disabled"
#   Secure Boot: "Enabled" / "Disabled"
# Owner GUID (unique per system) and Vendor Keys (any or none) are ignored.
sbctl_field() {
    local line
    case "$1" in
        installed)
            line=$(sbctl_line "Installed")
            if   [[ "$line" == *"sbctl is installed"* ]];     then echo 1
            elif [[ "$line" == *"sbctl is not installed"* ]]; then echo 0
            else echo unknown; fi
            ;;
        setup_mode|secure_boot)
            if [ "$1" = setup_mode ]; then line=$(sbctl_line "Setup Mode")
            else                           line=$(sbctl_line "Secure Boot"); fi
            if   [[ "$line" == *Disabled* ]]; then echo 0
            elif [[ "$line" == *Enabled* ]];  then echo 1
            else echo unknown; fi
            ;;
        *) echo unknown ;;
    esac
}

# True if sbctl's own keys are enrolled in firmware (sbctl status: "Installed")
sbctl_owns_pk() {
    [ "$(sbctl_field installed)" = "1" ]
}

# Persistent state so the flow survives the reboot (and the installer's login
# hook re-launching this script):
#   new            nothing done yet
#   pending_verify keys enrolled, waiting for the post-reboot check
#   skipped        user chose to skip Secure Boot (never auto-prompt again)
#   done           verified: installed, Setup Mode disabled, Secure Boot enabled
SB_STATE_FILE="/root/.postinstall_secureboot"
sb_state()     { cat "$SB_STATE_FILE" 2>/dev/null || echo new; }
sb_set_state() { echo "$1" > "$SB_STATE_FILE"; }

# Prints every EFI binary sbctl reports as unsigned (one per line).
sb_unsigned() {
    sbctl verify 2>&1 | sed -n 's/^.*✗ \(\/[^ ]*\) is not signed.*/\1/p'
}

# Reinstall the installed kernel package(s) so the pacman hooks regenerate the
# UKIs and sbctl re-signs them, proving automatic signing works.
sb_reinstall_kernels() {
    local kernels=() k
    for k in linux linux-lts linux-zen linux-hardened; do
        pacman -Q "$k" &>/dev/null && kernels+=("$k")
    done
    [ ${#kernels[@]} -gt 0 ] || { msg "Kernel" "No standard kernel package found to reinstall; skipping the automatic-signing test."; return 0; }
    sync_system || return 1
    run_logged "Reinstalling ${kernels[*]} (tests automatic signing)" pacman -S --noconfirm "${kernels[@]}"
}

# menu offering: reboot into firmware setup / skip / back. Returns after acting.
sb_firmware_prompt() {
    local text="$1" choice
    choice=$(menu "Secure Boot" "$text" "reboot" \
        "reboot" "Reboot into UEFI firmware setup now" \
        "skip"   "Skip Secure Boot setup (will not ask again)" \
        "back"   "Back (decide later)") || return 0
    case "$choice" in
        reboot) sb_set_state new; reboot_and_exit systemctl reboot --firmware-setup ;;
        skip)   sb_set_state skipped; msg "Secure Boot" "Skipped. Re-run phase 1 any time to set it up." ;;
    esac
}

# First-time setup: create keys, enrol, sign, test auto-signing, verify, reboot.
sb_setup() {
    if [ ! -f "$SBCTL_DIR/db/db.key" ]; then
        run_logged "Creating Secure Boot keys" sbctl create-keys \
            || { fail "sbctl create-keys failed. See $LOG_FILE."; return 1; }
    fi

    run_logged "Enrolling Secure Boot keys (with Microsoft keys)" sbctl enroll-keys -m \
        || { fail "sbctl enroll-keys failed. See $LOG_FILE.\n\nIf the firmware reports the keys are immutable, check 'sbctl status' and retry."; return 1; }
    log_file "keys enrolled"

    sb_sign_all || { fail "Some files could not be signed. See $LOG_FILE.\n\nNot rebooting: unsigned binaries would not boot under Secure Boot."; return 1; }

    # Reinstall the kernel: the sbctl pacman hook must sign the new UKI by itself.
    local before
    before=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
    sb_reinstall_kernels || { fail "Kernel reinstall failed. See $LOG_FILE."; return 1; }
    if tail -c +"$((before + 1))" "$LOG_FILE" 2>/dev/null | grep -qiE 'sbctl|signing|signed'; then
        log_file "sbctl signing seen during kernel reinstall"
    else
        log_file "WARNING: no sbctl signing output seen during kernel reinstall"
    fi
    sb_sign_all   # belt and braces: catches anything the hook missed

    local unsigned
    unsigned=$(sb_unsigned)
    show_text "sbctl verify" "$(sbctl verify 2>&1)"
    if [ -n "$unsigned" ]; then
        fail "These files are still unsigned:\n\n$unsigned\n\nNot rebooting: they would not boot under Secure Boot."
        return 1
    fi

    sb_set_state pending_verify
    ensure_script_copy

    local tpm_note reason
    reason=$(tpm_skip_reason)
    if [ -z "$reason" ]; then
        tpm_note="If that succeeds, LUKS + TPM2 auto-unlock is set up next.\n\nWARNING: if you choose No (continue without rebooting), TPM2 auto-unlock is\nSKIPPED. Binding the TPM before Secure Boot is active would not work and would\nhave to be redone. To set up TPM2 later: reboot, log in as root and run\nphase 1 (Secure Boot + LUKS/TPM2) on its own:\n\n    bash $SCRIPT_DEST --phase 1\n\nIt verifies Secure Boot and then sets up TPM2 automatically."
    else
        tpm_note="TPM2 auto-unlock will be skipped: $reason.\n\nIf you choose No, verify Secure Boot later by rebooting, logging in as root\nand running phase 1 on its own:\n\n    bash $SCRIPT_DEST --phase 1"
    fi

    if yesno "Reboot Required" "Keys are enrolled, automatic signing works and every EFI binary is signed.\n\nA reboot is needed to activate Secure Boot. Log in as root afterwards and this script re-launches automatically to verify:\n\n  Installed:   sbctl is installed\n  Setup Mode:  disabled\n  Secure Boot: enabled\n\n${tpm_note}\n\nReboot now?  (No = continue with the other phases)"; then
        reboot_and_exit systemctl reboot
    fi
    log_file "reboot after Secure Boot enrolment skipped; TPM2 deferred"
}

# True if the system booted via UEFI and the firmware supports Secure Boot.
sb_supported() {
    [ -d /sys/firmware/efi ] && [ -e "/sys/firmware/efi/efivars/SecureBoot-$EFI_GUID" ]
}

phase_secureboot() {
    if ! sb_supported; then
        if [ -d /sys/firmware/efi ]; then
            msg "Secure Boot" "The firmware does not report Secure Boot support.\n\nSecure Boot and TPM2 auto-unlock setup are skipped."
        else
            msg "Secure Boot" "This system was not booted in UEFI mode, so Secure Boot is not available.\n\nSecure Boot and TPM2 auto-unlock setup are skipped."
        fi
        sb_set_state skipped
        return 0
    fi
    command -v sbctl &>/dev/null || pac sbctl || return 1

    local state sb setup owns=0 choice
    state=$(sb_state)
    sb=$(sbctl_field secure_boot)
    setup=$(sbctl_field setup_mode)
    sbctl_owns_pk && owns=1

    # ── Success: installed, Setup Mode disabled, Secure Boot enabled ──
    if [ "$sb" = "1" ] && [ "$setup" = "0" ] && [ "$owns" -eq 1 ]; then
        sb_set_state done
        sb_sign_all   # idempotent; catches anything added since
        show_text "sbctl status" "$(sbctl status 2>&1)"
        show_text "sbctl verify" "$(sbctl verify 2>&1)"
        local reason
        reason=$(tpm_skip_reason)
        msg "Secure Boot" "SUCCESS: Secure Boot is enabled and boot binaries are signed.\n\n  Installed:   sbctl is installed\n  Setup Mode:  disabled\n  Secure Boot: enabled\n\nThe sbctl pacman hook keeps future kernel and bootloader updates signed automatically.\n\n$([ -z "$reason" ] && echo "Next: LUKS + TPM2 auto-unlock." || echo "TPM2 auto-unlock skipped: $reason.")"
        [ -z "$reason" ] && phase_luks_tpm
        return 0
    fi

    # ── We enrolled keys and rebooted, but the result is not what we expected ──
    if [ "$state" = "pending_verify" ]; then
        show_text "sbctl status" "$(sbctl status 2>&1)"
        choice=$(menu "Secure Boot: FAILED" "Secure Boot did not end up as expected after the reboot.\n\nExpected:\n  Installed:   sbctl is installed\n  Setup Mode:  disabled\n  Secure Boot: enabled\n\nFound: Secure Boot=$(flag_text "$sb"), Setup Mode=$(flag_text "$setup"), sbctl keys enrolled=$([ "$owns" -eq 1 ] && echo Yes || echo No)\n\nIf the firmware has Secure Boot switched off, enable it in firmware setup." "retry" \
            "retry" "Run the Secure Boot checks / setup again" \
            "skip"  "Skip Secure Boot setup (will not ask again)" \
            "back"  "Back (ask again next time)") || return 0
        case "$choice" in
            skip) sb_set_state skipped; msg "Secure Boot" "Skipped. Re-run phase 1 any time to set it up."; return 0 ;;
            back) return 0 ;;
        esac
        sb_set_state new
        state=new
        if [ "$owns" -eq 1 ] && [ "$setup" = "0" ]; then
            sb_firmware_prompt "Our sbctl keys are enrolled but Secure Boot is still disabled.\n\nEnable Secure Boot in the firmware setup."
            return 0
        fi
    elif [ "$state" = "skipped" ]; then
        yesno "Secure Boot" "Secure Boot setup was skipped earlier.\n\nSet it up now?" || return 0
        sb_set_state new
    fi

    # ── Setup Mode enabled: first-time setup ──
    if [ "$setup" = "1" ]; then
        choice=$(menu "Secure Boot Setup" "Current state:\n\n  sbctl installed (keys enrolled): $([ "$owns" -eq 1 ] && echo Yes || echo No)\n  Firmware Setup Mode:             Enabled\n  Secure Boot:                     $(flag_text "$sb")\n\nThis will:\n  1. sbctl create-keys + sbctl enroll-keys -m (Microsoft keys kept)\n  2. Sign every unsigned EFI binary from sbctl verify\n  3. Reinstall the kernel to confirm automatic signing works\n  4. Verify signatures, then reboot and re-check automatically\n\nTPM2 auto-unlock: $(r=$(tpm_skip_reason); [ -z "$r" ] && echo "set up after the reboot (encrypted disk + TPM 2.0 found)" || echo "skipped ($r)")" "setup" \
            "setup" "Set up Secure Boot now" \
            "skip"  "Skip Secure Boot setup (will not ask again)" \
            "back"  "Back (decide later)") || return 0
        case "$choice" in
            setup) sb_setup ;;
            skip)  sb_set_state skipped; msg "Secure Boot" "Skipped. Re-run phase 1 any time to set it up." ;;
        esac
        return 0
    fi

    # ── Setup Mode is not enabled ──
    if [ "$owns" -eq 1 ]; then
        sb_firmware_prompt "Our sbctl keys are enrolled but Secure Boot is not enabled.\n\nEnable Secure Boot in the firmware setup."
    else
        sb_firmware_prompt "The firmware is not in Setup Mode, so keys cannot be enrolled yet.\n\nIn the firmware setup, clear/erase the Platform Key (often 'Erase all Secure Boot keys' or 'Reset to Setup Mode'), save, and boot back in.\n\nThis script re-launches automatically after the reboot."
    fi
}

# Runs once when the script starts (menu mode): offer Secure Boot first unless
# it is already verified or the user skipped it.
sb_autorun() {
    case "$(sb_state)" in done|skipped) return 0 ;; esac
    phase_secureboot
}

# ============================================================================
# PHASE 1 (continued): LUKS + TPM2 auto-unlock
# Only called from phase_secureboot once Secure Boot is verified.
# ============================================================================

# Prints the block device holding the LUKS header (not the opened mapper).
find_luks_dev() {
    local uuid="" dev=""
    uuid=$(cat "$CMDLINE_FILE" /proc/cmdline 2>/dev/null \
        | sed -n 's/.*rd\.luks\.name=\([^= ]*\)=.*/\1/p' | head -1)
    [ -n "$uuid" ] && dev=$(blkid -U "$uuid" 2>/dev/null)
    if [ -z "$dev" ]; then
        dev=$(lsblk -rpno NAME,FSTYPE 2>/dev/null | awk '$2=="crypto_LUKS"{print $1; exit}')
    fi
    echo "$dev"
}

# True if a usable TPM 2.0 device exists (/dev/tpmrm0 only exists for TPM 2.0).
tpm2_present() {
    [ -e /dev/tpmrm0 ] || return 1
    local v=/sys/class/tpm/tpm0/tpm_version_major
    [ ! -r "$v" ] || [ "$(cat "$v" 2>/dev/null)" = "2" ]
}

# Prints why TPM2 auto-unlock cannot be set up, or nothing if it can:
# needs (A) an encrypted (LUKS) system and (B) a TPM 2.0 device.
tpm_skip_reason() {
    if [ -z "$(find_luks_dev)" ]; then
        echo "the system is not encrypted (no LUKS device)"
    elif ! tpm2_present; then
        echo "no TPM 2.0 device found (enable TPM / fTPM / PTT in the firmware)"
    fi
}

phase_luks_tpm() {
    local dev reason
    reason=$(tpm_skip_reason)
    if [ -n "$reason" ]; then
        msg "TPM2 Auto-Unlock" "Skipped: $reason."
        return 0
    fi
    dev=$(find_luks_dev)

    yesno "TPM2 Auto-Unlock" "LUKS device: $dev\n\nThis will bind a new key slot to the TPM so the disk unlocks automatically at boot.\nYour passphrase stays as a fallback.\n\nProceed?" || return 0

    pac tpm2-tss tpm2-tools || return 1

    local pcrs
    pcrs=$(menu "TPM PCRs" "Which measurements should the TPM key be bound to?" "0+7" \
        "0+7" "Firmware code + Secure Boot state (default; stricter, re-enrol after firmware updates)" \
        "7"   "Secure Boot state only (survives kernel and firmware updates)") || return 0

    local wipe=()
    if systemd-cryptenroll "$dev" 2>/dev/null | grep -qi tpm2; then
        yesno "Existing TPM Slot" "A TPM2 key slot already exists on $dev.\n\nReplace it with a new one?" || return 0
        wipe=(--wipe-slot=tpm2)
    fi

    local pass
    pass=$(password "LUKS Passphrase" "Enter an existing LUKS passphrase to authorise the enrolment:") || return 0
    [ -n "$pass" ] || { msg "Skipped" "No passphrase entered."; return 0; }

    (
        export PASSWORD="$pass"
        run_logged "Enrolling TPM2" systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs="$pcrs" "${wipe[@]}" "$dev"
    )
    local rc=$?
    pass=""
    [ "$rc" -eq 0 ] || { fail "TPM enrolment failed. See $LOG_FILE."; return 1; }

    # The initramfs must be told to try the TPM.
    local uuid
    uuid=$(blkid -s UUID -o value "$dev")
    if [ ! -f "$CMDLINE_FILE" ]; then
        fail "$CMDLINE_FILE not found; cannot add rd.luks.options. Add 'rd.luks.options=$uuid=tpm2-device=auto' to your kernel command line manually."
        return 1
    fi
    if ! grep -q 'rd\.luks\.options=' "$CMDLINE_FILE"; then
        sed -i "s|\$| rd.luks.options=${uuid}=tpm2-device=auto|" "$CMDLINE_FILE"
    fi

    # No kernel reinstall here: the UKIs are only rebuilt if they are out of
    # date (new kernel command line or TPM2 libraries), otherwise left alone.
    local uki_note="Unified Kernel Images already up to date (not rebuilt)."
    if uki_stale; then
        run_logged "Rebuilding Unified Kernel Images" mkinitcpio -P \
            || { fail "mkinitcpio failed. See $LOG_FILE."; return 1; }
        sb_sign_all   # rebuilt UKIs are unsigned until re-signed (no-op without sbctl keys)
        uki_note="Unified Kernel Images rebuilt and signed."
    else
        log_file "UKIs newer than $CMDLINE_FILE and tpm2-tss; not rebuilt"
    fi

    msg "TPM2 Enrolled" "TPM2 auto-unlock configured.\n\n  Device: $dev\n  PCRs:   $pcrs\n\n$uki_note\n\nThe next boot should unlock without a passphrase. If it doesn't, the passphrase prompt still works.\n\nIf you later change Secure Boot keys or firmware, re-run phase 1:\n\n    bash $SCRIPT_DEST --phase 1"
}

# True if a UKI needs rebuilding for TPM2 unlock: it is older than the kernel
# command line (which it embeds) or than the tpm2-tss install (sd-encrypt only
# adds the TPM2 libraries if tpm2-tss was installed when the image was built).
# Also true if no UKI is found, so the rebuild is never wrongly skipped.
uki_stale() {
    local uki tss="" f found=0
    for f in /var/lib/pacman/local/tpm2-tss-[0-9]*/desc; do
        [ -f "$f" ] && tss="$f"
    done
    for uki in /efi/EFI/Linux/*.efi; do
        [ -f "$uki" ] || continue
        found=1
        [ "$CMDLINE_FILE" -nt "$uki" ] && return 0
        [ -n "$tss" ] && [ "$tss" -nt "$uki" ] && return 0
    done
    [ "$found" -eq 0 ]
}

# ============================================================================
# PHASE 2: KDE Plasma
# ============================================================================

phase_plasma() {
    local sel
    sel=$(checklist "Plasma Packages" "Choose packages to install (Space to toggle):" \
        "plasma-meta"   "Plasma desktop (full meta-package)"   on \
        "sddm"          "SDDM display manager (login screen)"  on \
        "sddm-kcm"      "SDDM settings module"                 on \
        "konsole"       "Terminal emulator"                    on \
        "dolphin"       "File manager"                         on \
        "ark"           "Archive manager"                      on \
        "kate"          "Text editor"                          on \
        "kcalc"         "Calculator"                           on \
        "print-manager" "KDE print management"                off \
        "firefox"       "Web browser"                          off) || return 0

    local pkgs=() p
    while IFS= read -r p; do [ -n "$p" ] && pkgs+=("$p"); done <<< "$sel"
    [ ${#pkgs[@]} -gt 0 ] || { msg "Skipped" "No packages selected."; return 0; }

    pac "${pkgs[@]}" || return 1

    if pacman -Q sddm &>/dev/null; then
        run_logged "Enabling SDDM" systemctl enable --force sddm.service \
            || { fail "Could not enable sddm.service."; return 1; }
        msg "Plasma" "Plasma installed and SDDM enabled.\n\nReboot to reach the graphical login."
    else
        msg "Plasma" "Packages installed. No display manager was installed, so none was enabled."
    fi
}

# ============================================================================
# PHASE 3: AUR helper
# ============================================================================

# aur_helper — print the installed AUR helper (paru first, like the updater's
# -y), or return 1 if there is none.
aur_helper() {
    local h
    for h in paru yay; do
        command -v "$h" &>/dev/null && { echo "$h"; return 0; }
    done
    return 1
}

# Turn on 'Color' in pacman.conf (paru and yay follow pacman's setting).
enable_pacman_color() {
    grep -qE '^[[:space:]]*Color[[:space:]]*$' "$PACMAN_CONF" && return 0
    if grep -qE '^#[[:space:]]*Color[[:space:]]*$' "$PACMAN_CONF"; then
        sed -i -E 's/^#[[:space:]]*Color[[:space:]]*$/Color/' "$PACMAN_CONF"
    else
        sed -i '/^\[options\]/a Color' "$PACMAN_CONF"
    fi
    grep -qE '^Color$' "$PACMAN_CONF"
}

# aur_helper_configure paru|yay — first-use setup from each project's README:
# record the installed -git packages, and check them for new commits on every
# update (paru's packaged config already does; yay needs it saved).
aur_helper_configure() {
    local rc=0
    run_logged "Configuring $1" as_user bash -c '
        cd "$HOME" || exit 1
        case "$1" in
            paru) paru --gendb ;;
            yay)  yay -Y --gendb && yay -Y --devel --save ;;
        esac' _ "$1" || rc=1
    enable_pacman_color || rc=1
    return "$rc"
}

phase_aur_helper() {
    local choice
    choice=$(menu "AUR Helper" "Select an AUR helper to build and install\n(pre-built '-bin' packages are used to avoid long compile times):" "paru" \
        "paru" "paru — feature-rich AUR helper" \
        "yay"  "yay — popular Go-based AUR helper" \
        "none" "Skip") || return 0
    [ "$choice" = "none" ] && { msg "Skipped" "No AUR helper installed."; return 0; }

    pick_user || return 1
    if command -v "$choice" &>/dev/null; then
        aur_helper_configure "$choice" \
            || { fail "$choice is already installed, but configuring it failed. See $LOG_FILE."; return 1; }
        msg "AUR Helper" "$choice was already installed. Its settings and pacman's colour output are configured."
        return 0
    fi

    pac git base-devel || return 1

    # makepkg refuses to run as root: build as the normal user.
    local build_dir
    build_dir=$(as_user mktemp -d /tmp/aur-build.XXXXXX) || { fail "Could not create a build directory."; return 1; }

    grant_nopasswd || { fail "Could not set up temporary sudo access."; return 1; }
    local rc=0
    run_logged "Building $choice-bin" as_user bash -c '
        set -e
        git clone "https://aur.archlinux.org/$1-bin.git" "$2/$1-bin"
        cd "$2/$1-bin"
        makepkg -si --noconfirm' _ "$choice" "$build_dir" || rc=$?
    revoke_nopasswd
    rm -rf "$build_dir"

    if [ "$rc" -ne 0 ] || ! command -v "$choice" &>/dev/null; then
        fail "Building $choice failed. See $LOG_FILE."
        return 1
    fi
    aur_helper_configure "$choice" \
        || { fail "$choice is installed, but configuring it failed. See $LOG_FILE."; return 1; }
    msg "AUR Helper" "$choice installed and configured (for user '$TARGET_USER').\n\nUse it as the normal user, never as root."
}

# ============================================================================
# PHASE 4: zsh + Oh My Zsh
# ============================================================================

# Install Powerlevel11k with the AUR helper, as the normal user. Build-only
# dependencies (Rust etc.) that the helper added are removed again.
p11k_install() {
    [ -x /usr/bin/p11k ] && return 0
    local helper rc=0 args=(-S --needed --noconfirm --removemake)
    helper=$(aur_helper) || { fail "Powerlevel11k needs an AUR helper (phase 3)."; return 1; }
    if [ "$helper" = "paru" ]; then
        args+=(--skipreview)
    else
        args+=(--answerclean None --answerdiff None --answeredit None)
    fi
    pac git base-devel || return 1

    grant_nopasswd || { fail "Could not set up temporary sudo access."; return 1; }
    run_logged "Installing $P11K_PKG with $helper (compiles from source, may take a while)" \
        as_user bash -c 'cd "$HOME" && exec "$@"' _ "$helper" "${args[@]}" "$P11K_PKG" || rc=$?
    revoke_nopasswd

    if [ "$rc" -ne 0 ] || [ ! -x /usr/bin/p11k ]; then
        fail "Installing $P11K_PKG failed. zsh itself is set up and its current theme was kept.\n\nSee $LOG_FILE."
        return 1
    fi
}

# p11k_wire ZSHRC — start Powerlevel11k from .zshrc and turn off other themes
# (p11k replaces the shell theme; two themes would stack on screen).
p11k_wire() {
    local rc_file="$1"
    # Empty theme = none. Powerlevel10k's instant prompt block and config line
    # are commented out, not deleted.
    as_user sed -i \
        -e 's|^ZSH_THEME=.*|ZSH_THEME=""|' \
        -e '/^if \[\[ -r .*p10k-instant-prompt/,/^fi/s|^|# |' \
        -e '/^[^#].*\.p10k\.zsh/s|^|# |' "$rc_file" || return 1

    # Must be at the top: p11k starts an inner zsh that reads .zshrc again.
    # The guards keep zsh usable if p11k is removed, and skip 'zsh -ic CMD'.
    grep -q 'P11K_ENGINE' "$rc_file" && return 0
    as_user sed -i '1i\
# Powerlevel11k (keep at the top of this file)\
[[ -z "$P11K_ENGINE" && -z "$ZSH_EXECUTION_STRING" && -t 0 && -t 1 && -x /usr/bin/p11k ]] && exec /usr/bin/p11k --shell zsh\
' "$rc_file"
}

phase_zsh() {
    pick_user || return 1

    local sel
    sel=$(checklist "Oh My Zsh Plugins" "Plugins/themes to set up for '$TARGET_USER' (Space to toggle):" \
        "zsh-autosuggestions"       "Suggest commands as you type"                    on \
        "zsh-syntax-highlighting"   "Colour commands while typing"                    on \
        "z"                         "Jump to frequently used directories"             on \
        "history-substring-search"  "Search history with Up/Down"                     off \
        "fzf"                       "Fuzzy finder keybindings (installs fzf)"         off \
        "powerlevel11k"             "Prompt theme, alpha (AUR build + Nerd Font)"     off) || return 0

    local selected=() p
    while IFS= read -r p; do [ -n "$p" ] && selected+=("$p"); done <<< "$sel"
    has() { printf '%s\n' "${selected[@]:-}" | grep -qxF -- "$1"; }

    # Powerlevel11k comes from the AUR and is kept up to date by the AUR helper.
    if has powerlevel11k && ! aur_helper >/dev/null; then
        msg "Powerlevel11k" "Powerlevel11k is an AUR package, so it needs an AUR helper to install and update it.\n\nChoose one on the next screen, or 'Skip' to continue without Powerlevel11k."
        phase_aur_helper
        if ! aur_helper >/dev/null; then
            local kept=()
            for p in "${selected[@]}"; do [ "$p" = "powerlevel11k" ] || kept+=("$p"); done
            selected=("${kept[@]}")
            msg "Powerlevel11k" "No AUR helper is installed, so Powerlevel11k is skipped. The rest of the zsh setup continues."
        fi
    fi

    local pkgs=(zsh git)
    has fzf && pkgs+=(fzf)
    has powerlevel11k && pkgs+=(ttf-meslo-nerd)

    local omz="$TARGET_HOME/.oh-my-zsh"
    local custom="$omz/custom"
    local zshrc="$TARGET_HOME/.zshrc"

    # Everything to clone: "name|url|destination"
    local clones=("Oh My Zsh|https://github.com/ohmyzsh/ohmyzsh.git|$omz")
    has zsh-autosuggestions && \
        clones+=("zsh-autosuggestions|https://github.com/zsh-users/zsh-autosuggestions.git|$custom/plugins/zsh-autosuggestions")
    has zsh-syntax-highlighting && \
        clones+=("zsh-syntax-highlighting|https://github.com/zsh-users/zsh-syntax-highlighting.git|$custom/plugins/zsh-syntax-highlighting")

    # Build the plugin list ('plugins=(...)' is what Oh My Zsh actually reads).
    # zsh-syntax-highlighting must come last.
    local plugins=(git)
    for p in "${selected[@]:-}"; do
        case "$p" in
            powerlevel11k|zsh-syntax-highlighting|"") ;;
            *) plugins+=("$p") ;;
        esac
    done
    has zsh-syntax-highlighting && plugins+=(zsh-syntax-highlighting)
    local theme="unchanged"
    has powerlevel11k && theme="powerlevel11k (set up in the next step)"

    # All steps run inside ONE progress window, ending with a status summary.
    zsh_install_all() {
        local entry name url dest zsh_path status=()
        echo "==> Cloning into:"
        for entry in "${clones[@]}"; do
            IFS='|' read -r name url dest <<< "$entry"
            printf '      %-24s -> %s\n' "$name" "$dest"
        done
        echo

        if [ "$SYSTEM_SYNCED" -ne 1 ]; then
            echo "==> Updating system"
            pacman -Syu --noconfirm || { echo; echo "FAILED: system update. See $LOG_FILE."; return 1; }
        fi
        echo "==> Installing packages: ${pkgs[*]}"
        pacman -S --needed --noconfirm "${pkgs[@]}" \
            || { echo; echo "FAILED: package install. See $LOG_FILE."; return 1; }
        status+=("$(printf '%-24s %s' "Packages:" "${pkgs[*]} installed")")

        for entry in "${clones[@]}"; do
            IFS='|' read -r name url dest <<< "$entry"
            if [ -d "$dest" ]; then
                status+=("$(printf '%-24s already present' "$name")")
                continue
            fi
            echo "==> Cloning $name into $dest"
            if as_user git clone --depth=1 "$url" "$dest"; then
                status+=("$(printf '%-24s cloned' "$name")")
            else
                echo; echo "FAILED: cloning $name. See $LOG_FILE."; return 1
            fi
        done

        if [ ! -f "$zshrc" ]; then
            as_user cp "$omz/templates/zshrc.zsh-template" "$zshrc" \
                || { echo "FAILED: could not create $zshrc."; return 1; }
        fi
        if grep -q '^plugins=' "$zshrc"; then
            as_user sed -i "s|^plugins=.*|plugins=(${plugins[*]})|" "$zshrc"
        else
            echo "plugins=(${plugins[*]})" | as_user tee -a "$zshrc" >/dev/null
        fi

        zsh_path=$(command -v zsh)
        grep -qxF "$zsh_path" /etc/shells || echo "$zsh_path" >> /etc/shells
        if chsh -s "$zsh_path" "$TARGET_USER"; then
            status+=("$(printf '%-24s %s' "Default shell:" "$zsh_path")")
        else
            status+=("$(printf '%-24s %s' "Default shell:" "NOT changed (run: chsh -s $zsh_path)")")
        fi

        echo
        echo "============================================================"
        echo " zsh + Oh My Zsh set up for '$TARGET_USER'"
        echo "============================================================"
        printf '  %s\n' "${status[@]}"
        printf '  %-24s %s\n' "Plugins:" "${plugins[*]}"
        printf '  %-24s %s\n' "Theme:" "$theme"
        echo
        echo "  The new shell takes effect at the next login."
    }

    run_logged "zsh + Oh My Zsh" zsh_install_all
    local rc=$?
    unset -f zsh_install_all
    [ "$rc" -eq 0 ] || { log_file "ERROR: zsh setup failed"; return 1; }
    SYSTEM_SYNCED=1

    has powerlevel11k || return 0
    p11k_install || return 1
    p11k_wire "$zshrc" || { fail "Could not add Powerlevel11k to $zshrc."; return 1; }

    if yesno "Powerlevel11k" "Powerlevel11k is installed. Run its configuration wizard now?\n\nIt needs a terminal using a Nerd Font (e.g. 'MesloLGS Nerd Font') to render correctly.\nIf you skip it, the built-in 'lean' theme is used. '$TARGET_USER' can run 'p11k configure' at any time."; then
        clear
        as_user p11k configure || true
    fi
}

# ============================================================================
# PHASE 5: Firewall
# ============================================================================

phase_firewall() {
    local choice
    choice=$(menu "Firewall" "Select a firewall:" "gufw" \
        "gufw" "UFW + GUFW graphical front-end (GTK)" \
        "ufw"  "UFW only — Uncomplicated Firewall (command line)" \
        "none" "Skip") || return 0
    [ "$choice" = "none" ] && { msg "Skipped" "No firewall installed."; return 0; }

    local pkgs=(ufw)
    [ "$choice" = "gufw" ] && pkgs+=(gufw)
    pac "${pkgs[@]}" || return 1

    run_logged "Configuring UFW" bash -c '
        ufw default deny incoming &&
        ufw default allow outgoing &&
        ufw --force enable &&
        systemctl enable --now ufw.service' \
        || { fail "UFW configuration failed. See $LOG_FILE."; return 1; }

    msg "Firewall" "UFW is active: incoming denied, outgoing allowed, enabled at boot.\n\nOpen ports as needed, e.g.:\n  ufw allow ssh\n  ufw status verbose"
}

# ============================================================================
# PHASE 6: Printing (CUPS)
# ============================================================================

phase_printing() {
    local detected=""
    if command -v lsusb &>/dev/null && lsusb 2>/dev/null | grep -qiE 'printer|canon|epson|brother|hewlett'; then
        detected="A USB printer was detected.\n\n"
    fi

    local sel
    sel=$(checklist "Printing" "${detected}Choose print packages (Space to toggle):" \
        "cups"                  "CUPS print server"                              on \
        "cups-pdf"              "Virtual PDF printer"                            off \
        "nss-mdns"              "Network printer discovery (avahi + mDNS)"       on \
        "system-config-printer" "Printer configuration GUI"                      off) || return 0

    local selected=() p
    while IFS= read -r p; do [ -n "$p" ] && selected+=("$p"); done <<< "$sel"
    [ ${#selected[@]} -gt 0 ] || { msg "Skipped" "No packages selected."; return 0; }

    has() { printf '%s\n' "${selected[@]}" | grep -qxF -- "$1"; }
    local pkgs=("${selected[@]}")
    has cups || pkgs+=(cups)     # everything else needs the print server
    has nss-mdns && pkgs+=(avahi)

    pac "${pkgs[@]}" || return 1

    run_logged "Enabling CUPS" systemctl enable --now cups.service \
        || { fail "Could not enable cups.service."; return 1; }

    if has nss-mdns; then
        run_logged "Enabling Avahi" systemctl enable --now avahi-daemon.service \
            || { fail "Could not enable avahi-daemon.service."; return 1; }
        if ! grep -q 'mdns_minimal' /etc/nsswitch.conf; then
            sed -i '/^hosts:/ s/resolve/mdns_minimal [NOTFOUND=return] resolve/' /etc/nsswitch.conf
            grep -q 'mdns_minimal' /etc/nsswitch.conf \
                || msg "nsswitch" "Could not add mdns_minimal to /etc/nsswitch.conf automatically.\nAdd 'mdns_minimal [NOTFOUND=return]' before 'resolve' on the hosts: line."
        fi
    fi

    msg "Printing" "CUPS is installed and running.\n\nAdd a printer via:\n  - system-config-printer, or\n  - http://localhost:631/"
}

# ============================================================================
# PHASE 7: Shell tweaks & paccache.timer
# ============================================================================

append_flavours() {
    # append_flavours FILE [OWNER] — idempotent
    local f="$1" owner="${2:-}"
    grep -qF "# === Arch Shell Flavours ===" "$f" 2>/dev/null && return 1
    [ -e "$f" ] || touch "$f"
    cat >> "$f" << 'FLAVOURS'

# === Arch Shell Flavours ===
alias ls='ls --color=auto'
alias diff='diff --color=auto'
alias grep='grep --color=auto'
alias ip='ip -color=auto'
export LESS='-R --use-color -Dd+r$Du+b$'
# === End Arch Shell Flavours ===
FLAVOURS
    [ -n "$owner" ] && chown "$owner:" "$f"
    return 0
}

phase_shell() {
    local sel
    sel=$(checklist "Shell Configuration" "Select features to enable (Space to toggle):" \
        "paccache"   "Enable paccache.timer (weekly pacman cache cleanup)"       on \
        "bashrc"     "Colour aliases in .bashrc (root and your user)"            on \
        "zshrc"      "Colour aliases in .zshrc (if zsh is set up)"               on) || return 0

    local selected=() p
    while IFS= read -r p; do [ -n "$p" ] && selected+=("$p"); done <<< "$sel"
    [ ${#selected[@]} -gt 0 ] || { msg "Skipped" "Nothing selected."; return 0; }
    has() { printf '%s\n' "${selected[@]}" | grep -qxF -- "$1"; }

    local done_list=""

    if has paccache; then
        pac pacman-contrib || return 1
        run_logged "Enabling paccache.timer" systemctl enable --now paccache.timer \
            || { fail "Could not enable paccache.timer."; return 1; }
        done_list+="  paccache.timer enabled\n"
    fi

    if has bashrc || has zshrc; then
        pick_user || return 1
    fi

    if has bashrc; then
        append_flavours /root/.bashrc && done_list+="  /root/.bashrc updated\n"
        append_flavours "$TARGET_HOME/.bashrc" "$TARGET_USER" && done_list+="  $TARGET_HOME/.bashrc updated\n"
    fi

    if has zshrc; then
        if [ -f "$TARGET_HOME/.zshrc" ]; then
            append_flavours "$TARGET_HOME/.zshrc" "$TARGET_USER" && done_list+="  $TARGET_HOME/.zshrc updated\n"
        else
            done_list+="  .zshrc skipped (run the zsh phase first)\n"
        fi
    fi

    msg "Shell Configuration" "${done_list:-  Nothing changed (already configured).\n}"
}

# ============================================================================
# PHASE 8: Auto-updater (Update-ArchLinux.sh)
# ============================================================================

phase_autoupdate() {
    local already=""
    [ -x "$UPDATER_BIN" ] && sed -n 2p "$UPDATER_BIN" | grep -qxF "$UPDATER_MARKER" \
        && already="\n\nNOTE: it is already installed; this will reinstall the latest version."

    yesno "Auto-Updater" "Install the Arch Linux updater?\n\nIt is downloaded from GitHub:\n  $UPDATER_URL\n\nand installs:\n  - the 'update-archlinux' command  ($UPDATER_BIN)\n  - a KDE menu entry                'Full System Update'\n\nIt updates official packages, AUR, Flatpak, Oh My Zsh, rustup, pipx, uv tools\nand Distrobox (whichever are installed) in one go, with optional extras\n(mirrors, containers, firmware, cache cleanup). Its menu remembers your choices.\nRun 'update-archlinux --help' as your normal user for the options.${already}" || return 0

    command -v curl &>/dev/null || pac curl || return 1
    pick_user || return 1   # the updater refuses to run as root: install as the user

    local dir
    dir=$(as_user mktemp -d /tmp/update-install.XXXXXX) || { fail "Could not create a temporary directory."; return 1; }

    grant_nopasswd || { rm -rf "$dir"; fail "Could not set up temporary sudo access."; return 1; }
    local rc=0
    run_logged "Installing the auto-updater" as_user bash -c '
        set -e
        echo "==> Downloading $2"
        curl -fsSL --connect-timeout 10 --max-time 60 "$2" -o "$1/Update-ArchLinux.sh"
        if ! sed -n 2p "$1/Update-ArchLinux.sh" | grep -qxF "$3"; then
            echo "FAILED: the download is not Update-ArchLinux.sh"; exit 1
        fi
        bash -n "$1/Update-ArchLinux.sh"
        echo "==> Installing"
        bash "$1/Update-ArchLinux.sh" --install' _ "$dir" "$UPDATER_URL" "$UPDATER_MARKER" || rc=$?
    revoke_nopasswd
    rm -rf "$dir"

    if [ "$rc" -ne 0 ] || [ ! -x "$UPDATER_BIN" ] || [ ! -f "$UPDATER_DESKTOP" ]; then
        fail "Installing the auto-updater failed. See $LOG_FILE."
        return 1
    fi
    msg "Auto-Updater" "Installed.\n\n  Command:    $UPDATER_BIN  (run 'update-archlinux' as your normal user)\n  KDE entry:  Full System Update  (Applications > System)\n\nUseful commands:\n  update-archlinux               menu (remembers your choices)\n  update-archlinux --full        every installed package source\n  update-archlinux --help        all options\n  update-archlinux --uninstall   remove it again"
}

# ============================================================================
# PHASE 9: Summary & reboot
# ============================================================================

phase_summary() {
    local s=""
    local sb setup
    sb=$(sbctl_field secure_boot); setup=$(sbctl_field setup_mode)
    s+="Secure Boot enabled:  $(flag_text "$sb")\n"
    s+="sbctl keys created:   $([ -f "$SBCTL_DIR/db/db.key" ] && echo Yes || echo No)\n"

    local dev
    dev=$(find_luks_dev)
    if [ -z "$dev" ]; then
        s+="LUKS:                 not in use\n"
    elif systemd-cryptenroll "$dev" 2>/dev/null | grep -qi tpm2; then
        s+="LUKS:                 $dev, TPM2 unlock enrolled\n"
    else
        s+="LUKS:                 $dev, passphrase only\n"
    fi

    s+="Plasma:               $(pacman -Q plasma-meta &>/dev/null && echo Installed || echo 'Not installed')"
    systemctl is-enabled sddm.service &>/dev/null && s+=" (SDDM enabled)"
    s+="\n"

    local aur="none"
    command -v paru &>/dev/null && aur=paru
    command -v yay &>/dev/null && aur=yay
    s+="AUR helper:           $aur\n"

    local zsh_state="not set up"
    if [ -d /home ] && ls -d /home/*/.oh-my-zsh &>/dev/null; then zsh_state="Oh My Zsh installed"; fi
    s+="zsh:                  $zsh_state\n"

    s+="Firewall (UFW):       $(systemctl is-enabled ufw.service 2>/dev/null || echo 'not installed')\n"
    s+="CUPS:                 $(systemctl is-enabled cups.service 2>/dev/null || echo 'not installed')\n"
    s+="paccache.timer:       $(systemctl is-enabled paccache.timer 2>/dev/null || echo 'not enabled')\n"
    s+="Auto-updater:         $([ -x "$UPDATER_BIN" ] && echo "installed ($UPDATER_BIN)" || echo 'not installed')\n"

    if yesno "Post-Install Summary" "$s\nPost-install is finished. Reboot now?\n(Choose No to return to the menu.)"; then
        touch "$DONE_FILE"
        sync
        systemctl reboot
        exit 0
    fi
    return 0
}

# ============================================================================
# Dispatch
# ============================================================================

run_phase() {
    case "$1" in
        1) phase_secureboot ;;
        2) phase_plasma ;;
        3) phase_aur_helper ;;
        4) phase_zsh ;;
        5) phase_firewall ;;
        6) phase_printing ;;
        7) phase_shell ;;
        8) phase_autoupdate ;;
        9) phase_summary ;;
        *) echo "Unknown phase: $1" >&2; return 1 ;;
    esac
}

run_all() {
    local i tag label
    for ((i = 0; i < ${#PHASES[@]}; i += 2)); do
        tag="${PHASES[i]}"; label="${PHASES[i+1]}"
        yesno "Phase $tag" "Run phase $tag: $label?\n\nChoose No to skip it." || continue
        run_phase "$tag"
    done
}

main_menu() {
    local default="1" choice
    case "$(sb_state)" in done|skipped) default="2" ;; esac
    while true; do
        choice=$(menu "Post-Install Configuration" "Select a phase to run, or run them all in order." "$default" \
            "${PHASES[@]}" "A" "Run all phases in order" "Q" "Quit") || break
        case "$choice" in
            Q) break ;;
            A) run_all ;;
            *) run_phase "$choice"; [ "$choice" -lt 9 ] && default=$((choice + 1)) ;;
        esac
    done
    clear
    echo "Post-install exited. Re-run anytime with: bash $0"
}

case "${1:-}" in
    --phase|-p)
        [ -n "${2:-}" ] || { usage >&2; exit 1; }
        run_phase "$2"; clear ;;
    --all|-a) run_all; clear ;;
    "")       sb_autorun; main_menu ;;
    *)        echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
esac

if [ "$(sb_state)" = "pending_verify" ]; then
    echo "Secure Boot is waiting for a reboot. To verify it and set up TPM2 afterwards,"
    echo "log in as root and run phase 1:  bash $SCRIPT_DEST --phase 1"
fi
exit 0

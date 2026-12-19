#!/usr/bin/bash
# HelperScripts:Update-ArchLinux
# Version: 1.1.1
# ============================================================================
# Update-ArchLinux.sh - sequential system updater for Arch Linux and CachyOS
# ============================================================================
# Updates official repo packages (pacman), AUR packages (paru or yay) and
# Flatpaks (system + user) one after another, with optional extras: mirror
# refresh, firmware (fwupd), orphan removal, package cache trim and enabling
# paccache.timer.
#
# Run with no arguments for a checkbox menu, or see --help for the switches.
# --install adds the 'update' command and a KDE menu entry, "Full System Update".
#
# Logs: /var/log/update/ (last 10 runs kept)
# Docs: docs/Linux/ArchLinux/Update-ArchLinux.md
#
# Lines 2 and 3 are checked by --self-update: keep the marker on line 2 as it
# is, and bump the version on line 3 whenever the script changes.
#
# NOTE: 'set -e' is intentionally NOT used. Each step checks its own result so
# one failed step doesn't stop the ones after it.

set -uo pipefail

# ── Configuration ────────────────────────────────────────────────────────────
MARKER="# HelperScripts:Update-ArchLinux"
SCRIPT_URL="https://raw.githubusercontent.com/PaulTizzone/HelperScripts/main/Linux/ArchLinux/Update-ArchLinux.sh"
INSTALL_PATH="/usr/local/bin/update"
DESKTOP_FILE="/usr/share/applications/full-system-update.desktop"
LOG_DIR="/var/log/update"
LOG_KEEP=10
REFLECTOR_CONF="/etc/xdg/reflector/reflector.conf"
MIRRORLIST="/etc/pacman.d/mirrorlist"
CONFIG_FILE="/etc/update-archlinux.conf"   # saved Always/Never answers

SELF=$(readlink -f "${BASH_SOURCE[0]:-}" 2>/dev/null || true)
VERSION=$(sed -n '3s/^# Version: *//p' "$SELF" 2>/dev/null)
VERSION=${VERSION:-unknown}

# ── State ────────────────────────────────────────────────────────────────────
# Sources and extras: "" = not chosen, 1 = yes, 0 = no
DO_SYSTEM="" DO_AUR="" DO_FLATPAK=""
DO_MIRRORS="" DO_FIRMWARE="" DO_ORPHANS="" DO_CACHE="" DO_TIMER="" DO_SELFUPDATE=""
AUR_PREF="" AUR_HELPER=""
NOCONFIRM=0 PAUSE=0 ACTION=update
DECIDED=${UPDATE_DECIDED:-0}            # 1 = menu already decided every extra
OFFER_MIRRORS=0 OFFER_FIRMWARE=0 OFFER_PKG=0
LOG_FILE="" KEEPALIVE_PID=""
PENDING_LOG=() ORIG_ARGS=()
RESULT_NAMES=() RESULT_STATES=() RESULT_DETAILS=() REBOOT_PKGS=()
declare -A CONF=()                      # saved answers: key -> always|never
# Extras that can be saved: config key and the question used by --reconfigure
EXTRA_KEYS=(mirrors firmware orphans cache timer)
EXTRA_QUESTIONS=(
    "Refresh the mirror list first?"
    "Check for firmware updates (fwupd)?"
    "Check for and remove orphaned packages?"
    "Trim the package cache (keep the last 2 versions)?"
    "Enable paccache.timer if it's disabled?"
)

if [[ -t 1 ]]; then
    C_0=$'\e[0m' C_B=$'\e[1m' C_D=$'\e[2m' C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_C=$'\e[36m'
else
    C_0="" C_B="" C_D="" C_R="" C_G="" C_Y="" C_C=""
fi

# ── Output and logging ───────────────────────────────────────────────────────
log() {     # log LEVEL message - write a timestamped line to the log file
    local line
    line="$(date '+%F %T') [$1] ${*:2}"
    if [[ -n $LOG_FILE ]]; then
        printf '%s\n' "$line" >>"$LOG_FILE"
    else
        PENDING_LOG+=("$line")          # held until the log file exists
    fi
}
header() { printf '\n%s==>%s %s%s%s\n' "$C_C" "$C_0" "$C_B" "$*" "$C_0"; log STEP "$*"; }
info()   { printf '  %s\n' "$*"; log INFO "$*"; }
ok()     { printf '  %s✔%s %s\n' "$C_G" "$C_0" "$*"; log OK "$*"; }
warn()   { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; log WARN "$*"; }
skip()   { printf '  %s↷%s %s\n' "$C_Y" "$C_0" "$*" >&2; log SKIP "$*"; }
err()    { printf '  %s✘%s %s\n' "$C_R" "$C_0" "$*" >&2; log ERROR "$*"; }
die()    { err "$*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }
on()   { [[ ${!1:-} == 1 ]]; }

result() {  # result NAME OK|NONE|SKIP|FAIL detail - one line in the summary
    RESULT_NAMES+=("$1") RESULT_STATES+=("$2") RESULT_DETAILS+=("$3")
    log RESULT "$1: $2 - $3"
}

run() {     # run a command; stderr (errors, warnings, prompts) is also logged
    local cmd rc
    printf -v cmd '%q ' "$@"
    log CMD "${cmd% }"
    # stdout goes straight to the terminal; stderr is copied to the log by tee
    { "$@" 2>&1 1>&3 3>&- | tee -a "${LOG_FILE:-/dev/null}" >&2 3>&-; rc=${PIPESTATUS[0]}; } 3>&1
    return "$rc"
}

init_log() {
    if [[ -n ${UPDATE_LOG_FILE:-} && -w ${UPDATE_LOG_FILE} ]]; then
        LOG_FILE=$UPDATE_LOG_FILE        # restarted after a self-update
    else
        local file
        file="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S)-$$.log"
        if sudo install -d -m 755 "$LOG_DIR" &&
           sudo install -m 644 -o "$(id -u)" -g "$(id -g)" /dev/null "$file"; then
            LOG_FILE=$file
            local logs=("$LOG_DIR"/update-*.log)
            local n=${#logs[@]}
            (( n > LOG_KEEP )) && sudo rm -f -- "${logs[@]:0:n-LOG_KEEP}"
        else
            warn "Couldn't create a log file in $LOG_DIR - carrying on without a log."
            return 0
        fi
    fi
    [[ ${#PENDING_LOG[@]} -gt 0 ]] && printf '%s\n' "${PENDING_LOG[@]}" >>"$LOG_FILE"
    PENDING_LOG=()
}

# ── Saved answers (/etc/update-archlinux.conf) ───────────────────────────────
# The file is read as plain "key=always|never" lines and is never executed.
load_config() {
    CONF=()
    [[ -r $CONFIG_FILE ]] || return 0
    local k v
    while IFS='=' read -r k v; do
        [[ $k =~ ^[a-z-]+$ && ( $v == always || $v == never ) ]] && CONF[$k]=$v
    done <"$CONFIG_FILE"
    return 0
}

write_config() {    # write CONF to the config file (removes the file if CONF is empty)
    if (( ${#CONF[@]} == 0 )); then
        sudo rm -f -- "$CONFIG_FILE"
        return
    fi
    local tmp k
    tmp=$(mktemp) || return 1
    {
        printf '# Saved answers for Update-ArchLinux (always|never).\n'
        printf '# Change them with: update --reconfigure   Clear them with: update --reset-config\n'
        for k in $(printf '%s\n' "${!CONF[@]}" | sort); do printf '%s=%s\n' "$k" "${CONF[$k]}"; done
    } >"$tmp"
    sudo install -m 644 -o root -g root "$tmp" "$CONFIG_FILE"
    local rc=$?
    rm -f "$tmp"
    return "$rc"
}

save_choice() {     # save_choice KEY always|never|"" - "" forgets the saved answer
    if [[ -n $2 ]]; then CONF[$1]=$2; else unset "CONF[$1]"; fi
    write_config || warn "Couldn't write $CONFIG_FILE - the answer applies to this run only."
}

ask_choice() {      # ask_choice "question" - sets CHOICE to yes|no|always|never (Enter = no)
    local answer
    while true; do
        read -rp "$(printf '%s?%s %s [y]es / [N]o / [a]lways / ne[v]er: ' "$C_C" "$C_0" "$1")" answer || answer=n
        case ${answer,,} in
            y|yes)       CHOICE=yes ;;
            ''|n|no)     CHOICE=no ;;
            a|always)    CHOICE=always ;;
            v|never)     CHOICE=never ;;
            *) printf '  Please answer y, n, a (always) or v (never).\n' >&2; continue ;;
        esac
        return 0
    done
}

decide() {  # decide VAR KEY "question" - ask about an extra that wasn't chosen by switch or menu
    local var=$1 key=$2 question=$3 saved=${CONF[$2]:-}
    [[ -n ${!var} ]] && return 0
    if [[ $saved == always || $saved == never ]]; then
        if [[ $saved == always ]]; then printf -v "$var" 1; else printf -v "$var" 0; fi
        log INFO "Saved answer ($key=$saved): $question"
        return 0
    fi
    if (( NOCONFIRM || DECIDED )); then
        printf -v "$var" 0
        log INFO "Not requested: $question"
        return 0
    fi
    ask_choice "$question"
    case $CHOICE in
        yes|always) printf -v "$var" 1 ;;
        *)          printf -v "$var" 0 ;;
    esac
    [[ $CHOICE == always || $CHOICE == never ]] && save_choice "$key" "$CHOICE"
    log INFO "Asked: $question -> $CHOICE"
}

do_reconfigure() {
    header "Reconfigure saved answers"
    [[ -t 0 ]] || die "--reconfigure needs a terminal."
    info "Answer each question again. Yes/No means 'ask me each time'."
    local i key
    for i in "${!EXTRA_KEYS[@]}"; do
        key=${EXTRA_KEYS[i]}
        printf '  %sSaved: %s%s\n' "$C_D" "${CONF[$key]:-ask each time}" "$C_0"
        ask_choice "${EXTRA_QUESTIONS[i]}"
        case $CHOICE in
            always|never) CONF[$key]=$CHOICE ;;
            *)            unset "CONF[$key]" ;;
        esac
    done
    if write_config; then
        ok "Saved to $CONFIG_FILE."
        result "Reconfigure" OK "${#CONF[@]} saved answer(s)"
    else
        result "Reconfigure" FAIL "couldn't write $CONFIG_FILE"
    fi
}

do_reset_config() {
    header "Reset saved answers"
    sudo rm -f -- "$CONFIG_FILE" || die "Couldn't remove $CONFIG_FILE."
    CONF=()
    ok "Removed $CONFIG_FILE - you'll be asked about extras again."
    result "Reset config" OK "removed"
}

# ── Help ─────────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Update-ArchLinux $VERSION - sequential updater for Arch Linux and CachyOS

Usage: update [SOURCES] [EXTRAS] [OPTIONS]
       (or ./Update-ArchLinux.sh with the same switches before installing)

With no switches, a checkbox menu opens.

Sources:
  -f, --full          System, AUR and Flatpak (no extras)
  --system            Official repo packages (pacman -Syu, keyring first)
  --aur               AUR packages with paru or yay (asks if both are installed)
  --aur:paru          AUR packages with paru (ignored if paru isn't installed)
  --aur:yay           AUR packages with yay  (ignored if yay isn't installed)
  --flatpak           System and user Flatpaks, then remove unused runtimes

Extras (off unless switched on; without -y you're asked about them):
  (answer y/N/a/v: yes, no, always, never - always/never are saved to $CONFIG_FILE)
  --mirrors           Refresh the mirror list first (works on its own too)
  --firmware          Firmware updates with fwupdmgr
  --orphans           List and remove orphaned packages
  --clean-cache       Trim the package cache (paccache -rk2)
  --paccache-timer    Enable paccache.timer if it's disabled
  --self-update       Update the installed 'update' command from GitHub first

Options:
  -y, --y, --noconfirm  No prompts; extras run only if switched on or saved as "always"
  --pause             Wait for Enter before closing (used by the KDE entry)
  --reconfigure       Re-answer the extras questions and update the saved answers
  --reset-config      Delete the saved answers ($CONFIG_FILE)
  --install           Install as $INSTALL_PATH plus a KDE menu entry
  --uninstall         Remove the command and the KDE menu entry
  -h, --help          Show this help
  --version           Show the version

Examples:
  update                        open the menu
  update --full                 everything, with prompts
  update --full -y              everything, hands-free, no extras
  update --system --aur:paru    repo + AUR via paru
  update --mirrors              just refresh the mirror list

Logs: $LOG_DIR/ (last $LOG_KEEP runs)
EOF
}

parse_args() {
    local arg
    for arg in "$@"; do
        case $arg in
            -f|--full)          DO_SYSTEM=1; DO_AUR=1; DO_FLATPAK=1 ;;
            --system)           DO_SYSTEM=1 ;;
            --aur)              DO_AUR=1 ;;
            --aur:*)            DO_AUR=1; AUR_PREF=${arg#--aur:} ;;
            --flatpak)          DO_FLATPAK=1 ;;
            --mirrors)          DO_MIRRORS=1 ;;
            --firmware)         DO_FIRMWARE=1 ;;
            --orphans)          DO_ORPHANS=1 ;;
            --clean-cache)      DO_CACHE=1 ;;
            --paccache-timer)   DO_TIMER=1 ;;
            --self-update)      DO_SELFUPDATE=1 ;;
            -y|--y|--noconfirm) NOCONFIRM=1 ;;
            --pause)            PAUSE=1 ;;
            --reconfigure)      ACTION=reconfigure ;;
            --reset-config)     ACTION=reset-config ;;
            --install)          ACTION=install ;;
            --uninstall)        ACTION=uninstall ;;
            -h|--help)          usage; exit 0 ;;
            --version)          printf 'Update-ArchLinux %s\n' "$VERSION"; exit 0 ;;
            *) printf "Unknown option: %s\nRun 'update --help' for the list of switches.\n" "$arg" >&2
               exit 1 ;;
        esac
    done
}

anything_selected() {
    local v
    for v in DO_SYSTEM DO_AUR DO_FLATPAK DO_MIRRORS DO_FIRMWARE DO_ORPHANS DO_CACHE DO_TIMER DO_SELFUPDATE; do
        on "$v" && return 0
    done
    return 1
}

# ── Checkbox menu ────────────────────────────────────────────────────────────
aur_label() {
    if have paru && have yay; then echo "paru + yay - you'll be asked which"
    elif have paru; then echo "paru"
    elif have yay; then echo "yay"
    else echo "no paru or yay installed"
    fi
}

menu() {
    [[ -t 0 ]] || die "No switches given and no terminal for the menu. See --help."
    local keys=(full system aur flatpak mirrors firmware orphans cache timer)
    local labels=(
        "Full update (all sources below)"
        "System packages (pacman)"
        "AUR packages ($(aur_label))"
        "Flatpak packages (system + user)$(have flatpak || echo ' - not installed')"
        "Refresh mirrors first"
        "Firmware updates (fwupd)$(have fwupdmgr || echo ' - not installed')"
        "Remove orphaned packages"
        "Trim package cache (keep last 2 versions)$(have paccache || echo ' - pacman-contrib not installed')"
        "Enable paccache.timer$(have paccache || echo ' - pacman-contrib not installed')"
    )
    local sel=(1 1 1 1 0 0 0 0 0)
    if [[ $SELF == "$INSTALL_PATH" ]]; then
        keys+=(selfupdate); labels+=("Self-update this script from GitHub"); sel+=(0)
    fi
    local n=${#keys[@]} cur=0 i key rest v

    printf '\e[?25l'                    # hide cursor
    while true; do
        printf '\e[H\e[2J'
        printf '%sArch System Update%s  %sv%s%s\n' "$C_B" "$C_0" "$C_D" "$VERSION" "$C_0"
        printf '%s↑/↓ move   Space toggle   Enter run   q quit%s\n\n' "$C_D" "$C_0"
        for i in "${!keys[@]}"; do
            (( i == 4 )) && printf '\n  %sExtras%s\n' "$C_D" "$C_0"
            local ptr="  " box="[ ]"
            (( i == cur )) && ptr="${C_C}>${C_0} "
            (( sel[i] )) && box="[${C_G}x${C_0}]"
            printf '%s%s %s\n' "$ptr" "$box" "${labels[i]}"
        done

        IFS= read -rsn1 key
        if [[ $key == $'\e' ]]; then
            rest=""
            IFS= read -rsn2 -t 0.05 rest
            key+=$rest
        fi
        case $key in
            $'\e[A'|k) cur=$(( (cur - 1 + n) % n )) ;;
            $'\e[B'|j) cur=$(( (cur + 1) % n )) ;;
            ' ')
                if (( cur == 0 )); then
                    v=$(( ! sel[0] )); sel[0]=$v; sel[1]=$v; sel[2]=$v; sel[3]=$v
                else
                    sel[cur]=$(( ! sel[cur] ))
                    if (( sel[1] && sel[2] && sel[3] )); then sel[0]=1; else sel[0]=0; fi
                fi ;;
            '') break ;;
            q|Q|$'\e') printf '\e[?25h\n'; exit 0 ;;
        esac
    done
    printf '\e[?25h\n'

    # shellcheck disable=SC2034  # DO_* are read indirectly through on()
    for i in "${!keys[@]}"; do
        case ${keys[i]} in
            system)     DO_SYSTEM=${sel[i]} ;;
            aur)        DO_AUR=${sel[i]} ;;
            flatpak)    DO_FLATPAK=${sel[i]} ;;
            mirrors)    DO_MIRRORS=${sel[i]} ;;
            firmware)   DO_FIRMWARE=${sel[i]} ;;
            orphans)    DO_ORPHANS=${sel[i]} ;;
            cache)      DO_CACHE=${sel[i]} ;;
            timer)      DO_TIMER=${sel[i]} ;;
            selfupdate) DO_SELFUPDATE=${sel[i]} ;;
        esac
    done
    DO_SELFUPDATE=${DO_SELFUPDATE:-0}
    DECIDED=1
    anything_selected || { printf 'Nothing selected.\n'; exit 0; }
}

# ── sudo, cleanup ────────────────────────────────────────────────────────────
start_sudo() {
    if ! sudo -n true 2>/dev/null; then
        printf '%sAdministrator access is needed for system updates.%s\n' "$C_D" "$C_0"
    fi
    sudo -v || die "sudo authentication failed."
    # Keep the sudo timestamp fresh so long AUR builds don't ask again
    ( while kill -0 "$$" 2>/dev/null; do sudo -n -v; sleep 50; done ) >/dev/null 2>&1 &
    KEEPALIVE_PID=$!
}

stop_sudo() {
    [[ -n $KEEPALIVE_PID ]] || return 0
    pkill -P "$KEEPALIVE_PID" 2>/dev/null   # its sleep
    kill "$KEEPALIVE_PID" 2>/dev/null
    KEEPALIVE_PID=""
}

cleanup() {
    local rc=$?
    [[ -t 1 ]] && printf '\e[?25h'
    stop_sudo
    if (( PAUSE )); then
        printf '\n'
        read -rp "Press Enter to close..." _ || true
    fi
    exit "$rc"
}

# ── Package change tracking ──────────────────────────────────────────────────
pkg_changes() {     # pkg_changes "$before" "$after" -> "name old -> new" lines
    LC_ALL=C join -a1 -a2 -e '(none)' -o '0,1.2,2.2' \
        <(LC_ALL=C sort <<<"$1") <(LC_ALL=C sort <<<"$2") |
        awk 'NF == 3 && $2 != $3 { print $1 " " $2 " -> " $3 }'
}

record_pkg_result() {   # record_pkg_result NAME "$before" "$after" RC
    local name=$1 rc=$4 changes n=0 line pkg
    changes=$(pkg_changes "$2" "$3")
    if [[ -n $changes ]]; then
        n=$(wc -l <<<"$changes")
        while IFS= read -r line; do
            log PKG "$line"
            pkg=${line%% *}
            case $pkg in
                linux-api-headers|*-headers|*-docs) ;;
                linux|linux-*|systemd|glibc|mesa|nvidia*|amd-ucode|intel-ucode) REBOOT_PKGS+=("$pkg") ;;
            esac
        done <<<"$changes"
    fi
    if (( rc != 0 )); then
        result "$name" FAIL "failed or cancelled (exit $rc), $n package(s) changed"
    elif (( n > 0 )); then
        result "$name" OK "$n package(s) changed"
    else
        result "$name" NONE "nothing to do"
    fi
}

# ── Steps ────────────────────────────────────────────────────────────────────
step_selfupdate() {
    on DO_SELFUPDATE || return 0
    header "Self-update"
    if [[ $SELF != "$INSTALL_PATH" ]]; then
        skip "Self-update only applies to the installed command ($INSTALL_PATH) - skipped."
        result "Self-update" SKIP "not running the installed copy"
        return 0
    fi
    local tmp new_ver
    tmp=$(mktemp)
    info "Checking $SCRIPT_URL"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 -o "$tmp" "$SCRIPT_URL"; then
        warn "Download failed - keeping v$VERSION."
        result "Self-update" FAIL "download failed"
        rm -f "$tmp"; return 0
    fi
    new_ver=$(sed -n '3s/^# Version: *//p' "$tmp")
    if [[ $(sed -n 2p "$tmp") != "$MARKER" || -z $new_ver ]] || ! bash -n "$tmp" 2>/dev/null; then
        warn "Downloaded file failed validation (marker, version or syntax) - keeping v$VERSION."
        result "Self-update" FAIL "validation failed"
        rm -f "$tmp"; return 0
    fi
    if cmp -s "$tmp" "$SELF"; then
        ok "Already up to date (v$VERSION)."
        result "Self-update" NONE "already up to date (v$VERSION)"
        rm -f "$tmp"; return 0
    fi
    if ! sudo install -m 755 "$tmp" "$INSTALL_PATH"; then
        warn "Couldn't replace $INSTALL_PATH - keeping v$VERSION."
        result "Self-update" FAIL "install failed"
        rm -f "$tmp"; return 0
    fi
    rm -f "$tmp"
    ok "Updated v$VERSION -> v$new_ver. Restarting..."

    # Restart as the new version with the same choices, minus --self-update
    local args=()
    on DO_SYSTEM && args+=(--system)
    on DO_AUR && args+=("--aur${AUR_PREF:+:$AUR_PREF}")
    on DO_FLATPAK && args+=(--flatpak)
    on DO_MIRRORS && args+=(--mirrors)
    on DO_FIRMWARE && args+=(--firmware)
    on DO_ORPHANS && args+=(--orphans)
    on DO_CACHE && args+=(--clean-cache)
    on DO_TIMER && args+=(--paccache-timer)
    (( NOCONFIRM )) && args+=(-y)
    (( PAUSE )) && args+=(--pause)
    stop_sudo
    UPDATE_LOG_FILE=$LOG_FILE UPDATE_DECIDED=$DECIDED UPDATE_OLD_VERSION=$VERSION \
        exec "$INSTALL_PATH" "${args[@]}"
}

step_mirrors() {
    if (( OFFER_MIRRORS )) && [[ -z $DO_MIRRORS ]] && ! have cachyos-rate-mirrors && ! have reflector; then
        log SKIP "reflector not installed - mirror refresh not offered"
        return 0
    fi
    (( OFFER_MIRRORS )) && decide DO_MIRRORS mirrors "Refresh the mirror list first?"
    on DO_MIRRORS || return 0
    header "Mirror refresh"
    local rc
    if have cachyos-rate-mirrors; then
        run sudo cachyos-rate-mirrors; rc=$?
    elif have reflector; then
        sudo cp -f "$MIRRORLIST" "$MIRRORLIST.bak" 2>/dev/null && info "Backed up the current list to $MIRRORLIST.bak"
        if [[ -f $REFLECTOR_CONF ]]; then
            info "Using $REFLECTOR_CONF"
            run sudo reflector "@$REFLECTOR_CONF"; rc=$?
        else
            info "No reflector.conf - using the 20 most recent HTTPS mirrors, sorted by speed"
            run sudo reflector --latest 20 --protocol https --sort rate --save "$MIRRORLIST"; rc=$?
        fi
    else
        skip "reflector isn't installed - mirror refresh skipped."
        result "Mirrors" SKIP "reflector not installed"
        return 0
    fi
    if (( rc == 0 )); then ok "Mirror list refreshed."; result "Mirrors" OK "refreshed"
    else err "Mirror refresh failed (exit $rc)."; result "Mirrors" FAIL "exit $rc"; fi
}

step_system() {
    on DO_SYSTEM || return 0
    header "System packages (pacman)"
    local before after rc keyrings=(archlinux-keyring) nc=()
    (( NOCONFIRM )) && nc=(--noconfirm)
    pacman -Qq cachyos-keyring >/dev/null 2>&1 && keyrings+=(cachyos-keyring)
    before=$(pacman -Q)

    info "Refreshing keyring(s): ${keyrings[*]}"
    if ! run sudo pacman -Sy --needed --noconfirm "${keyrings[@]}"; then
        err "Keyring refresh failed - skipping the system upgrade."
        result "System packages" FAIL "keyring refresh failed"
        return 0
    fi
    run sudo pacman -Syu "${nc[@]}"; rc=$?
    after=$(pacman -Q)
    record_pkg_result "System packages" "$before" "$after" "$rc"
}

pick_aur_helper() {
    AUR_HELPER=""
    local found=() h answer
    for h in paru yay; do have "$h" && found+=("$h"); done
    if [[ -n $AUR_PREF ]]; then
        if [[ " ${found[*]} " == *" $AUR_PREF "* ]]; then AUR_HELPER=$AUR_PREF; return 0; fi
        warn "--aur:$AUR_PREF was requested, but $AUR_PREF isn't installed - ignoring it."
    fi
    case ${#found[@]} in
        0) return 0 ;;
        1) AUR_HELPER=${found[0]} ;;
        *)
            warn "Both paru and yay are installed."
            if (( NOCONFIRM )); then
                AUR_HELPER=paru
                warn "-y given, so using paru (use --aur:yay to pick yay)."
                return 0
            fi
            while [[ -z $AUR_HELPER ]]; do
                read -rp "$(printf '%s?%s Which one should be used? [p]aru / [y]ay: ' "$C_C" "$C_0")" answer
                case ${answer,,} in
                    p|paru) AUR_HELPER=paru ;;
                    y|yay)  AUR_HELPER=yay ;;
                esac
            done
            log INFO "Chose $AUR_HELPER" ;;
    esac
}

step_aur() {
    on DO_AUR || return 0
    header "AUR packages"
    pick_aur_helper
    if [[ -z $AUR_HELPER ]]; then
        skip "No AUR helper (paru or yay) is installed - skipped."
        result "AUR packages" SKIP "no paru or yay installed"
        return 0
    fi
    local before after rc args=(-Sua)
    if (( NOCONFIRM )); then
        args+=(--noconfirm)
        if [[ $AUR_HELPER == paru ]]; then args+=(--skipreview)
        else args+=(--answerclean None --answerdiff None --answeredit None); fi
    fi
    info "Using $AUR_HELPER"
    before=$(pacman -Q)
    run "$AUR_HELPER" "${args[@]}"; rc=$?
    after=$(pacman -Q)
    record_pkg_result "AUR packages ($AUR_HELPER)" "$before" "$after" "$rc"
}

step_flatpak() {
    on DO_FLATPAK || return 0
    header "Flatpak packages"
    if ! have flatpak; then
        skip "Flatpak isn't installed - skipped."
        result "Flatpak" SKIP "flatpak not installed"
        return 0
    fi
    local before after rc=0 n yes=()
    (( NOCONFIRM )) && yes=(-y)
    before=$(flatpak list --columns=installation,ref,active 2>/dev/null)

    info "System installation"
    run sudo flatpak update --system "${yes[@]}" || rc=1
    run sudo flatpak uninstall --system --unused "${yes[@]}" || rc=1
    info "User installation"
    run flatpak update --user "${yes[@]}" || rc=1
    run flatpak uninstall --user --unused "${yes[@]}" || rc=1

    after=$(flatpak list --columns=installation,ref,active 2>/dev/null)
    n=$(comm -13 <(LC_ALL=C sort <<<"$before") <(LC_ALL=C sort <<<"$after") | grep -c . || true)
    if (( rc != 0 )); then result "Flatpak" FAIL "a flatpak command failed or was cancelled"
    elif (( n > 0 )); then result "Flatpak" OK "$n app(s)/runtime(s) updated"
    else result "Flatpak" NONE "nothing to do"; fi
}

step_firmware() {
    if ! have fwupdmgr; then
        if on DO_FIRMWARE; then
            header "Firmware (fwupd)"
            skip "Firmware updates were requested, but fwupdmgr isn't installed - skipped."
            result "Firmware" SKIP "fwupd not installed"
        elif (( OFFER_FIRMWARE )); then
            log SKIP "fwupdmgr not installed - firmware updates not offered"
        fi
        return 0
    fi
    (( OFFER_FIRMWARE )) && decide DO_FIRMWARE firmware "Check for firmware updates (fwupd)?"
    on DO_FIRMWARE || return 0
    header "Firmware (fwupd)"
    local rc args=(--no-reboot-check)
    (( NOCONFIRM )) && args+=(-y)
    if ! run sudo fwupdmgr refresh --force; then
        result "Firmware" FAIL "metadata refresh failed"
        return 0
    fi
    run sudo fwupdmgr update "${args[@]}"; rc=$?
    case $rc in
        0) result "Firmware" OK "completed - reboot if firmware was applied" ;;
        2) result "Firmware" NONE "no firmware updates" ;;
        *) result "Firmware" FAIL "exit $rc" ;;
    esac
}

step_orphans() {
    (( OFFER_PKG )) && decide DO_ORPHANS orphans "Check for and remove orphaned packages?"
    on DO_ORPHANS || return 0
    header "Orphaned packages"
    local orphans=() nc=()
    (( NOCONFIRM )) && nc=(--noconfirm)
    mapfile -t orphans < <(pacman -Qdtq 2>/dev/null)
    if (( ${#orphans[@]} == 0 )); then
        ok "No orphaned packages."
        result "Orphans" NONE "none found"
        return 0
    fi
    info "Found ${#orphans[@]} orphaned package(s):"
    printf '    %s\n' "${orphans[@]}"
    log INFO "Orphans: ${orphans[*]}"
    if run sudo pacman -Rns "${nc[@]}" "${orphans[@]}"; then
        result "Orphans" OK "${#orphans[@]} removed"
    else
        result "Orphans" FAIL "removal failed or cancelled"
    fi
}

step_cache() {
    if ! have paccache; then
        if on DO_CACHE; then
            header "Package cache"
            skip "Cache trim was requested, but pacman-contrib (paccache) isn't installed - skipped."
            result "Package cache" SKIP "pacman-contrib not installed"
        elif (( OFFER_PKG )); then
            log SKIP "pacman-contrib not installed - cache trim not offered"
        fi
        return 0
    fi
    (( OFFER_PKG )) && decide DO_CACHE cache "Trim the package cache (keep the last 2 versions)?"
    on DO_CACHE || return 0
    header "Package cache"
    if run sudo paccache -rk2; then result "Package cache" OK "trimmed to the last 2 versions"
    else result "Package cache" FAIL "paccache failed"; fi
}

step_timer() {
    if ! have paccache; then
        if on DO_TIMER; then
            header "paccache.timer"
            skip "paccache.timer was requested, but pacman-contrib isn't installed - skipped."
            result "paccache.timer" SKIP "pacman-contrib not installed"
        elif (( OFFER_PKG )); then
            log SKIP "pacman-contrib not installed - paccache.timer not offered"
        fi
        return 0
    fi
    if systemctl is-enabled --quiet paccache.timer 2>/dev/null; then
        if on DO_TIMER; then
            header "paccache.timer"
            ok "Already enabled."
            result "paccache.timer" NONE "already enabled"
        else
            log INFO "paccache.timer already enabled"
        fi
        return 0
    fi
    (( OFFER_PKG )) && decide DO_TIMER timer "paccache.timer is disabled. Enable it (weekly automatic cache trim)?"
    on DO_TIMER || return 0
    header "paccache.timer"
    if run sudo systemctl enable --now paccache.timer; then
        ok "Enabled."
        result "paccache.timer" OK "enabled"
    else
        result "paccache.timer" FAIL "couldn't enable it"
    fi
}

summary() {
    header "Summary"
    local i icon failed=0
    if (( ${#RESULT_NAMES[@]} == 0 )); then info "Nothing was run."; fi
    for i in "${!RESULT_NAMES[@]}"; do
        case ${RESULT_STATES[i]} in
            OK)   icon="${C_G}✔${C_0}" ;;
            NONE) icon="${C_D}–${C_0}" ;;
            SKIP) icon="${C_Y}↷${C_0}" ;;
            *)    icon="${C_R}✘${C_0}"; failed=1 ;;
        esac
        printf '  %s %-28s %s\n' "$icon" "${RESULT_NAMES[i]}" "${RESULT_DETAILS[i]}"
    done
    if (( ${#REBOOT_PKGS[@]} > 0 )); then
        local unique
        unique=$(printf '%s\n' "${REBOOT_PKGS[@]}" | sort -u | paste -sd ' ')
        printf '\n  %s%sReboot recommended%s - updated: %s\n' "$C_B" "$C_Y" "$C_0" "$unique"
        log INFO "Reboot recommended: $unique"
    fi
    [[ -n $LOG_FILE ]] && printf '\n  %sLog: %s%s\n' "$C_D" "$LOG_FILE" "$C_0"
    log INFO "Finished$( (( failed )) && echo ' with failures')"
    return "$failed"
}

# ── Install / uninstall ──────────────────────────────────────────────────────
write_desktop_entry() {
    printf '%s\n' \
        "[Desktop Entry]" \
        "Type=Application" \
        "Name=Full System Update" \
        "GenericName=System Update" \
        "Comment=Update system, AUR and Flatpak packages in a terminal" \
        "Exec=$INSTALL_PATH --full --pause" \
        "Icon=system-software-update" \
        "Terminal=true" \
        "Categories=System;" \
        "Keywords=update;upgrade;pacman;aur;flatpak;" |
        sudo tee "$DESKTOP_FILE" >/dev/null &&
        sudo chmod 644 "$DESKTOP_FILE"
}

do_install() {
    header "Install"
    [[ -f $SELF ]] || die "Run --install from the downloaded script file, not from a pipe."
    if [[ $SELF != "$INSTALL_PATH" ]]; then
        sudo install -Dm755 "$SELF" "$INSTALL_PATH" || die "Couldn't copy the script to $INSTALL_PATH."
    fi
    ok "Command installed: $INSTALL_PATH (run 'update --help')"
    write_desktop_entry || die "Couldn't write $DESKTOP_FILE."
    have update-desktop-database && sudo update-desktop-database -q /usr/share/applications 2>/dev/null
    ok "KDE menu entry installed: Full System Update ($DESKTOP_FILE)"
    result "Install" OK "v$VERSION installed"
}

do_uninstall() {
    header "Uninstall"
    sudo rm -f "$INSTALL_PATH" "$DESKTOP_FILE" || die "Couldn't remove the installed files."
    have update-desktop-database && sudo update-desktop-database -q /usr/share/applications 2>/dev/null
    ok "Removed $INSTALL_PATH and $DESKTOP_FILE."
    info "Logs in $LOG_DIR were kept."
    result "Uninstall" OK "removed"
}

# ── Main ─────────────────────────────────────────────────────────────────────
main() {
    ORIG_ARGS=("$@")
    if [[ $EUID -eq 0 ]]; then
        printf 'Run this as your normal user, not root - it uses sudo when needed\n(AUR helpers refuse to run as root).\n' >&2
        exit 1
    fi
    parse_args "$@"
    trap cleanup EXIT
    trap 'printf "\n"; warn "Interrupted."; exit 130' INT TERM

    if [[ $ACTION == update ]] && ! anything_selected && [[ -z ${UPDATE_OLD_VERSION:-} ]]; then
        menu
    fi

    start_sudo
    init_log
    load_config
    log INFO "Update-ArchLinux v$VERSION run by $(id -un) on $(uname -n): ${ORIG_ARGS[*]:-(menu)}"

    case $ACTION in
        install)   do_install;   summary; exit ;;
        uninstall) do_uninstall; summary; exit ;;
        reconfigure)  do_reconfigure;  summary; exit ;;
        reset-config) do_reset_config; summary; exit ;;
    esac

    if [[ -n ${UPDATE_OLD_VERSION:-} ]]; then
        log INFO "Restarted after self-update (v$UPDATE_OLD_VERSION -> v$VERSION)"
        result "Self-update" OK "v$UPDATE_OLD_VERSION -> v$VERSION"
        [[ -f $DESKTOP_FILE ]] && write_desktop_entry
        DO_SELFUPDATE=0
    fi

    # Which unchosen extras are worth offering for this run
    on DO_SYSTEM && OFFER_MIRRORS=1
    { on DO_SYSTEM || on DO_AUR || on DO_FLATPAK; } && OFFER_FIRMWARE=1
    { on DO_SYSTEM || on DO_AUR; } && OFFER_PKG=1

    step_selfupdate
    step_mirrors
    step_system
    step_aur
    step_flatpak
    step_firmware
    step_orphans
    step_cache
    step_timer
    summary
}

main "$@"

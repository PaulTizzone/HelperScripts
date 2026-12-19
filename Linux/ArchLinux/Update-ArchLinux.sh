#!/usr/bin/bash
# HelperScripts:Update-ArchLinux
# Version: 1.2.0
# ============================================================================
# Update-ArchLinux.sh - sequential system updater for Arch Linux and CachyOS
# ============================================================================
# Updates official repo packages (pacman), AUR packages (paru or yay),
# Flatpaks (system + user), Oh My Zsh, rustup, pipx, uv tools and Distrobox
# one after another (whichever are installed), with optional extras: mirror
# refresh, container updates (Podman / Docker Compose), firmware (fwupd),
# orphan removal, package cache trim and enabling paccache.timer.
#
# Run with no arguments for a checkbox menu (it remembers your choices in the
# config file), or see --help for the switches.
# --install adds the 'update-archlinux' command and a KDE menu entry,
# "Full System Update".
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
INSTALL_PATH="/usr/local/bin/update-archlinux"
LEGACY_PATH="/usr/local/bin/update"           # name used before v1.2.0 (migrated)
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
# Sources and extras: "" = not chosen, 1 = yes, 0 = no.
# Each menu item / config key KEY has the variable DO_<KEY in capitals>.
DO_SYSTEM="" DO_AUR="" DO_FLATPAK="" DO_OMZ="" DO_RUSTUP="" DO_PIPX="" DO_UV="" DO_DISTROBOX=""
DO_MIRRORS="" DO_CONTAINERS="" DO_FIRMWARE="" DO_ORPHANS="" DO_CACHE="" DO_TIMER="" DO_SELFUPDATE=""
AUR_PREF="" AUR_HELPER=""
NOCONFIRM=0 PAUSE=0 FULL=0 MENU_SAVE=0 ACTION=update
DECIDED=${UPDATE_DECIDED:-0}            # 1 = menu already decided every extra
OFFER_MIRRORS=0 OFFER_FIRMWARE=0 OFFER_CONTAINERS=0 OFFER_PKG=0
LOG_FILE="" KEEPALIVE_PID=""
PENDING_LOG=() ORIG_ARGS=()
RESULT_NAMES=() RESULT_STATES=() RESULT_DETAILS=() REBOOT_PKGS=()
declare -A CONF=()                      # saved answers: key -> always|never
# Package sources, in menu and run order. --full selects all of them.
SOURCE_KEYS=(system aur flatpak omz rustup pipx uv distrobox)
# Extras, in menu order, with the question asked in switch runs / --reconfigure
EXTRA_KEYS=(mirrors containers firmware orphans cache timer)
EXTRA_QUESTIONS=(
    "Refresh the mirror list first?"
    "Update containers (Podman auto-update, Docker Compose)?"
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
# Real Docker, not the podman-docker wrapper (that one is covered by Podman)
have_docker()     { have docker && ! docker --version 2>/dev/null | grep -qi podman; }
have_containers() { have podman || have_docker; }
omz_dir()         { printf '%s' "${ZSH:-$HOME/.oh-my-zsh}"; }

available() {   # available KEY - is the tool behind this menu item / step installed?
    case $1 in
        system|orphans) return 0 ;;
        aur)         have paru || have yay ;;
        flatpak)     have flatpak ;;
        omz)         have zsh && [[ -f $(omz_dir)/tools/upgrade.sh ]] ;;
        rustup|pipx|uv|distrobox) have "$1" ;;
        mirrors)     have reflector || have cachyos-rate-mirrors ;;
        containers)  have_containers ;;
        firmware)    have fwupdmgr ;;
        cache|timer) have paccache ;;
        selfupdate)  [[ $SELF == "$INSTALL_PATH" ]] ;;
        *)           return 1 ;;
    esac
}

changed_lines() {   # changed_lines "$before" "$after" - lines in after that weren't in before
    comm -13 <(LC_ALL=C sort <<<"$1") <(LC_ALL=C sort <<<"$2") | grep -c . || true
}

missing() {     # missing NAME "reason" - a selected step whose tool isn't installed
    skip "$1 was selected, but $2 - skipped."
    result "$1" SKIP "$2"
}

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
        printf '# Saved choices for Update-ArchLinux (always|never). The menu saves every item\n'
        printf '# it shows; switch runs use the saved extras. Edit with the menu or with\n'
        printf '# update-archlinux --reconfigure (extras); clear with update-archlinux --reset-config\n'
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
    info "(The menu saves its own choices every time you run from it.)"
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
    ok "Removed $CONFIG_FILE - you'll be asked about extras again, and the menu is back to its defaults."
    result "Reset config" OK "removed"
}

# ── Help ─────────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Update-ArchLinux $VERSION - sequential updater for Arch Linux and CachyOS

Usage: update-archlinux [SOURCES] [EXTRAS] [OPTIONS]
       (or ./Update-ArchLinux.sh with the same switches before installing)

With no switches, a checkbox menu opens. Its ticks start from your saved
choices, and whatever you run is saved as the new defaults ($CONFIG_FILE).

Sources:
  -f, --full          Every source below that is installed (no extras)
  --system            Official repo packages (pacman -Syu, keyring first)
  --aur               AUR packages with paru or yay (asks if both are installed)
  --aur:paru          AUR packages with paru (ignored if paru isn't installed)
  --aur:yay           AUR packages with yay  (ignored if yay isn't installed)
  --flatpak           System and user Flatpaks, then remove unused runtimes
  --omz               Oh My Zsh, plus git-cloned custom plugins and themes
  --rustup            Rust toolchains (rustup update)
  --pipx              pipx apps (pipx upgrade-all)
  --uv                uv tools (uv tool upgrade --all)
  --distrobox         Packages inside Distrobox containers (distrobox upgrade --all)

Extras (off unless switched on; without -y you're asked about them):
  (answer y/N/a/v: yes, no, always, never - always/never are saved to $CONFIG_FILE)
  --mirrors           Refresh the mirror list first (works on its own too)
  --containers        Podman auto-update + running Docker Compose projects: pull
                      newer images, recreate changed containers (works on its own)
  --firmware          Firmware updates with fwupdmgr
  --orphans           List and remove orphaned packages
  --clean-cache       Trim the package cache (paccache -rk2)
  --paccache-timer    Enable paccache.timer if it's disabled
  --self-update       Update the installed 'update-archlinux' command from GitHub first

Options:
  -y, --y, --noconfirm  No prompts; extras run only if switched on or saved as "always"
  --pause             Wait for Enter before closing (the KDE entry uses it with the menu)
  --reconfigure       Re-answer the extras questions and update the saved answers
  --reset-config      Delete the saved answers ($CONFIG_FILE)
  --install           Install as $INSTALL_PATH plus a KDE menu entry
  --uninstall         Remove the command and the KDE menu entry
  -h, --help          Show this help
  --version           Show the version

Examples:
  update-archlinux                        open the menu (remembers your choices)
  update-archlinux --full                 every installed source, with prompts
  update-archlinux --full -y              every installed source, hands-free
  update-archlinux --system --aur:paru    repo + AUR via paru
  update-archlinux --mirrors              just refresh the mirror list
  update-archlinux --containers           just update containers

Logs: $LOG_DIR/ (last $LOG_KEEP runs)
EOF
}

parse_args() {
    local arg
    for arg in "$@"; do
        case $arg in
            -f|--full)          DO_SYSTEM=1; DO_AUR=1; DO_FLATPAK=1; FULL=1 ;;
            --system)           DO_SYSTEM=1 ;;
            --aur)              DO_AUR=1 ;;
            --aur:*)            DO_AUR=1; AUR_PREF=${arg#--aur:} ;;
            --flatpak)          DO_FLATPAK=1 ;;
            --omz)              DO_OMZ=1 ;;
            --rustup)           DO_RUSTUP=1 ;;
            --pipx)             DO_PIPX=1 ;;
            --uv)               DO_UV=1 ;;
            --distrobox)        DO_DISTROBOX=1 ;;
            --mirrors)          DO_MIRRORS=1 ;;
            --firmware)         DO_FIRMWARE=1 ;;
            --containers)       DO_CONTAINERS=1 ;;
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
            *) printf "Unknown option: %s\nRun 'update-archlinux --help' for the list of switches.\n" "$arg" >&2
               exit 1 ;;
        esac
    done
}

# --full: system, AUR and Flatpak as always; the other sources only if they
# are installed, so a missing tool is just logged instead of shown as skipped.
apply_full() {
    (( FULL )) || return 0
    local k
    for k in omz rustup pipx uv distrobox; do
        if available "$k"; then printf -v "DO_${k^^}" 1
        else log SKIP "$k not installed - not included in --full"; fi
    done
}

anything_selected() {
    local k
    for k in "${SOURCE_KEYS[@]}" "${EXTRA_KEYS[@]}" selfupdate; do
        on "DO_${k^^}" && return 0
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

item_label() {  # item_label KEY - menu text, with a note if the tool isn't installed
    local text note=" - not installed"
    case $1 in
        system)     text="System packages (pacman)" ;;
        aur)        text="AUR packages ($(aur_label))"; note="" ;;
        flatpak)    text="Flatpak packages (system + user)" ;;
        omz)        text="Oh My Zsh + custom plugins/themes" ;;
        rustup)     text="Rust toolchains (rustup)" ;;
        pipx)       text="pipx apps" ;;
        uv)         text="uv tools" ;;
        distrobox)  text="Distrobox containers (packages inside)" ;;
        mirrors)    text="Refresh mirrors first"; note=" - reflector not installed" ;;
        containers) text="Containers (Podman auto-update, Docker Compose)"; note=" - podman/docker not installed" ;;
        firmware)   text="Firmware updates (fwupd)" ;;
        orphans)    text="Remove orphaned packages" ;;
        cache)      text="Trim package cache (keep last 2 versions)"; note=" - pacman-contrib not installed" ;;
        timer)      text="Enable paccache.timer"; note=" - pacman-contrib not installed" ;;
        selfupdate) text="Self-update this script from GitHub" ;;
    esac
    available "$1" || text+=$note
    printf '%s' "$text"
}

# Checkbox menu. Each tick starts from the saved choice (always = ticked,
# never = unticked); with nothing saved, sources are ticked if installed and
# extras are unticked. On Enter the choices are saved (written in main, once
# sudo is up) for every item that is installed or that you changed.
menu() {
    [[ -t 0 ]] || die "No switches given and no terminal for the menu. See --help."
    local keys=(full "${SOURCE_KEYS[@]}" "${EXTRA_KEYS[@]}")
    available selfupdate && keys+=(selfupdate)
    local n=${#keys[@]} cur=0 i k key rest v
    local sel=() init=() avail=() src=() labels=()
    for i in "${!keys[@]}"; do
        k=${keys[i]}
        if [[ $k == full ]]; then
            sel+=(0) avail+=(1) src+=(0) labels+=("Full update (all installed sources below)")
            continue
        fi
        if available "$k"; then avail+=(1); else avail+=(0); fi
        if [[ " ${SOURCE_KEYS[*]} " == *" $k "* ]]; then src+=(1); else src+=(0); fi
        labels+=("$(item_label "$k")")
        case ${CONF[$k]:-} in
            always) sel+=(1) ;;
            never)  sel+=(0) ;;
            *)      if (( src[i] )); then sel+=("${avail[i]}"); else sel+=(0); fi ;;
        esac
    done
    init=("${sel[@]}")
    # "Full" is ticked when every installed source is ticked
    full_state() {
        local j any=0
        sel[0]=0
        for j in "${!keys[@]}"; do
            (( src[j] && avail[j] )) || continue
            any=1
            (( sel[j] )) || return 0
        done
        sel[0]=$any
    }
    full_state

    printf '\e[?25l'                    # hide cursor
    while true; do
        printf '\e[H\e[2J'
        printf '%sArch System Update%s  %sv%s%s\n' "$C_B" "$C_0" "$C_D" "$VERSION" "$C_0"
        printf '%s↑/↓ move   Space toggle   Enter run (and save choices)   q quit%s\n\n' "$C_D" "$C_0"
        for i in "${!keys[@]}"; do
            [[ ${keys[i]} == "${EXTRA_KEYS[0]}" ]] && printf '\n  %sExtras%s\n' "$C_D" "$C_0"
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
                    # Full: tick every installed source, or clear every source
                    v=$(( ! sel[0] ))
                    for i in "${!keys[@]}"; do
                        (( src[i] )) || continue
                        if (( v )); then (( avail[i] )) && sel[i]=1; else sel[i]=0; fi
                    done
                else
                    sel[cur]=$(( ! sel[cur] ))
                fi
                full_state ;;
            '') break ;;
            q|Q|$'\e') printf '\e[?25h\n'; PAUSE=0; exit 0 ;;
        esac
    done
    printf '\e[?25h\n'

    for i in "${!keys[@]}"; do
        k=${keys[i]}
        [[ $k == full ]] && continue
        printf -v "DO_${k^^}" '%s' "${sel[i]}"
        if (( avail[i] || sel[i] != init[i] )); then
            if (( sel[i] )); then CONF[$k]=always; else CONF[$k]=never; fi
        fi
    done
    DO_SELFUPDATE=${DO_SELFUPDATE:-0}
    DECIDED=1
    anything_selected || { printf 'Nothing selected.\n'; exit 0; }
    MENU_SAVE=1
}

# ── sudo, cleanup ────────────────────────────────────────────────────────────
start_sudo() {
    # Only authenticate if sudo actually needs a password right now. 'sudo -v'
    # is skipped otherwise: with a NOPASSWD rule next to a normal one (as when
    # PostInstall-ArchLinux runs --install) it would still ask for the password,
    # because of sudo's default verifypw=all.
    if ! sudo -n true 2>/dev/null; then
        printf '%sAdministrator access is needed for system updates.%s\n' "$C_D" "$C_0"
        sudo -v || die "sudo authentication failed."
    fi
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
    on DO_OMZ && args+=(--omz)
    on DO_RUSTUP && args+=(--rustup)
    on DO_PIPX && args+=(--pipx)
    on DO_UV && args+=(--uv)
    on DO_DISTROBOX && args+=(--distrobox)
    on DO_MIRRORS && args+=(--mirrors)
    on DO_FIRMWARE && args+=(--firmware)
    on DO_CONTAINERS && args+=(--containers)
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

# Oh My Zsh updates itself with its own upgrade script. Plugins and themes
# cloned into $ZSH_CUSTOM (e.g. by PostInstall-ArchLinux) are not covered by
# that, so each git clone there is fast-forwarded too.
repo_heads() { local d; for d; do printf '%s %s\n' "$d" "$(git -C "$d" rev-parse HEAD 2>/dev/null)"; done; }

step_omz() {
    on DO_OMZ || return 0
    header "Oh My Zsh"
    local dir; dir=$(omz_dir)
    available omz || { missing "Oh My Zsh" "it isn't installed ($dir, needs zsh)"; return 0; }
    local custom=${ZSH_CUSTOM:-$dir/custom} repos=("$dir") d before after rc=0 n
    for d in "$custom"/plugins/*/ "$custom"/themes/*/; do
        [[ -e $d.git ]] && repos+=("${d%/}")
    done
    before=$(repo_heads "${repos[@]}")
    info "Oh My Zsh ($dir)"
    run env ZSH="$dir" zsh -f "$dir/tools/upgrade.sh" || rc=1
    for d in "${repos[@]:1}"; do
        info "${d#"$custom"/}"
        run git -C "$d" pull --ff-only || rc=1
    done
    after=$(repo_heads "${repos[@]}")
    n=$(changed_lines "$before" "$after")
    if (( rc != 0 )); then result "Oh My Zsh" FAIL "an update failed (local changes in a clone?), $n repo(s) updated"
    elif (( n > 0 )); then result "Oh My Zsh" OK "$n of ${#repos[@]} repo(s) updated"
    else result "Oh My Zsh" NONE "nothing to do"; fi
}

step_rustup() {
    on DO_RUSTUP || return 0
    header "Rust toolchains (rustup)"
    have rustup || { missing "rustup" "rustup isn't installed"; return 0; }
    # Each toolchain's channel manifest changes when that toolchain is updated
    local manifests=("${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*/lib/rustlib/multirust-channel-manifest.toml)
    local before after rc n
    before=$(md5sum "${manifests[@]}" 2>/dev/null)
    run rustup update; rc=$?
    after=$(md5sum "${manifests[@]}" 2>/dev/null)
    n=$(changed_lines "$before" "$after")
    if (( rc != 0 )); then result "rustup" FAIL "exit $rc"
    elif (( n > 0 )); then result "rustup" OK "$n toolchain(s) updated"
    else result "rustup" NONE "nothing to do"; fi
}

step_pipx() {
    on DO_PIPX || return 0
    header "pipx apps"
    have pipx || { missing "pipx" "pipx isn't installed"; return 0; }
    local before after rc n
    before=$(pipx list --short 2>/dev/null)     # "app version" per line
    if [[ -z $before ]]; then
        ok "No pipx apps installed."
        result "pipx" NONE "no apps installed"
        return 0
    fi
    run pipx upgrade-all; rc=$?
    after=$(pipx list --short 2>/dev/null)
    n=$(changed_lines "$before" "$after")
    if (( rc != 0 )); then result "pipx" FAIL "exit $rc, $n app(s) upgraded"
    elif (( n > 0 )); then result "pipx" OK "$n app(s) upgraded"
    else result "pipx" NONE "nothing to do"; fi
}

step_uv() {
    on DO_UV || return 0
    header "uv tools"
    have uv || { missing "uv tools" "uv isn't installed"; return 0; }
    local before after rc n
    before=$(uv tool list 2>/dev/null | grep -v '^-')   # "tool vX.Y" lines, not the "- exe" ones
    if [[ -z $before ]]; then
        ok "No uv tools installed."
        result "uv tools" NONE "no tools installed"
        return 0
    fi
    run uv tool upgrade --all; rc=$?
    after=$(uv tool list 2>/dev/null | grep -v '^-')
    n=$(changed_lines "$before" "$after")
    if (( rc != 0 )); then result "uv tools" FAIL "exit $rc, $n tool(s) upgraded"
    elif (( n > 0 )); then result "uv tools" OK "$n tool(s) upgraded"
    else result "uv tools" NONE "nothing to do"; fi
}

step_distrobox() {
    on DO_DISTROBOX || return 0
    header "Distrobox containers"
    have distrobox || { missing "Distrobox" "distrobox isn't installed"; return 0; }
    local boxes n
    boxes=$(distrobox list --no-color 2>/dev/null | tail -n +2 | grep -c . || true)
    if (( boxes == 0 )); then
        ok "No Distrobox containers."
        result "Distrobox" NONE "no containers"
        return 0
    fi
    # Runs each container's own package manager; stopped containers are started
    if run distrobox upgrade --all; then
        result "Distrobox" OK "$boxes container(s) upgraded"
    else
        result "Distrobox" FAIL "distrobox upgrade failed in at least one container"
    fi
}

running_ids() {    # running_ids "cmd;cmd;" - running container IDs for each engine command
    local cmd
    local -a c
    while IFS= read -r -d ';' cmd; do
        read -ra c <<<"$cmd"
        "${c[@]}" ps -q --no-trunc 2>/dev/null
    done <<<"$1"
}

# Containers are never changed in place: a newer image is pulled and the
# container is recreated from it. Only containers whose recreation is fully
# described somewhere are touched:
#   Podman  'podman auto-update' (system and user): containers labelled
#           io.containers.autoupdate (Quadlet / systemd units). Podman restarts
#           the unit and rolls back if it fails to start.
#   Docker  running Compose projects: 'compose pull' + 'compose up -d' for the
#           services that are running, so stopped ones stay stopped.
# Plain 'docker run' containers can't be recreated safely (their options
# aren't stored anywhere reusable), so they are only counted and reported.
step_containers() {
    if ! have_containers; then
        if on DO_CONTAINERS; then
            header "Containers"
            skip "Container updates were requested, but neither podman nor docker is installed - skipped."
            result "Containers" SKIP "podman/docker not installed"
        elif (( OFFER_CONTAINERS )); then
            log SKIP "podman/docker not installed - container updates not offered"
        fi
        return 0
    fi
    (( OFFER_CONTAINERS )) && decide DO_CONTAINERS containers "Update containers (Podman auto-update, Docker Compose)?"
    on DO_CONTAINERS || return 0
    header "Containers"
    local rc=0 before="" after="" n notes=()

    local pm_sys=(sudo podman) pm_user=(podman) dk=(sudo docker)
    have_docker && docker info >/dev/null 2>&1 && dk=(docker)   # user in the docker group
    # Running container IDs of every engine and scope: a recreated container gets a new ID
    local ids=""
    have podman && ids+="${pm_sys[*]};${pm_user[*]};"
    have_docker && ids+="${dk[*]};"
    before=$(running_ids "$ids")

    if have podman; then
        local scope total labelled
        for scope in system user; do
            local pm=("${pm_user[@]}")
            [[ $scope == system ]] && pm=("${pm_sys[@]}")
            info "Podman ($scope)"
            total=$("${pm[@]}" ps -q 2>/dev/null | grep -c . || true)
            labelled=$("${pm[@]}" ps -q --filter label=io.containers.autoupdate 2>/dev/null | grep -c . || true)
            if (( total == 0 )); then
                info "No running containers."
                continue
            fi
            if (( labelled == 0 )); then
                info "No running container has the io.containers.autoupdate label - nothing to update."
            else
                run "${pm[@]}" auto-update || rc=1
                run "${pm[@]}" image prune -f || rc=1   # old, now untagged images
            fi
            (( total > labelled )) && notes+=("$((total - labelled)) Podman ($scope) container(s) without the auto-update label left alone")
        done
    fi

    if have_docker; then
        info "Docker"
        if ! "${dk[@]}" info >/dev/null 2>&1; then
            warn "The Docker daemon isn't running - Docker skipped."
            notes+=("Docker daemon not running")
        elif ! "${dk[@]}" compose version >/dev/null 2>&1; then
            warn "The Docker Compose plugin isn't installed (package docker-compose) - Docker skipped."
            notes+=("docker compose not installed")
        else
            local line project wd files envs f cfs=() efs=() svcs=() args=() standalone
            local fmt='{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.project.config_files"}}|{{.Label "com.docker.compose.project.environment_file"}}'
            # fd 4, so the compose commands in the loop can't swallow the project list
            while IFS= read -r line <&4; do
                IFS='|' read -r project wd files envs <<<"$line"
                [[ -n $project ]] || continue
                args=(-p "$project")
                [[ -n $wd ]] && args+=(--project-directory "$wd")
                IFS=',' read -ra cfs <<<"$files"
                for f in "${cfs[@]}"; do
                    [[ -n $f ]] || continue
                    [[ -r $f ]] || { warn "Compose project $project: $f is missing - skipped."; rc=1; continue 2; }
                    args+=(-f "$f")
                done
                IFS=',' read -ra efs <<<"$envs"
                for f in "${efs[@]}"; do [[ -r $f ]] && args+=(--env-file "$f"); done
                mapfile -t svcs < <("${dk[@]}" ps --filter "label=com.docker.compose.project=$project" \
                    --format '{{.Label "com.docker.compose.service"}}' | sort -u)
                info "Compose project $project (${wd:-?}): ${svcs[*]}"
                if run "${dk[@]}" compose "${args[@]}" pull --ignore-buildable "${svcs[@]}"; then
                    run "${dk[@]}" compose "${args[@]}" up -d --no-deps "${svcs[@]}" || rc=1
                else
                    rc=1
                fi
            done 4< <("${dk[@]}" ps --format "$fmt" | sort -u)
            standalone=$("${dk[@]}" ps --format '{{.Label "com.docker.compose.project"}}' | grep -c '^$' || true)
            (( standalone > 0 )) && notes+=("$standalone standalone Docker container(s) (not Compose) left alone")
            run "${dk[@]}" image prune -f || rc=1   # old, now untagged images
        fi
    fi

    after=$(running_ids "$ids")
    n=$(comm -13 <(LC_ALL=C sort <<<"$before") <(LC_ALL=C sort <<<"$after") | grep -c . || true)
    local note="" joined
    if (( ${#notes[@]} )); then
        for joined in "${notes[@]}"; do info "Note: $joined"; done
        printf -v joined '%s; ' "${notes[@]}"
        note=" (${joined%; })"
    fi
    if (( rc != 0 )); then result "Containers" FAIL "a container command failed$note"
    elif (( n > 0 )); then result "Containers" OK "$n container(s) recreated$note"
    else result "Containers" NONE "nothing to do$note"; fi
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
        "Comment=Choose and run system, AUR, Flatpak and other updates in a terminal" \
        "Exec=$INSTALL_PATH --pause" \
        "Icon=system-software-update" \
        "Terminal=true" \
        "Categories=System;" \
        "Keywords=update;upgrade;pacman;aur;flatpak;rustup;pipx;containers;" |
        sudo tee "$DESKTOP_FILE" >/dev/null &&
        sudo chmod 644 "$DESKTOP_FILE"
}

do_install() {
    header "Install"
    [[ -f $SELF ]] || die "Run --install from the downloaded script file, not from a pipe."
    if [[ $SELF != "$INSTALL_PATH" ]]; then
        sudo install -Dm755 "$SELF" "$INSTALL_PATH" || die "Couldn't copy the script to $INSTALL_PATH."
    fi
    ok "Command installed: $INSTALL_PATH (run 'update-archlinux --help')"
    migrate_legacy
    write_desktop_entry || die "Couldn't write $DESKTOP_FILE."
    have update-desktop-database && sudo update-desktop-database -q /usr/share/applications 2>/dev/null
    ok "KDE menu entry installed: Full System Update ($DESKTOP_FILE)"
    result "Install" OK "v$VERSION installed"
}

# Before v1.2.0 the command was installed as $LEGACY_PATH ('update'). If that
# file is this script (marker on line 2), move it to $INSTALL_PATH, remove the
# old name and point the KDE entry at the new one.
is_legacy_install() { [[ -f $LEGACY_PATH && $(sed -n 2p "$LEGACY_PATH" 2>/dev/null) == "$MARKER" ]]; }

migrate_legacy() {
    is_legacy_install || return 0
    header "Rename: 'update' -> 'update-archlinux'"
    if [[ ! -f $INSTALL_PATH ]] && ! sudo install -Dm755 "$LEGACY_PATH" "$INSTALL_PATH"; then
        warn "Couldn't copy $LEGACY_PATH to $INSTALL_PATH - keeping the old name for now."
        result "Rename" FAIL "copy to $INSTALL_PATH failed"
        return 0
    fi
    sudo rm -f -- "$LEGACY_PATH" || warn "Couldn't remove $LEGACY_PATH."
    [[ -f $DESKTOP_FILE ]] && write_desktop_entry
    [[ $SELF == "$LEGACY_PATH" ]] && SELF=$INSTALL_PATH
    ok "The command is now 'update-archlinux' ($INSTALL_PATH). The old 'update' name was removed."
    result "Rename" OK "update -> update-archlinux"
}

do_uninstall() {
    header "Uninstall"
    local files=("$INSTALL_PATH" "$DESKTOP_FILE")
    is_legacy_install && files+=("$LEGACY_PATH")
    sudo rm -f -- "${files[@]}" || die "Couldn't remove the installed files."
    have update-desktop-database && sudo update-desktop-database -q /usr/share/applications 2>/dev/null
    ok "Removed ${files[*]}."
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
    load_config                         # the menu needs the saved choices
    apply_full
    trap cleanup EXIT
    trap 'printf "\n"; warn "Interrupted."; exit 130' INT TERM

    if [[ $ACTION == update ]] && ! anything_selected && [[ -z ${UPDATE_OLD_VERSION:-} ]]; then
        menu
    fi

    start_sudo
    init_log
    log INFO "Update-ArchLinux v$VERSION run by $(id -un) on $(uname -n): ${ORIG_ARGS[*]:-(menu)}"
    if (( MENU_SAVE )); then
        if write_config; then log INFO "Menu choices saved to $CONFIG_FILE"
        else warn "Couldn't save the menu choices to $CONFIG_FILE."; fi
    fi
    # Running as the old 'update' command (e.g. right after a self-update from
    # v1.1.x, which installs to the old path): rename it first.
    [[ $SELF == "$LEGACY_PATH" && $ACTION != uninstall ]] && migrate_legacy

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
    { on DO_SYSTEM || on DO_AUR || on DO_FLATPAK; } && OFFER_FIRMWARE=1 OFFER_CONTAINERS=1
    { on DO_SYSTEM || on DO_AUR; } && OFFER_PKG=1

    step_selfupdate
    step_mirrors
    step_system
    step_aur
    step_flatpak
    step_omz
    step_rustup
    step_pipx
    step_uv
    step_distrobox
    step_containers
    step_firmware
    step_orphans
    step_cache
    step_timer
    summary
}

main "$@"

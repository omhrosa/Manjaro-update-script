#!/bin/bash
# System update/maintenance script for Manjaro.

# UI colors
cyan='\033[38;5;38m'     # Operation headings: Checking / Running / current action
red='\033[38;5;162m'     # Errors: failure / abort / dangerous condition
yellow='\033[38;5;178m'  # Warnings: skipped actions / user decisions / attention needed
orange='\033[38;5;173m'  # Values: numbers / targets / versions / highlighted data
green='\033[38;5;77m'    # Success: OK / completed / nothing needs action
purple='\033[38;5;105m'  # Major section headers
gray='\033[38;5;245m'    # Secondary information / metadata
reset='\033[0m'           # Reset terminal color

# Print exactly three blank lines between distinct operations.
ui_gap() {
    printf '\n\n\n'
}

# Prevent two copies of the update script from running at the same time.
# flock itself is required before the general dependency pass can run.
if ! command -v flock > /dev/null 2>&1; then
    echo -e "${red}Error: flock is required (package: util-linux). Install it and rerun.${reset}"
    exit 1
fi
if (( EUID == 0 )) || [[ ! -t 0 || ! -t 1 || -z "$HOME" || "$HOME" != /* ]]; then
    echo "Run as your regular user in an interactive terminal." >&2
    exit 1
fi
lock_dir="${XDG_RUNTIME_DIR:-/run/user/$UID}"
if [[ ! -d "$lock_dir" || ! -O "$lock_dir" || -L "$lock_dir" ]]; then
    lock_dir="$HOME"
fi
UPDATE_LOCK="$lock_dir/manjaro-update-${UID}.lock"
[[ ! -L "$UPDATE_LOCK" ]] || exit 1
exec 9>>"$UPDATE_LOCK" || {
    echo -e "${red}Error: could not open update lock file: ${orange}$UPDATE_LOCK${reset}"
    exit 1
}
if ! flock -n 9; then
    echo -e "${red}Another instance of the update script is already running. Exiting.${reset}"
    exit 1
fi

# Progress UI config
PROG_WIDTH=20
total_steps=5
current_step=0
TITLE_PREFIX="Update"

# Set terminal window title without polluting logs.
# Uses OSC sequences written to /dev/tty for safety.
set_term_title() {
    local tty="/dev/tty"
    local title="$1"
    printf '\033]0;%s\007' "$title" > "$tty"
}

# Initialize the progress UI and set the initial title.
# Keeps terminal scrollback intact (no scroll-region hacks).
progress_ui_init() {
    show_progress "$current_step" "$total_steps"
}

# Finalize the progress UI state.
# Leaves the terminal title in a clean, predictable state.
progress_ui_end() {
    set_term_title "${TITLE_PREFIX}"
}

# Compute and render the progress bar title string.
# Updates the terminal title with percent and bar state.
show_progress() {
    local current="$1"
    local total="$2"
    ((total <= 0)) && total=1
    ((current < 0)) && current=0
    ((current > total)) && current=$total
    local percent=$((100 * current / total))
    local filled=$((PROG_WIDTH * current / total))
    local empty=$((PROG_WIDTH - filled))
    local done_sub_bar todo_sub_bar text
    done_sub_bar=$(printf "%${filled}s" "" | tr " " "#")
    todo_sub_bar=$(printf "%${empty}s" "" | tr " " "-")
    text="[${done_sub_bar}${todo_sub_bar}] ${percent}%"
    set_term_title "${TITLE_PREFIX}  ${text}"
}

# Print the startup banner.
echo -ne "${cyan}"
echo '    888     888               888          888                 .d8888b.                   d8b          888   '
echo '    888     888               888          888                d88P  Y88b                  Y8P          888   '
echo '    888     888               888          888                Y88b.                                    888   '
echo '    888     888 88888b.   .d88888  8888b.  888888 .d88b.       "Y888b.    .d8888b 888d888 888 88888b.  888888'
echo '    888     888 888 "88b d88" 888     "88b 888   d8P  Y8b         "Y88b. d88P"    888P"   888 888 "88b 888   '
echo '    888     888 888  888 888  888 .d888888 888   88888888           "888 888      888     888 888  888 888   '
echo '    Y88b. .d88P 888 d88P Y88b 888 888  888 Y88b. Y8b.         Y88b  d88P Y88b.    888     888 888 d88P Y88b. '
echo '    "Y88888P"  88888P"   "Y88888 "Y888888  "Y888 "Y8888       "Y8888P"   "Y8888P 888     888 88888P"   "Y888"'
echo '                888                                                                           888            '
echo '                888                                                                           888            '
echo '                888                                                                                          '
echo -ne "${reset}"
echo -e "\n\n"
echo -ne "${yellow}"

# Prompt for sudo once and validate privileges.
if ! sudo -v; then
    echo -e "${red}Error: sudo authentication failed. Exiting.${reset}"
    exit 1
fi

# Temporary Flatpak pin state used only during stale-pin probing.
# on_exit restores these pins if the script is interrupted mid-probe.
FLATPAK_TEMP_PIN_SCOPE=""
FLATPAK_TEMP_PINS=()

# List configured Flatpak pin patterns for one installation scope.
list_flatpak_pins() {
    local scope="$1"
    local -a cmd

    if [[ "$scope" == "user" ]]; then
        cmd=(flatpak --user)
    else
        cmd=(flatpak --system)
    fi

    local listing
    listing=$(LC_ALL=C "${cmd[@]}" pin) || return 1
    sed -n 's/^[[:space:]]\+\([^[:space:]]\+\)[[:space:]]*$/\1/p' <<< "$listing"
}

# Restore pins removed temporarily by the stale-pin probe.
restore_temp_flatpak_pins() {
    [[ -n "${FLATPAK_TEMP_PIN_SCOPE:-}" ]] || return 0
    ((${#FLATPAK_TEMP_PINS[@]} > 0)) || return 0

    local scope="$FLATPAK_TEMP_PIN_SCOPE"
    local -a write_cmd
    local current pin
    local failed=0

    if [[ "$scope" == "user" ]]; then
        write_cmd=(flatpak --user)
    else
        # on_exit must never block on a password prompt.
        write_cmd=(sudo -n flatpak --system)
    fi

    current="$(list_flatpak_pins "$scope")" || current=""

    for pin in "${FLATPAK_TEMP_PINS[@]}"; do
        if ! grep -Fxq -- "$pin" <<< "$current"; then
            if ! "${write_cmd[@]}" pin "$pin" >/dev/null 2>&1; then
                ((failed++))
            fi
        fi
    done

    if ((failed == 0)); then
        current=$(list_flatpak_pins "$scope") || return 1
        for pin in "${FLATPAK_TEMP_PINS[@]}"; do
            grep -Fxq -- "$pin" <<< "$current" || return 1
        done
        FLATPAK_TEMP_PIN_SCOPE=""
        FLATPAK_TEMP_PINS=()
        return 0
    fi

    return 1
}

RUN_DIR=$(mktemp -d /tmp/manjaro-update.XXXXXXXXXX) || exit 1
readonly RUN_DIR
PREVIEW_DB=""
KEY_BACKUP=""
KEY_REBUILD_PENDING=false
LOG_TEE_PID=""
log_path=""
ISSUES=()
issue() {
    ISSUES+=("$*")
    printf '%b%s%b\n' "$yellow" "$*" "$reset" >&2
}
drop_preview_db() {
    [[ -n "$PREVIEW_DB" ]] || return 0
    [[ "$PREVIEW_DB" =~ ^/var/tmp/manjaro-preview\.[a-zA-Z0-9]{10}$ ]] || return 1
    sudo -n rm -rf -- "$PREVIEW_DB" || return 1
    PREVIEW_DB=""
}
restore_keyring() {
    [[ "$KEY_REBUILD_PENDING" == true ]] || return 0
    local ring=/etc/pacman.d/gnupg
    [[ "$KEY_BACKUP" =~ ^/etc/pacman.d/keyring-backup\.[a-zA-Z0-9]{10}$ ]] || return 1
    sudo -n test -d "$KEY_BACKUP/gnupg" || return 1
    if sudo -n test -e "$ring"; then
        sudo -n mv -T -- "$ring" "$KEY_BACKUP/failed" || return 1
    fi
    sudo -n mv -T -- "$KEY_BACKUP/gnupg" "$ring" || return 1
    KEY_REBUILD_PENDING=false
    echo "Original keyring restored."
}
save_update_log() {
    local tmp final
    final="$HOME/Update-${datetime_str}.log"
    tmp=$(mktemp "$HOME/.update-log.XXXXXXXXXX") || return 1
    if LC_ALL=C sed -E 's/\x1B\[[0-9;?]*[A-Za-z]//g; s/\x1B\][^\x07\x1B]*(\x07|\x1B\\)//g' \
        "$log_path" > "$tmp" && [[ -s "$tmp" ]] && mv -fT -- "$tmp" "$final"; then
        # Rotate only logs bearing our timestamp format, after successful publication.
        find "$HOME" -maxdepth 1 -type f -name 'Update-*_[0-9][0-9]_*_[0-9][0-9]-[0-9][0-9]*.log' \
            ! -samefile "$final" -delete || echo "Old log cleanup incomplete." >&2
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}
on_exit() {
    local rc=$? retain=false
    trap - EXIT
    trap '' INT TERM HUP
    if ! restore_temp_flatpak_pins; then
        printf 'ERROR: restore %s Flatpak pins manually:\n' "$FLATPAK_TEMP_PIN_SCOPE" >&2
        printf '  %s\n' "${FLATPAK_TEMP_PINS[@]}" >&2
        retain=true
        ((rc)) || rc=1
    fi
    if ! restore_keyring; then
        echo "ERROR: restore original keyring from $KEY_BACKUP/gnupg before retrying." >&2
        ((rc)) || rc=1
    fi
    drop_preview_db || echo "Preview database retained: $PREVIEW_DB" >&2
    progress_ui_end
    if [[ -n "${SUDOREFRESHPID:-}" ]]; then
        kill "$SUDOREFRESHPID" 2>/dev/null || true
        wait "$SUDOREFRESHPID" 2>/dev/null || true
    fi
    if [[ -n "$LOG_TEE_PID" ]]; then
        exec 1>&3 2>&4
        if ! wait "$LOG_TEE_PID" || ! save_update_log; then
            echo "Log write failed. Previous log preserved." >&2
            retain=true
            ((rc)) || rc=1
        fi
    fi
    if [[ "$retain" == true ]]; then
        echo "Recovery files: $RUN_DIR" >&2
    else
        rm -rf -- "$RUN_DIR"
    fi
    flock -u 9
    exec 9>&-
    exit "$rc"
}

# Arm exit traps after defining cleanup.
# Ensures logs and temp files are always finalized safely.
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
# Background children must never keep the updater lock alive.
(while sleep 60; do sudo -n -v || exit; done) 9>&- &
SUDOREFRESHPID=$!
clear

# Clock sanity gate
clock_sanity_gate() {
    local max_drift_ms=5000 # Round fractional milliseconds up before comparison.
    local auto_tried=false
    local drift_ms ans

    get_drift_ms() {
        [[ "$(timedatectl show -p NTPSynchronized --value 2> /dev/null)" == "yes" ]] || return 1

        local report
        report=$(LC_ALL=C SYSTEMD_COLORS=0 timedatectl timesync-status 2>/dev/null) || return 1
        LC_ALL=C awk '
        $1=="Offset:" {
            sub(/^[[:space:]]*Offset:[[:space:]]*/, "")
            gsub(/[[:space:]]/, "")
            sub(/^[+-]/, "")
            if ($0 ~ /^0([.]0+)?$/) { print 0; ok=1; exit }
            gsub(/μs|µs/, "us")
            while (length($0)) {
                if (!match($0, /^[0-9]+([.][0-9]+)?/)) exit 1
                val=substr($0,1,RLENGTH)+0; $0=substr($0,RLENGTH+1)
                if (!match($0,/^(ns|us|ms|s|min|h|d|w)/)) exit 1
                unit=substr($0,1,RLENGTH); $0=substr($0,RLENGTH+1)
                ms+=val*(unit=="ns"?0.000001:unit=="us"?0.001:unit=="ms"?1:unit=="s"?1000:unit=="min"?60000:unit=="h"?3600000:unit=="d"?86400000:604800000)
                seen=1
            }
            if (!seen) exit 1
            printf "%.0f\n", int(ms)+(ms>int(ms))
            ok=1; exit
        }
        END {if(!ok) exit 1}' <<< "$report"
    }

    while true; do
        if drift_ms="$(get_drift_ms)"; then
            ((drift_ms <= max_drift_ms)) && return 0
            echo "ERROR: Clock drift ~${drift_ms}ms (limit ${max_drift_ms}ms). Check synchronization before updating."
        else
            echo -e "${red}ERROR: Clock not synchronized (can't read NTP offset).${reset}"
        fi

        if [[ "$auto_tried" == false ]]; then
            auto_tried=true
            echo -e "${cyan}Trying one automatic NTP resync...${reset}"
            sudo systemctl restart systemd-timesyncd || true
            sleep 5
            continue
        fi

        read -rp "Retry NTP (r)esync or (e)xit? " ans
        case "${ans,,}" in
            r)
                sudo systemctl restart systemd-timesyncd || true
                sleep 5
                ;;
            e)
                echo -e "${red}Exiting. Fix time sync and rerun.${reset}"
                exit 1
                ;;
            *)
                echo -e "${yellow}Invalid choice. Exiting.${reset}"
                exit 1
                ;;
        esac
    done
}

clock_sanity_gate
clear

# Detect dependencies without modifying the system.
# Missing packages are installed only after SMART and Snapper safety gates pass.
MISSING_CMDS=()
MISSING_REPO_PKGS=()
MISSING_AUR_PKGS=()

detect_dependencies() {
    MISSING_CMDS=()
    MISSING_REPO_PKGS=()
    MISSING_AUR_PKGS=()

    local cmd p
    for cmd in \
        sudo pacman pacman-key pacman-mirrors curl smartctl snapper grub-mkconfig flatpak yay gext checkrebuild fuser \
        python3 timedatectl systemctl findmnt lsblk realpath script flock mhwd-kernel meld gnome-text-editor xdg-open \
        awk sed tr find grep sort comm stat df head wc tail cut basename dirname date mkdir rm cp mv cat touch chmod chown tee \
        mktemp stty sleep yes ls uname ldd; do
        command -v "$cmd" > /dev/null 2>&1 || MISSING_CMDS+=("$cmd")
    done


    for cmd in "${MISSING_CMDS[@]}"; do
        case "$cmd" in
            sudo) MISSING_REPO_PKGS+=(sudo) ;;
            pacman | pacman-key) MISSING_REPO_PKGS+=(pacman) ;;
            smartctl) MISSING_REPO_PKGS+=(smartmontools) ;;
            snapper) MISSING_REPO_PKGS+=(snapper) ;;
            grub-mkconfig) MISSING_REPO_PKGS+=(grub) ;;
            pacman-mirrors) MISSING_REPO_PKGS+=(pacman-mirrors) ;;
            curl) MISSING_REPO_PKGS+=(curl) ;;
            flatpak) MISSING_REPO_PKGS+=(flatpak) ;;
            yay) MISSING_REPO_PKGS+=(yay) ;;
            gext) MISSING_AUR_PKGS+=(gnome-extensions-cli) ;;
            checkrebuild) MISSING_AUR_PKGS+=(rebuild-detector) ;;
            fuser) MISSING_REPO_PKGS+=(psmisc) ;;
            python3) MISSING_REPO_PKGS+=(python) ;;
            timedatectl | systemctl) MISSING_REPO_PKGS+=(systemd) ;;
            findmnt | lsblk | script | flock) MISSING_REPO_PKGS+=(util-linux) ;;
            mhwd-kernel) MISSING_REPO_PKGS+=(mhwd) ;;
            xdg-open) MISSING_REPO_PKGS+=(xdg-utils) ;;
            meld) MISSING_REPO_PKGS+=(meld) ;;
            gnome-text-editor) MISSING_REPO_PKGS+=(gnome-text-editor) ;;
            awk) MISSING_REPO_PKGS+=(gawk) ;;
            sed) MISSING_REPO_PKGS+=(sed) ;;
            grep) MISSING_REPO_PKGS+=(grep) ;;
            find) MISSING_REPO_PKGS+=(findutils) ;;
            ldd) MISSING_REPO_PKGS+=(glibc) ;;
            realpath | stat | df | tr | sort | comm | head | wc | tail | cut | basename | dirname | date | mkdir | rm | cp | mv | cat | touch | chmod | chown | tee | mktemp | stty | sleep | yes | ls | uname)
                MISSING_REPO_PKGS+=(coreutils)
                ;;
        esac
    done

    local -a uniq_repo=() uniq_aur=()
    for p in "${MISSING_REPO_PKGS[@]}"; do
        [[ " ${uniq_repo[*]} " == *" $p "* ]] || uniq_repo+=("$p")
    done
    for p in "${MISSING_AUR_PKGS[@]}"; do
        [[ " ${uniq_aur[*]} " == *" $p "* ]] || uniq_aur+=("$p")
    done
    MISSING_REPO_PKGS=("${uniq_repo[@]}")
    MISSING_AUR_PKGS=("${uniq_aur[@]}")
}

# Commands required to complete SMART/Snapper preflight cannot be auto-installed
# before those safety gates without defeating the preflight policy.
preflight_dependencies_ready() {
    local -a required=(sudo pacman pacman-key pacman-mirrors smartctl snapper grub-mkconfig python3 timedatectl systemctl findmnt lsblk realpath awk sort head date mktemp tee)
    local -a missing=()
    local cmd
    for cmd in "${required[@]}"; do
        command -v "$cmd" > /dev/null 2>&1 || missing+=("$cmd")
    done
    if ((${#missing[@]} > 0)); then
        echo -e "${red}Missing preflight dependencies:${reset} ${missing[*]}"
        echo -e "${yellow}They cannot be auto-installed before SMART/Snapper checks. Install them and rerun.${reset}"
        return 1
    fi
    return 0
}

approve_dependencies() {
    ((${#MISSING_CMDS[@]} == 0)) && return 0

    local ans p
    echo -e "${yellow}Missing dependencies detected.${reset}"
    echo -e "${gray}Missing commands:${reset} ${orange}${MISSING_CMDS[*]}${reset}"
    ((${#MISSING_REPO_PKGS[@]})) && echo -e "${gray}Repo packages:${reset} ${orange}${MISSING_REPO_PKGS[*]}${reset}"
    ((${#MISSING_AUR_PKGS[@]})) && echo -e "${gray}AUR packages:${reset} ${orange}${MISSING_AUR_PKGS[*]}${reset}"
    echo -ne "${yellow}Include dependencies in the full upgrade, then install missing AUR tools? [y/N]: ${reset}"
    read -r ans || return 1
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

finish_dependencies() {
    # Repo dependencies were targets in the single full upgrade transaction.
    if ((${#MISSING_AUR_PKGS[@]})); then
        yay -S --needed --noconfirm "${MISSING_AUR_PKGS[@]}" || return 1
    fi

    # Confirm that the dependency pass actually resolved everything.
    detect_dependencies
    if ((${#MISSING_CMDS[@]} > 0)); then
        echo -e "${red}Dependencies still missing after installation:${reset} ${MISSING_CMDS[*]}"
        return 1
    fi
    return 0
}

detect_dependencies
preflight_dependencies_ready || exit 1

echo -ne "${reset}"
clear
progress_ui_init
show_progress "$current_step" "$total_steps"

# Initialize tmp workspace and enable logging.
# Duplicates output to screen while tee-ing to a tmpfs log.
exec 3>&1 4>&2
log_dir="$RUN_DIR/"
datetime_str=$(LC_TIME=el_GR.UTF-8 date +'%A_%d_%B_%I-%M%p')
log_file="Update-${datetime_str}.log"
log_path="${log_dir}${log_file}"
(umask 077; : > "$log_path") || exit 1
exec > >(tee -a "$log_path" 9>&-) 2>&1
LOG_TEE_PID=$!

# Report how long it has been since the last successful update stage.
# Updated at the end of a run with no tracked errors.
SUCCESS_STAMP="$HOME/.manjaro_update_last_success"
if [[ -f "$SUCCESS_STAMP" ]]; then
    last_success_epoch="$(cat "$SUCCESS_STAMP" 2> /dev/null)"
    if [[ "$last_success_epoch" =~ ^[0-9]+$ ]]; then
        now_time=$(date +%s)
        seconds_diff=$((now_time - last_success_epoch))
        ((seconds_diff < 0)) && seconds_diff=0
        days=$((seconds_diff / 86400))
        hours=$(((seconds_diff % 86400) / 3600))
        echo -e "${gray}Time since last successful update: ${orange}${days}${reset} days and ${orange}${hours}${reset} hours"
    else
        echo -e "${yellow}Last successful update timestamp is invalid.${reset}"
    fi
else
    echo -e "${yellow}No successful update timestamp found yet.${reset}"
fi

# Gate the run on basic NVMe SMART health.
# smartctl uses a bitmask exit status: bits 0-2 are command/device-access failures,
# while higher bits can report SMART findings even when the command itself succeeded.
ui_gap
echo -e "${cyan}Checking NVMe SMART health...${reset}"
root_src="$(findmnt -n -o SOURCE / 2> /dev/null)"
root_src="${root_src%%[*}"
[[ -n "$root_src" && "$root_src" == /dev/* ]] && root_src="$(realpath "$root_src" 2> /dev/null || echo "$root_src")"
disk="$root_src"
while true; do
    pk="$(lsblk -ndo PKNAME "$disk" 2> /dev/null | head -n 1)"
    [[ -z "$pk" ]] && break
    disk="/dev/$pk"
done
if [[ -z "$disk" || "$disk" != /dev/* ]]; then
    echo -e "${red}Error: could not detect OS disk device for /.${reset}"
    echo -e "${red}Exiting script...${reset}"
    read -r
    exit 1
fi
SMART_DEV="$disk"
if [[ "$SMART_DEV" =~ ^/dev/nvme[0-9]+n[0-9]+p[0-9]+$ ]]; then
    SMART_DEV="${SMART_DEV%p*}"
fi
echo -e "${gray}Device:${reset} ${orange}${SMART_DEV}${reset}"

while true; do
    smart_err="$RUN_DIR/smartctl.err"
    : > "$smart_err"
    out="$(sudo smartctl -a -j "$SMART_DEV" 2> "$smart_err")"
    st=$?

    # smartctl bits 0-2 mean the command/device access itself failed.
    if (((st & 7) != 0)); then
        echo -e "${red}Error: smartctl could not reliably read ${SMART_DEV} (exit ${st}).${reset}"
        [[ -s "$smart_err" ]] && cat "$smart_err"
        while true; do
            echo -ne "${yellow}(r)etry SMART check or (e)xit script: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r) break ;;
                e)
                    echo -e "${red}Exiting script...${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                    ;;
            esac
        done
        continue
    fi

    parsed="$(printf '%s' "$out" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
nv = d.get("nvme_smart_health_information_log")
if not isinstance(nv, dict):
    raise SystemExit(2)
crit = nv.get("critical_warning")
if isinstance(crit, int):
    crit = f"0x{crit:02x}"
elif crit is None:
    crit = "NA"
else:
    crit = str(crit)
passed = d.get("smart_status", {}).get("passed")
passed = "yes" if passed is True else "no" if passed is False else "NA"
def v(name):
    x = nv.get(name)
    return "NA" if x is None else str(x)
print("|".join([crit, v("temperature"), v("available_spare"),
                v("available_spare_threshold"), v("percentage_used"),
                v("media_errors"), v("num_err_log_entries"), passed]))
')"
    parse_status=$?

    if ((parse_status != 0)); then
        echo -e "${red}Error: could not parse smartctl JSON output for ${SMART_DEV}.${reset}"
        while true; do
            echo -ne "${yellow}(r)etry SMART check or (e)xit script: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r) break ;;
                e)
                    echo -e "${red}Exiting script...${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                    ;;
            esac
        done
        continue
    fi

    IFS='|' read -r crit temp spare thresh used media_err err_log smart_passed <<< "$parsed"
    health_ok=true
    health_warn=false

    if [[ "$smart_passed" == "no" ]]; then
        health_ok=false
    fi
    if [[ "$spare" != "NA" && "$thresh" != "NA" ]] && ((spare < thresh)); then
        health_ok=false
    fi
    if [[ "$crit" == "NA" || "$crit" != "0x00" ]]; then
        health_warn=true
    fi
    if [[ "$media_err" != "NA" ]] && ((media_err > 0)); then
        health_warn=true
    fi

    {
        echo "SMART full stats:"
        echo "smartctl exit status: $st"
        echo "SMART overall passed: $smart_passed"
        echo "Critical Warning: $crit"
        echo "Temperature: $temp C"
        echo "Available Spare: $spare%  Threshold: $thresh%"
        echo "Percentage Used: $used%"
        echo "Media/Data Integrity Errors: $media_err"
        echo "Error Log Entries: $err_log"
        echo
    } >> "$log_path"

    if [[ "$health_ok" == false ]]; then
        echo -e "${red}SMART health looks BAD.${reset}"
        echo -e "${gray}SMART overall passed:${reset} ${orange}${smart_passed}${reset}"
        echo -e "${gray}Critical Warning:${reset} ${orange}${crit}${reset}"
        echo -e "${gray}Temperature:${reset} ${orange}${temp}${reset} C"
        echo -e "${gray}Available Spare:${reset} ${orange}${spare}${reset}%  Threshold:${reset} ${orange}${thresh}${reset}%"
        echo -e "${gray}Percentage Used:${reset} ${orange}${used}${reset}%"
        echo -e "${gray}Media/Data Integrity Errors:${reset} ${orange}${media_err}${reset}"
        echo -e "${gray}Error Log Entries:${reset} ${orange}${err_log}${reset}"
        while true; do
            echo -ne "${yellow}(r)etry SMART check or (e)xit script: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r) break ;;
                e)
                    echo -e "${red}Exiting script...${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                    ;;
            esac
        done
        continue
    fi

    if [[ "$health_warn" == true ]]; then
        echo -e "${yellow}SMART reports warnings. Backups recommended.${reset}"
        echo -e "${gray}SMART overall passed:${reset} ${orange}${smart_passed}${reset}"
        echo -e "${gray}Critical Warning:${reset} ${orange}${crit}${reset}"
        echo -e "${gray}Temperature:${reset} ${orange}${temp}${reset} C"
        echo -e "${gray}Available Spare:${reset} ${orange}${spare}${reset}%  Threshold:${reset} ${orange}${thresh}${reset}%"
        echo -e "${gray}Percentage Used:${reset} ${orange}${used}${reset}%"
        echo -e "${gray}Media/Data Integrity Errors:${reset} ${orange}${media_err}${reset}"
        echo -e "${gray}Error Log Entries:${reset} ${orange}${err_log}${reset}"
        echo -ne "${yellow}Proceed anyway? (y)es or (e)xit script: ${reset}"
        read -r go
        if [[ "${go,,}" != "y" ]]; then
            echo -e "${red}Exiting script...${reset}"
            exit 1
        fi
        break
    fi

    echo -e "${green}SMART OK (temp ${temp}C, used ${used}%)${reset}"
    break
done
ui_gap
echo -e "${cyan}Checking for Btrfs snapshots...${reset}"
if [[ ! -d "/.snapshots" ]]; then
    echo -e "${red}Error: /.snapshots not found.${reset}"
    echo -e "${yellow}Btrfs snapshots are not mounted/configured for root.${reset}"
    echo -e "${red}Exiting script...${reset}"
    read -r
    exit 1
fi

# Btrfs snapshots handling
SNAPPER_CONFIG="$(
    sudo snapper --csvout --separator '|' --no-headers list-configs --columns config,subvolume 2> /dev/null \
        | awk -F'|' '$2=="/"{print $1; exit}'
)"
SNAPPER_CONFIG="${SNAPPER_CONFIG:-root}"
cutoff_epoch="$(date -d '7 days ago' +%s)"

# Helper function: load all snapshots, sorted from newest to oldest.
# Interactive retry/exit handling stays in the main shell.
get_snapshots_sorted() {
    local out
    out="$(sudo snapper -c "$SNAPPER_CONFIG" --csvout --separator '|' --no-headers list --columns number,date,description 2> /dev/null)" || return 1

    mapfile -t all_snapshot_lines < <(
        printf '%s\n' "$out" \
            | awk -F'|' '$1 ~ /^[0-9]+$/ && $1 != "0" {print $1 "|" $2 "|" $3}' \
            | while IFS='|' read -r num sdate desc; do
                snap_epoch="$(date -d "$sdate" +%s 2> /dev/null || echo 0)"
                printf '%s|%s|%s|%s\n' "$snap_epoch" "$num" "$sdate" "$desc"
            done \
            | sort -nr
    )
    return 0
}

while true; do
    if get_snapshots_sorted; then
        break
    fi

    echo -e "${red}Error: snapper list failed (config: ${SNAPPER_CONFIG}).${reset}"
    while true; do
        echo -ne "${yellow}(r)etry or (e)xit script: ${reset}"
        read -r choice || exit 1
        case "${choice,,}" in
            r) break ;;
            e)
                echo -e "${red}Exiting script...${reset}"
                exit 1
                ;;
            *)
                echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                ;;
        esac
    done
done

recent_snapshot_found=false
if ((${#all_snapshot_lines[@]} > 0)); then
    echo -e "${cyan}All Btrfs snapshots (newest to oldest):${reset}"
    for line in "${all_snapshot_lines[@]}"; do
        IFS='|' read -r epoch num sdate desc <<< "$line"
        echo -e "${reset}${num}${reset}  ${sdate}  ${desc}"
        if ((epoch >= cutoff_epoch)); then
            recent_snapshot_found=true
        fi
    done
else
    echo -e "${yellow}No Btrfs snapshots found.${reset}"
fi

if [[ "$recent_snapshot_found" == true ]]; then
    echo -e "${green}Found Btrfs snapshot 7 days or newer, continuing...${reset}"
else
    echo -e "${yellow}No snapshots found from the last 7 days.${reset}"
    snapshot_desc="Update-$(date +%F_%H-%M-%S)"
    new_num=""
    while true; do
        echo -e "${cyan}Creating snapshot: ${orange}${snapshot_desc}${reset}"
        new_num="$(sudo snapper -c "$SNAPPER_CONFIG" create --description "$snapshot_desc" --print-number 2> /dev/null)"
        snap_status=$?
        if ((snap_status == 0)) && [[ "$new_num" =~ ^[0-9]+$ ]]; then
            echo -e "${green}Snapshot created: ${orange}#${new_num} ${snapshot_desc}${reset}"
            break
        fi
        echo -e "${red}Error: snapper snapshot creation failed.${reset}"
        while true; do
            echo -ne "${yellow}(r)etry snapshot or (e)xit script: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r) break ;;
                e)
                    echo -e "${red}Exiting script...${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                    ;;
            esac
        done
    done
    while true; do
        echo -e "${cyan}Updating GRUB config...${reset}"
        if sudo grub-mkconfig -o /boot/grub/grub.cfg; then
            echo -e "${green}GRUB updated successfully.${reset}"
            break
        fi
        echo -e "${red}Error: grub-mkconfig failed.${reset}"
        while true; do
            echo -ne "${yellow}(r)etry grub update or (e)xit script: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r) break ;;
                e)
                    echo -e "${red}Exiting script...${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Please answer with (r)etry or (e)xit.${reset}"
                    ;;
            esac
        done
    done
fi

# Safety gates passed; system modifications for dependency installation are now allowed.
approve_dependencies || exit 1

# Manjaro forum stats
CATEGORY_JSON="$RUN_DIR/category.json"
TOPIC_JSON="$RUN_DIR/topic.json"
if ! curl -fsSL --connect-timeout 10 --max-time 30 -A 'Mozilla/5.0' \
    "https://forum.manjaro.org/c/announcements/stable-updates/12.json" \
    -o "$CATEGORY_JSON"; then
    FIRST_TOPIC_URL=""
    TOPIC_JSON_URL=""
    VOTERS=0
    NO_ISSUE_VOTES=0
else
    FIRST_TOPIC_URL="$(
        python3 - "$CATEGORY_JSON" << 'PY' 2> /dev/null
import json,sys
d=json.load(open(sys.argv[1]))
topics=sorted(d["topic_list"]["topics"], key=lambda t: t.get("created_at",""), reverse=True)
for t in topics:
    if not t.get("pinned", False):
        print(f'https://forum.manjaro.org/t/{t["slug"]}/{t["id"]}')
        break
PY
    )"
    if [[ -n "$FIRST_TOPIC_URL" ]]; then
        TOPIC_JSON_URL="${FIRST_TOPIC_URL}.json"
        if curl -fsSL --connect-timeout 10 --max-time 30 -A 'Mozilla/5.0' "$TOPIC_JSON_URL" -o "$TOPIC_JSON"; then
            read -r VOTERS NO_ISSUE_VOTES <<< "$(
                python3 - "$TOPIC_JSON" << 'PY' 2> /dev/null
import json,sys
d=json.load(open(sys.argv[1]))
posts=d.get("post_stream",{}).get("posts",[])
poll=None
for p in posts:
    pls=p.get("polls") or []
    if pls:
        poll=pls[0]
        break
if not poll:
    print("0 0"); raise SystemExit
voters=int(poll.get("voters",0) or 0)
no_issue=0
for opt in poll.get("options",[]):
    txt=(opt.get("html","") or "").lower()
    if "no issu" in txt or "smooth" in txt:
        no_issue=int(opt.get("votes",0) or 0)
        break
print(voters, no_issue)
PY
            )"
            VOTERS="${VOTERS:-0}"
            NO_ISSUE_VOTES="${NO_ISSUE_VOTES:-0}"
        else
            VOTERS=0
            NO_ISSUE_VOTES=0
        fi
    else
        TOPIC_JSON_URL=""
        VOTERS=0
        NO_ISSUE_VOTES=0
    fi
fi
if [[ -n "$VOTERS" && "$VOTERS" -ne 0 ]]; then
    NO_ISSUE_PERCENT=$(((100 * NO_ISSUE_VOTES + VOTERS / 2) / VOTERS))
    PERCENT_TEXT="${NO_ISSUE_PERCENT}"
else
    NO_ISSUE_PERCENT=-1
    PERCENT_TEXT="N/A"
fi
ui_gap
echo -e "${gray}No issue:${reset} ${orange}${PERCENT_TEXT}%${reset}  ${gray}Total votes:${reset} ${orange}${VOTERS:-0}${reset}"
get_gnome_version() {
    local version
    version="$(gnome-shell --version 2> /dev/null | awk 'NF {print $NF; exit}')"
    if [[ -n "$version" ]]; then
        printf '%s\n' "$version"
        return 0
    fi

    pacman -Q gnome-shell 2> /dev/null \
        | awk '{v=$2; sub(/^[0-9]+:/,"",v); sub(/-[^-]+$/,"",v); sub(/\+.*/,"",v); print v}'
}

gnome_version_before="$(get_gnome_version)"

aur_count=$(pacman -Qm | wc -l)
extensions_count="N/A"
flatpak_count="N/A"
if command -v gext >/dev/null; then extensions_count=$(gext list | wc -l); fi
if command -v flatpak >/dev/null; then flatpak_count=$(flatpak list --app --columns=application | wc -l); fi

read total used avail <<< $(df / --block-size=1 | awk 'NR==2 {print $2, $3, $4}')
percent=$(awk -v u="$used" -v t="$total" 'BEGIN { printf "%.1f", (u/t)*100 }')
used_gb=$(awk -v u="$used" 'BEGIN { printf "%.1f", u/1e9 }')
explicit_count=$(pacman -Qe | wc -l)

echo -e "${gray}AUR:${reset} ${orange}${aur_count}${reset}  ${gray}Extensions:${reset} ${orange}${extensions_count}${reset}  ${gray}Flatpaks:${reset} ${orange}${flatpak_count}${reset}"
echo -e "${gray}Disk used:${reset} ${orange}${used_gb}GB${reset} (${percent}% full)  ${gray}Programs:${reset} ${orange}${explicit_count}${reset}"
echo -e "${gray}GNOME:${reset} ${orange}${gnome_version_before}${reset}"

# Run a command with consistent logging and error handling.
# Shows status, captures failures, and preserves exit codes.
run_command() {
    local pretty="$*"
    ui_gap
    echo -e "${cyan}Running:${reset} ${orange}${pretty}${reset}"
    if (($# == 0)); then
        echo -e "${red}Error: run_command called with no arguments.${reset}"
        return 1
    fi
    local status=0
    "$@"
    status=$?
    if ((status != 0)); then
        echo -e "${red}Error: Command '${pretty}' failed with exit code ${status}${reset}"
        return 1
    fi
    echo -e "${green}Command '${pretty}' completed successfully.${reset}"
    return 0
}

# Helper function: prompt_for_db_lock_resolution.
# Never unlink a database lock based on a negative fuser result.
prompt_for_db_lock_resolution() {
    local choice
    while [[ -e /var/lib/pacman/db.lck || -L /var/lib/pacman/db.lck ]]; do
        echo "Pacman database is locked. No lock will be removed automatically." >/dev/tty
        if command -v fuser >/dev/null; then
            sudo fuser -v /var/lib/pacman/db.lck >/dev/tty 2>&1 ||
                echo "Owner unknown. This does not prove a stale lock." >/dev/tty
        fi
        read -rp "Check the package manager. (r)etry or (e)xit: " choice </dev/tty || exit 1
        case "${choice,,}" in
            r) sleep 5 ;;
            e) exit 1 ;;
        esac
    done
}
if ((NO_ISSUE_PERCENT < 88 || VOTERS < 100)); then
    echo -ne "${yellow}Low 'No issue' percentage or low Voters count. (y)es to open Manjaro topic or any other key to continue: ${reset}"
    read -r REPLY || exit 1
    if [[ "${REPLY,,}" == "y" ]]; then
        xdg-open "$FIRST_TOPIC_URL" > /dev/null 2>&1 &
    fi

fi
echo -ne "${yellow}Proceed with the update? (n)o or any other key: ${reset}"
read -r update || exit 1
if [[ "${update,,}" = "n" ]]; then
    exit
fi

ui_gap

echo -e "${purple}$(printf '%*s' 49 '' | tr ' ' '-') Mirrors refresh $(printf '%*s' 49 '' | tr ' ' '-')${reset}"

# Refresh and validate mirror configuration for stable updates.
# Rebuilds a sane mirrorlist and warns if the result is too small.
refresh_mirrors=true
MIRRORLIST="/etc/pacman.d/mirrorlist"
if [[ -f "$MIRRORLIST" ]]; then
    mirrorlist_age=$(($(date +%s) - $(stat -c %Y "$MIRRORLIST")))
    if ((mirrorlist_age < 7200)); then
        ui_gap
        echo -ne "${yellow}Mirrorlist refreshed within the last 2 hours. (r)efresh anyway or any other key to continue: ${reset}"
        read -r mirror_recent_choice || exit 1
        if [[ "${mirror_recent_choice,,}" != "r" ]]; then
            refresh_mirrors=false
        fi
    fi
fi
if [[ "$refresh_mirrors" == true ]]; then
    while true; do
        if run_command sudo pacman-mirrors --fasttrack 20 --api --protocols all --set-branch stable; then
            MIRRORLIST="/etc/pacman.d/mirrorlist"
            mirror_count=$(grep -c '^Server *= *' "$MIRRORLIST")
            echo -e "${gray}Mirrors saved:${reset} ${orange}$mirror_count${reset}"
            if ((mirror_count >= 6)); then
                break
            else
                if [[ -z "${mirror_prompt_shown:-}" ]]; then
                    echo -ne "${yellow}Saved mirrors are less than 6.  (o)pen Manjaro status of mirrors page, or any other key to continue: ${reset}"
                    read -r open_status || exit 1
                    if [[ "${open_status,,}" == "o" ]]; then
                        xdg-open "https://repo.manjaro.org/" > /dev/null 2>&1 &
                    fi
                    mirror_prompt_shown=1
                fi
                echo -e "${yellow}Mirror count too low.${reset}"
            fi
        else
            echo -e "${red}Failed to refresh mirrors.${reset}"
        fi
        while true; do
            echo -ne "${yellow}(r)etry Fasttrack  (u)se Global mirrors  (c)ontinue script  or (e)xit: ${reset}"
            read -r choice || exit 1
            case "${choice,,}" in
                r)
                    break # restart fasttrack attempt
                    ;;
                u)
                    if run_command sudo pacman-mirrors --country all --api --protocols all --set-branch stable; then
                        MIRRORLIST="/etc/pacman.d/mirrorlist"
                        mirror_count=$(grep -c '^Server *= *' "$MIRRORLIST")
                        echo -e "${gray}Mirrors saved:${reset} ${orange}$mirror_count${reset}"
                        if ((mirror_count >= 6)); then
                            break 2 # done with mirror setup, exit both loops
                        else
                            echo -e "${yellow}Mirror count too low.${reset}"
                        fi
                    else
                        echo -e "${red}Global mirrors refresh failed.${reset}"
                    fi
                    ;;
                c)
                    echo -e "${yellow}Continuing script despite mirror issues...${reset}"
                    break 2 # break out of both loops, continue script
                    ;;
                e)
                    echo -e "${red}Exiting.${reset}"
                    exit 1
                    ;;
                *)
                    echo -e "${yellow}Invalid choice. Please try again.${reset}"
                    ;;
            esac
        done
    done
fi

((++current_step))
show_progress $current_step $total_steps
ui_gap
echo -e "${purple}$(printf '%*s' 48 '' | tr ' ' '-') Packages updates $(printf '%*s' 49 '' | tr ' ' '-')${reset}"
ui_gap

# Shared recovery state for the initial database refresh and the repo transaction.
# One automatic Fasttrack retry per script run; manual refresh remains available.
repo_auto_refresh_used=false
repo_needs_preflight=true

refresh_repo_mirrors() {
    local count
    repo_needs_preflight=true
    if ! run_command sudo pacman-mirrors --fasttrack 20 --api --protocols all --set-branch stable; then
        echo -e "${red}Mirror refresh failed.${reset}"
        return 1
    fi
    count=$(grep -c '^Server *= *' "$MIRRORLIST" 2>/dev/null) || true
    count=${count:-0}
    echo -e "${gray}Mirrors saved:${reset} ${orange}$count${reset}"
    if ((count < 6)); then
        echo -e "${yellow}Mirror count too low; automatic retry stopped.${reset}"
        return 1
    fi
    return 0
}

# Classify actual diagnostic lines, not package names or command-line arguments.
# A missing keyring package download is a mirror error, not a PGP error.
repo_failure_kind() {
    local diagnostics="$1"
    local download_pattern='failed retrieving file|failed to retrieve some files|failed to retrieve files|the requested URL returned error: (404|503)|connection timed out|operation timed out|could not resolve host|failed to connect to|connection reset by peer|SSL connect error|transfer closed with outstanding read data|download library error'
    local pgp_pattern='signature.*(could not be verified|invalid|unknown|revoked|failed)|invalid.*signature|failed to verify signature|PGP signature|keyring.*(not writable|not found|corrupt|invalid|not initialized)|gpgme|gpg:|public key|unknown trust|marginal trust|trust database|expired key|revoked key'
    if grep -viE "$download_pattern" "$diagnostics" | grep -qiE "$pgp_pattern"; then
        printf '%s\n' pgp
    elif grep -qiE "$download_pattern" "$diagnostics"; then
        printf '%s\n' mirror
    else
        printf '%s\n' other
    fi
}

# Return success only when the user/automatic recovery wants another attempt.
# Any mirror or database change invalidates the previous dry run.
recover_repo_failure() {
    local diagnostics="$1" kind ans
    kind=$(repo_failure_kind "$diagnostics")
    if [[ "$kind" == pgp ]]; then
        echo -e "${red}PGP / signature error detected.${reset}"
        echo -e "${yellow}Choose recovery action:${reset}"
        echo "  [r] Refresh keyring (non-destructive)"
        echo "  [n] Back up and rebuild keyring"
        echo "  [e] Exit"
        read -rp "> " ans || return 1
        case "${ans,,}" in
            r)
                echo "Refreshing installed keyrings..."
                repo_needs_preflight=true
                sudo pacman-key --populate archlinux manjaro &&
                    sudo pacman-key --refresh-keys || {
                    echo "Keyring refresh failed. Stopping." >&2
                    return 1
                }
                return 0 ;;
            n)
                local ring=/etc/pacman.d/gnupg
                [[ -d "$ring" && ! -L "$ring" ]] || { echo "Expected a real keyring directory." >&2; return 1; }
                KEY_BACKUP=$(sudo mktemp -d /etc/pacman.d/keyring-backup.XXXXXXXXXX) || return 1
                echo "Original keyring backup: $KEY_BACKUP/gnupg"
                # The exit trap also handles interruptions during the rebuild.
                KEY_REBUILD_PENDING=true
                if ! sudo mv -T -- "$ring" "$KEY_BACKUP/gnupg"; then
                    KEY_REBUILD_PENDING=false
                    echo "Cannot save original keyring. Aborting." >&2
                    return 1
                fi
                if sudo pacman-key --init && sudo pacman-key --populate archlinux manjaro &&
                   sudo pacman-key --list-keys >/dev/null; then
                    KEY_REBUILD_PENDING=false
                    repo_needs_preflight=true
                    return 0
                fi
                echo "Keyring rebuild failed." >&2
                restore_keyring || echo "Recovery required: $KEY_BACKUP/gnupg" >&2
                return 1 ;;
            e) echo -e "${red}Aborting.${reset}"; return 1 ;;
            *) echo -e "${red}Invalid choice. Aborting.${reset}"; return 1 ;;
        esac
    fi

    if [[ "$kind" == mirror ]]; then
        echo -e "${red}Mirror / download error detected.${reset}"
        if [[ "$repo_auto_refresh_used" == false ]]; then
            repo_auto_refresh_used=true
            echo -e "${cyan}Trying one automatic Fasttrack refresh and retry...${reset}"
            if refresh_repo_mirrors; then
                return 0
            fi
        fi
    else
        echo -e "${red}Pacman failed (non-PGP error).${reset}"
    fi

    while true; do
        echo -e "${yellow}Choose action:${reset}"
        echo "  [r] Retry"
        echo "  [m] Refresh mirrors and retry"
        echo "  [e] Exit"
        read -rp "> " ans || return 1
        case "${ans,,}" in
            r) return 0 ;;
            m) if refresh_repo_mirrors; then return 0; fi ;;
            e) return 1 ;;
            *) echo -e "${yellow}Invalid choice. Please answer r, m or e.${reset}" ;;
        esac
    done
}

# Refresh databases and preview the transaction before any repo upgrade.
# Re-run this gate after recovery changes the mirrorlist or databases.
repo_preflight() {
    local diagnostics="$RUN_DIR/repo_preflight.err"
    local updates plan total_bytes planned_count query_status update
    local threshold_bytes=$((300 * 1024 * 1024))
    local -a repo_up=()
    repo_needs_preflight=true
    # Keep sync databases isolated until the user accepts. Read the actual
    # installed package inventory through the local symlink, as checkupdates does.
    if [[ -z "$PREVIEW_DB" ]]; then
        PREVIEW_DB=$(sudo mktemp -d /var/tmp/manjaro-preview.XXXXXXXXXX) || return 1
        sudo ln -s /var/lib/pacman/local "$PREVIEW_DB/local" &&
            sudo chmod 755 "$PREVIEW_DB" || return 1
    fi
    local -a preview=(sudo env LC_ALL=C pacman --dbpath "$PREVIEW_DB" --logfile /dev/null)
    while true; do
        ui_gap
        echo -e "${cyan}Estimating download size (isolated database)...${reset}"
        prompt_for_db_lock_resolution
        : > "$diagnostics"
        if ! "${preview[@]}" -Syy --noconfirm >/dev/null 2>"$diagnostics"; then
            cat "$diagnostics"
            echo -e "${red}Repository database refresh failed.${reset}"
            recover_repo_failure "$diagnostics" || return 1
            continue
        fi
        [[ ! -s "$diagnostics" ]] || cat "$diagnostics"

        updates=$("${preview[@]}" -Qu 2>"$diagnostics")
        query_status=$?
        # Pacman may return 1 with no output when there are no upgrades.
        if ((query_status != 0)) && ! { ((query_status == 1)) && [[ -z "$updates" && ! -s "$diagnostics" ]]; }; then
            cat "$diagnostics"
            echo -e "${red}Could not list repo updates.${reset}"
            recover_repo_failure "$diagnostics" || return 1
            continue
        fi
        [[ ! -s "$diagnostics" ]] || cat "$diagnostics"
        repo_up=()
        [[ -z "$updates" ]] || mapfile -t repo_up <<< "$updates"

        # Always resolve the full transaction, including replacements/new dependencies.
        # Tagged numeric output prevents unrelated text from affecting the byte count.
        if ! plan=$("${preview[@]}" -Sup --needed --noconfirm --print-format 'PLAN:%n %v %s' "${MISSING_REPO_PKGS[@]}" 2>"$diagnostics"); then
            cat "$diagnostics"
            echo -e "${red}Could not calculate repo update size.${reset}"
            recover_repo_failure "$diagnostics" || return 1
            continue
        fi
        [[ ! -s "$diagnostics" ]] || cat "$diagnostics"
        if ! read -r planned_count total_bytes <<< "$(awk '
            /^PLAN:/ {
                if (NF != 3 || $3 !~ /^[0-9]+$/) { bad=1; next }
                n++; s+=$3
            }
            END { if (bad) exit 1; printf "%d %.0f\n", n, s }
        ' <<< "$plan")" || [[ ! "$planned_count" =~ ^[0-9]+$ || ! "$total_bytes" =~ ^[0-9]+$ ]]; then
            echo -e "${red}Invalid repo transaction size output.${reset}"
            : > "$diagnostics"
            recover_repo_failure "$diagnostics" || return 1
            continue
        fi
        if ((planned_count == 0 && ${#repo_up[@]} > 0)) && grep -qvE '\[ignored\][[:space:]]*$' <<< "$updates"; then
            echo -e "${red}No transaction targets returned for available repo updates.${reset}"
            : > "$diagnostics"
            recover_repo_failure "$diagnostics" || return 1
            continue
        fi

        echo -e "${gray}Packages to update (repo):${reset} ${orange}${#repo_up[@]}${reset}"
        if ((${#repo_up[@]})); then
            printf '%s\n' "${repo_up[@]}" | sed 's/^/  - /'
        fi
        if ((planned_count != ${#repo_up[@]})); then
            echo -e "${gray}Full transaction targets (including replacements/dependencies):${reset} ${orange}${planned_count}${reset}"
            printf '%s\n' "$plan" | awk '/^PLAN:/ {sub(/^PLAN:/,"",$1); print "  - " $1 " " $2}'
        fi
        awk -v b="$total_bytes" -v gray="$gray" -v orange="$orange" -v reset="$reset" 'BEGIN{printf "%sEstimated download size (repo):%s %s%.2f MiB%s\n", gray, reset, orange, b/1024/1024, reset}'
        if ((total_bytes >= threshold_bytes)); then
            echo -ne "${yellow}Proceed with the update? (n)o or any other key: ${reset}"
            read -rp "" update || return 1
            [[ "${update,,}" != "n" ]] || return 1
        fi
        repo_needs_preflight=false
        return 0
    done
}

repo_preflight || exit 1

# Resolve a package name against the synced Manjaro repository index.
# Only a whole package-name match counts; loose substring matching gives false positives.
repo_exact_package_name() {
    local wanted="$1"
    local repo_file="${2:-$RUN_DIR/repo_pkgs.txt}"
    [[ -n "$wanted" && -f "$repo_file" ]] || return 1
    LC_ALL=C awk -v wanted="$wanted" '
        tolower($0) == tolower(wanted) { print; found=1; exit }
        END { if (!found) exit 1 }
    ' "$repo_file"
}

# Helper function: replace_aur_with_repo.
replace_aur_with_repo() {
    ui_gap
    echo -e "${cyan}Checking for AUR packages that now exist in Manjaro repos...${reset}"

    local exclude_file="$HOME/.aur_excluded_pkg"
    if [[ -L "$exclude_file" ]] || ! touch "$exclude_file" || [[ ! -f "$exclude_file" || ! -r "$exclude_file" ]]; then
        issue "Exclusion list unavailable. Replacement skipped: $exclude_file"
        return 0
    fi

    declare -A excluded=()
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        excluded["$line"]=1
    done < "$exclude_file"

    local default_suffixes=(
        "-git" "-bin" "-vcs" "-aur" "-devel" "-nightly" "-wayland" "-stable" "-legacy"
        "-nox" "-gtk2" "-gtk3" "-gtk4" "-qt4" "-qt5" "-qt6" "-beta" "-alpha"
    )
    local suffixes=("${default_suffixes[@]}")

    if [[ ! -f "$RUN_DIR/repo_pkgs.txt" ]]; then
        echo "Repo list unavailable. Skipping package replacements."
        return 0
    fi

    mapfile -t repo_pkgs < "$RUN_DIR/repo_pkgs.txt"
    local foreign rc
    foreign=$(pacman -Qmq 2>"$RUN_DIR/foreign.err")
    rc=$?
    if ((rc != 0)) && ! { ((rc == 1)) && [[ -z "$foreign" && ! -s "$RUN_DIR/foreign.err" ]]; }; then
        issue "Foreign package inventory unavailable. Replacement skipped."
        return 0
    fi
    local -a aur_pkgs=()
    [[ -z "$foreign" ]] || mapfile -t aur_pkgs <<< "$foreign"

    if ((${#aur_pkgs[@]} == 0)); then
        echo -e "${green}No AUR packages detected. Nothing to check.${reset}"
        return 0
    fi

    # Shared replacement list (parent scope)
    local -a to_replace=()

    # Helper function: add_to_exclude_file.
    add_to_exclude_file() {
        local pkg="$1"
        if ! grep -qxF "$pkg" "$exclude_file"; then
            printf '%s\n' "$pkg" >> "$exclude_file"
        fi
        excluded["$pkg"]=1
    }

    # Helper function: fuzzy_match.
    fuzzy_match() {
        local aur_pkg="$1"
        local aur_base="$2"
        local aur_base_esc
        aur_base_esc=$(printf '%s' "$aur_base" | sed -e 's/[][(){}.^$*+?|\\]/\\&/g')

        mapfile -t matches < <(
            printf '%s\n' "${repo_pkgs[@]}" \
                | grep -iE "(^|[-_])${aur_base_esc}($|[-_])"
        )

        if ((${#matches[@]} == 0)); then
            echo ""
            return
        fi

        {
                echo -e "${yellow}Fuzzy matches for '$aur_base' (from AUR '$aur_pkg'):${reset}"
            local i=1
            for match in "${matches[@]}"; do
                echo " [$i] $match"
                ((i++))
            done
            echo " [0] Skip"
            echo " [x] Exclude '$aur_pkg' permanently"
        } > /dev/tty

        local choice
        while true; do
            echo -ne "${yellow}Choose number / 0 / x: ${reset}" > /dev/tty
            read -r choice < /dev/tty || return 1
            if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 0 && choice < i)); then
                break
            elif [[ "${choice,,}" == "x" ]]; then
                break
            fi
        done

        if [[ "${choice,,}" == "x" ]]; then
            add_to_exclude_file "$aur_pkg"
            echo ""
        elif ((choice == 0)); then
            echo ""
        else
            echo "${matches[choice - 1]}"
        fi
    }

    # Helper function: find_aur_replacements.
    find_aur_replacements() {
        local aur_pkgs=("$@")
        to_replace=() # reset shared array

        for aur in "${aur_pkgs[@]}"; do
            if [[ -n "${excluded[$aur]:-}" ]]; then
                echo -e "Excluded from replacement (persistent):${gray} ${aur}${reset}"
                continue
            fi

            local base="$aur"
            for suf in "${suffixes[@]}"; do
                if [[ "$aur" == *"$suf" ]]; then
                    base="${aur%"$suf"}"
                    break
                fi
            done

            local exact_repo_pkg
            if exact_repo_pkg="$(repo_exact_package_name "$base")"; then
                echo -e "${cyan}Exact repo match:${reset} ${orange}${aur}${reset} -> ${orange}${exact_repo_pkg}${reset}" > /dev/tty
                local choice
                while true; do
                    echo -ne "${yellow}[1] Replace  [0] Skip  [x] Exclude permanently (Enter=1): ${reset}" > /dev/tty
                    read -r choice < /dev/tty || return 1
                    case "${choice,,}" in
                        1 | "") to_replace+=("$aur|$exact_repo_pkg"); break ;;
                        0) break ;;
                        x) add_to_exclude_file "$aur"; break ;;
                        *) echo -e "${yellow}Invalid choice. Try again.${reset}" > /dev/tty ;;
                    esac
                done
            else
                local matched_pkg
                matched_pkg="$(fuzzy_match "$aur" "$base")"
                [[ -n "$matched_pkg" ]] && to_replace+=("$aur|$matched_pkg") || true
            fi
        done
    }

    find_aur_replacements "${aur_pkgs[@]}" || return 1

    local valid_replace=()
    for entry in "${to_replace[@]}"; do
        local aur="${entry%%|*}"
        local base="${entry##*|}"
        [[ -n "$aur" && -n "$base" ]] && valid_replace+=("$entry")
    done

    if ((${#valid_replace[@]} == 0)); then
        echo -e "${green}No AUR packages found in official repos (after exclusions). Nothing to replace.${reset}"
        return 0
    fi

    echo -e "${yellow}The following AUR packages are now in the official repos:${reset}"
    printf "%-30s %-30s\n" "AUR Package" "Repo Package"
    printf "%-30s %-30s\n" "-----------" "------------"

    for entry in "${valid_replace[@]}"; do
        local aur="${entry%%|*}"
        local base="${entry##*|}"
        printf "%-30s %-30s\n" "$aur" "$base"
    done

    echo -ne "${yellow}Proceed with replacing them? (y)es or any other key to skip: ${reset}"
    read -r choice < /dev/tty || return 1

    if [[ "$choice" =~ ^[Yy]$ ]]; then
        local failed_count=0
        for entry in "${valid_replace[@]}"; do
            local aur="${entry%%|*}"
            local base="${entry##*|}"

            # Pacman handles declared conflicts in the same transaction. Do not
            # remove the foreign package and attempt a speculative reinstall.
            prompt_for_db_lock_resolution
            if ! run_command sudo pacman -S --needed "$base" ||
               ! pacman -Qq -- "$base" >/dev/null; then
                ((failed_count++))
                issue "Installation of $base failed or was cancelled. Check $aur."
                pacman -Qq -- "$aur" >/dev/null || return 1
                continue
            fi
            if pacman -Qq -- "$aur" &>/dev/null; then
                echo "Both packages are installed. Review removal of $aur."
                if ! run_command sudo pacman -R -- "$aur"; then
                    ((failed_count++))
                    issue "Keeping both $aur and $base."
                    continue
                fi
            fi
            echo -e "${green}Replaced $aur with $base.${reset}"
        done

        if ((failed_count == 0)); then
            echo -e "${green}All replacements completed.${reset}"
        else
            echo -e "${yellow}Replacement pass completed with ${failed_count} incomplete replacement(s).${reset}"
        fi
    else
        echo -e "${yellow}Replacement operation skipped by user.${reset}"
    fi
    return 0
}

# Use the same Flatpak-to-package name normalization for prompts and summary.
flatpak_repo_basename() {
    local appid="$1"
    local last="${appid##*.}"
    local base="$last"
    case "$last" in
        Client | client | Desktop | desktop | App | app)
            local prev="${appid%.*}"
            base="${prev##*.}"
            ;;
    esac
    local suf
    local -a suffixes=(
        "-git" "-bin" "-vcs" "-aur" "-devel" "-nightly" "-wayland" "-stable" "-legacy"
        "-nox" "-gtk2" "-gtk3" "-gtk4" "-qt4" "-qt5" "-qt6" "-beta" "-alpha"
    )
    for suf in "${suffixes[@]}"; do
        if [[ "$base" == *"$suf" ]]; then
            base="${base%"$suf"}"
            break
        fi
    done
    printf '%s\n' "$base"
}

# Helper function: replace_flatpaks_with_repo.
replace_flatpaks_with_repo() {
    ui_gap
    echo -e "${cyan}Checking for Flatpak apps that also exist as Manjaro repo packages...${reset}"

    local exclude_file="$HOME/.flatpak_excluded_app"
    if [[ -L "$exclude_file" ]] || ! touch "$exclude_file" || [[ ! -f "$exclude_file" || ! -r "$exclude_file" ]]; then
        issue "Exclusion list unavailable. Replacement skipped: $exclude_file"
        return 0
    fi

    local -a to_replace=()
    declare -A excluded=()
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        excluded["$line"]=1
    done < "$exclude_file"

    if [[ ! -f "$RUN_DIR/repo_pkgs.txt" ]]; then
        echo "Repo list unavailable. Skipping package replacements."
        return 0
    fi

    mapfile -t repo_pkgs < "$RUN_DIR/repo_pkgs.txt"

    local listing
    listing=$(LC_ALL=C flatpak list --app --columns=application,origin,installation) ||
        { issue "Flatpak inventory unavailable. Replacement skipped."; return 0; }
    mapfile -t flatpak_rows < <(awk 'NF==3 && ($3=="user" || $3=="system") {print $1 "|" $2 "|" $3}' <<< "$listing" | sort -u)

    if ((${#flatpak_rows[@]} == 0)); then
        echo -e "${green}No Flatpaks detected. Nothing to check.${reset}"
        return 0
    fi

    # --- Flatpak-scoped helper functions ---

    fp_add_to_exclude_file() {
        local appid="$1"
        if ! grep -qxF "$appid" "$exclude_file"; then
            printf '%s\n' "$appid" >> "$exclude_file"
        fi
        excluded["$appid"]=1
    }

    fp_fuzzy_match() {
        local appid="$1"
        local base="$2"
        local base_esc
        base_esc=$(printf '%s' "$base" | sed -e 's/[][(){}.^$*+?|\\]/\\&/g')

        mapfile -t matches < <(
            printf '%s\n' "${repo_pkgs[@]}" | grep -iE "(^|[-_])${base_esc}($|[-_])"
        )

        if ((${#matches[@]} == 0)); then
            echo ""
            return
        fi

        {
                echo -e "${yellow}Fuzzy matches for '$base' (from Flatpak '$appid'):${reset}"
            local i=1
            for match in "${matches[@]}"; do
                echo " [$i] $match"
                ((i++))
            done
            echo " [0] Skip"
            echo " [x] Exclude '$appid' permanently"
        } > /dev/tty

        local choice
        while true; do
            echo -ne "${yellow}Choose number / 0 / x: ${reset}" > /dev/tty
            read -r choice < /dev/tty || return 1
            if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 0 && choice < i)); then
                break
            elif [[ "${choice,,}" == "x" ]]; then
                break
            fi
        done

        if [[ "${choice,,}" == "x" ]]; then
            fp_add_to_exclude_file "$appid"
            echo ""
        elif ((choice == 0)); then
            echo ""
        else
            echo "${matches[choice - 1]}"
        fi
    }

    fp_find_flatpak_replacements() {
        local rows=("$@")
        to_replace=()
        local row appid origin install base matched_pkg

        for row in "${rows[@]}"; do
            appid="${row%%|*}"
            origin="${row#*|}"
            origin="${origin%%|*}"
            install="${row##*|}"

            if [[ -n "${excluded[$appid]:-}" ]]; then
                echo -e "Excluded from replacement (persistent):${gray} ${appid}${reset}"
                continue
            fi

            base="$(flatpak_repo_basename "$appid")"

            local exact_repo_pkg
            if exact_repo_pkg="$(repo_exact_package_name "$base")"; then
                echo -e "${cyan}Exact repo match:${reset} ${orange}${appid}${reset} -> ${orange}${exact_repo_pkg}${reset}" > /dev/tty
                local choice
                while true; do
                    echo -ne "${yellow}[1] Replace  [0] Skip  [x] Exclude permanently (Enter=1): ${reset}" > /dev/tty
                    read -r choice < /dev/tty || return 1
                    case "${choice,,}" in
                        1 | "") to_replace+=("$appid|$origin|$install|$exact_repo_pkg"); break ;;
                        0) break ;;
                        x) fp_add_to_exclude_file "$appid"; break ;;
                        *) echo -e "${yellow}Invalid choice. Try again.${reset}" > /dev/tty ;;
                    esac
                done
            else
                matched_pkg="$(fp_fuzzy_match "$appid" "$base")"
                [[ -n "$matched_pkg" ]] && to_replace+=("$appid|$origin|$install|$matched_pkg") || true
            fi
        done
    }

    fp_find_flatpak_replacements "${flatpak_rows[@]}" || return 1

    local valid_replace=()
    local entry appid origin install repo_pkg

    for entry in "${to_replace[@]}"; do
        appid="$(cut -d'|' -f1 <<< "$entry")"
        origin="$(cut -d'|' -f2 <<< "$entry")"
        install="$(cut -d'|' -f3 <<< "$entry")"
        repo_pkg="$(cut -d'|' -f4- <<< "$entry")"
        [[ -n "$appid" && -n "$repo_pkg" ]] && valid_replace+=("$entry")
    done

    if ((${#valid_replace[@]} == 0)); then
        echo -e "${green}No Flatpaks found with matching Manjaro repo packages (after exclusions). Nothing to replace.${reset}"
        return 0
    fi

    echo -e "${yellow}The following Flatpaks appear to exist as Manjaro repo packages:${reset}"
    printf "%-45s %-8s %-20s %-30s\n" "Flatpak AppID" "Scope" "Origin" "Repo Package"
    printf "%-45s %-8s %-20s %-30s\n" "-----------" "-----" "------" "------------"

    for entry in "${valid_replace[@]}"; do
        appid="$(cut -d'|' -f1 <<< "$entry")"
        origin="$(cut -d'|' -f2 <<< "$entry")"
        install="$(cut -d'|' -f3 <<< "$entry")"
        repo_pkg="$(cut -d'|' -f4- <<< "$entry")"
        printf "%-45s %-8s %-20s %-30s\n" "$appid" "$install" "${origin:-NA}" "$repo_pkg"
    done

    echo -ne "${yellow}Proceed with replacing them? (y)es or any other key to skip: ${reset}"
    read -r choice < /dev/tty || return 1

    if [[ "$choice" =~ ^[Yy]$ ]]; then
        local failed_count=0
        for entry in "${valid_replace[@]}"; do
            appid="$(cut -d'|' -f1 <<< "$entry")"
            origin="$(cut -d'|' -f2 <<< "$entry")"
            install="$(cut -d'|' -f3 <<< "$entry")"
            repo_pkg="$(cut -d'|' -f4- <<< "$entry")"

            prompt_for_db_lock_resolution
            if ! run_command sudo pacman -S --needed "$repo_pkg" ||
               ! pacman -Qq -- "$repo_pkg" >/dev/null; then
                ((failed_count++))
                issue "Native installation failed or cancelled. Keeping $appid."
                continue
            fi
            # Do not delete user data. Retain the old app if removal fails.
            local -a remove_cmd=(flatpak --user uninstall --app)
            [[ "$install" == system ]] && remove_cmd=(sudo flatpak --system uninstall --app)
            if ! run_command "${remove_cmd[@]}" "$appid"; then
                ((failed_count++))
                issue "Native package installed. Check remaining Flatpak $appid."
                continue
            fi
            MIGRATED_APPS["$appid"]=1
            echo -e "${green}Installed $repo_pkg. Data retained in ~/.var/app/$appid.${reset}"
        done
        if ((failed_count == 0)); then
            echo -e "${green}All Flatpak replacements completed.${reset}"
        else
            echo -e "${yellow}Flatpak replacement pass completed with ${failed_count} incomplete replacement(s).${reset}"
        fi
    else
        echo -e "${yellow}Replacement operation skipped by user.${reset}"
    fi
    return 0
}

# Orchestrate the full update flow across pacman, AUR, and Flatpak.
perform_updates() {
    # ---- Pacman repo update loop (hard gate) ----
    while true; do
        if [[ "$repo_needs_preflight" == true ]]; then
            repo_preflight || return 1
        fi
        prompt_for_db_lock_resolution
        local pacman_tmp_log="$RUN_DIR/pacman_attempt.log"
        local pacman_stderr_log="$RUN_DIR/pacman_stderr.log"
        : > "$pacman_tmp_log"
        : > "$pacman_stderr_log"

        local pacman_log="/var/log/pacman.log"
        local log_start
        log_start=$(wc -l < "$pacman_log" 2> /dev/null || echo 0)

        ui_gap

        # Preserve Pacman's terminal output while capturing its actual stderr.
        # Keep the tee descriptor open until Pacman exits, then wait for tee
        # before classifying errors so no PGP message can be missed.
        local pacman_stderr_fd pacman_stderr_tee_pid
        exec {pacman_stderr_fd}> >(tee "$pacman_stderr_log" >&4)
        pacman_stderr_tee_pid=$!
        echo -e "${cyan}Running:${reset} ${orange}sudo pacman -Syyu --needed --noconfirm ${MISSING_REPO_PKGS[*]}${reset}"
        sudo env LC_ALL=C pacman -Syyu --needed --noconfirm "${MISSING_REPO_PKGS[@]}" >&3 2>&"$pacman_stderr_fd"
        local status=$?
        exec {pacman_stderr_fd}>&-
        if ! wait "$pacman_stderr_tee_pid"; then
            echo -e "${yellow}Warning: could not fully capture Pacman stderr; using pacman.log as fallback.${reset}"
        fi
        if ((status == 0)); then
            echo -e "${green}Command 'sudo pacman -Syyu --needed --noconfirm' completed successfully.${reset}"
        else
            echo -e "${red}Command 'sudo pacman -Syyu --needed --noconfirm' failed with exit code ${status}.${reset}"
        fi

        # Both the pacman transaction log and the terminal error stream can
        # carry useful diagnostics. The original terminal output is unchanged.
        if [[ -r "$pacman_log" ]]; then
            tail -n +"$((log_start + 1))" "$pacman_log" > "$pacman_tmp_log" 2> /dev/null
        fi
        cat "$pacman_stderr_log" >> "$pacman_tmp_log"
        cat "$pacman_tmp_log" >> "$log_path"
        if ((status == 0)); then
            break
        fi

        # ---- Failure classification ----
        # Prefer Pacman's actual stderr; fall back to the transaction log only
        # when stderr was empty. Do not refresh databases on a plain retry.
        local diagnostics="$pacman_stderr_log"
        [[ -s "$diagnostics" ]] || diagnostics="$pacman_tmp_log"
        recover_repo_failure "$diagnostics" || return 1
    done

    drop_preview_db || issue "Preview database cleanup failed."
    finish_dependencies || return 1
    if ! (set -o pipefail; pacman -Slq | LC_ALL=C sort -u > "$RUN_DIR/repo_pkgs.txt") ||
       [[ ! -s "$RUN_DIR/repo_pkgs.txt" ]]; then
        rm -f -- "$RUN_DIR/repo_pkgs.txt"
        issue "Repo inventory unavailable. Replacement checks disabled."
    fi

    # ---- Replace AUR with repo ----
    if ! replace_aur_with_repo; then
        echo -e "${red}AUR-to-repo replacement incomplete.${reset}"
        return 1
    fi

    # ---- Yay update (best effort) ----
    prompt_for_db_lock_resolution
    while true; do
        if run_command yay -Syu --devel --noconfirm --cleanafter --editmenu=false --combinedupgrade; then
            break
        fi
        echo -e "${red}Yay update failed.${reset}"
        while true; do
            echo -e "${yellow}Choose action:${reset}"
            echo "  [r] Retry yay"
            echo "  [c] Continue without yay"
            read -rp "> " ans || exit 1
            case "${ans,,}" in
                r|c) break ;;
                *) echo -e "${yellow}Invalid choice. Please answer r or c.${reset}" ;;
            esac
        done
        [[ "${ans,,}" == "r" ]] && continue
        issue "AUR upgrade failed and was skipped."
        break
    done

    return 0
}

# Helper function: rebuild_aur_if_needed.
choose_provider() {
    local lib="$1"
    shift
    local -a providers=("$@")

    ((${#providers[@]} > 0)) || return 1

    echo > /dev/tty
    echo -e "${yellow}Multiple providers found for:${reset} ${orange}${lib}${reset}" > /dev/tty

    local i=1
    local provider
    for provider in "${providers[@]}"; do
        echo " [$i] $provider" > /dev/tty
        ((i++))
    done
    echo " [0] Skip / keep package for rebuild" > /dev/tty

    local choice
    while true; do
        echo -ne "${yellow}Choose provider for ${lib}: ${reset}" > /dev/tty
        read -r choice < /dev/tty || return 1

        if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 0 && choice < i)); then
            break
        fi

        echo -e "${yellow}Invalid choice.${reset}" > /dev/tty
    done

    ((choice == 0)) && return 1

    printf '%s\n' "${providers[choice - 1]}"
    return 0
}

# Shared rebuild exclusion policy for both the active pass and final health check.
# Repackaging a prebuilt binary cannot relink it against changed system libraries.
rebuild_is_excluded() {
    case "$1" in
        *-bin | viber) return 0 ;;
        *) return 1 ;;
    esac
}

get_rebuilds() (
    set -o pipefail
    LC_ALL=C checkrebuild | awk '$1=="foreign" && NF>=2 {print $2}' | LC_ALL=C sort -u
)
get_failed_units() (
    set -o pipefail
    LC_ALL=C systemctl --failed --no-legend --plain --no-pager |
        awk 'NF {print $1}' | LC_ALL=C sort -u
)
rebuild_aur_if_needed() {
    ui_gap
    echo -e "${cyan}Checking AUR rebuilds...${reset}"
    local -a flagged=()
    local listing
    listing=$(get_rebuilds) || { echo "checkrebuild failed." >&2; return 1; }
    [[ -z "$listing" ]] || mapfile -t flagged <<< "$listing"

    if ((${#flagged[@]} == 0)); then
        echo -e "${green}No AUR rebuilds needed.${reset}"
        return 0
    fi

    local -A installed_foreign=()
    local pkg
    listing=$(pacman -Qqm) || return 1
    while read -r pkg; do
        [[ -n "$pkg" ]] && installed_foreign["$pkg"]=1
    done <<< "$listing"

    local -a to_rebuild=()
    local excluded_count=0
    for pkg in "${flagged[@]}"; do
        [[ -n "${installed_foreign[$pkg]:-}" ]] || continue
        if rebuild_is_excluded "$pkg"; then
            ((excluded_count++))
        else
            to_rebuild+=("$pkg")
        fi
    done

    if ((${#to_rebuild[@]} == 0)); then
        if ((excluded_count)); then
            echo -e "${green}No actionable AUR rebuilds (${excluded_count} excluded).${reset}"
        else
            echo -e "${green}No actionable AUR rebuilds.${reset}"
        fi
        return 0
    fi

    echo -e "${cyan}Rebuilding:${reset} ${orange}${to_rebuild[*]}${reset}"
    if ! run_command yay -S --noconfirm --rebuild --rebuildtree --cleanafter --editmenu=false "${to_rebuild[@]}"; then
        echo -e "${red}AUR rebuild failed.${reset}"
        return 1
    fi

    echo -e "${green}AUR rebuild completed.${reset}"
    return 0
}
# ---- Call site: core updates; rebuild runs once after Topgrade ----
# Capture pre-update state silently. Keep the recovery manifest separate from the update log.
FAILED_UNITS_BEFORE=()
baseline_ok=false
if before_units=$(get_failed_units); then
    baseline_ok=true
    [[ -z "$before_units" ]] || mapfile -t FAILED_UNITS_BEFORE <<< "$before_units"
else
    issue "Cannot determine pre-update systemd state."
fi
declare -A MIGRATED_APPS=()

RECOVERY_MANIFEST="$HOME/Recovery-Manifest.log"
recovery_tmp="${RECOVERY_MANIFEST}.tmp.$$"
if {
    echo "===== PRE-UPDATE RECOVERY MANIFEST ====="
    echo "Timestamp: $(date --iso-8601=seconds)"
    echo "Running kernel: $(uname -r 2> /dev/null || true)"
    echo
    echo "--- Installed packages (pacman -Q) ---"
    pacman -Q 2>&1 || true
    echo
    echo "--- Explicit packages (pacman -Qqe) ---"
    pacman -Qqe 2>&1 || true
    echo
    echo "--- Foreign/AUR packages (pacman -Qqm) ---"
    pacman -Qqm 2>&1 || true
    echo
    echo "--- Installed Manjaro kernels (mhwd-kernel -li) ---"
    mhwd-kernel -li 2>&1 || true
    echo
    echo "--- Failed systemd units before update ---"
    if [[ "$baseline_ok" != true ]]; then
        echo "unknown"
    elif ((${#FAILED_UNITS_BEFORE[@]} > 0)); then
        printf '%s\n' "${FAILED_UNITS_BEFORE[@]}"
    else
        echo "none"
    fi
    echo "===== END PRE-UPDATE RECOVERY MANIFEST ====="
} > "$recovery_tmp" && mv -f "$recovery_tmp" "$RECOVERY_MANIFEST"; then
    :
else
    rm -f "$recovery_tmp" 2> /dev/null || true
    issue "Could not save recovery manifest."
fi

if ! perform_updates; then
    echo -e "${red}Update stage failed. Exiting.${reset}"
    exit 1
fi


((++current_step))
show_progress $current_step $total_steps
ui_gap
echo -e "${purple}$(printf '%*s' 43 '' | tr ' ' '-') Extensions-Flatpaks updates $(printf '%*s' 43 '' | tr ' ' '-')${reset}"

# Extensions updates
if ! run_command gext update -y; then
    issue "GNOME extension update failed."
fi
if ! replace_flatpaks_with_repo; then
    echo -e "${red}Flatpak replacement incomplete. Exiting.${reset}"
    exit 1
fi
if ! run_command flatpak update -y; then
    issue "Flatpak update failed."
fi


ui_gap

echo -e "${cyan}Running:${reset} ${orange}topgrade${reset}"

if command -v topgrade >/dev/null; then
    # 1. Force refresh firmware DB
    if ! sudo timeout -k 5s 30s fwupdmgr refresh --force; then
        issue "Firmware metadata refresh failed or timed out."
    fi

    # Intentionally repeat earlier update steps through Topgrade.
    set -o pipefail

TOPGRADE_SKIP_BRKC_NOTIFY=true topgrade \
    --yes \
    --disable firmware config_update \
    --notify-end never \
    | sed 's/^/[topgrade] /'
topgrade_status=$?

set +o pipefail

if ((topgrade_status != 0)); then
    issue "Topgrade reported errors."
fi


    # 3. Firmware interactive (μόνο αν υπάρχουν updates)
    # fwupdmgr human-readable output is not stable for parsing. Exit status 2 means
    # the command completed successfully but there were no actions/updates.
    fwupd_json="$RUN_DIR/fwupd-updates.json"
    sudo timeout -k 5s 30s fwupdmgr get-updates --json > "$fwupd_json" 2>/dev/null
    fwupd_status=$?

    case "$fwupd_status" in
        0)
            ui_gap
            echo -e "${cyan}Running:${reset} ${orange}firmware updates${reset}"
            if sudo fwupdmgr update; then
                :
            else
                fwupd_update_status=$?
                if ((fwupd_update_status == 2)); then
                    echo -e "${green}No firmware updates available (fwupd reported no actions).${reset}"
                else
                    issue "Firmware update failed or cancelled (exit ${fwupd_update_status})."
                fi
            fi
            ;;
        2)
            ui_gap
            echo -e "${green}No firmware updates available.${reset}"
            ;;
        *)
            ui_gap
    issue "Firmware check failed (exit $fwupd_status)."
            ;;
    esac

else
    echo -e "${yellow}Topgrade not installed, skipping...${reset}"
fi

# Final active rebuild pass after both package-update waves.
rebuild_aur_if_needed || issue "AUR rebuild check or rebuild failed."

((++current_step))
show_progress $current_step $total_steps
ui_gap
echo -e "${purple}$(printf '%*s' 49 '' | tr ' ' '-') Cleanup-Repairs $(printf '%*s' 49 '' | tr ' ' '-')${reset}"
ui_gap

# Automatic recursive cleanup. The immunity list applies to manual leaf review only.
cleanup_pacman_orphans() {
    local pending rc
    local -a orphaned_packages=()
    pending=$(LC_ALL=C pacman -Qtdq 2>"$RUN_DIR/orphans.err")
    rc=$?
    if ((rc != 0)) && ! { ((rc == 1)) && [[ -z "$pending" && ! -s "$RUN_DIR/orphans.err" ]]; }; then
        cat "$RUN_DIR/orphans.err" >&2
        return 1
    fi
    if [[ -z "$pending" ]]; then echo "No orphaned packages found."; return 0; fi
    mapfile -t orphaned_packages <<< "$pending" || return 1
    prompt_for_db_lock_resolution
    sudo pacman -Rns --noconfirm "${orphaned_packages[@]}"
}
echo -e "${cyan}Checking for orphaned packages...${reset}"
cleanup_pacman_orphans || issue "Pacman orphan query or removal failed."


# Interactive review of explicitly installed leaf packages.
# Insert immediately after the existing pacman orphan cleanup.
review_leaf_packages() {
    local immune_file="$HOME/.immune-list"
    local pkg info desc size optional choice plan member tmp
    local -a leaves=() candidates=()
    local idx=0 added=0 blocked=0

    ui_gap
    echo -e "${cyan}Checking explicitly installed leaf packages...${reset}"
    if [[ -L "$immune_file" || ! -f "$immune_file" || ! -r "$immune_file" || ! -w "$immune_file" ]]; then
        echo -e "${yellow}Immune file missing or inaccessible: ${orange}$immune_file${reset}"
        echo -e "${yellow}Debloat skipped; immune file will not be created or overwritten.${reset}"
        return 0
    fi

    # Capture query status; process substitution alone would mask pacman failures.
    local query_output
    if ! query_output="$(pacman -Qettq)"; then
        echo -e "${red}Could not query pacman; debloat skipped.${reset}"
        return 0
    fi
    if [[ -n "$query_output" ]]; then
        mapfile -t leaves <<< "$query_output"
    fi
    for pkg in "${leaves[@]}"; do
        grep -Fxq -- "$pkg" "$immune_file" || candidates+=("$pkg")
    done
    if ((${#candidates[@]} == 0)); then
        echo -e "${green}No unreviewed leaf packages.${reset}"
        return 0
    fi
    echo -e "${gray}Packages to review: ${orange}${#candidates[@]}${reset}"

    for pkg in "${candidates[@]}"; do
        ((++idx))
        # An earlier -Rs may already have removed the next candidate.
        info="$(LC_ALL=C pacman -Qi "$pkg" 2>/dev/null)" || continue
        desc="$(awk '/^Description[[:space:]]*:/ {sub(/^[^:]*:[[:space:]]*/, ""); print; exit}' <<< "$info")"
        size="$(awk '/^Installed Size[[:space:]]*:/ {sub(/^[^:]*:[[:space:]]*/, ""); print; exit}' <<< "$info")"
        optional="$(awk '/^Optional For[[:space:]]*:/ {sub(/^[^:]*:[[:space:]]*/, ""); print; exit}' <<< "$info")"

        printf '\n'
        echo -e "${cyan}[$idx/${#candidates[@]}] ${orange}$pkg${reset}  ${gray}(${size:-size unknown})${reset}"
        echo -e "${gray}${desc:-No description}${reset}"
        [[ -n "$optional" && "$optional" != "None" ]] &&
            echo -e "${yellow}Optional for: ${orange}$optional${reset}"

        while true; do
            echo -ne "${yellow}(i)mmune  (u)ninstall  (s)kip [Enter]: ${reset}"
            if ! read -r choice; then
                echo -e "${yellow}Input closed; ending review.${reset}"
                break 2
            fi
            case "${choice,,}" in
                ''|s)
                    echo -e "${gray}Skipped: $pkg${reset}"
                    break
                    ;;
                i)
                    if printf '%s\n' "$pkg" >> "$immune_file"; then
                        ((++added))
                        echo -e "${green}Added to immunity: $pkg${reset}"
                    else
                        issue "Cannot write immune list: $immune_file"
                    fi
                    break
                    ;;
                u)
                    prompt_for_db_lock_resolution
                    # --print-format implies --print: no changes are made here.
                    if [[ ! -r "$immune_file" ]] || ! plan="$(LC_ALL=C pacman -Rs --print-format '%n' "$pkg")" || [[ -z "$plan" ]]; then
                        echo -e "${red}Unable to preview removal of $pkg; skipped.${reset}"
                        break
                    fi
                    blocked=0
                    echo -e "${yellow}Planned removal (including unused dependencies):${reset}"
                    while IFS= read -r member; do
                        [[ -z "$member" ]] && continue
                        echo -e "  ${orange}$member${reset}"
                        grep -Fxq -- "$member" "$immune_file"
                        if [[ $? != 1 ]]; then
                            echo -e "${red}BLOCKED: $member is protected or the immune list could not be checked.${reset}"
                            blocked=1
                        fi
                    done <<< "$plan"
                    if ((blocked)); then
                        echo -e "${red}Removal cancelled to protect the immune list.${reset}"
                        break
                    fi
                    echo -e "${yellow}Pacman will ask for final confirmation.${reset}"
                    if sudo pacman -Rs -- "$pkg"; then
                        echo -e "${green}Removed: $pkg${reset}"
                    else
                        echo -e "${yellow}Not removed (cancelled or failed): $pkg${reset}"
                    fi
                    break
                    ;;
                *)
                    echo -e "${yellow}Invalid selection: choose i, u or s.${reset}"
                    ;;
            esac
        done
    done

    # Save additions immediately above; sort/deduplicate once at the end.
    if ((added)); then
        if tmp="$(mktemp "${immune_file}.XXXXXX")"; then
            if LC_ALL=C sort -u "$immune_file" > "$tmp" &&
               chmod 600 "$tmp" && mv -f -- "$tmp" "$immune_file"; then
                echo -e "${green}Immune list updated: $added added; sorted and saved.${reset}"
            else
                issue "Could not sort immune list; added entries remain saved."
                rm -f -- "$tmp"
            fi
        else
            issue "Could not create temporary file; additions remain saved."
        fi
    fi
}
review_leaf_packages


# Wait rather than skipping package cache cleanup when another package manager is active.
# A stale db.lck is handled by the existing interactive lock-resolution guard.
pacman_cache_manager_running() {
    command -v pgrep >/dev/null 2>&1 &&
        pgrep -x 'pacman|yay|paru|topgrade|pamac-cli' >/dev/null 2>&1
}

wait_for_pacman_cache_access() {
    local waited=0
    while [[ -e /var/lib/pacman/db.lck ]] || pacman_cache_manager_running; do
        if [[ -e /var/lib/pacman/db.lck ]] &&
            ! pacman_cache_manager_running &&
            ! sudo fuser -s /var/lib/pacman/db.lck >/dev/null 2>&1; then
            echo -e "${yellow}Pacman lock may be stale; manual resolution required.${reset}"
            prompt_for_db_lock_resolution
            continue
        fi

        if ((waited == 0)); then
            echo -e "${cyan}Waiting for the active package manager before cache cleanup...${reset}"
        fi
        sleep 5
        ((waited += 5))
        if ((waited % 60 == 0)); then
            echo -e "${gray}Still waiting for package manager (${waited}s).${reset}"
        fi
    done
}

# Keep the latest three cached releases, including rollback candidates.
# Avoid purging the AUR build cache or installing a new tool only for cleanup.
while true; do
    wait_for_pacman_cache_access

    if [[ -d /var/cache/pacman/pkg ]]; then
        if ! sudo find /var/cache/pacman/pkg -mindepth 1 -maxdepth 1 \
            -type d -name 'download-*' -empty -exec rmdir -- {} +; then
            echo -e "${yellow}Could not remove some empty pacman download directories.${reset}"
        fi
    fi

    if ! command -v paccache >/dev/null; then
        echo "paccache unavailable (pacman-contrib). Keeping cached packages."
        break
    fi
    if run_command sudo paccache -rk3; then
        break
    fi

    # A package manager may have started between the check and pacman's lock acquisition.
    if [[ -e /var/lib/pacman/db.lck ]] || pacman_cache_manager_running; then
        echo -e "${yellow}Package manager contention; waiting and retrying cache cleanup.${reset}"
        continue
    fi

    while true; do
        echo -ne "${yellow}Package cache cleanup failed. (r)etry or (e)xit update: ${reset}"
        if ! read -r cache_choice < /dev/tty; then
            echo -e "${red}No input available; cache cleanup unresolved. Exiting.${reset}"
            exit 1
        fi
        case "${cache_choice,,}" in
            r) break ;;
            e) echo -e "${red}Cache cleanup unresolved. Exiting.${reset}"; exit 1 ;;
            *) echo -e "${yellow}Please enter r or e.${reset}" ;;
        esac
    done
done

# Generic Flatpak stale-pin detection.
# Temporarily removes all pins together, asks Flatpak which runtimes become unused,
# restores every pin immediately, then asks before making any permanent pin change.
ui_gap
echo -e "${cyan}Checking Flatpak pins for unused runtimes...${reset}"

cleanup_flatpak_pins() {

    # Match one Flatpak pin pattern against a full installed runtime ref.
    # Pin patterns are partial refs; '*' is matched independently per ref component.
    fp_pin_matches_ref() {
        local pattern="$1"
        local ref="$2"

        [[ "$ref" == runtime/* ]] || return 1

        local p="${pattern#runtime/}"
        local r="${ref#runtime/}"
        local rid rarch rbranch
        local pid parch pbranch rest

        IFS='/' read -r rid rarch rbranch <<< "$r"

        pid="${p%%/*}"
        parch=""
        pbranch=""

        if [[ "$p" == */* ]]; then
            rest="${p#*/}"
            parch="${rest%%/*}"

            if [[ "$rest" == */* ]]; then
                pbranch="${rest#*/}"
            fi
        fi

        [[ "$rid" == $pid ]] || return 1
        [[ -z "$parch" || "$rarch" == $parch ]] || return 1
        [[ -z "$pbranch" || "$rbranch" == $pbranch ]] || return 1

        return 0
    }

    # Preview Flatpak's own --unused result for one architecture without removing
    # anything. Every confirmation is answered "no" and the transaction table is
    # converted to ID|ARCH|BRANCH records.
    fp_preview_unused_arch() {
        local scope="$1"
        local arch="$2"
        local result_file="$3"
        local raw_file="$4"
        local -a cmd

        if [[ "$scope" == "user" ]]; then
            cmd=(env LC_ALL=C flatpak --user uninstall --unused "--arch=$arch")
        else
            cmd=(sudo env LC_ALL=C flatpak --system uninstall --unused "--arch=$arch")
        fi

        : > "$raw_file"

        yes n | "${cmd[@]}" > "$raw_file" 2>&1

        # If Flatpak itself warns that an extension may still be used, do not
        # try to decide whether the warning is safe to ignore.
        if grep -qF "Really remove?" "$raw_file" \
            || grep -qF "applications using the extension" "$raw_file"; then
            return 2
        fi

        if grep -qF "Nothing unused to uninstall" "$raw_file"; then
            return 0
        fi

        if grep -qF "Proceed with these changes" "$raw_file"; then
            # Flatpak CLI versions may print either ID/Branch/Op or ID/Arch/Branch/Op.
            # Identify the optional Arch column before extracting the runtime ID.
            if ! awk -v arch="$arch" '
                $1 ~ /^[0-9]+\.$/ && $NF == "r" {
                    id = ($(NF-2) == arch ? $(NF-3) : $(NF-2))
                    if (id !~ /\./) exit 1
                    matched=1; print id "|" arch "|" $(NF-1)
                }
                    END {if (!matched) exit 1}
                ' "$raw_file" >> "$result_file"; then
                return 1
            fi
            return 0
        fi

        # Unknown CLI output: fail closed instead of guessing.
        return 1
    }

    # Preview all architectures currently present in one Flatpak installation.
    fp_preview_unused() {
        local scope="$1"
        local result_file="$2"
        local raw_prefix="$3"
        shift 3
        local -a arches=("$@")

        : > "$result_file"

        local arch status
        for arch in "${arches[@]}"; do
            fp_preview_unused_arch "$scope" "$arch" "$result_file" "${raw_prefix}-${arch}.raw"
            status=$?
            ((status == 0)) || return "$status"
        done

        sort -u -o "$result_file" "$result_file" || return 1
        return 0
    }

    local scope

    for scope in user system; do
        local label="${scope^}"
        local -a read_cmd write_cmd

        if [[ "$scope" == "user" ]]; then
            read_cmd=(flatpak --user)
            write_cmd=(flatpak --user)
        else
            read_cmd=(flatpak --system)
            write_cmd=(sudo flatpak --system)
        fi

        local -a pins installed_refs arches

        local pin_output runtime_output
        if ! pin_output=$(list_flatpak_pins "$scope"); then
            issue "$label Flatpak pin query failed. Skipping pin cleanup."
            continue
        fi
        pins=()
        [[ -z "$pin_output" ]] || mapfile -t pins <<< "$pin_output"

        if ((${#pins[@]} == 0)); then
            echo -e "${gray}${label}:${reset} ${green}No Flatpak pins found.${reset}"
            continue
        fi

        # Build canonical runtime refs ourselves from explicit Flatpak columns.
        # `flatpak list --columns=ref` does not include the `runtime/` prefix,
        # while pin patterns may do so; normalizing here keeps matching generic.
        if ! runtime_output=$(LC_ALL=C "${read_cmd[@]}" list --runtime --all --columns=application,arch,branch) ||
           ! awk 'NF && NF!=3 {exit 1}' <<< "$runtime_output"; then
            issue "$label runtime inventory unavailable. All pins retained."
            continue
        fi
        mapfile -t installed_refs < <(awk 'NF==3 {print "runtime/" $1 "/" $2 "/" $3}' <<< "$runtime_output" | sort -u)

        mapfile -t arches < <(
            printf '%s\n' "${installed_refs[@]}" \
                | awk -F/ 'NF >= 4 && $3 != "" {print $3}' \
                | sort -u
        )

        # No runtime is installed in this scope. All pins are unmatched policy
        # entries; ask about them rather than inventing dependency logic.
        if ((${#arches[@]} == 0)); then
            echo -e "${gray}${label}:${reset} ${yellow}Pin(s) found but no installed runtimes match this scope:${reset}"
            printf '  %s\n' "${pins[@]}"
            echo -ne "${yellow}Remove these unmatched ${scope} pins? (y)es or any other key to keep: ${reset}"
            read -r ans || exit 1
            if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                local removed_empty=0 pin_empty
                for pin_empty in "${pins[@]}"; do
                    if "${write_cmd[@]}" pin --remove "$pin_empty"; then
                        ((removed_empty++))
                    else
                        issue "Failed to remove Flatpak pin: ${pin_empty}"
                    fi
                done
                echo -e "${gray}${label}:${reset} ${green}${removed_empty} Flatpak pin(s) removed.${reset}"
            else
                echo -e "${yellow}${label} unmatched pins kept by user choice.${reset}"
            fi
            continue
        fi

        local base_refs="$RUN_DIR/flatpak-pins-${scope}-base.txt"
        local unpinned_refs="$RUN_DIR/flatpak-pins-${scope}-unpinned.txt"
        local new_refs="$RUN_DIR/flatpak-pins-${scope}-new.txt"
        local base_raw="$RUN_DIR/flatpak-pins-${scope}-base"
        local unpinned_raw="$RUN_DIR/flatpak-pins-${scope}-unpinned"

        # Baseline: refs already unused while all configured pins are active.
        fp_preview_unused "$scope" "$base_refs" "$base_raw" "${arches[@]}"
        local preview_status=$?

        if ((preview_status == 2)); then
            echo -e "${gray}${label}:${reset} ${yellow}Flatpak reported dependency warnings during unused-runtime detection.${reset}"
            echo -e "${yellow}Pin analysis skipped for safety.${reset}"
            continue
        elif ((preview_status != 0)); then
            issue "${label}: Could not reliably determine the current unused Flatpak set."
            echo -e "${yellow}Pin analysis skipped; no pins were changed.${reset}"
            continue
        fi

        # Remove every pin together during the probe. Testing one pin at a time
        # can hide groups of mutually-related stale runtimes/extensions.
        FLATPAK_TEMP_PIN_SCOPE="$scope"
        FLATPAK_TEMP_PINS=("${pins[@]}")
        printf '%s\n' "${pins[@]}" > "$RUN_DIR/$scope-pins.before" || exit 1

        local unpin_failed=false
        local pin

        for pin in "${pins[@]}"; do
            if ! "${write_cmd[@]}" pin --remove "$pin" >/dev/null 2>&1; then
                issue "${label}: Failed to temporarily remove pin: ${pin}"
                unpin_failed=true
                break
            fi
        done

        if [[ "$unpin_failed" == true ]]; then
            if ! restore_temp_flatpak_pins; then
                echo -e "${red}CRITICAL: failed to restore temporary Flatpak pins.${reset}"
                exit 1
            fi

            echo -e "${yellow}${label} pin analysis skipped.${reset}"
            continue
        fi

        # Ask Flatpak again with no pins influencing its dependency resolver.
        fp_preview_unused "$scope" "$unpinned_refs" "$unpinned_raw" "${arches[@]}"
        preview_status=$?

        # Restore every pin before analysing results or asking the user anything.
        if ! restore_temp_flatpak_pins; then
            echo -e "${red}CRITICAL: failed to restore temporary Flatpak pins.${reset}"
            exit 1
        fi

        if ((preview_status == 2)); then
            echo -e "${gray}${label}:${reset} ${yellow}Flatpak reported dependency warnings while testing unpinned runtimes.${reset}"
            echo -e "${yellow}Pins were restored and cleanup was skipped for safety.${reset}"
            continue
        elif ((preview_status != 0)); then
            issue "${label}: Could not reliably analyse Flatpak pins."
            echo -e "${yellow}Pins were restored and left unchanged.${reset}"
            continue
        fi

        # Only refs newly reported as unused after removing the pins are refs
        # whose automatic cleanup was being prevented by those pins.
        if ! comm -13 "$base_refs" "$unpinned_refs" > "$new_refs"; then
            issue "Cannot compare Flatpak pin inventories. No pins removed."
            continue
        fi

        declare -A newly_unused=()
        local id arch branch

        while IFS='|' read -r id arch branch; do
            [[ -n "$id" && -n "$arch" && -n "$branch" ]] || continue
            newly_unused["$id|$arch|$branch"]=1
        done < "$new_refs"

        local -a removable_pins=()
        local -a mixed_pins=()
        local -a unmatched_pins=()
        declare -A covered_unused=()

        local ref r
        local matched_any matched_unused matched_used

        for pin in "${pins[@]}"; do
            matched_any=false
            matched_unused=false
            matched_used=false

            for ref in "${installed_refs[@]}"; do
                if ! fp_pin_matches_ref "$pin" "$ref"; then
                    continue
                fi

                matched_any=true

                r="${ref#runtime/}"
                id="${r%%/*}"
                r="${r#*/}"
                arch="${r%%/*}"
                branch="${r#*/}"

                if [[ -n "${newly_unused["$id|$arch|$branch"]:-}" ]]; then
                    matched_unused=true
                    covered_unused["$id|$arch|$branch"]=1
                else
                    matched_used=true
                fi
            done

            if [[ "$matched_any" == false ]]; then
                unmatched_pins+=("$pin")
            elif [[ "$matched_unused" == true && "$matched_used" == true ]]; then
                mixed_pins+=("$pin")
            elif [[ "$matched_unused" == true ]]; then
                removable_pins+=("$pin")
            fi
        done

        # If Flatpak found a newly-unused ref that cannot be mapped back to a
        # configured pin, the model is incomplete. Ask nothing and change nothing.
        local mapping_failed=false
        local key

        for key in "${!newly_unused[@]}"; do
            if [[ -z "${covered_unused[$key]:-}" ]]; then
                mapping_failed=true
                echo -e "${gray}${label}:${reset} ${yellow}Could not map unused ref to a pin:${reset} ${orange}${key}${reset}"
            fi
        done

        if [[ "$mapping_failed" == true ]]; then
            echo -e "${yellow}Pin cleanup skipped for ${scope}; no pins were changed.${reset}"
            continue
        fi

        local removed_count=0
        local ans

        if ((${#removable_pins[@]} > 0)); then
            echo -e "${gray}${label}:${reset} ${yellow}Pin(s) protecting only currently unused runtimes:${reset}"
            printf '  %s\n' "${removable_pins[@]}"

            echo -ne "${yellow}Remove these ${scope} Flatpak pins? (y)es or any other key to keep: ${reset}"
            read -r ans || exit 1

            if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                for pin in "${removable_pins[@]}"; do
                    if "${write_cmd[@]}" pin --remove "$pin"; then
                        ((removed_count++))
                    else
                        issue "Failed to remove Flatpak pin: ${pin}"
                    fi
                done
            else
                echo -e "${yellow}${label} unused-runtime pins kept by user choice.${reset}"
            fi
        fi

        # Broad patterns that cover both newly-unused and still-needed refs are
        # ambiguous policy. Show them separately and ask instead of guessing.
        if ((${#mixed_pins[@]} > 0)); then
            echo -e "${gray}${label}:${reset} ${yellow}Broad pin(s) matching both unused and still-used runtimes:${reset}"
            printf '  %s\n' "${mixed_pins[@]}"

            echo -ne "${yellow}Remove these mixed ${scope} pins too? (y)es or any other key to keep: ${reset}"
            read -r ans || exit 1

            if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                for pin in "${mixed_pins[@]}"; do
                    if "${write_cmd[@]}" pin --remove "$pin"; then
                        ((removed_count++))
                    else
                        issue "Failed to remove Flatpak pin: ${pin}"
                    fi
                done
            else
                echo -e "${yellow}${label} mixed pins kept by user choice.${reset}"
            fi
        fi

        # A pin with no installed match can be stale, but it can also be an
        # intentional future policy. Always ask.
        if ((${#unmatched_pins[@]} > 0)); then
            echo -e "${gray}${label}:${reset} ${yellow}Pin(s) matching no installed runtime:${reset}"
            printf '  %s\n' "${unmatched_pins[@]}"

            echo -ne "${yellow}Remove these unmatched ${scope} pins? (y)es or any other key to keep: ${reset}"
            read -r ans || exit 1

            if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                for pin in "${unmatched_pins[@]}"; do
                    if "${write_cmd[@]}" pin --remove "$pin"; then
                        ((removed_count++))
                    else
                        issue "Failed to remove Flatpak pin: ${pin}"
                    fi
                done
            else
                echo -e "${yellow}${label} unmatched pins kept by user choice.${reset}"
            fi
        fi

        if ((removed_count > 0)); then
            echo -e "${gray}${label}:${reset} ${green}${removed_count} Flatpak pin(s) removed.${reset}"
        elif ((${#removable_pins[@]} == 0 \
                && ${#mixed_pins[@]} == 0 \
                && ${#unmatched_pins[@]} == 0)); then
            echo -e "${gray}${label}:${reset} ${green}No removable Flatpak pins detected.${reset}"
        fi
    done
}

cleanup_flatpak_pins

# Flatpak cleanup
if ! run_command flatpak uninstall --unused -y; then
    issue "Flatpak unused runtime cleanup failed."
fi
ui_gap
# Use an exact inventory covering every visible installation. A failed
# query, unexpected line or changed inventory cancels destructive cleanup.
flatpak_inventory() {
    local output
    output=$(LC_ALL=C flatpak list --app --columns=application) || return 1
    LC_ALL=C awk 'NF && ($0 !~ /^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$/) {exit 1}' <<< "$output" || return 1
    LC_ALL=C sort -u <<< "$output"
}
review_flatpak_storage() {
    local before after id file dir answer scope
    local -a paths=() candidates=()
    local -a roots=("$HOME/.var/app" "$HOME/.local/share/flatpak/overrides" /var/lib/flatpak/overrides)
    before=$(flatpak_inventory) || return 1
    for dir in "${roots[@]}"; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        local -a prefix=()
        scope=user
        if [[ "$dir" == /var/lib/flatpak/overrides ]]; then
            prefix=(sudo)
            scope=system
        fi
        local kind=f
        [[ "$dir" == "$HOME/.var/app" ]] && kind=d
        "${prefix[@]}" find "$dir" -mindepth 1 -maxdepth 1 -type "$kind" -print0 >"$RUN_DIR/fp-files" || return 1
        mapfile -d '' -t paths < "$RUN_DIR/fp-files"
        candidates=()
        for file in "${paths[@]}"; do
            id=${file##*/}
            [[ "$id" != global && "$id" =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$ ]] || continue
            [[ -z "${MIGRATED_APPS[$id]:-}" ]] || continue
            if grep -Fqx -- "$id" <<< "$before"; then continue; else [[ $? == 1 ]] || return 1; fi
            candidates+=("$file")
        done
        ((${#candidates[@]})) || continue
        echo "Unowned Flatpak paths ($scope). Check for profiles and personal data:"
        printf '  %s\n' "${candidates[@]}"
        for file in "${candidates[@]}"; do
            read -rp "Permanently delete $file? [y/N] " answer </dev/tty || return 1
            [[ "${answer,,}" == y ]] || continue
            after=$(flatpak_inventory) && [[ "$after" == "$before" ]] || return 1
            [[ ! -L "$dir" && ! -L "$file" ]] || return 1
            if [[ "$kind" == d ]]; then
                [[ -d "$file" && "$(realpath -e -- "$file")" == "$file" ]] || return 1
                rm -rf --one-file-system -- "$file" || return 1
            else
                [[ -f "$file" ]] || return 1
                "${prefix[@]}" rm -f -- "$file" || return 1
            fi
        done
    done
}


ui_gap
echo -e "${cyan}Checking Flatpak exports for broken symlinks...${reset}"

if [[ -d "$HOME/.local/share/flatpak/exports" ]]; then
    mapfile -t broken_user < <(find "$HOME/.local/share/flatpak/exports" -xtype l 2> /dev/null)
    if ((${#broken_user[@]} > 0)); then
        echo -e "${gray}User:${reset} ${yellow}${#broken_user[@]} broken export link(s) found:${reset}"
        printf '  %s\n' "${broken_user[@]}"
        if find "$HOME/.local/share/flatpak/exports" -xtype l -delete 2> /dev/null; then
            echo -e "${gray}User:${reset} ${green}Removed ${#broken_user[@]} broken export link(s).${reset}"
        else
            issue "User: Failed to remove some broken export links, continuing..."
        fi
    else
        echo -e "${gray}User:${reset} ${green}No broken Flatpak export links found.${reset}"
    fi
else
    echo -e "${gray}User:${reset} ${green}No Flatpak exports directory found.${reset}"
fi

if sudo test -d /var/lib/flatpak/exports; then
    mapfile -t broken_sys < <(sudo find /var/lib/flatpak/exports -xtype l 2> /dev/null)
    if ((${#broken_sys[@]} > 0)); then
        echo -e "${gray}System:${reset} ${yellow}${#broken_sys[@]} broken export link(s) found:${reset}"
        printf '  %s\n' "${broken_sys[@]}"
        if sudo find /var/lib/flatpak/exports -xtype l -delete 2> /dev/null; then
            echo -e "${gray}System:${reset} ${green}Removed ${#broken_sys[@]} broken export link(s).${reset}"
        else
            issue "System: Failed to remove some broken export links, continuing..."
        fi
    else
        echo -e "${gray}System:${reset} ${green}No broken Flatpak export links found.${reset}"
    fi
else
    echo -e "${gray}System:${reset} ${green}No Flatpak exports directory found.${reset}"
fi

ui_gap
echo -e "${cyan}Reviewing Flatpak app data and overrides...${reset}"
review_flatpak_storage || issue "Flatpak storage review stopped. Check the inventory."

ui_gap

# Check the standalone GNOME Extensions management application.
printf '%b\n' "${cyan}Checking GNOME Extensions application...${reset}"

ext_pkg='gnome-extensions-app'
if pacman -Qq "$ext_pkg" >/dev/null 2>&1; then
    printf '%b\n' "${green}${ext_pkg} is installed.${reset}"
else
    printf '%b\n' "${yellow}${ext_pkg} is not installed (optional).${reset}"
fi

# Remove obsolete GNOME Shell extension UUIDs and their dconf settings.
# Python stdlib is used to read GSettings lists and extension GSchema XML files.
printf '%b\n' "${cyan}Checking obsolete GNOME extension settings...${reset}"
if ! command -v python3 >/dev/null 2>&1 ||
   ! command -v dconf >/dev/null 2>&1 ||
   ! command -v gnome-extensions >/dev/null 2>&1; then
    printf '%b\n' "${yellow}Required tools unavailable; skipping GNOME settings cleanup.${reset}"
else
    if ! python3 - <<'PY'
import ast
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = '/org/gnome/shell/extensions/'

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout.strip()

try:
    shell_uuids = set(run('gnome-extensions', 'list').splitlines())
    data_dirs = [os.environ.get('XDG_DATA_HOME') or str(Path.home() / '.local/share')]
    data_dirs += (os.environ.get('XDG_DATA_DIRS') or '/usr/local/share:/usr/share').split(':')
    ext_roots = [Path(x) / 'gnome-shell/extensions' for x in data_dirs if x]

    # Filesystem check also protects extensions not yet registered by the running Shell.
    installed = set()
    ext_dirs = []
    for root in ext_roots:
        if root.is_dir():
            for p in root.iterdir():
                if p.is_dir() and (p / 'metadata.json').is_file():
                    installed.add(p.name)
                    ext_dirs.append(p)
    if not shell_uuids and not installed:
        raise RuntimeError('Cannot establish an installed-extension inventory')
    installed.update(shell_uuids)  # Fail safe if GNOME uses a non-standard location.

    # Preserve dconf directories used by installed extensions, even if their
    # GSettings directory name differs from their extension UUID.
    protected = set()
    schema_files = [x for p in ext_dirs for x in (p / 'schemas').glob('*.gschema.xml')]
    for base in data_dirs:
        if base:
            schema_files.extend((Path(base) / 'glib-2.0/schemas').glob('*.gschema.xml'))
    for xml in schema_files:
        try:
            tree = ET.parse(xml)
        except (ET.ParseError, OSError) as exc:
            raise RuntimeError(f'Cannot inspect {xml}: {exc}') from exc
        for node in tree.iter('schema'):
            path = node.get('path', '')
            if path.startswith(ROOT):
                protected.add(path[len(ROOT):].split('/', 1)[0])

    # Fallback for extensions with custom paths but no accessible schema XML.
    def norm(name):
        return re.sub(r'[^a-z0-9]', '', name.lower())

    for uuid in installed:
        protected.add(uuid.split('@', 1)[0])

    old_lists = {}
    stale_uuids = {}
    for key in ('enabled-extensions', 'disabled-extensions'):
        value = run('gsettings', 'get', 'org.gnome.shell', key)
        if value.startswith('@as '):
            value = value[4:]
        old = ast.literal_eval(value)
        if not isinstance(old, list) or not all(isinstance(x, str) for x in old):
            raise ValueError(f'Unexpected GSettings format: {key}')
        old_lists[key] = old
        stale_uuids[key] = [x for x in old if x not in installed]

    dirs = [x[:-1] for x in run('dconf', 'list', ROOT).splitlines() if x.endswith('/')]
    obsolete_dirs = [d for d in dirs if d not in protected and not any(
        norm(d) == norm(u.split('@', 1)[0]) or
        (len(norm(d)) >= 6 and norm(u.split('@', 1)[0]).startswith(norm(d))) or
        (len(norm(u.split('@', 1)[0])) >= 6 and norm(d).startswith(norm(u.split('@', 1)[0])))
        for u in installed)]

    if not obsolete_dirs and not any(stale_uuids.values()):
        print('No obsolete GNOME extension settings found.')
        sys.exit(0)

    print(f'Installed extensions: {len(installed)} (GNOME Shell reports {len(shell_uuids)}).')
    for key, uuids in stale_uuids.items():
        if uuids:
            print(f'Obsolete {key} entries ({len(uuids)}):')
            for uuid in uuids:
                print('  ' + uuid)
    if obsolete_dirs:
        print('Potentially obsolete dconf directories (review before removing):')
        for name in obsolete_dirs:
            print('  ' + ROOT + name + '/')
    print('Clean these entries? (y)es or any other key to keep: ', end='', flush=True)
    try:
        with open('/dev/tty', encoding='utf-8') as tty:
            choice = tty.readline().strip().lower()
    except OSError:
        choice = ''
    if choice not in ('y', 'yes'):
        print('GNOME settings kept by user choice.')
        sys.exit(0)

    for key, uuids in stale_uuids.items():
        if uuids:
            kept = [x for x in old_lists[key] if x in installed]
            run('gsettings', 'set', 'org.gnome.shell', key, repr(kept))
            print(f'Cleaned {len(uuids)} obsolete {key} entries.')
    for name in obsolete_dirs:
        run('dconf', 'reset', '-f', ROOT + name + '/')
        print('Removed dconf: ' + ROOT + name + '/')
except Exception as exc:
    print(f'GNOME settings cleanup skipped or interrupted: {exc}', file=sys.stderr)
    sys.exit(1)
PY
    then
    issue "GNOME settings cleanup failed."
    fi
fi

# Restore custom Pamac tray icons after package/extension updates.
patch_pamac_tray_icons() {
    local ext="/usr/share/gnome-shell/extensions/pamac-updates@manjaro.org/extension.js"
    local icon_dir="$HOME/.local/share/icons/Tela-circle-light/16/panel"
    local update_icon="$icon_dir/pamac-tray-update.svg"
    local no_update_icon="$icon_dir/pamac-tray-no-update.svg"

    ui_gap
    echo -e "${cyan}Checking Pamac tray icon patch...${reset}"
    if [[ ! -f "$ext" ]]; then
        echo -e "${yellow}Pamac Updates extension not found, skipping.${reset}"
        return 0
    fi

    if [[ ! -f "$update_icon" || ! -f "$no_update_icon" ]]; then
        echo -e "${yellow}Custom Pamac icons not found, skipping.${reset}"
        return 0
    fi

    # Already patched.
    if grep -qF "$update_icon" "$ext" &&
       grep -qF "$no_update_icon" "$ext"; then
        echo -e "${green}Pamac tray icon patch already applied.${reset}"
        return 0
    fi

    # Only patch the known/current Pamac structure.
    if ! grep -qF 'this.updateIcon = new St.Icon({icon_name: "pamac-tray-no-update"' "$ext" ||
       ! grep -qF 'this.updateIcon.set_icon_name("pamac-tray-update")' "$ext" ||
       ! grep -qF 'this.updateIcon.set_icon_name("pamac-tray-no-update")' "$ext"; then
        echo -e "${yellow}Pamac extension structure has changed; patch skipped.${reset}"
        return 0
    fi

    local version
    version="$(grep -oP '"version"\s*:\s*\K[0-9]+' \
        /usr/share/gnome-shell/extensions/pamac-updates@manjaro.org/metadata.json 2>/dev/null)"

    if [[ -z "$version" ]]; then
        echo -e "${yellow}Could not determine Pamac extension version; patch skipped.${reset}"
        return 0
    fi

    local backup="${ext}.pamac-original"

    echo -e "${cyan}Applying Pamac tray icon patch:${reset} ${orange}v${version}${reset}"

    # Remove all previous backups before creating the new one.
    if ! run_command sudo rm -f \
        "${ext}.pamac-original" \
        "${ext}.pamac-v"*-original; then
        echo -e "${red}Failed to remove previous Pamac backups; patch aborted.${reset}"
        return 1
    fi

    # Backup the current unpatched extension.
    if ! run_command sudo cp -a "$ext" "$backup"; then
        echo -e "${red}Failed to backup Pamac extension; patch aborted.${reset}"
        return 1
    fi

    if ! sudo python3 - "$ext" "$update_icon" "$no_update_icon" <<'PY'
from pathlib import Path
import sys

ext = Path(sys.argv[1])
update_icon = sys.argv[2]
no_update_icon = sys.argv[3]

s = ext.read_text()

replacements = [
    (
        'this.updateIcon = new St.Icon({icon_name: "pamac-tray-no-update", style_class: \'system-status-icon\'});',
        f'''this.updateIcon = new St.Icon({{
            gicon: Gio.FileIcon.new(Gio.file_new_for_path("{no_update_icon}")),
            style_class: 'system-status-icon'
        }});'''
    ),
    (
        'this.updateIcon.set_icon_name("pamac-tray-update");',
        f'''this.updateIcon.set_gicon(
                Gio.FileIcon.new(Gio.file_new_for_path("{update_icon}"))
            );'''
    ),
    (
        'this.updateIcon.set_icon_name("pamac-tray-no-update");',
        f'''this.updateIcon.set_gicon(
                Gio.FileIcon.new(Gio.file_new_for_path("{no_update_icon}"))
            );'''
    )
]

for old, new in replacements:
    if s.count(old) != 1:
        sys.exit(1)
    s = s.replace(old, new, 1)

ext.write_text(s)
PY
    then
        echo -e "${red}Pamac tray icon patch failed; restoring backup...${reset}"
        sudo cp -a "$backup" "$ext"
        return 1
    fi

    if grep -qF "$update_icon" "$ext" &&
       grep -qF "$no_update_icon" "$ext" &&
       grep -qF "set_gicon" "$ext"; then
        echo -e "${green}Pamac tray icon patch applied successfully.${reset}"
    else
        echo -e "${red}Pamac tray icon patch verification failed; restoring backup...${reset}"
        sudo cp -a "$backup" "$ext"
        return 1
    fi
}

patch_pamac_tray_icons || issue "Pamac patch failed."

ui_gap

# Cleaning thumbnails, screenshots, downloads, and trash
echo -e "${cyan}Checking thumbnails and trash...${reset}"
TARGETS=(
    "$HOME/.cache/thumbnails"
  #"$HOME/Screenshots"
  #"$HOME/Downloads"
)
TRASH_SUBFOLDERS=(files info expunged)
for SUB in "${TRASH_SUBFOLDERS[@]}"; do
    TARGETS+=("$HOME/.local/share/Trash/$SUB")
done
for DIR in "${TARGETS[@]}"; do
    if [ -d "$DIR" ]; then
        if find "$DIR" -mindepth 1 -print -quit 2> /dev/null | read -r _; then
            if find "$DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2> /dev/null; then
                echo -e "${green}Cleaned:${reset} ${orange}$DIR${reset}"
            else
                issue "Failed to clean: $DIR"
            fi
        else
            echo -e "${green}Nothing to clean in:${reset} $DIR"
        fi
    else
        echo -e "${yellow}Directory not found:${reset} ${orange}$DIR${reset}"
    fi
done
ui_gap
echo -e "${cyan}Checking orphaned app configs...${reset}"

# Clean Home folder leftovers
# Shared orphan matching policy (keep identical in Update and Maintenance).
# Match complete normalized names or complete package-name components, never
# arbitrary substrings: e.g. uad must not match libquadmath.
: "${ORPHAN_FUZZY:=1}"
ORPHAN_KEEP_BASENAMES=("Trash" "dconf" "gtk-3.0" "gtk-4.0" "fontconfig" "pulse" "pipewire" "codex-runtimes" "ccache" "mesa_shader_cache" "go-build" "pip" "flatpak" "yay" "keyrings" "gnupg" "pki" "gcr" "gnome-shell" "systemd" "applications" "icons" "fonts" "mime" "dbus-1" "evolution" "accounts" "goa-1.0" "BraveSoftware" "mozilla" "chromium" "password-store" "autostart" "containers" "Steam" "virt-manager" "libvirt" "ssh")
declare -A ORPHAN_EXACT=() ORPHAN_COMPONENT=()

orphan_normalize() {
    local LC_ALL=C
    ORPHAN_KEY="${1,,}"
    ORPHAN_KEY="${ORPHAN_KEY//[^a-z0-9]/}"
}

orphan_build_index() {
    local packages="$1" flatpaks="$2" name key base component
    local -a components=()
    ORPHAN_EXACT=()
    ORPHAN_COMPONENT=()
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        orphan_normalize "$name"; key="$ORPHAN_KEY"
        [[ -n "$key" ]] || continue
        ORPHAN_EXACT["$key"]="$name"
        base="${name,,}"
        while [[ "$base" =~ -(bin|git|svn|hg|nightly|beta|stable)$ ]]; do
            base="${base%-*}"
        done
        orphan_normalize "$base"; key="$ORPHAN_KEY"
        [[ -n "$key" ]] && ORPHAN_COMPONENT["$key"]="$name"
        IFS='-._' read -r -a components <<< "$base"
        for component in "${components[@]}"; do
            orphan_normalize "$component"; key="$ORPHAN_KEY"
            ((${#key} >= 4)) && ORPHAN_COMPONENT["$key"]="$name"
        done
    done <<< "$packages"
    while IFS= read -r name; do
        [[ "$name" =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$ ]] || continue
        orphan_normalize "$name"; key="$ORPHAN_KEY"
        ORPHAN_EXACT["$key"]="$name"
        orphan_normalize "${name##*.}"; key="$ORPHAN_KEY"
        [[ -n "$key" ]] && ORPHAN_EXACT["$key"]="$name"
    done <<< "$flatpaks"
    return 0
}

orphan_is_kept() {
    local name="$1" kept
    for kept in "${ORPHAN_KEEP_BASENAMES[@]}"; do
        [[ "$name" == "$kept" ]] && return 0
    done
    return 1
}

# On success, expose the matching package in ORPHAN_MATCH.
orphan_matches_installed() {
    local key
    ORPHAN_MATCH=""
    orphan_normalize "$1"; key="$ORPHAN_KEY"
    [[ -n "$key" ]] || return 1
    if [[ -n "${ORPHAN_EXACT[$key]:-}" ]]; then
        ORPHAN_MATCH="${ORPHAN_EXACT[$key]}"
    elif [[ "$ORPHAN_FUZZY" == 1 && -n "${ORPHAN_COMPONENT[$key]:-}" ]]; then
        ORPHAN_MATCH="${ORPHAN_COMPONENT[$key]}"
    fi
    [[ -n "$ORPHAN_MATCH" ]]
}

# The exact suffix is metadata, not part of the actual directory name.
orphan_parse_entry() {
    ORPHAN_ENTRY="${1%$'\r'}"
    ORPHAN_ENTRY="${ORPHAN_ENTRY#"${ORPHAN_ENTRY%%[![:space:]]*}"}"
    ORPHAN_ENTRY="${ORPHAN_ENTRY%"${ORPHAN_ENTRY##*[![:space:]]}"}"
    ORPHAN_EXEMPT=false
    [[ -n "$ORPHAN_ENTRY" && "$ORPHAN_ENTRY" != \#* ]] || return 1
    if [[ "$ORPHAN_ENTRY" == *'   *' ]]; then
        ORPHAN_ENTRY="${ORPHAN_ENTRY%'   *'}"
        ORPHAN_EXEMPT=true
    fi
    [[ -n "$ORPHAN_ENTRY" ]]
}

EXCLUDE_FILE="$HOME/.orphaned_home_apps.exclude"
# Do not interpret an inventory failure as an empty list of installed apps.
if ! orphan_packages="$(LC_ALL=C pacman -Qq 2>/dev/null)" || [[ -z "$orphan_packages" ]] ||
   ! orphan_flatpaks="$(LC_ALL=C flatpak list --app --columns=application 2>/dev/null)"; then
    issue "Package inventory unavailable; orphaned app cleanup skipped."
elif [[ -L "$EXCLUDE_FILE" || ( -e "$EXCLUDE_FILE" && ! -f "$EXCLUDE_FILE" ) ]] ||
     ! touch -- "$EXCLUDE_FILE" || ! chmod 600 -- "$EXCLUDE_FILE" || [[ ! -r "$EXCLUDE_FILE" || ! -w "$EXCLUDE_FILE" ]]; then
    issue "Exclusion list unavailable/unsafe; orphaned app cleanup skipped."
else
    orphan_build_index "$orphan_packages" "$orphan_flatpaks"
    declare -A EXCLUDED_PATHS=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        orphan_parse_entry "$line" || continue
        EXCLUDED_PATHS["$ORPHAN_ENTRY"]=1
    done < "$EXCLUDE_FILE"

    # New explicit 'exclude forever' decisions are permanently protected.
    exclude_path() {
        local p="$1"
        [[ -n "${EXCLUDED_PATHS[$p]:-}" ]] && return 0
        # A manually edited list may not end in a newline.
        if [[ -s "$EXCLUDE_FILE" && -n "$(tail -c 1 -- "$EXCLUDE_FILE")" ]]; then
            printf '\n' >> "$EXCLUDE_FILE" || return 1
        fi
        printf '%s   *\n' "$p" >> "$EXCLUDE_FILE" || return 1
        EXCLUDED_PATHS["$p"]=1
    }
    SCAN_DIRS=("$HOME/.config" "$HOME/.cache" "$HOME/.local/share" "$HOME/.local/state")
    CANDIDATES=()
    for dir in "${SCAN_DIRS[@]}"; do
        [[ -d "$dir" ]] || continue
        while IFS= read -r -d '' entry; do
            base=${entry##*/}
            orphan_is_kept "$base" && continue
            orphan_normalize "$base"
            ((${#ORPHAN_KEY} < 3)) && continue
            orphan_matches_installed "$base" && continue
            entry_real=$(realpath -e -- "$entry" 2> /dev/null || printf '%s' "$entry")
            [[ -n "${EXCLUDED_PATHS[$entry_real]:-}" ]] && continue
            CANDIDATES+=("$entry_real")
        done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)
    done
    outfile="$RUN_DIR/orphaned_home_apps.txt"
    printf "%s\n" "${CANDIDATES[@]}" > "$outfile"
    DELETED_ANY=false
    if ((${#CANDIDATES[@]} == 0)); then
        echo -e "${green}No orphaned app configs detected.${reset}"
    else
        echo -e "${yellow}Probable orphaned app directories found: ${orange}${#CANDIDATES[@]}${reset}"
        echo -e "${gray}Saved list:${reset} ${orange}$outfile${reset}"
        echo -e "${gray}Exclude list:${reset} ${orange}$EXCLUDE_FILE${reset}"
        for candidate in "${CANDIDATES[@]}"; do
            [[ -d "$candidate" ]] || continue
            cand_real=$(realpath -e -- "$candidate" 2> /dev/null || printf '%s' "$candidate")
            case "$cand_real" in
                "$HOME/.config/"* | "$HOME/.cache/"* | "$HOME/.local/share/"* | "$HOME/.local/state/"*) ;;
                *)
                    echo -e "${red}Refusing to touch outside scan roots:${reset} ${orange}$cand_real${reset}"
                    continue
                    ;;
            esac
            echo -e "$cand_real"
            echo -ne "${yellow}(e)xclude forever  (d)elete permanently  (s)kip: ${reset}"
            read -r action || break
            case "${action,,}" in
                e | "")
                    if exclude_path "$cand_real"; then
                        echo -e "${green}Excluded permanently:${reset} ${orange}$cand_real${reset}"
                    else
                        issue "Could not save exclusion: $cand_real"
                    fi
                    ;;
            d)
                read -rp "No package name match does not prove disuse. Type DELETE to permanently remove $cand_real: " confirm || break
                [[ "$confirm" == DELETE ]] || { echo "Kept: $cand_real"; continue; }
                    if [[ ! -L "$candidate" && -d "$candidate" ]] &&
                       [[ "$(realpath -e -- "$candidate" 2>/dev/null)" == "$cand_real" ]] &&
                       rm -rf -- "$cand_real"; then
                        echo -e "${green}Deleted:${reset} ${orange}$cand_real${reset}"
                        DELETED_ANY=true
                    else
                        issue "Failed to delete: $cand_real"
                    fi
                    ;;
                *)
                    echo -e "${yellow}Skipped:${reset} ${orange}$cand_real${reset}"
                    ;;
            esac
        done
    fi
    if $DELETED_ANY; then
        echo -e "${green}Orphaned app configs cleaned.${reset}"
    fi
fi

# Targeted cleanup inside protected ~/.cache
ui_gap
echo -e "${cyan}Cleaning safe user caches...${reset}"

CACHE_ROOT="$HOME/.cache"

# Count only persistent data on the same filesystem.
# This excludes tmpfs mounts such as browser/Codex caches.
cache_before="$(du -sbx "$CACHE_ROOT" 2>/dev/null | awk '{print $1}')"
cache_before="${cache_before:-0}"

# Safe, fully rebuildable caches.
safe_cache_dirs=(
    "$CACHE_ROOT/pip"
    "$CACHE_ROOT/go-build"
)

for dir in "${safe_cache_dirs[@]}"; do
    if [[ -d "$dir" ]]; then
        if rm -rf -- "$dir"; then
            echo -e "${green}Cleaned:${reset} ${orange}$dir${reset}"
        else
            issue "Failed to clean: $dir"
        fi
    fi
done

# Remove abandoned Codex runtime-install staging directories.
# NEVER touches codex-primary-runtime.
#
# Safety rule:
# delete only when NOTHING anywhere inside the staging directory
# has been modified during the last 24 hours.
CODEX_RUNTIME_ROOT="$CACHE_ROOT/codex-runtimes"

if [[ -d "$CODEX_RUNTIME_ROOT" ]]; then
    while IFS= read -r -d '' dir; do
        if find "$dir" -xdev -mmin -1440 -print -quit 2>/dev/null |
            grep -q .; then
            echo -e "${yellow}Keeping recent Codex staging:${reset} ${orange}$dir${reset}"
            continue
        fi

        echo -e "${cyan}Removing abandoned Codex staging:${reset} ${orange}$dir${reset}"

        if rm -rf -- "$dir"; then
            echo -e "${green}Removed:${reset} ${orange}$dir${reset}"
        else
            issue "Failed to remove: $dir"
        fi

    done < <(
        find "$CODEX_RUNTIME_ROOT" \
            -mindepth 1 -maxdepth 1 \
            -type d \
            -name 'codex-runtime-install-*' \
            -print0 2>/dev/null
    )
fi

cache_after="$(du -sbx "$CACHE_ROOT" 2>/dev/null | awk '{print $1}')"
cache_after="${cache_after:-0}"

cache_freed=$((cache_before - cache_after))
((cache_freed < 0)) && cache_freed=0

cache_freed_human="$(
    awk -v b="$cache_freed" '
        BEGIN {
            if (b >= 1073741824)
                printf "%.2f GiB", b / 1073741824;
            else if (b >= 1048576)
                printf "%.1f MiB", b / 1048576;
            else if (b >= 1024)
                printf "%.1f KiB", b / 1024;
            else
                printf "%d B", b;
        }
    '
)"

echo -e "${green}Safe user cache cleanup complete:${reset} ${orange}${cache_freed_human}${reset} freed"

((++current_step))
show_progress $current_step $total_steps
ui_gap
echo -e "${purple}$(printf '%*s' 44 '' | tr ' ' '-') .Pacsave .Pacnew handling $(printf '%*s' 44 '' | tr ' ' '-')${reset}"
ui_gap

# Unified Pacnew/Pacsave/config-backup handling.
# Scan once, stay on the root filesystem, and apply no age limit.
scan_ok=true
if ! sudo find / -xdev \
        \( \
            -path "/proc" -o \
            -path "/sys" -o \
            -path "/dev" -o \
            -path "/run" -o \
            -path "/.snapshots" \
        \) -prune -o \
        -type f \( \
            -name "*.pacnew" -o \
            -name "*.pacsave" -o \
            -name "*.backup-*" \
        \) -print0 >"$RUN_DIR/config-scan"; then
    scan_ok=false
    issue "Config scan incomplete. Skipping editing and backup cleanup."
    pac_scan_files=()
else
    mapfile -d '' -t pac_scan_files < "$RUN_DIR/config-scan"
fi

pac_files=()
backup_files=()
for file in "${pac_scan_files[@]}"; do
    case "$file" in
        *.pacnew | *.pacsave) pac_files+=("$file") ;;
        *.backup-*) backup_files+=("$file") ;;
    esac
done

echo -e "${cyan}Checking .pacnew/.pacsave and config backup files...${reset}"

if [[ "$scan_ok" != true ]]; then
    echo "Config inventory unavailable."
elif ((${#pac_files[@]} == 0)); then
    echo -e "${green}No .pacnew or .pacsave found.${reset}"
else
    echo -e "${yellow}Found ${#pac_files[@]} .pacnew/.pacsave file(s):${reset}"
    printf '%s\n' "${pac_files[@]}"
    echo -ne "${yellow}Deal with .pacsave/.pacnew? (n)o or any other key: ${reset}"
    read -r choice || exit 1
    if [[ "${choice,,}" != n ]]; then
        # The editor and all staging paths belong to the regular user. The
        # privileged helper never opens a path supplied by the editor.
        if ! python3 -I - "${pac_files[@]}" <<'PY_CONFIG'
import hashlib, json, os, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

HELPER = r"""
import hashlib, json, os, stat, subprocess, sys, tempfile, time
from pathlib import Path

op, name, expected = sys.argv[1:]
p = Path(name)
def require(cond, msg):
    if not cond:
        raise RuntimeError(msg + ': ' + str(p))

def snapshot():
    require(p.is_absolute() and '..' not in p.parts, 'Invalid path')
    for parent in reversed(p.parents):
        m = parent.lstat()
        require(stat.S_ISDIR(m.st_mode) and m.st_uid == 0 and not m.st_mode & 0o022,
                'Symlink or untrusted parent')
    st = p.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1, 'Expected one regular file')
    require(st.st_uid == 0 and not st.st_mode & 0o022, 'Check ownership or write access')
    with os.fdopen(os.open(p, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as f:
        m = os.fstat(f.fileno())
        require(os.path.samestat(m, st), 'File changed during open')
        data = f.read()
    token = [m.st_dev, m.st_ino, m.st_ctime_ns, m.st_mtime_ns, m.st_uid,
             m.st_gid, m.st_mode, hashlib.sha256(data).hexdigest()]
    return json.dumps(token, separators=(',', ':')), data

def attributes(path):
    st = path.lstat()
    return (st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode),
            {key: os.getxattr(path, key, follow_symlinks=False)
             for key in os.listxattr(path, follow_symlinks=False)})

def publish(content, backup=False):
    mode = attributes(p)
    fd, tmpname = tempfile.mkstemp(prefix='.manjaro-config-', dir=p.parent)
    tmp = Path(tmpname)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(content)
            out.flush()
            os.fsync(out.fileno())
            # Retain owner/group, mode, ACLs and xattrs of the live file only.
            subprocess.run(['cp', '--attributes-only', '--preserve=mode,ownership,xattr',
                            '--', str(p), str(tmp)], check=True)
            require(attributes(tmp) == mode, 'Metadata verification failed')
            require(tmp.read_bytes() == content, 'Content verification failed')
            os.fsync(out.fileno())
        require(snapshot()[0] == expected, 'Original changed while editing')
        if backup:
            dest = p.with_name(p.name + '.backup-' + time.strftime('%Y%m%d-%H%M%S') +
                               '-' + str(time.time_ns()))
            os.link(tmp, dest)
            print('Backup:', dest, flush=True)
        else:
            os.replace(tmp, p)
    finally:
        tmp.unlink(missing_ok=True)

token, original = snapshot()
if op == 'read':
    sys.stdout.buffer.write(token.encode() + b'\n' + original)
    sys.exit(0)
require(token == expected, 'Original changed since staging')
if op == 'delete':
    require(name.endswith(('.pacnew', '.pacsave')), 'Delete refused')
    p.unlink()
elif op == 'write':
    content = sys.stdin.buffer.read()
    require(content or not original, 'Empty replacement refused')
    if content == original:
        sys.exit(0)
    publish(original, backup=True)
    publish(content)
    require(snapshot()[1] == content, 'Post-write verification failed')
else:
    raise RuntimeError('Invalid operation')
fd = os.open(p.parent, os.O_DIRECTORY)
try:
    os.fsync(fd)
finally:
    os.close(fd)
"""

def privileged(op, path, token='', content=b''):
    cmd = ['sudo', 'python3', '-I', '-c', HELPER, op, str(path), token]
    return subprocess.run(cmd, input=content, check=True,
                          stdout=subprocess.PIPE if op == 'read' else None).stdout

def ask(prompt):
    print(prompt, end='', flush=True)
    reply = tty.readline()
    if not reply:
        raise EOFError('Input closed')
    return reply.strip().lower()

def stage(path):
    if path in records:
        return records[path][0]
    raw = privileged('read', path)
    marker, content = raw.split(b'\n', 1)
    target = workspace / path.relative_to('/')
    target.parent.mkdir(parents=True, exist_ok=True)
    with target.open('xb') as f:
        f.write(content)
    records[path] = (target, marker.decode(), content)
    return target

def read_edit(target):
    if target.resolve(strict=True) != target:
        raise RuntimeError('Symlink in staged path')
    fd = os.open(target, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_nlink != 1:
            raise RuntimeError('Invalid staged file: ' + str(target))
        return f.read()

os.umask(0o077)
workspace = Path(tempfile.mkdtemp(prefix='.meld-review-', dir=Path.home())).resolve()
print('Private review directory:', workspace, flush=True)
records, deletes, pairs = {}, set(), []
keep = True
try:
    with open('/dev/tty', encoding='utf-8') as tty:
        for name in sys.argv[1:]:
            path = Path(name)
            other = path.with_suffix('')
            staged = stage(path)
            # Errors other than an absent sibling must abort the review.
            try:
                other.lstat()
            except FileNotFoundError:
                other = None
            if other is not None:
                stage(other)
            pairs.append((path, other))
        for path, other in pairs:
            staged = records[path][0]
            args = (['meld', str(records[other][0]), str(staged)] if other is not None
                    else ['gnome-text-editor', str(staged)])
            print('Reviewing:', path, flush=True)
            if subprocess.run(args, stdin=tty).returncode:
                raise RuntimeError('Editor failed for ' + str(path))
            if ask('Finish editing and save before answering. Delete original ' + str(path) + ' after successful sync? [y/N] ') == 'y':
                deletes.add(path)
        # Read all edits before touching any live file. The editor never
        # controls file metadata, destinations, or deletion of missing files.
        changes = {}
        for path, (target, token, initial) in records.items():
            if path not in deletes:
                data = read_edit(target)
                if data != initial:
                    changes[path] = data
        for path in changes:
            print('Update:', path)
        for path in sorted(deletes):
            print('Delete:', path)
        if not changes and not deletes:
            print('No changes.')
            keep = False
        elif ask('Finalize the listed changes? [y/N] ') == 'y':
            updated = removed = 0
            try:
                for path, content in changes.items():
                    privileged('write', path, records[path][1], content)
                    updated += 1
                for path in sorted(deletes):
                    privileged('delete', path, records[path][1])
                    removed += 1
            finally:
                print(f'Config sync: {updated}/{len(changes)} updated, {removed}/{len(deletes)} removed.')
            keep = False
        else:
            print('Original files untouched.')
            keep = bool(changes) and ask('Discard staged edits too? [y/N] ') != 'y'
except (Exception, KeyboardInterrupt) as exc:
    print('Config review stopped:', str(exc) if not isinstance(exc, subprocess.CalledProcessError)
          else 'helper exited with status ' + str(exc.returncode), file=sys.stderr)
    sys.exit(1)
finally:
    if keep:
        print('Staged copies retained for recovery:', workspace, file=sys.stderr)
    else:
        shutil.rmtree(workspace)
PY_CONFIG
        then
            issue "Config sync incomplete. Review retained copies before retrying."
        fi
    fi
fi

# Existing config backups from the single scan are handled here, with no age limit.
if [[ "$scan_ok" != true ]]; then
    echo "Backup inventory unavailable."
elif ((${#backup_files[@]} == 0)); then
    echo -e "${green}No existing config backup files found.${reset}"
else
    echo -e "${yellow}Found ${#backup_files[@]} existing config backup file(s):${reset}"
    printf '%s\n' "${backup_files[@]}"
    deleted_count=0
    skipped_count=0
    for file in "${backup_files[@]}"; do
        [[ -f "$file" && ! -L "$file" && "$file" =~ \.backup-[0-9]{8}-[0-9]{6}(-[0-9]+)?$ ]] || continue
        echo -ne "${yellow}Delete $file? (y)es or any other key: ${reset}"
        read -r confirm || exit 1
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            if sudo rm -f -- "$file"; then
                echo -e "${green}Deleted:${reset} ${orange}$file${reset}"
                ((deleted_count++))
            else
                issue "Failed to delete: $file"
                ((skipped_count++))
            fi
        else
            echo -e "${yellow}Skipped:${reset} ${orange}$file${reset}"
            ((skipped_count++))
        fi
    done
    echo -e "${gray}Backup cleanup:${reset}  ${green}Deleted:${reset} ${orange}$deleted_count${reset}  ${yellow}Kept/failed:${reset} ${orange}$skipped_count${reset}"
fi

# Keep a cheap exact pending count for the final health summary; no second filesystem scan.
CONFIG_PENDING_COUNT=0
for file in "${pac_files[@]}"; do
    [[ -e "$file" ]] && ((CONFIG_PENDING_COUNT++))
done

((++current_step))
show_progress $current_step $total_steps
ui_gap
echo -e "${purple}$(printf '%*s' 55 '' | tr ' ' '-') End $(printf '%*s' 55 '' | tr ' ' '-')${reset}"
echo

# Stats after updates
gnome_version_after="$(get_gnome_version)"

explicit_count2=$(pacman -Qe | wc -l)
read total used avail <<< $(df / --block-size=1 | awk 'NR==2 {print $2, $3, $4}')
used_gb2=$(awk -v u="$used" 'BEGIN { printf "%.1f", u/1e9 }')

explicit_diff=$((explicit_count2 - explicit_count))
used_diff=$(awk -v u1="$used_gb2" -v u2="$used_gb" 'BEGIN { d = u1 - u2; printf "%+.1f", d }')

echo -e "${gray}Disk used:${reset} ${orange}${used_gb2}GB${reset}  ${gray}diff:${reset} ${orange}${used_diff}GB${reset}"
echo -e "${gray}Programs:${reset} ${orange}${explicit_count2}${reset}  ${gray}diff:${reset} ${orange}${explicit_diff}${reset}"


# Helper function: list_flatpaks_with_repo_check.
list_flatpaks_with_repo_check() {
    local repo_file="$RUN_DIR/repo_pkgs.txt"
    if [[ ! -f "$repo_file" ]]; then
        echo "Repo list unavailable."
        return 1
    fi
    local -a flatpaks=()
    mapfile -t flatpaks < <(flatpak list --app --columns=application 2> /dev/null | sort)
    if ((${#flatpaks[@]} == 0)); then
        echo -e "${green}No Flatpaks installed.${reset}"
        return 0
    fi
    echo -e "${cyan}Flatpaks:${reset} ${orange}${#flatpaks[@]}${reset}"
    local width=0 app app_base
    for app in "${flatpaks[@]}"; do
        ((${#app} > width)) && width=${#app}
    done
    for app in "${flatpaks[@]}"; do
        app_base="$(flatpak_repo_basename "$app")"
        if repo_exact_package_name "$app_base" "$repo_file" >/dev/null; then
            printf '%s    %b\n' "$app" "${orange}in Manjaro repos${reset}"
        else
            printf '%s\n' "$app"
        fi
    done
}

# Helper function: list_aur_with_repo_check.
list_aur_with_repo_check() {
    local repo_file="$RUN_DIR/repo_pkgs.txt"
    if [[ ! -f "$repo_file" ]]; then
        echo "Repo list unavailable."
        return 1
    fi
    local -a defaultsuffixes=(
        -git -bin -vcs -aur -devel -nightly -wayland -stable -legacy -nox
        -gtk2 -gtk3 -gtk4 -qt4 -qt5 -qt6 -beta -alpha
    )
    local -a aurpkgs=()
    mapfile -t aurpkgs < <(pacman -Qm | awk '{print $1}' | sort)
    if ((${#aurpkgs[@]} == 0)); then
        echo -e "${green}No AUR packages installed.${reset}"
        return 0
    fi
    echo -e "${cyan}AUR packages:${reset} ${orange}${#aurpkgs[@]}${reset}"
    local width=0 pkg base suf
    for pkg in "${aurpkgs[@]}"; do
        ((${#pkg} > width)) && width=${#pkg}
    done
    for pkg in "${aurpkgs[@]}"; do
        base="$pkg"
        for suf in "${defaultsuffixes[@]}"; do
            if [[ "$base" == *"$suf" ]]; then
                base="${base%"$suf"}"
                break
            fi
        done
        if repo_exact_package_name "$base" "$repo_file" >/dev/null || repo_exact_package_name "$pkg" "$repo_file" >/dev/null; then
            printf '%s    %b\n' "$pkg" "${orange}in Manjaro repos${reset}"
        else
            printf '%s\n' "$pkg"
        fi
    done
}
echo
list_aur_with_repo_check
echo
list_flatpaks_with_repo_check

# Helper function: check_newer_manjaro_lts_kernel.
check_newer_manjaro_lts_kernel() {
    _k_mm() {
        local k="${1#linux}" major minor
        if ((${#k} == 2)); then
            major="${k:0:1}"
            minor="${k:1:1}"
        else
            major="${k:0:${#k}-2}"
            minor="${k: -2}"
        fi
        printf '%d.%d\n' "$((10#$major))" "$((10#$minor))"
    }
    local lts_mm
    if ! lts_mm="$(
        curl -fsSL --connect-timeout 10 --max-time 30 'https://www.kernel.org/releases.json' \
            | python3 -c 'import json,sys
d=json.load(sys.stdin)
out=set()
for r in d.get("releases",[]):
    if r.get("moniker")=="longterm" and not r.get("iseol",False):
        v=r.get("version","")
        out.add(".".join(v.split(".")[:2]))
print("\n".join(sorted(out, key=lambda s: tuple(map(int,s.split("."))))))
'
    )"; then
        return 0 # stay silent on network/parse errors
    fi
    mapfile -t avail < <(mhwd-kernel -l | grep -oE 'linux[0-9]+' | sort -u)
    mapfile -t inst < <(mhwd-kernel -li | grep -oE 'linux[0-9]+' | sort -u)
    local latest_avail_line latest_avail_mm latest_avail_k
    latest_avail_line="$(
        for k in "${avail[@]}"; do
            mm="$(_k_mm "$k")"
            grep -qxF "$mm" <<< "$lts_mm" || continue
            printf '%s %s\n' "$mm" "$k"
        done | sort -V | tail -n1
    )"
    [[ -n "$latest_avail_line" ]] || return 0
    read -r latest_avail_mm latest_avail_k <<< "$latest_avail_line"
    local latest_inst_line latest_inst_mm latest_inst_k
    latest_inst_line="$(
        for k in "${inst[@]}"; do
            mm="$(_k_mm "$k")"
            grep -qxF "$mm" <<< "$lts_mm" || continue
            printf '%s %s\n' "$mm" "$k"
        done | sort -V | tail -n1
    )"
    if [[ -n "$latest_inst_line" ]]; then
        read -r latest_inst_mm latest_inst_k <<< "$latest_inst_line"
    else
        latest_inst_mm=""
        latest_inst_k=""
    fi
    if [[ -z "$latest_inst_mm" ]] \
        || [[ "$(printf '%s\n%s\n' "$latest_inst_mm" "$latest_avail_mm" | sort -V | tail -n1)" != "$latest_inst_mm" ]]; then
        echo -e "${yellow}Newer LTS kernel series available: ${orange}${latest_avail_k}${yellow} (installed LTS: ${orange}${latest_inst_k:-none}${yellow})${reset}"
    fi
}
# The kernel notification runs last, after GNOME and post-update health.

# Concise post-update health summary.
echo
echo -e "${cyan}Post-update health:${reset}"

pkg_db_output="$(pacman -Dk 2>&1)"
pkg_db_status=$?
if ((pkg_db_status == 0)); then
    echo -e "${gray}Package database:${reset} ${green}OK${reset}"
else
    issue "Package database: FAIL"
    {
        echo
        echo "===== POST-UPDATE pacman -Dk FAILURE ====="
        printf '%s\n' "$pkg_db_output"
        echo "===== END pacman -Dk FAILURE ====="
    } >> "$log_path"
fi

if rebuild_output=$(get_rebuilds); then
    rebuild_actionable=()
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        rebuild_is_excluded "$p" || rebuild_actionable+=("$p")
    done <<< "$rebuild_output"
    if ((${#rebuild_actionable[@]})); then
        issue "Pending rebuilds: ${rebuild_actionable[*]}"
    else
        echo -e "${green}AUR rebuilds: 0 pending${reset}"
    fi
else
    issue "AUR rebuild status unknown (checkrebuild failed)."
fi
if [[ "$baseline_ok" == true ]] && after_units=$(get_failed_units) &&
   new_units=$(LC_ALL=C comm -13 <(printf '%s\n' "$before_units" | sed '/^$/d') \
                                  <(printf '%s\n' "$after_units" | sed '/^$/d')); then
    if [[ -n "$new_units" ]]; then
        issue "New failed systemd units: $new_units"
    else
        echo -e "${green}New failed services: 0${reset}"
    fi
else
    issue "New failed services: unknown. Check systemctl --failed."
fi
if [[ "$scan_ok" != true ]]; then
    echo "Config files pending: unknown."
else
    echo "Config files pending: $CONFIG_PENDING_COUNT"
fi

# Notify only when this run installed a newer GNOME version.
# Compare against the version captured before the update, not upstream GNOME.
if [[ -n "$gnome_version_before" && -n "$gnome_version_after" &&
      "$gnome_version_before" != "$gnome_version_after" ]] &&
   [[ "$(printf '%s\n%s\n' "$gnome_version_before" "$gnome_version_after" | sort -V | tail -n1)" == "$gnome_version_after" ]]; then
    echo
    echo -e "${yellow}GNOME updated: ${orange}${gnome_version_before}${yellow} -> ${orange}${gnome_version_after}${reset}"
fi

# Keep the newest available Manjaro LTS kernel notification at the very end.
check_newer_manjaro_lts_kernel

#Exit message
press_any_key_to_exit() (
    exec < /dev/tty > /dev/tty 2> /dev/tty || exit 0 # no TTY => don't pause

    local colors=("$cyan" "$red" "$yellow" "$orange" "$green" "$purple" "$gray")
    local msg="Press any key to Exit"
    local delay="0.20"

    # Hide cursor; always restore it.
    printf '\e[?25l'
    trap 'printf "\e[?25h\e[0m\n"' EXIT

    while :; do
        local rows cols row col c
        read -r rows cols < <(stty size 2> /dev/null || echo "24 80")

        row=$((rows / 2))
        col=$(((cols - ${#msg}) / 2))
        ((row < 1)) && row=1
        ((col < 1)) && col=1

        for c in "${colors[@]}"; do
            # Move, print message, clear to end-of-line
            printf '\e[%d;%dH%b%s%b\e[K' "$row" "$col" "$c" "$msg" "$reset"

            # Any key to exit (with timeout for animation)
            if IFS= read -rsn1 -t "$delay" _; then
                exit 0
            fi
        done
    done
)
# Success means the upgrade and all tracked checks completed. A deliberate
# decision to leave a .pacnew pending is not an update failure.
finish_run() {
    local tmp
    if ((${#ISSUES[@]} == 0)); then
        if tmp=$(mktemp "$HOME/.manjaro-success.XXXXXXXXXX") &&
           date +%s >"$tmp" && mv -fT -- "$tmp" "$SUCCESS_STAMP"; then
            echo -e "${green}Update completed successfully.${reset}"
            return 0
        fi
        [[ -z "$tmp" ]] || rm -f -- "$tmp"
        issue "Could not save successful-update timestamp."
    fi
    printf '%bUpdate completed with issues. Last success unchanged.%b\n' "$yellow" "$reset"
    printf '  - %s\n' "${ISSUES[@]}"
    return 2
}
finish_run
run_status=$?
press_any_key_to_exit
exit "$run_status"

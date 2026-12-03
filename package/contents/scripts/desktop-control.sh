#!/usr/bin/env bash
# Helper invoked by the Plasma 5 widget's executable data engine.
# Desktop names are persistent KDE/KWin settings; session-only notes never enter here.
set -euo pipefail

usage() {
    echo "Usage: desktop-control.sh settings | rename <desktop-id-or-number> <position> <new-name> | reset-all <desktop-id-or-number> <position> [<desktop-id-or-number> <position> ...] | auto-reset-check <enabled|disabled> [<desktop-id-or-number> <position> ...]" >&2
    exit 2
}

# Reuse the same KWin D-Bus rename path for one desktop or for the full batch.
rename_desktop() {
    local desktop_key="$1" position="$2" name="$3" config_file
    [[ "$position" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid desktop position." >&2; return 2; }
    [[ -n "$desktop_key" && "$desktop_key" != *$'\n'* && "$desktop_key" != *$'\r'* ]] || {
        echo "Invalid desktop ID." >&2
        return 2
    }
    [[ "$name" != *$'\n'* && "$name" != *$'\r'* ]] || {
        echo "The desktop name must be on one line." >&2
        return 2
    }
    # Blank names restore the stable English Desktop N default.
    if [[ -z "${name//[[:space:]]/}" ]]; then
        name="Desktop ${position}"
    fi
    command -v dbus-send >/dev/null 2>&1 || { echo "dbus-send is required." >&2; return 1; }

    # TaskManager.VirtualDesktopInfo exposes 1-based numbers on X11 but
    # UUID strings on Wayland. KWin's D-Bus setter always expects a UUID.
    if [[ "$desktop_key" =~ ^[1-9][0-9]*$ ]]; then
        [[ "$desktop_key" == "$position" ]] || { echo "Desktop ID/position mismatch." >&2; return 2; }
        if command -v kreadconfig5 >/dev/null 2>&1; then
            desktop_key="$(kreadconfig5 --file kwinrc --group Desktops --key "Id_${position}")" || {
                echo "Could not read the KWin desktop UUID." >&2
                return 1
            }
        else
            config_file="${XDG_CONFIG_HOME:-$HOME/.config}/kwinrc"
            [[ -f "$config_file" ]] || { echo "Could not locate KWin configuration." >&2; return 1; }
            desktop_key="$(awk -F= -v wanted="Id_${position}" '$1 == wanted { print substr($0, index($0, "=") + 1); exit }' "$config_file")"
        fi
        [[ -n "$desktop_key" ]] || { echo "Could not resolve the KWin desktop UUID." >&2; return 1; }
    fi
    dbus-send --session --print-reply --reply-timeout=4000 \
        --dest=org.kde.KWin /VirtualDesktopManager \
        org.kde.KWin.VirtualDesktopManager.setDesktopName \
        "string:${desktop_key}" "string:${name}" >/dev/null || {
            echo "KWin could not rename Desktop ${position}." >&2
            return 1
        }

    # Persist the numbered name in kwinrc for affected KWin releases.
    # Do not restart KWin or touch notes, colors, and icons.
    if command -v kwriteconfig5 >/dev/null 2>&1; then
        kwriteconfig5 --file kwinrc --group Desktops --key "Name_${position}" "$name" || {
            echo "Could not persist the name of Desktop ${position}." >&2
            return 1
        }
    fi
}

validate_reset_args() {
    [[ $# -ge 2 && $(( $# % 2 )) -eq 0 ]] || {
        echo "Reset requires one or more desktop ID/position pairs." >&2
        return 2
    }
    local -a args=("$@")
    local i key position
    local -A seen_positions=()
    for ((i = 0; i < ${#args[@]}; i += 2)); do
        key="${args[i]}"
        position="${args[i+1]}"
        [[ -n "$key" && "$key" != *$'\n'* && "$key" != *$'\r'* ]] || {
            echo "Invalid desktop ID." >&2
            return 2
        }
        [[ "$position" =~ ^[1-9][0-9]*$ ]] || {
            echo "Invalid desktop position." >&2
            return 2
        }
        if [[ "$key" =~ ^[1-9][0-9]*$ && "$key" != "$position" ]]; then
            echo "Desktop ID/position mismatch." >&2
            return 2
        fi
        [[ -z "${seen_positions[$position]+x}" ]] || {
            echo "Duplicate desktop position: ${position}." >&2
            return 2
        }
        seen_positions[$position]=1
    done
}

# Manual reset keeps its existing one-pass behavior. Automatic reset calls the
# same operation repeatedly only when KWin is still starting or a transient
# D-Bus/configuration write fails.
reset_all_names() {
    validate_reset_args "$@" || return $?
    local -a args=("$@")
    local i position failures=0
    for ((i = 0; i < ${#args[@]}; i += 2)); do
        position="${args[i+1]}"
        if ! rename_desktop "${args[i]}" "$position" "Desktop ${position}"; then
            echo "Failed to reset Desktop ${position}." >&2
            failures=$((failures + 1))
        fi
    done
    if (( failures > 0 )); then
        echo "Unable to reset ${failures} virtual desktop name(s)." >&2
        return 1
    fi
    printf 'Reset %s desktop name(s).\n' "$(( ${#args[@]} / 2 ))"
}

kwin_is_ready() {
    local reply
    reply="$(dbus-send --session --print-reply --reply-timeout=1000 \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.NameHasOwner string:org.kde.KWin 2>/dev/null)" || return 1
    [[ "$reply" == *"boolean true"* ]]
}

current_session_id() {
    local session_id="${XDG_SESSION_ID:-}" audit_id="" sessions candidate active type
    if [[ -z "$session_id" || "$session_id" == "unspecified" ]]; then
        if [[ -r /proc/self/sessionid ]]; then
            read -r audit_id < /proc/self/sessionid || true
            if [[ "$audit_id" =~ ^[0-9]+$ && "$audit_id" != "0" && "$audit_id" != "4294967295" ]]; then
                session_id="audit-${audit_id}"
            fi
        fi
    fi
    if [[ -z "$session_id" ]] && command -v loginctl >/dev/null 2>&1; then
        sessions="$(loginctl show-user "$(id -u)" -p Sessions --value 2>/dev/null || true)"
        for candidate in $sessions; do
            active="$(loginctl show-session "$candidate" -p Active --value 2>/dev/null || true)"
            type="$(loginctl show-session "$candidate" -p Type --value 2>/dev/null || true)"
            if [[ "$active" == "yes" && ( "$type" == "x11" || "$type" == "wayland" ) ]]; then
                session_id="$candidate"
                break
            fi
        done
    fi
    if [[ -z "$session_id" && -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
        local bus_hash
        bus_hash="$(printf '%s|%s|%s' "$DBUS_SESSION_BUS_ADDRESS" \
            "${XDG_SESSION_TYPE:-}" "${XDG_VTNR:-}" | sha256sum | awk '{print $1}')"
        session_id="bus-${bus_hash:0:24}"
    fi
    [[ -n "$session_id" ]] || {
        echo "Cannot identify the current KDE login session; automatic reset was not run." >&2
        return 1
    }
    printf '%s' "$session_id"
}

write_session_marker() {
    local marker="$1" value="$2" temporary="${1}.tmp.$$"
    (umask 077; printf '%s\n' "$value" > "$temporary") && mv -f -- "$temporary" "$marker"
}

auto_reset_check() {
    local mode="$1"
    shift
    [[ "$mode" == "enabled" || "$mode" == "disabled" ]] || usage
    if [[ "$mode" == "enabled" ]]; then
        validate_reset_args "$@" || return $?
        command -v dbus-send >/dev/null 2>&1 || {
            echo "dbus-send is required for automatic desktop-name reset." >&2
            return 1
        }
    elif [[ $# -ne 0 ]]; then
        usage
    fi

    local session_id runtime_root state_dir safe_session_id lock_file marker
    session_id="$(current_session_id)" || return 1
    runtime_root="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}/kde-virtual-desktop-notes-${UID}}"
    state_dir="${runtime_root%/}/kde-virtual-desktop-notes"
    mkdir -p -- "$state_dir" || { echo "Cannot create the automatic-reset session state directory." >&2; return 1; }
    chmod 700 "$state_dir" || { echo "Cannot secure the automatic-reset session state directory." >&2; return 1; }
    safe_session_id="$(printf '%s' "$session_id" | tr -c '[:alnum:]_.-' '_')"
    lock_file="$state_dir/auto-reset-${safe_session_id}.lock"
    marker="$state_dir/auto-reset-${safe_session_id}.checked"
    command -v flock >/dev/null 2>&1 || { echo "flock is required for a safe one-time session reset." >&2; return 1; }
    if ! exec 9>"$lock_file"; then
        echo "Cannot open the automatic-reset session lock." >&2
        return 1
    fi
    flock -w 90 9 || { echo "Timed out waiting for the automatic-reset session lock." >&2; return 1; }

    if [[ -f "$marker" ]]; then
        echo "Automatic desktop-name reset was already checked for this login session; skipping."
        return 0
    fi

    if [[ "$mode" == "disabled" ]]; then
        write_session_marker "$marker" "disabled" || {
            echo "Cannot record the disabled automatic-reset setting for this session." >&2
            return 1
        }
        echo "Automatic desktop-name reset is disabled for this login session."
        return 0
    fi

    local attempt max_attempts=30 last_error="KWin D-Bus interface is not ready." attempt_output
    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        if kwin_is_ready; then
            if attempt_output="$(reset_all_names "$@" 2>&1)"; then
                [[ -z "$attempt_output" ]] || printf '%s\n' "$attempt_output"
                write_session_marker "$marker" "completed" || {
                    echo "Desktop names were reset, but the session marker could not be saved." >&2
                    return 1
                }
                echo "Automatic desktop-name reset completed for this login session."
                return 0
            else
                last_error="$attempt_output"
            fi
        fi
        if (( attempt < max_attempts )); then
            sleep 1
        fi
    done
    echo "Automatic desktop-name reset failed after ${max_attempts} attempts; no session marker was saved, so a later Plasma Shell startup can retry." >&2
    [[ -z "$last_error" ]] || printf '%s\n' "$last_error" >&2
    return 1
}

command="${1:-}"
case "$command" in
    settings)
        [[ $# -eq 1 ]] || usage
        if command -v systemsettings5 >/dev/null 2>&1; then
            nohup systemsettings5 kcm_kwin_virtualdesktops >/dev/null 2>&1 </dev/null &
        elif command -v kcmshell5 >/dev/null 2>&1; then
            nohup kcmshell5 kcm_kwin_virtualdesktops >/dev/null 2>&1 </dev/null &
        else
            echo "KDE System Settings 5 is not installed." >&2
            exit 1
        fi
        ;;
    rename)
        [[ $# -eq 4 ]] || usage
        rename_desktop "$2" "$3" "$4"
        ;;
    reset-all)
        shift
        reset_all_names "$@"
        ;;
    auto-reset-check)
        [[ $# -ge 2 ]] || usage
        mode="$2"
        shift 2
        auto_reset_check "$mode" "$@"
        ;;
    *) usage ;;
esac

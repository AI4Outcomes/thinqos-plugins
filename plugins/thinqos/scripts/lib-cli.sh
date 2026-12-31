# shellcheck shell=sh
# Find the thinqOS command-line tool, check that it runs, and repair it when it
# does not (TOS-8289).
#
# Sourced after lib-host.sh, never executed. The plugin reaches people through
# the host's plugin updates; the CLI is a separate uv tool. A CLI that cannot
# start also cannot update or repair itself, and before this every hook failed
# silently against it. Seen on Windows: an upgrade left the tool environment
# half removed, so the launcher existed but every call raised
# `ModuleNotFoundError: No module named 'thinqos_capture'`.
#
# What the hooks do about it:
#   - a missing CLI, or one whose `--help` fails, counts as broken;
#   - the repair reinstalls the tool with uv, in a detached worker, so no
#     session waits on a download;
#   - nothing while the CLI's own upgrade holds its lock (see
#     thinqos_upgrade_in_progress): its tool environment is briefly absent
#     then, and a reinstall into the same place would collide with it;
#   - one repair at a time (a lock directory) and at most one attempt per
#     THINQOS_REPAIR_INTERVAL_S (a stamp file), so a failure that persists
#     cannot retry on every hook event;
#   - the person is told once, through the hook's `systemMessage`, what was
#     wrong, whether it was fixed, and the command to run when it was not.
#
# Paths follow the CLI (selfupdate.py): UV_TOOL_BIN_DIR, then XDG_BIN_HOME,
# then ~/.local/bin for the launcher; UV_TOOL_DIR for the tool environments.
# uv itself reads the same variables, so a reinstall lands where they point.
#
# Every function here is fail-open: nothing in this file makes a hook fail.

# The reinstall. `--force` rebuilds the tool environment even when uv's receipt
# says it is installed, which is what a half-removed environment needs (checked
# on Windows against an environment with the package, then also python.exe,
# deleted). `--link-mode copy` matches the CLI's own installs: hardlinks into a
# cloud-synced profile fail on Windows.
THINQOS_REPAIR_COMMAND="uv tool install --force --link-mode copy thinqos"

THINQOS_NOTICE_SHOWN=""

# Who is asking, for the messages that name a host. The Claude Code plugin
# leaves these unset; the Codex guard (codex-guard.sh) sets them.
thinqos_client_name() {
    printf '%s
' "${THINQOS_CLIENT_NAME:-Claude Code}"
}

thinqos_client_id() {
    printf '%s
' "${THINQOS_CLIENT_ID:-claude}"
}

thinqos_is_windows() {
    # THINQOS_PLUGIN_PLATFORM lets the tests exercise either branch anywhere.
    case "${THINQOS_PLUGIN_PLATFORM:-}" in
        windows) return 0 ;;
        posix) return 1 ;;
    esac
    case "$(uname -s 2>/dev/null)" in
        MINGW* | MSYS* | CYGWIN*) return 0 ;;
    esac
    return 1
}

# Git Bash hands Windows-form paths through from the environment (APPDATA,
# or a UV_TOOL_DIR set in PowerShell); convert them so tests and globs work.
thinqos_unix_path() {
    case "$1" in
        *\\* | [A-Za-z]:*)
            if command -v cygpath >/dev/null 2>&1; then
                cygpath -u "$1" 2>/dev/null && return 0
            fi
            ;;
    esac
    printf '%s\n' "$1"
}

thinqos_bin_dir() {
    if [ -n "${UV_TOOL_BIN_DIR:-}" ]; then
        thinqos_unix_path "$UV_TOOL_BIN_DIR"
    elif [ -n "${XDG_BIN_HOME:-}" ]; then
        thinqos_unix_path "$XDG_BIN_HOME"
    else
        printf '%s\n' "$HOME/.local/bin"
    fi
}

thinqos_tool_dir() {
    if [ -n "${UV_TOOL_DIR:-}" ]; then
        thinqos_unix_path "$UV_TOOL_DIR"
    elif thinqos_is_windows; then
        thinqos_unix_path "${APPDATA:-$HOME/AppData/Roaming}/uv/tools"
    else
        printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/uv/tools"
    fi
}

# Print the CLI to run, or nothing. Resolution order (TOS-1649): the Windows
# thinqos.cmd launcher first, because uv's own thinqos.exe is unsigned and
# Application Control may block it; then `thinqos`; then the retired
# `thinqos-harvest` name for machines that never upgraded.
thinqos_find_cli() {
    _tq_bindir="$(thinqos_bin_dir)"
    if [ -f "$_tq_bindir/thinqos.cmd" ]; then
        printf '%s\n' "$_tq_bindir/thinqos.cmd"
        return 0
    fi
    for _tq_name in thinqos thinqos-harvest; do
        _tq_found="$(command -v "$_tq_name" 2>/dev/null)"
        if [ -z "$_tq_found" ] && [ -x "$_tq_bindir/$_tq_name" ]; then
            _tq_found="$_tq_bindir/$_tq_name"
        fi
        if [ -n "$_tq_found" ]; then
            printf '%s\n' "$_tq_found"
            return 0
        fi
    done
    return 1
}

# Set BIN to the CLI to run, or to nothing: thinqos_find_cli without its
# subshells where the answer is the usual one. Every hook runs this while the
# person waits, and on a busy Windows computer each subshell or helper program
# takes a second or two to start (COM-1417).
thinqos_set_bin() {
    BIN="$HOME/.local/bin/thinqos.cmd"
    if [ -n "${UV_TOOL_BIN_DIR:-}${XDG_BIN_HOME:-}" ] || [ ! -f "$BIN" ]; then
        BIN="$(thinqos_find_cli)"
    fi
}

# Run the CLI at $BIN with "$@". The Windows launcher is a batch file with one
# command in it, so run that command here instead of starting cmd.exe to read
# it. A launcher that says anything else is run as it is.
thinqos_run_cli() {
    case "$BIN" in
        *.cmd)
            _tq_line=""
            { IFS= read -r _tq_line && IFS= read -r _tq_line; } <"$BIN" 2>/dev/null
            case "$_tq_line" in
                '"'*'\python.exe" -m thinqos_capture %*'*)
                    _tq_line="${_tq_line#?}"
                    _tq_line="${_tq_line%%\"*}"
                    if [ -f "$_tq_line" ]; then
                        "$_tq_line" -m thinqos_capture "$@"
                        return $?
                    fi
                    ;;
            esac
            ;;
    esac
    "$BIN" "$@"
}

# Print an absolute uv, or nothing. Hooks run in a non-login shell that often
# lacks uv's directory on PATH, so look where its installers put it.
thinqos_find_uv() {
    _tq_found="$(command -v uv 2>/dev/null)"
    if [ -n "$_tq_found" ]; then
        printf '%s\n' "$_tq_found"
        return 0
    fi
    _tq_winget=""
    if [ -n "${LOCALAPPDATA:-}" ]; then
        _tq_winget="$(thinqos_unix_path "$LOCALAPPDATA")/Microsoft/WinGet/Links/uv.exe"
    fi
    for _tq_candidate in "$HOME/.local/bin/uv" "$HOME/.local/bin/uv.exe" \
        "$HOME/.cargo/bin/uv" "$HOME/.cargo/bin/uv.exe" \
        /opt/homebrew/bin/uv /usr/local/bin/uv "$_tq_winget"; do
        if [ -n "$_tq_candidate" ] && [ -f "$_tq_candidate" ]; then
            printf '%s\n' "$_tq_candidate"
            return 0
        fi
    done
    return 1
}

# Run "$@" for at most $1 seconds. Returns its status, or 124 when it was
# stopped for running too long. Callers redirect its output. Polls instead of
# a watchdog process so nothing outlives the hook; fractional sleep works on
# GNU, BSD/macOS and busybox, and if it did not the loop would only end early
# with 124, which every caller treats as "not known to be broken".
thinqos_run_bounded() {
    _tq_ticks=$(($1 * 5))
    shift
    "$@" </dev/null &
    _tq_pid=$!
    while kill -0 "$_tq_pid" 2>/dev/null; do
        if [ "$_tq_ticks" -le 0 ]; then
            kill "$_tq_pid" 2>/dev/null
            wait "$_tq_pid" 2>/dev/null
            return 124
        fi
        sleep 0.2
        _tq_ticks=$((_tq_ticks - 1))
    done
    wait "$_tq_pid"
}

# 0 unless the CLI at $1 demonstrably cannot start. `--help` works on every
# CLI release (`--version` only from 1.9.0). A call still running at the limit
# is not counted as broken: a slow cold start is not a broken install, and
# reinstalling over a tool that is in use is how this breakage happens.
thinqos_cli_runs() {
    thinqos_run_bounded "${THINQOS_HEALTH_TIMEOUT_S:-5}" "$1" --help >/dev/null 2>&1
    _tq_rc=$?
    [ "$_tq_rc" -eq 0 ] || [ "$_tq_rc" -eq 124 ]
}

# Tell the CLI when the host started this hook, so its lookup ends inside the
# host's limit even when this shell and Python were slow to start (COM-1417).
# EPOCHSECONDS costs no process (bash 5, which is Git Bash's sh). A shell
# without it leaves the CLI counting from its own start, as before. Always set,
# so a value inherited from an outer hook never reaches the CLI.
thinqos_mark_hook_start() {
    # shellcheck disable=SC3028 # empty in a shell without it, on purpose
    THINQOS_HOOK_STARTED_AT="${EPOCHSECONDS:-}"
    export THINQOS_HOOK_STARTED_AT
}

# The CLI ran a hook to the end just now. Touching a file starts no process.
thinqos_mark_cli_ok() {
    _tq_state="${THINQOS_PLUGIN_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thinqos-plugin}"
    [ -d "$_tq_state" ] || mkdir -p "$_tq_state" 2>/dev/null || return 0
    # `true`, not `:`: a failed redirection on a special builtin ends the shell.
    { true >"$_tq_state/cli-ok"; } 2>/dev/null
    return 0
}

thinqos_cli_ok_recently() {
    thinqos_is_fresh "$(thinqos_repair_state_dir)/cli-ok" "${THINQOS_CLI_OK_S:-3600}"
}

thinqos_repair_state_dir() {
    printf '%s\n' "${THINQOS_PLUGIN_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thinqos-plugin}"
}

# 0 when $1 exists and was modified less than $2 seconds ago.
thinqos_is_fresh() {
    [ -e "$1" ] || return 1
    # GNU form FIRST: on Linux `stat -f %m` can succeed and print a MOUNT POINT,
    # which would mask the BSD fallback. `stat -c` errors cleanly on BSD/macOS.
    _tq_mtime="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null)"
    case "$_tq_mtime" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ $(($(date +%s) - _tq_mtime)) -lt "$2" ]
}

# 0 when the CLI already took a mid-session snapshot of the session in hook input
# $1 inside the debounce window, so starting Python would only find that out.
# PostToolUse runs after every tool call, and on Windows that start takes a second
# on an idle computer and many on a busy one (COM-1417). The CLI stamps one file
# per session, named by the sha1 of the transcript path, in the state directory
# of the account it posts to (incremental.py, accountscope.py); the first path is
# where releases before per-account state put it. Anything uncertain returns 1,
# and the CLI makes the real check.
thinqos_capture_is_recent() {
    _tq_iv="${THINQOS_INCREMENTAL_MIN_INTERVAL_S:-90}"
    case "$_tq_iv" in
        '' | *[!0-9]*) return 1 ;;
    esac
    # The path is a JSON string: a Windows path arrives with its backslashes doubled.
    _tq_path="$(printf '%s' "$1" | sed -n \
        -e '/"transcript_path"[[:space:]]*:[[:space:]]*"/{' \
        -e 's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/' \
        -e 's/\\\\/\\/g' -e p -e '}')"
    [ -n "$_tq_path" ] || return 1
    # sha1sum first: on Windows shasum is a Perl script and slow to start.
    _tq_digest="$(printf '%s' "$_tq_path" | { sha1sum 2>/dev/null || shasum 2>/dev/null; })"
    _tq_digest="${_tq_digest%% *}"
    [ -n "$_tq_digest" ] || return 1
    for _tq_stamp in "$HOME/.config/thinqos/debounce/$_tq_digest" \
        "$HOME"/.config/thinqos/accounts/v1/*/debounce/"$_tq_digest"; do
        thinqos_is_fresh "$_tq_stamp" "$_tq_iv" && return 0
    done
    return 1
}

# Print a message to the person, once per hook run. Claude Code shows a hook's
# `systemMessage` to the person directly, on every hook event. Only called
# where this script owns stdout: the CLI's own prime output is JSON too, and
# two documents on one stdout would lose both.
thinqos_show_notice() {
    [ -z "$THINQOS_NOTICE_SHOWN" ] || return 1
    THINQOS_NOTICE_SHOWN=1
    # The texts are fixed strings, but never let one break the JSON.
    _tq_text="$(printf '%s' "$1" | tr -d '"\\\r' | tr '\n' ' ')"
    printf '{"systemMessage": "%s"}\n' "$_tq_text"
}

# Show the repair worker's result if one is waiting. Claiming it with a rename
# makes parallel hooks show it once between them.
thinqos_deliver_pending_notice() {
    [ -z "$THINQOS_NOTICE_SHOWN" ] || return 1
    # Runs on every tool call: no subshell until there is something to show.
    _tq_state="${THINQOS_PLUGIN_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thinqos-plugin}"
    [ -f "$_tq_state/notice" ] || return 1
    _tq_claim="$_tq_state/notice.$$"
    mv "$_tq_state/notice" "$_tq_claim" 2>/dev/null || return 1
    _tq_text="$(cat "$_tq_claim" 2>/dev/null)"
    rm -f "$_tq_claim"
    [ -n "$_tq_text" ] || return 1
    thinqos_show_notice "$_tq_text"
}

# mkdir is atomic on every filesystem these hooks meet, NTFS under Git Bash
# included. A lock older than any repair can run was left by a worker that
# died; it is moved aside by one hook (rename is atomic) and taken over.
thinqos_repair_lock() {
    _tq_lock="$1/repair.lock"
    mkdir "$_tq_lock" 2>/dev/null && return 0
    thinqos_is_fresh "$_tq_lock" "${THINQOS_REPAIR_LOCK_STALE_S:-900}" && return 1
    mv "$_tq_lock" "$_tq_lock.stale.$$" 2>/dev/null || return 1
    rm -rf "$_tq_lock.stale.$$"
    mkdir "$_tq_lock" 2>/dev/null
}

thinqos_repair_unlock() {
    rm -rf "$1/repair.lock"
}

# 0 while the CLI's own upgrade is running. On Windows it moves thinqos.exe and
# the tool environment aside, runs uv into the empty place and moves them back
# on failure, holding <tool dir>/../thinqos-upgrade-backup/upgrade.lock all
# the while. For those seconds the CLI looks missing or broken; a reinstall
# then would run uv into the same place at the same time. A lock older than
# the CLI's own timeout (20 minutes) was left by an upgrade that died.
thinqos_upgrade_in_progress() {
    thinqos_is_fresh "$(dirname "$(thinqos_tool_dir)")/thinqos-upgrade-backup/upgrade.lock" \
        "${THINQOS_UPGRADE_LOCK_STALE_S:-1200}"
}

# 0 when this computer had the CLI set up before, so a missing one was lost
# rather than never installed. Someone who installed the plugin but never the
# CLI gets setup instructions, not a silent install of a tool with no account.
thinqos_was_set_up() {
    [ -d "$HOME/.config/thinqos" ] || [ -d "$HOME/.config/thinqos-harvest" ] ||
        [ -d "$(thinqos_tool_dir)/thinqos" ]
}

# 0 when another process has $1 open as a running program or loaded library.
# Windows refuses write access to such a file; opening it for append writes
# nothing and leaves its timestamps alone. A read-only file proves nothing.
thinqos_file_in_use() {
    [ -f "$1" ] && [ -w "$1" ] || return 1
    if (: >>"$1") 2>/dev/null; then
        return 1
    fi
    return 0
}

# Windows only: 0 when a process is running uv's thinqos.exe trampoline or
# from the tool environment, such as an open Codex session's `thinqos mcp
# serve` or a self-update still in flight. Windows cannot delete a file in
# use. Every `uv tool install` deletes and recreates <bin dir>/thinqos.exe;
# when that delete fails, uv rolls back by deleting the whole tool
# environment, which stops halfway at the running python.exe: the
# half-removed state being repaired (shown on uv 0.13.12). On macOS and Linux
# a running program keeps its deleted files, so a reinstall under it is safe
# and uv's own lock on the tool directory serializes installs.
thinqos_tool_env_busy() {
    thinqos_is_windows || return 1
    thinqos_file_in_use "$(thinqos_bin_dir)/thinqos.exe" && return 0
    _tq_env="$(thinqos_tool_dir)/thinqos"
    [ -d "$_tq_env" ] || return 1
    for _tq_file in "$_tq_env"/Scripts/*.exe; do
        thinqos_file_in_use "$_tq_file" && return 0
    done
    find "$_tq_env/Lib/site-packages" -name '*.pyd' 2>/dev/null | {
        while IFS= read -r _tq_file; do
            thinqos_file_in_use "$_tq_file" && exit 0
        done
        exit 1
    }
}

# Windows: write the thinqos.cmd launcher the CLI writes (ensure_windows_launcher
# in selfupdate.py, byte for byte) and move uv's unsigned thinqos.exe aside so
# PATHEXT cannot pick it first. A reinstall recreates thinqos.exe, and when the
# launcher itself was lost nothing else would write it until the next upgrade.
thinqos_write_windows_launcher() {
    _tq_bindir="$(thinqos_bin_dir)"
    _tq_python="$(thinqos_tool_dir)/thinqos/Scripts/python.exe"
    [ -f "$_tq_python" ] || return 1
    if command -v cygpath >/dev/null 2>&1; then
        _tq_python="$(cygpath -w "$_tq_python")"
    fi
    mkdir -p "$_tq_bindir" || return 1
    _tq_tmp="$_tq_bindir/thinqos.cmd.tmp.$$"
    if ! printf '@echo off\r\n"%s" -m thinqos_capture %%*\r\nexit /b %%ERRORLEVEL%%\r\n' \
        "$_tq_python" >"$_tq_tmp"; then
        rm -f "$_tq_tmp"
        return 1
    fi
    # Rewrite only on a difference: cmd.exe reads a running batch file as it
    # goes, so replacing one in use with identical bytes gains nothing.
    if [ -f "$_tq_bindir/thinqos.cmd" ] && cmp -s "$_tq_tmp" "$_tq_bindir/thinqos.cmd"; then
        rm -f "$_tq_tmp"
    elif ! mv -f "$_tq_tmp" "$_tq_bindir/thinqos.cmd"; then
        rm -f "$_tq_tmp"
        return 1
    fi
    if [ -f "$_tq_bindir/thinqos.exe" ]; then
        mv -f "$_tq_bindir/thinqos.exe" "$_tq_bindir/thinqos.exe.uv" || return 1
    fi
    return 0
}

# Windows: rename <bin dir>/thinqos.exe to thinqos.exe.old-<stamp> before uv
# runs, so a program that starts the trampoline after the in-use check
# cannot make uv's delete of it fail. Windows lets a running program be
# renamed, only not deleted; Git Bash's mv is a true rename here (checked on
# Windows 11 against a running exe with a native directory listing). Sets
# _tq_aside to the new name, or empty when there was nothing to move.
thinqos_set_trampoline_aside() {
    _tq_aside=""
    _tq_bindir="$(thinqos_bin_dir)"
    [ -f "$_tq_bindir/thinqos.exe" ] || return 0
    _tq_target="$_tq_bindir/thinqos.exe.old-$(date +%Y%m%d%H%M%S)-$$"
    mv -f "$_tq_bindir/thinqos.exe" "$_tq_target" || return 1
    _tq_aside="$_tq_target"
    return 0
}

# Remove trampolines set aside earlier, by this or by the CLI's upgrade.
# One still running is skipped rather than removed: Git Bash's rm "succeeds"
# on a running exe by moving it to the recycle bin until the program exits,
# which is not a deletion this should rely on.
thinqos_clean_old_trampolines() {
    for _tq_old in "$(thinqos_bin_dir)"/thinqos.exe.old-*; do
        [ -f "$_tq_old" ] || continue
        thinqos_file_in_use "$_tq_old" && continue
        rm -f "$_tq_old"
    done
    return 0
}

thinqos_problem_text() {
    if [ "$1" = missing ]; then
        echo "the thinqOS command-line tool on this computer is missing, so your Mind is not being recalled or saved."
    else
        echo "the thinqOS command-line tool on this computer has stopped working, so your Mind is not being recalled or saved."
    fi
}

# Called by a hook that found the CLI missing ($1 = missing) or unable to start
# ($1 = broken). Decides whether to repair, and says so at most once. Never
# fails the hook and never waits longer than THINQOS_REPAIR_WAIT_S.
thinqos_cli_unhealthy() {
    _tq_reason="$1"
    thinqos_deliver_pending_notice && return 0
    # The CLI is upgrading itself: say nothing and record nothing, so the
    # next hook decides afresh once the upgrade has finished or failed.
    thinqos_upgrade_in_progress && return 0
    _tq_state="$(thinqos_repair_state_dir)"
    _tq_interval="${THINQOS_REPAIR_INTERVAL_S:-21600}"
    # Cheap exit before the lock: after an attempt, stay quiet until the
    # interval has passed. The person was told when it was made.
    thinqos_is_fresh "$_tq_state/last-attempt" "$_tq_interval" && return 0
    mkdir -p "$_tq_state" 2>/dev/null || return 0
    # Held by a repair in progress, or by a parallel hook deciding right now.
    thinqos_repair_lock "$_tq_state" || return 0
    if thinqos_is_fresh "$_tq_state/last-attempt" "$_tq_interval"; then
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    if [ "$_tq_reason" = missing ] && ! thinqos_was_set_up; then
        if ! thinqos_is_fresh "$_tq_state/setup-notice" "${THINQOS_SETUP_NOTICE_INTERVAL_S:-604800}"; then
            : >"$_tq_state/setup-notice"
            thinqos_show_notice "thinqOS: the thinqOS command-line tool is not installed on this computer, so your Mind is not recalled or saved in $(thinqos_client_name). To set it up, run this in a terminal: uvx thinqos install --client $(thinqos_client_id)"
        fi
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    _tq_problem="$(thinqos_problem_text "$_tq_reason")"
    if [ "${THINQOS_PLUGIN_NO_REPAIR:-}" = "1" ]; then
        : >"$_tq_state/last-attempt"
        thinqos_show_notice "thinqOS: $_tq_problem To fix it, run this in a terminal: $THINQOS_REPAIR_COMMAND"
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    _tq_uv="$(thinqos_find_uv)"
    if [ -z "$_tq_uv" ]; then
        : >"$_tq_state/last-attempt"
        thinqos_show_notice "thinqOS: $_tq_problem It could not be reinstalled automatically because uv, the installer it uses, was not found. Install uv from https://docs.astral.sh/uv/ and then run this in a terminal: $THINQOS_REPAIR_COMMAND"
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    if thinqos_tool_env_busy; then
        # No attempt stamp: the next hook checks again, so the repair runs
        # as soon as the other program lets go. Only the notice is limited.
        if ! thinqos_is_fresh "$_tq_state/busy-notice" "$_tq_interval"; then
            : >"$_tq_state/busy-notice"
            thinqos_show_notice "thinqOS: $_tq_problem Another program on this computer is still using it, so it was not reinstalled yet; that is tried again automatically. To fix it now, close other apps that use thinqOS, such as Codex or Claude Code, and then run this in a terminal: $THINQOS_REPAIR_COMMAND"
        fi
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    : >"$_tq_state/last-attempt"
    rm -f "$_tq_state/busy-notice"
    # The worker owns the lock from here and removes it when done.
    _tq_worker="$(thinqos_scripts_dir)/repair-cli.sh"
    if [ "${THINQOS_REPAIR_SYNC:-}" = "1" ]; then
        sh "$_tq_worker" "$_tq_reason" "$_tq_uv" >/dev/null 2>&1
    else
        thinqos_detach "" sh "$_tq_worker" "$_tq_reason" "$_tq_uv"
    fi
    # A reinstall from uv's cache takes about a second. Wait briefly so the
    # common case is reported in this hook; a slower one is reported by the
    # next hook that can show a message.
    _tq_ticks=$((${THINQOS_REPAIR_WAIT_S:-3} * 5))
    while [ ! -f "$_tq_state/notice" ] && [ "$_tq_ticks" -gt 0 ]; do
        sleep 0.2
        _tq_ticks=$((_tq_ticks - 1))
    done
    thinqos_deliver_pending_notice
    return 0
}

thinqos_scripts_dir() {
    printf '%s\n' "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts"
}

# The detached worker's body (repair-cli.sh). $1 = missing|broken, $2 = uv.
# Bounded by THINQOS_REPAIR_TIMEOUT_S; always leaves a notice and frees the lock.
thinqos_repair_run() {
    _tq_reason="$1"
    _tq_uv="$2"
    _tq_state="$(thinqos_repair_state_dir)"
    _tq_log="$_tq_state/repair.log"
    # Run from the state directory: uv reads configuration and Python version
    # pins from the working directory, which for a hook is the person's project.
    cd "$_tq_state" || {
        thinqos_repair_unlock "$_tq_state"
        return 1
    }
    echo "thinqOS plugin repair, $(date), CLI $_tq_reason" >"$_tq_log" 2>&1
    # The CLI may have started its own upgrade since the hook decided. Stand
    # down without a word and without using up the attempt.
    if thinqos_upgrade_in_progress; then
        echo "the CLI is upgrading itself; not reinstalling" >>"$_tq_log"
        rm -f "$_tq_state/last-attempt"
        thinqos_repair_unlock "$_tq_state"
        return 0
    fi
    _tq_aside=""
    _tq_rc=0
    if thinqos_is_windows && ! thinqos_set_trampoline_aside >>"$_tq_log" 2>&1; then
        echo "could not move thinqos.exe aside; not running uv" >>"$_tq_log"
        _tq_rc=1
    fi
    if [ "$_tq_rc" -eq 0 ]; then
        [ -z "$_tq_aside" ] || echo "moved thinqos.exe to $_tq_aside" >>"$_tq_log"
        echo "running: $_tq_uv tool install --force --link-mode copy thinqos" >>"$_tq_log"
        thinqos_run_bounded "${THINQOS_REPAIR_TIMEOUT_S:-300}" \
            "$_tq_uv" tool install --force --link-mode copy thinqos >>"$_tq_log" 2>&1
        _tq_rc=$?
        echo "uv exit status: $_tq_rc" >>"$_tq_log"
    fi
    # A failed uv that wrote no new trampoline gets the old one back, so the
    # computer is left no worse than it was found.
    if [ "$_tq_rc" -ne 0 ] && [ -n "$_tq_aside" ] && [ ! -e "$(thinqos_bin_dir)/thinqos.exe" ]; then
        if mv -f "$_tq_aside" "$(thinqos_bin_dir)/thinqos.exe" >>"$_tq_log" 2>&1; then
            echo "put thinqos.exe back" >>"$_tq_log"
        fi
    fi
    if thinqos_is_windows; then
        if [ "$_tq_rc" -eq 0 ]; then
            thinqos_write_windows_launcher >>"$_tq_log" 2>&1 ||
                echo "could not write the thinqos.cmd launcher" >>"$_tq_log"
        fi
        thinqos_clean_old_trampolines
    fi
    _tq_bin="$(thinqos_find_cli)"
    _tq_ok=""
    if [ "$_tq_rc" -eq 0 ] && [ -n "$_tq_bin" ]; then
        # Strict here: a reinstall is reported as working only when it ran.
        thinqos_run_bounded 30 "$_tq_bin" --help >/dev/null 2>&1 && _tq_ok=1
    fi
    echo "check of $_tq_bin: ${_tq_ok:-failed}" >>"$_tq_log"
    if [ "$_tq_reason" = missing ]; then
        _tq_was="was missing"
    else
        _tq_was="had stopped working"
    fi
    if [ -n "$_tq_ok" ]; then
        _tq_text="thinqOS: the thinqOS command-line tool on this computer $_tq_was, so your Mind was not being recalled or saved. It has been reinstalled and works again."
    else
        _tq_text="thinqOS: $(thinqos_problem_text "$_tq_reason") Reinstalling it automatically did not work. To fix it, run this in a terminal: $THINQOS_REPAIR_COMMAND"
    fi
    printf '%s\n' "$_tq_text" >"$_tq_state/notice.tmp.$$" &&
        mv -f "$_tq_state/notice.tmp.$$" "$_tq_state/notice"
    thinqos_repair_unlock "$_tq_state"
    return 0
}

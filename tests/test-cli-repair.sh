#!/bin/sh
# Assertions are passed to `check` as words or `eval` strings, so they expand
# when checked (SC2016) and helpers are called indirectly (SC2329); subshells
# change variables on purpose to keep cases apart (SC2030, SC2031).
# shellcheck disable=SC2016,SC2030,SC2031,SC2329
# Tests for the CLI health check and automatic repair (TOS-8289).
#
# Run under /bin/sh (dash in CI) for the same reason as test-cli-compat.sh.
# Every location the hooks or uv could touch is redirected into a temporary
# sandbox: HOME, UV_TOOL_DIR, UV_TOOL_BIN_DIR, the plugin state directory,
# APPDATA and LOCALAPPDATA. uv is a fake unless THINQOS_TEST_REAL_UV=1, which
# runs the real reinstall inside the sandbox (network, about a second warm).
#
# The Windows cases (launcher, locked files) run only under Git Bash on
# Windows, where cmd.exe and Windows file locking are real.
#
# HOOK_SHELL picks the shell that runs the hook scripts (default: sh).
set -u

ORIGINAL_PATH="$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN="$ROOT/plugins/thinqos"
HOOK_SHELL="${HOOK_SHELL:-sh}"
REPAIR_ARGS="tool install --force --link-mode copy thinqos"

failures=0
pass() { printf '  ok   %s\n' "$1"; }
fail() {
    printf '  FAIL %s\n' "$1" >&2
    failures=$((failures + 1))
}
check() {
    # $1 description; the rest is a command that must succeed.
    desc="$1"
    shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}

on_windows=""
case "$(uname -s 2>/dev/null)" in
    MINGW* | MSYS* | CYGWIN*) on_windows=1 ;;
esac

BASE_PATH="/usr/bin:/bin"
if [ -n "$on_windows" ]; then
    BASE_PATH="$BASE_PATH:$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
case "$tmp" in
    /*) ;;
    *)
        echo "refusing to run: temporary directory '$tmp' is not absolute" >&2
        exit 1
        ;;
esac

# Fake CLIs, written once and copied into each sandbox's bin directory.
mkdir -p "$tmp/fakes"
cat >"$tmp/fakes/healthy" <<'SH'
#!/bin/sh
echo "$*" >>"$HOME/cli-calls"
case "$1" in
    --version) echo "thinqos 9.9.9" ;;
    hook) [ "${3:-}" = "--help" ] || echo '{"cli": "ran"}' ;;
esac
exit 0
SH
cat >"$tmp/fakes/broken" <<'SH'
#!/bin/sh
echo "ModuleNotFoundError: No module named 'thinqos_capture'" >&2
exit 1
SH
cat >"$tmp/fakes/old" <<'SH'
#!/bin/sh
# Runs, but predates every hook subcommand the plugin asks for.
case "$1" in
    --help) exit 0 ;;
esac
exit 2
SH
cat >"$tmp/fakes/slow" <<'SH'
#!/bin/sh
sleep 30
SH
# A fake uv: records its arguments, then installs a healthy fake CLI where uv
# would, unless $HOME/uv-mode says to fail.
cat >"$tmp/fakes/uv" <<SH
#!/bin/sh
echo "\$*" >>"\$HOME/uv-calls"
if [ -e "\$UV_TOOL_BIN_DIR/thinqos.exe" ]; then
    echo present >>"\$HOME/uv-saw-trampoline"
fi
if [ -f "\$HOME/uv-writes-trampoline" ]; then
    echo "new trampoline" >"\$UV_TOOL_BIN_DIR/thinqos.exe"
fi
if [ "\$(cat "\$HOME/uv-mode" 2>/dev/null)" = fail ]; then
    echo "error: simulated failure" >&2
    exit 2
fi
mkdir -p "\$UV_TOOL_BIN_DIR" "\$UV_TOOL_DIR/thinqos"
cp "$tmp/fakes/healthy" "\$UV_TOOL_BIN_DIR/thinqos"
chmod +x "\$UV_TOOL_BIN_DIR/thinqos"
exit 0
SH
chmod +x "$tmp/fakes/"*

# new_sandbox NAME: point every location at a fresh directory under $tmp.
sandbox_count=0
new_sandbox() {
    sandbox_count=$((sandbox_count + 1))
    SB="$tmp/sb$sandbox_count-$1"
    mkdir -p "$SB/home" "$SB/bin" "$SB/tools" "$SB/fakebin" "$SB/state"
    export HOME="$SB/home"
    export UV_TOOL_BIN_DIR="$SB/bin"
    export UV_TOOL_DIR="$SB/tools"
    export THINQOS_PLUGIN_STATE_DIR="$SB/state"
    export APPDATA="$SB/appdata"
    export LOCALAPPDATA="$SB/localappdata"
    export XDG_STATE_HOME="$SB/xdg-state"
    export XDG_DATA_HOME="$SB/xdg-data"
    export CLAUDE_PLUGIN_ROOT="$PLUGIN"
    export PATH="$SB/fakebin:$BASE_PATH"
    export THINQOS_REPAIR_SYNC=1
    export THINQOS_REPAIR_WAIT_S=0
    export TMPDIR="$SB"
    unset XDG_BIN_HOME THINQOS_REPAIR_INTERVAL_S THINQOS_PLUGIN_NO_REPAIR \
        THINQOS_REPAIR_LOCK_STALE_S THINQOS_HEALTH_TIMEOUT_S THINQOS_PLUGIN_PLATFORM \
        THINQOS_PLUGIN_FORCE_HOOKS CODEX_HOOKS_PATH THINQOS_UPGRADE_LOCK_STALE_S 2>/dev/null
    cp "$tmp/fakes/uv" "$SB/fakebin/uv"
    # A computer where the CLI was set up before keeps its settings here.
    mkdir -p "$HOME/.config/thinqos"
}

use_cli() {
    cp "$tmp/fakes/$1" "$UV_TOOL_BIN_DIR/thinqos"
    chmod +x "$UV_TOOL_BIN_DIR/thinqos"
}

# Never let a hook below reach outside the sandbox.
assert_sandboxed() {
    case "$UV_TOOL_DIR:$UV_TOOL_BIN_DIR:$HOME:$THINQOS_PLUGIN_STATE_DIR" in
        "$tmp"/*:"$tmp"/*:"$tmp"/*:"$tmp"/*) ;;
        *)
            echo "refusing to run a hook outside the sandbox" >&2
            exit 1
            ;;
    esac
}

# run_hook SCRIPT [ARGS]: runs a hook with empty stdin; sets OUT and RC.
run_hook() {
    assert_sandboxed
    script="$1"
    shift
    OUT="$("$HOOK_SHELL" "$PLUGIN/scripts/$script" "$@" </dev/null 2>"$SB/stderr")"
    RC=$?
}

uv_calls() {
    if [ -f "$HOME/uv-calls" ]; then wc -l <"$HOME/uv-calls" | tr -d ' '; else echo 0; fi
}

# One JSON object on one line carrying a systemMessage.
is_one_notice() {
    [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] &&
        printf '%s' "$OUT" | grep -q '^{"systemMessage": "thinqOS: [^"\\]*"}$'
}
out_has() { printf '%s' "$OUT" | grep -qF -- "$1"; }
no_lock() { [ ! -d "$THINQOS_PLUGIN_STATE_DIR/repair.lock" ]; }
no_old_trampolines() {
    for old in "$UV_TOOL_BIN_DIR"/thinqos.exe.old-*; do
        [ -e "$old" ] && return 1
    done
    return 0
}
uv_saw_trampoline() { [ -f "$HOME/uv-saw-trampoline" ]; }
# Runs the repair worker directly, as the hook would after taking the lock.
run_worker() {
    assert_sandboxed
    mkdir -p "$THINQOS_PLUGIN_STATE_DIR/repair.lock"
    : >"$THINQOS_PLUGIN_STATE_DIR/last-attempt"
    "$HOOK_SHELL" "$PLUGIN/scripts/repair-cli.sh" broken "$SB/fakebin/uv" </dev/null >/dev/null 2>&1
}

echo "== a healthy CLI is left alone"
new_sandbox healthy
use_cli healthy
run_hook thinqos.sh prime-session
check "prime-session exits 0" [ "$RC" -eq 0 ]
check "the CLI's own output is passed through" [ "$OUT" = '{"cli": "ran"}' ]
check "uv is not called" [ "$(uv_calls)" = 0 ]
check "no repair state is written" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
run_hook thinqos.sh prime
check "prime passes through" [ "$OUT" = '{"cli": "ran"}' ]

echo "== a prompt starts the CLI once (COM-1417)"
new_sandbox once
use_cli healthy
run_hook thinqos.sh prime
check "one start, for the hook itself" [ "$(cat "$HOME/cli-calls")" = "hook prime" ]
run_hook thinqos.sh capture
sleep 1
check "Stop after a working prompt skips the check" eval '! grep -q -- "--help" "$HOME/cli-calls"'
rm -f "$THINQOS_PLUGIN_STATE_DIR/cli-ok"
run_hook thinqos.sh capture
check "without a recent success Stop checks first" grep -q "hook capture --help" "$HOME/cli-calls"
rm -f "$HOME/cli-calls"
run_hook thinqos.sh resume
check "resume starts it once too" [ "$(cat "$HOME/cli-calls")" = "hook resume" ]

echo "== the launcher's own command is run without cmd.exe (COM-1417)"
new_sandbox launcher
mkdir -p "$SB/py dir" "$HOME/.local/bin"
if [ -n "$on_windows" ]; then
    # A real .exe that prints its arguments and exits 0.
    cp /usr/bin/echo.exe "$SB/py dir/python.exe"
    launcher_python="$(cygpath -w "$SB/py dir/python.exe")"
    launcher_rc=0
else
    # Off Windows a backslash is an ordinary character in a file name.
    launcher_python="$SB/py dir/x\\python.exe"
    printf '#!/bin/sh\necho "$@"\nexit 7\n' >"$launcher_python"
    chmod +x "$launcher_python"
    launcher_rc=7
fi
printf '@echo off\r\n"%s" -m thinqos_capture %%*\r\nexit /b %%ERRORLEVEL%%\r\n' \
    "$launcher_python" >"$SB/bin/thinqos.cmd"
launcher_out="$(
    # shellcheck source=/dev/null
    . "$PLUGIN/scripts/lib-host.sh"
    # shellcheck source=/dev/null
    . "$PLUGIN/scripts/lib-cli.sh"
    BIN="$SB/bin/thinqos.cmd"
    thinqos_run_cli hook prime "two  words" | tr -d '\r'
    thinqos_run_cli hook prime >/dev/null
    echo "rc=$?"
)"
check "same arguments and exit status" \
    [ "$launcher_out" = "-m thinqos_capture hook prime two  words
rc=$launcher_rc" ]
printf '#!/bin/sh\necho "custom $*"\n' >"$SB/bin/thinqos.cmd"
chmod +x "$SB/bin/thinqos.cmd"
if [ -z "$on_windows" ]; then
    launcher_out="$(
        # shellcheck source=/dev/null
        . "$PLUGIN/scripts/lib-host.sh"
        # shellcheck source=/dev/null
        . "$PLUGIN/scripts/lib-cli.sh"
        BIN="$SB/bin/thinqos.cmd"
        thinqos_run_cli hook prime
    )"
    check "a launcher that says something else is run as it is" \
        [ "$launcher_out" = "custom hook prime" ]
fi
: >"$HOME/.local/bin/thinqos.cmd"
usual="$(
    # shellcheck source=/dev/null
    . "$PLUGIN/scripts/lib-host.sh"
    # shellcheck source=/dev/null
    . "$PLUGIN/scripts/lib-cli.sh"
    unset UV_TOOL_BIN_DIR
    thinqos_set_bin
    printf '%s|' "$BIN"
    [ "$BIN" = "$(thinqos_find_cli)" ] && echo same
)"
check "the quick way finds the same CLI" [ "$usual" = "$HOME/.local/bin/thinqos.cmd|same" ]

echo "== a broken CLI is still found by a prompt"
new_sandbox prompt-broken
use_cli broken
run_hook thinqos.sh prime
check "exits 0" [ "$RC" -eq 0 ]
check "prints exactly one notice" is_one_notice
check "and repairs it" [ "$(uv_calls)" = 1 ]

echo "== an older CLI without the hook is not mistaken for a broken one"
new_sandbox old
use_cli old
run_hook thinqos.sh resume
check "exits 0 silently" eval '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'
check "uv is not called" [ "$(uv_calls)" = 0 ]

echo "== a broken CLI is reinstalled and the person is told once"
new_sandbox broken
use_cli broken
run_hook thinqos.sh prime-session
check "prime-session exits 0" [ "$RC" -eq 0 ]
check "prints exactly one notice" is_one_notice
check "the notice says it had stopped working" out_has "had stopped working"
check "the notice says it works again" out_has "has been reinstalled and works again"
check "uv ran the documented reinstall" [ "$(cat "$HOME/uv-calls")" = "$REPAIR_ARGS" ]
check "the lock is released" no_lock
check "the attempt is stamped" [ -f "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
check "the notice is not left to show again" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/notice" ]
check "the repair keeps a log" grep -q "uv exit status: 0" "$THINQOS_PLUGIN_STATE_DIR/repair.log"
run_hook thinqos.sh prime
check "the repaired CLI is used on the next prompt" [ "$OUT" = '{"cli": "ran"}' ]

echo "== a failure that persists does not retry on every hook"
use_cli broken
run_hook thinqos.sh prime
check "exits 0" [ "$RC" -eq 0 ]
check "says nothing inside the interval" [ -z "$OUT" ]
check "does not call uv again" [ "$(uv_calls)" = 1 ]
run_hook thinqos.sh prime-session
check "a new session inside the interval is quiet too" eval '[ -z "$OUT" ] && [ "$(uv_calls)" = 1 ]'

echo "== a failed reinstall names the manual command"
export THINQOS_REPAIR_INTERVAL_S=0
echo fail >"$HOME/uv-mode"
run_hook thinqos.sh prime
check "exits 0" [ "$RC" -eq 0 ]
check "prints exactly one notice" is_one_notice
check "says the automatic reinstall did not work" out_has "Reinstalling it automatically did not work"
check "names the exact command" out_has "run this in a terminal: uv $REPAIR_ARGS"
check "uv was tried once more" [ "$(uv_calls)" = 2 ]
check "the lock is released" no_lock

echo "== Stop shows a waiting result once, then stays quiet"
new_sandbox stop
use_cli healthy
echo "thinqOS: test result" >"$THINQOS_PLUGIN_STATE_DIR/notice"
run_hook thinqos.sh capture
check "Stop exits 0" [ "$RC" -eq 0 ]
check "Stop shows the waiting result" [ "$OUT" = '{"systemMessage": "thinqOS: test result"}' ]
run_hook thinqos.sh capture
check "a second Stop shows nothing" [ -z "$OUT" ]
echo "thinqOS: tool result" >"$THINQOS_PLUGIN_STATE_DIR/notice"
run_hook capture-incremental.sh
check "PostToolUse shows a waiting result" [ "$OUT" = '{"systemMessage": "thinqOS: tool result"}' ]
check "and consumes it" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/notice" ]
run_hook thinqos.sh prime
check "prime never mixes a notice into the CLI's output" [ "$OUT" = '{"cli": "ran"}' ]

echo "== a missing CLI on a computer that had it is reinstalled"
new_sandbox missing
run_hook capture-incremental.sh
check "PostToolUse exits 0" [ "$RC" -eq 0 ]
check "prints exactly one notice" is_one_notice
check "says it was missing" out_has "was missing"
check "uv ran the reinstall" [ "$(uv_calls)" = 1 ]
check "the reinstalled CLI is found" [ -x "$UV_TOOL_BIN_DIR/thinqos" ]

echo "== a missing CLI that was never set up gets setup steps, not an install"
new_sandbox never
rm -rf "$HOME/.config/thinqos"
run_hook thinqos.sh prime-session
check "exits 0" [ "$RC" -eq 0 ]
check "prints exactly one notice" is_one_notice
check "gives the setup commands" out_has "run this in a terminal: uvx thinqos install --client claude"
check "installs nothing" [ "$(uv_calls)" = 0 ]
run_hook thinqos.sh prime
check "the setup note is not repeated" [ -z "$OUT" ]

echo "== repair can be switched off"
new_sandbox optout
use_cli broken
export THINQOS_PLUGIN_NO_REPAIR=1
run_hook thinqos.sh prime-session
check "prints exactly one notice" is_one_notice
check "names the command" out_has "uv $REPAIR_ARGS"
check "installs nothing" [ "$(uv_calls)" = 0 ]

echo "== no uv: the person is told what to install"
new_sandbox nouv
use_cli broken
rm -f "$SB/fakebin/uv"
if [ -e /usr/local/bin/uv ] || [ -e /opt/homebrew/bin/uv ] || [ -e /usr/bin/uv ] || [ -e /bin/uv ]; then
    echo "  skip uv is installed system-wide on this machine"
else
    run_hook thinqos.sh prime-session
    check "exits 0" [ "$RC" -eq 0 ]
    check "prints exactly one notice" is_one_notice
    check "says uv was not found" out_has "uv, the installer it uses, was not found"
    check "names the command" out_has "uv $REPAIR_ARGS"
    check "the lock is released" no_lock
fi

echo "== one repair at a time"
new_sandbox locked
use_cli broken
mkdir "$THINQOS_PLUGIN_STATE_DIR/repair.lock"
run_hook thinqos.sh prime-session
check "a hook that finds the lock held is silent" eval '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'
check "and does not start uv" [ "$(uv_calls)" = 0 ]
check "and leaves the lock to its owner" [ -d "$THINQOS_PLUGIN_STATE_DIR/repair.lock" ]
export THINQOS_REPAIR_LOCK_STALE_S=0
run_hook thinqos.sh prime-session
check "a lock left by a dead worker is taken over" out_has "works again"
check "and released after" no_lock

echo "== the health check is bounded"
new_sandbox slow
use_cli slow
export THINQOS_HEALTH_TIMEOUT_S=1
# shellcheck source=/dev/null
. "$PLUGIN/scripts/lib-host.sh"
# shellcheck source=/dev/null
. "$PLUGIN/scripts/lib-cli.sh"
started="$(date +%s)"
thinqos_cli_runs "$UV_TOOL_BIN_DIR/thinqos"
slow_rc=$?
took=$(($(date +%s) - started))
check "a CLI still starting at the limit is not called broken" [ "$slow_rc" -eq 0 ]
check "the check returns near its limit (${took}s)" [ "$took" -le 4 ]
use_cli broken
check "a CLI that fails to start is called broken" eval '! thinqos_cli_runs "$UV_TOOL_BIN_DIR/thinqos"'

echo "== paths follow uv's variables, as the CLI does"
(
    failures=0
    export UV_TOOL_BIN_DIR=/a XDG_BIN_HOME=/b HOME=/h
    check "UV_TOOL_BIN_DIR comes first" [ "$(thinqos_bin_dir)" = /a ]
    unset UV_TOOL_BIN_DIR
    check "then XDG_BIN_HOME" [ "$(thinqos_bin_dir)" = /b ]
    unset XDG_BIN_HOME
    check "then ~/.local/bin" [ "$(thinqos_bin_dir)" = /h/.local/bin ]
    export UV_TOOL_DIR=/t
    check "UV_TOOL_DIR is the tool directory" [ "$(thinqos_tool_dir)" = /t ]
    unset UV_TOOL_DIR XDG_DATA_HOME
    check "POSIX default tool directory" \
        [ "$(THINQOS_PLUGIN_PLATFORM=posix thinqos_tool_dir)" = /h/.local/share/uv/tools ]
    export APPDATA=/r
    check "Windows default tool directory" \
        [ "$(THINQOS_PLUGIN_PLATFORM=windows thinqos_tool_dir)" = /r/uv/tools ]
    exit "$failures"
) || failures=$((failures + 1))

echo "== the Windows launcher matches the CLI's"
new_sandbox launcher
mkdir -p "$UV_TOOL_DIR/thinqos/Scripts"
: >"$UV_TOOL_DIR/thinqos/Scripts/python.exe"
echo "uv trampoline" >"$UV_TOOL_BIN_DIR/thinqos.exe"
(
    export THINQOS_PLUGIN_PLATFORM=windows
    thinqos_write_windows_launcher
) || fail "thinqos_write_windows_launcher returned an error"
python_path="$UV_TOOL_DIR/thinqos/Scripts/python.exe"
if command -v cygpath >/dev/null 2>&1; then
    python_path="$(cygpath -w "$python_path")"
fi
printf '@echo off\r\n"%s" -m thinqos_capture %%*\r\nexit /b %%ERRORLEVEL%%\r\n' "$python_path" \
    >"$SB/expected.cmd"
check "thinqos.cmd has the CLI's exact bytes" cmp -s "$SB/expected.cmd" "$UV_TOOL_BIN_DIR/thinqos.cmd"
check "uv's unsigned thinqos.exe is moved aside" [ ! -e "$UV_TOOL_BIN_DIR/thinqos.exe" ]
check "to thinqos.exe.uv, as the CLI does" [ -f "$UV_TOOL_BIN_DIR/thinqos.exe.uv" ]
check "the launcher is found first" [ "$(thinqos_find_cli)" = "$UV_TOOL_BIN_DIR/thinqos.cmd" ]

echo "== the repair runs detached and the result reaches the next hook"
new_sandbox detached
use_cli broken
unset THINQOS_REPAIR_SYNC
started="$(date +%s)"
run_hook thinqos.sh prime-session
took=$(($(date +%s) - started))
check "the hook returns without waiting (${took}s)" [ "$took" -le 3 ]
check "and exits 0" [ "$RC" -eq 0 ]
waited=0
while [ ! -f "$THINQOS_PLUGIN_STATE_DIR/notice" ] && [ "$waited" -lt 30 ]; do
    sleep 1
    waited=$((waited + 1))
done
check "the detached worker finished the repair" [ -f "$THINQOS_PLUGIN_STATE_DIR/notice" ]
check "and released the lock" no_lock
run_hook thinqos.sh capture
check "the next Stop tells the person" out_has "works again"

echo "== a quick repair is reported by the hook that started it"
new_sandbox waited
use_cli broken
unset THINQOS_REPAIR_SYNC
export THINQOS_REPAIR_WAIT_S=10
run_hook thinqos.sh prime
check "prints exactly one notice" is_one_notice
check "with the result" out_has "works again"

echo "== the CLI's own upgrade is left to finish"
new_sandbox upgrading
use_cli broken
mkdir -p "$SB/thinqos-upgrade-backup"
: >"$SB/thinqos-upgrade-backup/upgrade.lock"
run_hook thinqos.sh prime-session
check "a broken CLI during the upgrade gets no notice" eval '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'
check "and no reinstall" [ "$(uv_calls)" = 0 ]
check "and no attempt is recorded" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
check "and no lock is left" no_lock
rm -f "$UV_TOOL_BIN_DIR/thinqos"
run_hook capture-incremental.sh
check "a CLI missing mid-swap is left alone too" eval '[ -z "$OUT" ] && [ "$(uv_calls)" = 0 ]'
export THINQOS_UPGRADE_LOCK_STALE_S=0
run_hook thinqos.sh prime
check "a lock left by an upgrade that died does not stop a repair" out_has "works again"

echo "== the worker stands down if the upgrade started after the hook decided"
new_sandbox upgrade-race
use_cli broken
mkdir -p "$SB/thinqos-upgrade-backup"
: >"$SB/thinqos-upgrade-backup/upgrade.lock"
run_worker
check "uv is not run" [ "$(uv_calls)" = 0 ]
check "no result is queued for the person" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/notice" ]
check "the attempt is given back" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
check "the lock is released" no_lock

echo "== Windows logic: the trampoline is out of uv's way while it runs"
new_sandbox aside-fail
use_cli broken
export THINQOS_PLUGIN_PLATFORM=windows
echo "old trampoline" >"$UV_TOOL_BIN_DIR/thinqos.exe"
echo fail >"$HOME/uv-mode"
run_hook thinqos.sh prime-session
check "uv ran" [ "$(uv_calls)" = 1 ]
check "without thinqos.exe in place" eval '! uv_saw_trampoline'
check "a failed uv gets the old trampoline back" grep -qx "old trampoline" "$UV_TOOL_BIN_DIR/thinqos.exe"
check "and leaves no copy behind" no_old_trampolines
check "the person gets the manual command" out_has "uv $REPAIR_ARGS"

new_sandbox aside-ok
use_cli broken
export THINQOS_PLUGIN_PLATFORM=windows
echo "old trampoline" >"$UV_TOOL_BIN_DIR/thinqos.exe"
echo "left by an earlier upgrade" >"$UV_TOOL_BIN_DIR/thinqos.exe.old-20200101000000-1"
: >"$HOME/uv-writes-trampoline"
run_hook thinqos.sh prime-session
check "uv ran without thinqos.exe in place" eval '[ "$(uv_calls)" = 1 ] && ! uv_saw_trampoline'
check "the new trampoline is kept" grep -qx "new trampoline" "$UV_TOOL_BIN_DIR/thinqos.exe"
check "old trampolines are cleaned up" no_old_trampolines
check "the repair is reported" out_has "works again"
unset THINQOS_PLUGIN_PLATFORM

if [ -n "$on_windows" ]; then
    POWERSHELL="$(cygpath -u "${SYSTEMROOT:-C:\Windows}")/System32/WindowsPowerShell/v1.0/powershell.exe"
    # Names in a folder as Windows itself lists them, not as Git Bash reports.
    native_names() {
        "$POWERSHELL" -NoProfile -Command \
            "(Get-ChildItem -Force -LiteralPath '$(cygpath -w "$1")' | Select-Object -ExpandProperty Name | Sort-Object) -join ' '" |
            tr -d '\r'
    }

    echo "== Windows: a running trampoline blocks the reinstall"
    new_sandbox win-trampoline
    use_cli broken
    cp /usr/bin/sleep.exe "$UV_TOOL_BIN_DIR/thinqos.exe"
    "$UV_TOOL_BIN_DIR/thinqos.exe" 20 &
    holder=$!
    sleep 1
    check "the running trampoline is detected" thinqos_tool_env_busy
    run_hook thinqos.sh prime-session
    check "the person is told another program is using it" out_has "Another program on this computer is still using it"
    check "uv is not started" [ "$(uv_calls)" = 0 ]

    echo "== Windows: a trampoline that starts after the check is renamed, not deleted"
    echo fail >"$HOME/uv-mode"
    run_worker
    check "uv ran without thinqos.exe in place" eval '[ "$(uv_calls)" = 1 ] && ! uv_saw_trampoline'
    check "the running trampoline is back under its name (Windows' own listing)" \
        eval '[ "$(native_names "$UV_TOOL_BIN_DIR")" = "thinqos thinqos.exe" ]'
    check "and it is still running" kill -0 "$holder"
    rm -f "$HOME/uv-mode"
    : >"$HOME/uv-writes-trampoline"
    run_worker
    check "a successful uv writes a new trampoline" grep -qx "new trampoline" "$UV_TOOL_BIN_DIR/thinqos.exe"
    old_names="$(native_names "$UV_TOOL_BIN_DIR")"
    check "the running one stays aside, not deleted ($old_names)" \
        eval 'case "$old_names" in *"thinqos.exe.old-"*) true ;; *) false ;; esac'
    check "and it is still running" kill -0 "$holder"
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    thinqos_clean_old_trampolines
    check "once it exits, cleanup removes it (Windows' own listing)" \
        eval '[ "$(native_names "$UV_TOOL_BIN_DIR")" = "thinqos thinqos.exe" ]'

    echo "== Windows: a launcher whose environment is gone counts as broken"
    new_sandbox win-broken
    printf '@echo off\r\n"%s" -m thinqos_capture %%*\r\nexit /b %%ERRORLEVEL%%\r\n' \
        "$(cygpath -w "$UV_TOOL_DIR/thinqos/Scripts/python.exe")" >"$UV_TOOL_BIN_DIR/thinqos.cmd"
    check "the launcher is what the hooks run" [ "$(thinqos_find_cli)" = "$UV_TOOL_BIN_DIR/thinqos.cmd" ]
    check "and it is reported as broken" sh -c '! "$1" --help >/dev/null 2>&1' _ "$UV_TOOL_BIN_DIR/thinqos.cmd"
    check "by the health check too" eval '! thinqos_cli_runs "$UV_TOOL_BIN_DIR/thinqos.cmd"'

    echo "== Windows: no reinstall while another program runs from the tool"
    new_sandbox win-busy
    use_cli broken
    mkdir -p "$UV_TOOL_DIR/thinqos/Scripts"
    # Any running program stands in for a `thinqos mcp serve` left open.
    cp /usr/bin/sleep.exe "$UV_TOOL_DIR/thinqos/Scripts/python.exe"
    "$UV_TOOL_DIR/thinqos/Scripts/python.exe" 20 &
    holder=$!
    sleep 1
    check "the running program is detected" thinqos_tool_env_busy
    run_hook thinqos.sh prime-session
    check "prints exactly one notice" is_one_notice
    check "says another program is using it" out_has "Another program on this computer is still using it"
    check "names the command" out_has "uv $REPAIR_ARGS"
    check "does not start uv" [ "$(uv_calls)" = 0 ]
    check "does not stamp an attempt, so it retries" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
    run_hook thinqos.sh prime
    check "the busy note is not repeated" eval '[ -z "$OUT" ] && [ "$(uv_calls)" = 0 ]'
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    check "once it exits the tool is free" eval '! thinqos_tool_env_busy'
    # The stand-in is not a Python; take it away so the fake reinstall's
    # result is what the hook checks.
    rm -rf "$UV_TOOL_DIR/thinqos/Scripts"
    run_hook thinqos.sh prime
    check "and the next hook repairs" out_has "works again"
    check "with one uv run" [ "$(uv_calls)" = 1 ]
fi

if [ "${THINQOS_TEST_REAL_UV:-}" = "1" ]; then
    echo "== real uv: install, break, and repair inside the sandbox"
    real_uv="$(PATH="$ORIGINAL_PATH" command -v uv)"
    # uv's download cache is shared on purpose: it holds no installs.
    UV_CACHE_DIR="$(PATH="$ORIGINAL_PATH" uv cache dir)"
    export UV_CACHE_DIR
    new_sandbox real
    rm -f "$SB/fakebin/uv"
    PATH="$SB/fakebin:$(dirname "$real_uv"):$BASE_PATH"
    export PATH
    assert_sandboxed
    # shellcheck disable=SC2086 # REPAIR_ARGS is a word list on purpose
    (cd "$SB" && uv $REPAIR_ARGS >"$SB/setup.log" 2>&1) ||
        fail "sandbox install failed: $(tail -n 3 "$SB/setup.log")"
    if thinqos_is_windows; then
        thinqos_write_windows_launcher || fail "could not write the sandbox launcher"
    fi
    bin="$(thinqos_find_cli)"
    check "the sandbox CLI runs before the break ($bin)" "$bin" --version
    if [ -f "$UV_TOOL_BIN_DIR/thinqos.exe.uv" ]; then
        # Put uv's real trampoline back where uv deletes and recreates it,
        # so the repair has to move it out of the way first.
        mv "$UV_TOOL_BIN_DIR/thinqos.exe.uv" "$UV_TOOL_BIN_DIR/thinqos.exe"
    fi
    site="$(find "$UV_TOOL_DIR/thinqos" -type d -name thinqos_capture | head -n 1)"
    rm -rf "$site"
    check "removing the package breaks it the way seen on Windows" eval '! "$bin" --version >/dev/null 2>&1'
    export THINQOS_REPAIR_WAIT_S=120
    unset THINQOS_REPAIR_SYNC
    run_hook thinqos.sh prime-session
    check "prints exactly one notice" is_one_notice
    check "reports the repair" out_has "has been reinstalled and works again"
    check "the CLI runs again" "$bin" --version
    check "the launcher still points at the sandbox" eval '[ "$(thinqos_find_cli)" = "$bin" ]'
    if [ -n "$on_windows" ]; then
        check "the repair moved the real trampoline aside first" \
            grep -q "moved thinqos.exe to" "$THINQOS_PLUGIN_STATE_DIR/repair.log"
        check "uv's new trampoline is set aside as the CLI does" \
            eval '[ -f "$UV_TOOL_BIN_DIR/thinqos.exe.uv" ] && [ ! -e "$UV_TOOL_BIN_DIR/thinqos.exe" ]'
        check "the old one is cleaned up" no_old_trampolines
    fi
fi

echo "== the Codex guard runs the CLI as before and repairs it when it is dead (TOS-8289)"
cat >"$tmp/fakes/readsin" <<'SH'
#!/bin/sh
case "$1" in
    --help) exit 0 ;;
esac
cat >"$HOME/cli-stdin"
echo '{"cli": "ran"}'
exit 0
SH
cat >"$tmp/fakes/failhook" <<'SH'
#!/bin/sh
case "$1" in
    --help) exit 0 ;;
esac
echo "hook failed on its own" >&2
exit 3
SH
chmod +x "$tmp/fakes/readsin" "$tmp/fakes/failhook"

# install_guard: lay the guard out the way `thinqos install` does.
install_guard() {
    mkdir -p "$SB/guard/scripts"
    cp "$PLUGIN/scripts/codex-guard.sh" "$SB/guard/thinqos"
    for lib in lib-host.sh lib-cli.sh repair-cli.sh; do
        cp "$PLUGIN/scripts/$lib" "$SB/guard/scripts/$lib"
    done
    # The guard must not lean on the plugin's own location.
    export CLAUDE_PLUGIN_ROOT="$SB/not-the-plugin"
}
# run_guard [ARGS]: runs the guard with empty stdin; sets OUT and RC.
run_guard() {
    assert_sandboxed
    OUT="$("$HOOK_SHELL" "$SB/guard/thinqos" "$@" </dev/null 2>"$SB/stderr")"
    RC=$?
}

new_sandbox guard-healthy
install_guard
use_cli readsin
OUT="$(printf '{"session_id":"s1"}' | "$HOOK_SHELL" "$SB/guard/thinqos" hook capture --source openai.com/codex 2>"$SB/stderr")"
RC=$?
check "a healthy CLI gets the hook's stdin and its output passes through" \
    eval '[ "$RC" -eq 0 ] && [ "$OUT" = "{\"cli\": \"ran\"}" ] && [ "$(cat "$HOME/cli-stdin")" = "{\"session_id\":\"s1\"}" ]'
check "uv is not called" [ "$(uv_calls)" = 0 ]
check "no repair state is written" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/last-attempt" ]
run_guard something-else
check "a call that is not a hook does nothing" eval '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'

new_sandbox guard-hook-fails
install_guard
use_cli failhook
run_guard hook prime
check "a hook failure on a CLI that runs keeps its exit status" [ "$RC" -eq 3 ]
check "and is not repaired" [ "$(uv_calls)" = 0 ]

new_sandbox guard-broken
install_guard
use_cli broken
run_guard hook prime
check "a dead CLI exits 0" [ "$RC" -eq 0 ]
check "says it in one message naming the fix" is_one_notice
check "the message says it had stopped working" out_has "had stopped working"
check "the message says it works again" out_has "has been reinstalled and works again"
check "uv ran the documented reinstall" [ "$(cat "$HOME/uv-calls")" = "$REPAIR_ARGS" ]
check "the lock is released" no_lock
check "the repair keeps a log" grep -q "uv exit status: 0" "$THINQOS_PLUGIN_STATE_DIR/repair.log"
run_guard hook prime
check "the repaired CLI runs on the next hook" [ "$OUT" = '{"cli": "ran"}' ]

new_sandbox guard-quiet
install_guard
use_cli broken
run_guard hook capture --source openai.com/codex
check "the first dead hook repairs" [ "$(uv_calls)" = 1 ]
use_cli broken
run_guard hook capture --source openai.com/codex
check "a second inside the interval says nothing and does not retry" \
    eval '[ -z "$OUT" ] && [ "$(uv_calls)" = 1 ]'

new_sandbox guard-uv-fails
install_guard
use_cli broken
echo fail >"$HOME/uv-mode"
run_guard hook prime
check "a failed reinstall says so" out_has "Reinstalling it automatically did not work"
check "and names the exact command" out_has "run this in a terminal: uv $REPAIR_ARGS"

new_sandbox guard-missing
install_guard
run_guard hook resume
check "a missing CLI on a set-up computer is repaired" is_one_notice
check "the message says it was missing" out_has "was missing"
check "uv ran the documented reinstall" [ "$(cat "$HOME/uv-calls")" = "$REPAIR_ARGS" ]

new_sandbox guard-never-set-up
install_guard
rm -rf "$HOME/.config/thinqos"
run_guard hook prime
check "a computer that never had the CLI is not given one" [ "$(uv_calls)" = 0 ]
check "it is told to set up Codex, not Claude Code" \
    eval 'printf "%s" "$OUT" | grep -q "install --client codex" && ! printf "%s" "$OUT" | grep -q "Claude Code"'

new_sandbox guard-pending
install_guard
use_cli healthy
mkdir -p "$THINQOS_PLUGIN_STATE_DIR"
echo "thinqOS: test result" >"$THINQOS_PLUGIN_STATE_DIR/notice"
run_guard hook prime
check "prime never mixes a waiting notice into the CLI's output" [ "$OUT" = '{"cli": "ran"}' ]
run_guard hook capture --source openai.com/codex
check "a capture hook shows the waiting result" out_has '{"systemMessage": "thinqOS: test result"}'
check "and consumes it" [ ! -e "$THINQOS_PLUGIN_STATE_DIR/notice" ]

new_sandbox guard-upgrade
install_guard
use_cli broken
mkdir -p "$SB/thinqos-upgrade-backup"
: >"$SB/thinqos-upgrade-backup/upgrade.lock"
run_guard hook prime
check "stands down while the CLI's own upgrade runs" eval '[ -z "$OUT" ] && [ "$(uv_calls)" = 0 ]'

echo "== a recent snapshot is found where the CLI records it, without starting the CLI (COM-1417)"
# The CLI names the stamp by the sha1 of the path as the system writes it, and the
# host sends that path as JSON, so a Windows path arrives with its backslashes doubled.
stamp_for() {
    mkdir -p "$1"
    : >"$1/$(printf '%s' "$2" | { sha1sum 2>/dev/null || shasum; } | cut -c1-40)"
}
# run_tool_hook HOOK JSON_PATH: one PostToolUse through the plugin or the Codex guard.
run_tool_hook() {
    assert_sandboxed
    printf '{"session_id":"s1","transcript_path":"%s","tool_input":{"command":"echo \\"transcript_path\\""}}' "$2" >"$SB/payload"
    case "$1" in
        plugin) "$HOOK_SHELL" "$PLUGIN/scripts/capture-incremental.sh" <"$SB/payload" >/dev/null 2>"$SB/stderr" ;;
        guard) "$HOOK_SHELL" "$SB/guard/thinqos" hook capture-incremental --source openai.com/codex <"$SB/payload" >/dev/null 2>"$SB/stderr" ;;
    esac
    RC=$?
}
# The plugin starts the CLI in the background, so give it time to show up.
cli_ran() {
    waited=0
    while [ ! -s "$HOME/cli-calls" ]; do
        [ "$waited" -lt "$1" ] || return 1
        sleep 1
        waited=$((waited + 1))
    done
}
for hook in plugin guard; do
    new_sandbox "recent-$hook"
    # Only for the guard: it points CLAUDE_PLUGIN_ROOT away from the plugin.
    [ "$hook" != guard ] || install_guard
    use_cli healthy
    account="$HOME/.config/thinqos/accounts/v1/abc123/debounce"
    run_tool_hook "$hook" "/work/none.jsonl"
    check "$hook: no snapshot yet, so the CLI runs" eval '[ "$RC" -eq 0 ] && cli_ran 15'
    rm -f "$HOME/cli-calls"
    stamp_for "$account" "/work/s1.jsonl"
    run_tool_hook "$hook" "/work/s1.jsonl"
    check "$hook: a recent snapshot skips the CLI" eval '[ "$RC" -eq 0 ] && ! cli_ran 2'
    stamp_for "$account" 'C:\Users\x\s2.jsonl'
    run_tool_hook "$hook" 'C:\\Users\\x\\s2.jsonl'
    check "$hook: and so does one for a Windows path" eval '! cli_ran 2'
    stamp_for "$HOME/.config/thinqos/debounce" "/work/s3.jsonl"
    run_tool_hook "$hook" "/work/s3.jsonl"
    check "$hook: and one an older release recorded" eval '! cli_ran 2'
    export THINQOS_INCREMENTAL_MIN_INTERVAL_S=0
    run_tool_hook "$hook" "/work/s1.jsonl"
    check "$hook: once the interval has passed the CLI runs again" cli_ran 15
    unset THINQOS_INCREMENTAL_MIN_INTERVAL_S
done

echo "== the plugin yields to guard-wired Codex hooks"
new_sandbox guard-standdown
cat >"$SB/hooks.json" <<'JSON'
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "THINQOS_BASE_URL='https://app.thinqos.com' THINQOS_HOOK_OWNER=codex sh \"C:/Users/x/.config/thinqos/codex-guard/thinqos\" hook capture --source openai.com/codex"}]}]}}
JSON
standdown() {
    CODEX_HOOKS_PATH="$SB/hooks.json" CLAUDE_PLUGIN_ROOT="$SB/.codex/plugins/thinqos" \
        "$HOOK_SHELL" -c ". '$PLUGIN/scripts/lib-host.sh'; thinqos_should_stand_down"
}
check "a quoted guard command counts as the CLI's wiring" standdown
echo '{"hooks": {}}' >"$SB/hooks.json"
check "an empty hooks file does not" eval '! standdown'

echo
if [ "$failures" -eq 0 ]; then
    echo "all cli-repair checks passed"
    exit 0
fi
echo "$failures cli-repair check(s) failed" >&2
exit 1

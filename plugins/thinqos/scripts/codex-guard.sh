#!/bin/sh
# Codex hook guard: runs the thinqOS CLI for a Codex hook and, when the CLI
# cannot start, repairs it the way the Claude Code plugin does (TOS-8289).
#
# Codex has no plugin hooks it reliably runs, so `thinqos install --client
# codex` writes hooks that call the CLI directly. A CLI that cannot start
# cannot repair itself, and nothing told anyone. `thinqos install` now copies
# this script, as `thinqos`, with lib-host.sh, lib-cli.sh and repair-cli.sh
# into <state dir>/codex-guard/, outside the uv tool environment that breaks,
# and points the Codex hooks at it:
#
#     sh <state dir>/codex-guard/thinqos hook <kind> [args]
#
# The arguments are exactly the CLI's, so a healthy CLI behaves as before:
# same stdin, same stdout, same exit status. Only a failure triggers a health
# check, and only a CLI that demonstrably cannot start is repaired.
#
# The repair, its lock, its 6 hour stamp and its stand-down while the CLI's
# own upgrade runs are lib-cli.sh, shared with the Claude Code plugin and the
# same state directory, so the two never repair at once.
#
# Fail open: nothing here makes a hook fail that the CLI itself would not.

# Codex names this file by its full path; the first two need no subshell.
case "$0" in
    [A-Za-z]:*\\*) here="${0%\\*}" ;;
    /*) here="${0%/*}" ;;
    *) here="$(cd "$(dirname "$0")" && pwd)" ;;
esac
# lib-cli.sh finds repair-cli.sh through this variable.
CLAUDE_PLUGIN_ROOT="$here"
export CLAUDE_PLUGIN_ROOT
THINQOS_CLIENT_NAME="Codex"
THINQOS_CLIENT_ID="codex"
export THINQOS_CLIENT_NAME THINQOS_CLIENT_ID

# shellcheck source=/dev/null
. "$here/scripts/lib-host.sh"
# shellcheck source=/dev/null
. "$here/scripts/lib-cli.sh"

thinqos_mark_hook_start

if [ "${1:-}" != "hook" ] || [ -z "${2:-}" ]; then
    exit 0
fi
kind="$2"

# Kinds that print nothing of their own can carry the result of a background
# repair to the person. prime and resume print the CLI's JSON; a second
# document on the same stdout would lose both.
case "$kind" in
    capture | capture-incremental | capture-detached | self-update)
        thinqos_deliver_pending_notice
        ;;
esac

# Codex runs this after every tool call and waits for it, so skip the CLI while it
# would only find its last snapshot is recent (COM-1417).
payload=""
if [ "$kind" = capture-incremental ]; then
    payload="$(cat)"
    if thinqos_capture_is_recent "$payload"; then
        exit 0
    fi
fi

thinqos_set_bin
if [ -z "$BIN" ]; then
    thinqos_cli_unhealthy missing
    exit 0
fi

if [ "$kind" = capture-incremental ]; then
    printf '%s' "$payload" | thinqos_run_cli "$@"
else
    thinqos_run_cli "$@"
fi
rc=$?
if [ "$rc" -eq 0 ]; then
    exit 0
fi
# A failure is either the hook's own (pass it on unchanged) or a CLI that
# cannot start at all (repair it).
if thinqos_cli_runs "$BIN"; then
    exit "$rc"
fi
thinqos_cli_unhealthy broken
exit 0

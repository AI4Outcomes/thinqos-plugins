#!/bin/sh
# thinqOS plugin debounce shim for PostToolUse capture-incremental
# (TOS-1217 Phase C semantics, plugin packaging per Phase A).
#
# PostToolUse fires after every tool call; starting a Python interpreter each
# time costs ~90-100ms. This gate checks the per-session mtime stamp the
# engine's incremental.record_attempt touches and only hands off to Python
# when the debounce window has elapsed. Fail-open in every branch: anything
# uncertain (unparseable stdin, missing stamp, non-integer interval, no
# usable stat) runs the engine, which performs the authoritative check.

# Resolved at runtime from the host-supplied plugin root, so the linter
# cannot follow it. Both libraries are linted on their own.
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-host.sh"
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-cli.sh"

json=$(cat)

# TOS-2773: yield to the CLI's own hooks where the CLI is the reliable wiring,
# so capture posts once rather than twice.
if thinqos_should_stand_down; then
    exit 0
fi

# TOS-8289: this hook prints nothing of its own, so it is where the result of
# a background repair of the CLI reaches the person. One file test when idle.
thinqos_deliver_pending_notice

iv="${THINQOS_INCREMENTAL_MIN_INTERVAL_S:-90}"
case "$iv" in
    ''|*[!0-9]*) iv="" ;;
esac
if [ -n "$iv" ]; then
    tp=$(printf '%s' "$json" | sed -n \
        's/.*"transcript_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
    if [ -n "$tp" ]; then
        digest=$(printf '%s' "$tp" | (shasum 2>/dev/null || sha1sum) | cut -c1-40)
        stamp="$HOME/.config/thinqos/debounce/$digest"
        if [ -n "$digest" ] && [ -f "$stamp" ]; then
            now=$(date +%s)
            # GNU form FIRST: on Linux `stat -f %m` can succeed and print a
            # MOUNT POINT (non-numeric, exit 0, coreutils-version-dependent),
            # which would mask the BSD fallback. `stat -c` errors cleanly on
            # BSD/macOS, so this order is unambiguous on both.
            mt=$(stat -c %Y "$stamp" 2>/dev/null || stat -f %m "$stamp" 2>/dev/null)
            case "$mt" in
                ''|*[!0-9]*) mt="" ;;
            esac
            if [ -n "$mt" ] && [ $((now - mt)) -lt "$iv" ]; then
                exit 0
            fi
        fi
    fi
fi

# Resolution order and the Windows launcher: see thinqos_find_cli. A CLI that
# is present but broken is found by the prime and Stop hooks, which already
# start it; starting it here on every tool call would cost every turn.
BIN="$(thinqos_find_cli)"
if [ -z "$BIN" ]; then
    thinqos_cli_unhealthy missing
    exit 0
fi
# No THINQOS_BASE_URL default: see thinqos.sh.

# TOS-2773: hand the payload off on a temp file rather than a pipe. A pipe
# would make this shell block on `printf` once the payload exceeds the pipe
# buffer, which reintroduces exactly the critical-path stall TOS-1542 removed.
payload="$(mktemp "${TMPDIR:-/tmp}/thinqos-capture.XXXXXX" 2>/dev/null)" || exit 0
printf '%s' "$json" >"$payload" 2>/dev/null || {
    rm -f "$payload"
    exit 0
}
thinqos_detach "$payload" "$BIN" hook capture-incremental
exit 0

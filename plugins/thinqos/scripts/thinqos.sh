#!/bin/sh
# thinqOS plugin hook dispatcher.
#
# The plugin packages hooks; the uv-installed thinqos CLI performs the work.
# Fail open: a missing or broken CLI never blocks a session. The hook repairs
# it in the background and tells the person once (TOS-8289, lib-cli.sh).

# Resolved at runtime from the host-supplied plugin root, so the linter
# cannot follow it. Both libraries are linted on their own.
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-host.sh"
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-cli.sh"

# TOS-2773: yield to the CLI's own hooks where the CLI is the reliable wiring,
# so prime/resume/capture each run once rather than twice.
if thinqos_should_stand_down; then
    exit 0
fi

# Windows (Git Bash) prefers the thinqos.cmd launcher; see thinqos_find_cli.
BIN="$(thinqos_find_cli)"
if [ -z "$BIN" ]; then
    thinqos_cli_unhealthy missing
    exit 0
fi

# No THINQOS_BASE_URL default here: the CLI resolves the server from this
# machine's active connection, and a server that disagrees with it drops the key.

kind="$1"
if [ -z "$kind" ]; then
    exit 0
fi
shift

# Capture prints nothing of its own, so its stdout can carry the result of a
# background repair to the person. Prime and resume stdout belongs to the CLI.
case "$kind" in
    capture | capture-incremental) thinqos_deliver_pending_notice ;;
esac

if [ "$kind" = "prime-session" ]; then
    # TOS-4490: the plugin auto-updates onto every installed machine; the CLI
    # only moves when someone runs the upgrade. Say so once per session, on
    # stderr, rather than letting new hooks fail silently against an old CLI.
    # SessionStart is the only place this runs - per-capture warnings would be
    # noise nobody reads. Never blocks: this stays exit-0 either way.
    found_version="$(thinqos_cli_version "$BIN")"
    # Only a CLI that cannot report a version can be broken; check it runs.
    if [ -z "$found_version" ] && ! thinqos_cli_runs "$BIN"; then
        thinqos_cli_unhealthy broken
        exit 0
    fi
    thinqos_warn_if_cli_too_old "$BIN" "$found_version"
    ("$BIN" hook self-update >/dev/null 2>&1 &)
    exec "$BIN" hook prime "$@"
fi

# Marketplace and CLI updates are independent. Do not turn an unknown hook
# command into a blocking Claude Code failure. A failure here is either a CLI
# that predates this hook or one that cannot start at all; only the second is
# worth repairing, and a healthy CLI never pays for telling them apart.
if ! "$BIN" hook "$kind" --help >/dev/null 2>&1; then
    thinqos_cli_runs "$BIN" || thinqos_cli_unhealthy broken
    exit 0
fi

# TOS-2773: capture posts over the network and must never hold a turn open.
# It used to rely on `"async": true` in hooks.json, which Codex rejects
# outright (skipping the hook entirely), so detach here instead - that works
# on every host. prime/resume stay synchronous: their stdout IS the context
# block the host injects, so backgrounding them would emit nothing.
case "$kind" in
    capture | capture-incremental)
        payload="$(mktemp "${TMPDIR:-/tmp}/thinqos-capture.XXXXXX" 2>/dev/null)" || exit 0
        cat >"$payload" 2>/dev/null || {
            rm -f "$payload"
            exit 0
        }
        thinqos_detach "$payload" "$BIN" hook "$kind" "$@"
        exit 0
        ;;
esac

exec "$BIN" hook "$kind" "$@"

#!/bin/sh
# Detached worker that reinstalls the thinqOS command-line tool (TOS-8289).
#
# Started by thinqos_cli_unhealthy in lib-cli.sh, which holds the repair lock
# and hands it to this process. Usage: repair-cli.sh missing|broken <uv>

# Resolved at runtime from the host-supplied plugin root, so the linter
# cannot follow it. Both libraries are linted on their own.
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-host.sh"
# shellcheck source=/dev/null
. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/scripts/lib-cli.sh"

thinqos_repair_run "$@"
exit 0

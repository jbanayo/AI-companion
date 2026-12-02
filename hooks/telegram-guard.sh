#!/bin/bash
# E13.3, E14.5: PreToolUse hook for the Claude Code runs The Companion starts for Telegram messages.
# Reads go through; writes to Plane or The List are blocked unless the run was confirmed with the
# Confirm button, which sets COMPANION_WRITE_OK=1 for that one run. Any other MCP server is blocked.
# The app passes the Plane MCP server's name (settings.json `plane.mcpServer`) as COMPANION_PLANE_MCP.
#
# E14.5: Bash is open only for single `rig` commands that read OpenRig (ps, capture, status, whoami,
# parked, queue list/show). `rig queue create`, which hands a team work, needs the Confirm tap.
# Nothing else runs, confirmed or not: no `rig send` (it types into an agent, so it could answer a
# permission prompt), no `rig up`/`down`, no other program, no chaining or redirection.
#
# Claude Code runs this with the hook's JSON on stdin. Exit 0 lets the tool run; exit 2 blocks it
# and shows stderr to Claude. Passed in with `claude -p --settings …`, so only those runs use it.

input="$(cat)"
jq=/usr/bin/jq
[ -x "$jq" ] || jq="$(command -v jq)"
if [ -z "$jq" ]; then
    echo "telegram-guard: jq not found, so every guarded call is blocked." >&2
    exit 2
fi

tool="$(printf '%s' "$input" | "$jq" -r '.tool_name // empty')"
plane="${COMPANION_PLANE_MCP:-plane}"

block() {
    echo "Blocked in Telegram mode: $1. Don't retry. Write what you'd do and end with a PROPOSE: line so the user can confirm." >&2
    exit 2
}

# Bash first: a confirmed run must not unlock anything beyond `rig queue create`.
if [ "$tool" = Bash ]; then
    cmd="$(printf '%s' "$input" | "$jq" -r '.tool_input.command // empty')"
    nl=$'\n'
    case "$cmd" in
        *"$nl"* | *';'* | *'&'* | *'|'* | *'`'* | *'$'* | *'<'* | *'>'* | *'\'*)
            echo "Blocked in Telegram mode: run one plain rig command, with no ; & | \` \$ < > or backslashes." >&2
            exit 2 ;;
    esac
    set -f
    read -r -a words <<<"$cmd"
    set +f
    [ "${words[0]}" = rig ] || block "only rig commands run here (got ${words[0]:-nothing})"
    case "${words[1]}" in
        ps | capture | status | whoami | parked) exit 0 ;;
        queue)
            case "${words[2]}" in
                list | show) exit 0 ;;
                create)
                    for w in "${words[@]}"; do
                        case "$w" in --body-file* | --body-context*) block "queue create takes --body inline here, not a file" ;; esac
                    done
                    [ "$COMPANION_WRITE_OK" = 1 ] && exit 0
                    block "handing a team work" ;;
                *) block "rig queue ${words[2]}" ;;
            esac ;;
        send | broadcast) block "typing into an agent (approve prompts in the OpenRig dashboard instead)" ;;
        *) block "rig ${words[1]}" ;;
    esac
fi

[ "$COMPANION_WRITE_OK" = 1 ] && exit 0

action="$(printf '%s' "$input" | "$jq" -r '.tool_input.action // empty')"

case "$tool" in
    "mcp__${plane}__"*)
        case "$action" in
            "" | list* | retrieve* | search | count | get*) exit 0 ;;
            *) block "Plane $action" ;;
        esac
        ;;
    mcp__the-list__list_todos | mcp__the-list__get_settings) exit 0 ;;
    mcp__the-list__*) block "changing The List" ;;
    mcp__*) block "only Plane and The List are available here" ;;
    *) exit 0 ;;
esac

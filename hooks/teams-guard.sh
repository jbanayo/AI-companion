#!/bin/bash
# E16.2: PreToolUse hook for the Claude Code runs The Companion starts to review Microsoft Teams.
# The run only reads: the Microsoft 365 connector's read tools, and The List's list_todos and
# get_settings. Anything that could send, reply, react or change something is blocked, as are every
# other MCP server, Bash, file edits, the web and subagents. The app itself files what you pick.
#
# Claude Code runs this with the hook's JSON on stdin. Exit 0 lets the tool run; exit 2 blocks it
# and shows stderr to Claude. Passed in with `claude -p --settings …`, so only those runs use it.

input="$(cat)"
jq=/usr/bin/jq
[ -x "$jq" ] || jq="$(command -v jq)"
if [ -z "$jq" ]; then
    echo "teams-guard: jq not found, so every guarded call is blocked." >&2
    exit 2
fi

tool="$(printf '%s' "$input" | "$jq" -r '.tool_name // empty')"

block() {
    echo "Blocked in Teams review: $1. This run only reads Teams. Don't retry; carry on with the review." >&2
    exit 2
}

case "$tool" in
    mcp__claude_ai_Microsoft_365__*)
        name="$(printf '%s' "${tool#mcp__claude_ai_Microsoft_365__}" | tr '[:upper:]' '[:lower:]')"
        case "$name" in
            *send* | *reply* | *create* | *update* | *delete* | *post* | *react* | *forward* | *move* | *write* | *upload* | *share*)
                block "$name changes Teams or Outlook" ;;
            *) exit 0 ;;
        esac ;;
    mcp__the-list__list_todos | mcp__the-list__get_settings) exit 0 ;;
    mcp__*) block "only the Microsoft 365 connector and The List's reads are available here" ;;
    Bash | Edit | Write | MultiEdit | NotebookEdit | WebFetch | WebSearch | Task | Agent)
        block "$tool isn't used in a Teams review" ;;
    # Built-in reads, and the tool `--json-schema` answers through.
    *) exit 0 ;;
esac

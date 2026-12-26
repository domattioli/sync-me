#!/usr/bin/env bash
# Optional Claude Code Stop hook for sync-me decide mode.
#
# When the agent ends its turn with decisions for the user written as prose,
# and that turn made no AskUserQuestion call, this hook blocks the stop once
# and tells the agent to run decide mode.
#
# Off by default. It acts only when the user turned it on:
#   SYNC_ME_DECIDE_HOOK=on|off in the environment (wins over the config), or
#   a line decide_hook=on in the sync-me config:
#     1. <repo>/.sync-me/config
#     2. ${SYNC_ME_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/sync-me/config}
#   In a linked git worktree with no config of its own, <repo> is the main
#   checkout. The first file with a decide_hook line wins. Set it with
#   notes_path.sh --hook on|off [--user].
#
# Input: the Stop hook JSON on stdin (transcript_path, stop_hook_active, cwd).
# Output: nothing, or {"decision": "block", "reason": "..."} on stdout.
# Always exits 0. Writes no files. Needs jq; without jq it does nothing.
#
# Silent when: disabled, stop_hook_active is true (never loops),
# AGENTS_INC_WORKER is set, jq is missing, or the transcript is missing or
# unreadable.

# Lines that open a decision list: the label starts the line (after list or
# heading markup) and ends with a colon, a question mark or the line end.
LABEL_RE='^\s*(?:[-*+]\s+|\d+[.)]\s+)?(?:#{1,6}\s+)?(?:\*\*|__)?\s*(?:your\s+(?:calls?|decisions?|rulings?|pick)|decide|(?:decisions?|rulings?|calls?)\s+(?:for\s+you|needed|pending|waiting(?:\s+on\s+you)?|you\s+need\s+to\s+make|only\s+you\s+can\s+make)|(?:open|pending)\s+decisions|needs?\s+your\s+(?:decision|call|ruling|sign-?off|approval|input)|(?:open\s+)?questions?\s+for\s+you|what\s+you\s+need\s+to\s+(?:decide|choose)|what\s+i\s+need\s+from\s+you|to\s+decide)\s*(?:\*\*|__)?\s*(?::|\?|$)'

# Phrases that ask the user for a decision anywhere in a line.
PHRASE_RE='\bi\s+need\s+(?:(?:one|two|three|four|five|six|\d+|a\s+few|several|some)\s+)?(?:decisions?|rulings?|calls?|answers?|sign-?offs?)\s+from\s+you\b|\bi\s+need\s+(?:one|two|three|four|five|six|\d+|a\s+few|several)\s+(?:decisions?|rulings?|calls?)\b|\bi\s+need\s+(?:a|your)\s+(?:decision|ruling|call|sign-?off|go-?ahead)\b|\b(?:still\s+)?waiting\s+on\s+(?:you\b|your\s+(?:decision|call|answer|ruling|input|sign-?off|go-?ahead))|\b(?:need|needs|waiting\s+for)\s+your\s+(?:decision|ruling|call|sign-?off)\b|\b(?:rulings?|decisions?|calls?)\s+only\s+you\s+can\s+make\b|\bonly\s+you\s+can\s+(?:decide|choose|rule|pick|approve)\b|\buntil\s+you\s+(?:rule|decide|choose|pick|approve|sign\s+off|confirm|say\s+which)\b|\bdecisions?\s+(?:for|from)\s+you\b|\bwhich\s+(?:one\s+|option\s+|way\s+|path\s+)?(?:do\s+you\s+(?:want|prefer)|would\s+you\s+(?:like|prefer|pick|choose))\b[^?]*\?'

# A list item that ends with a question mark. Two or more of them fire.
QITEM_RE='^\s*(?:[-*+]\s+|\d+[.)]\s+).*\?\s*(?:\*\*|__)?\s*$'

# Text that says no decision waits. It is removed before the match, so a real
# decision on the same line still fires.
NONE_RE='\b(?:no|zero|(?:not|never|without|(?:do|does|did|is|are)n.t)(?:\s+(?:need|have|see))?\s+any)\s+(?:(?:more|other|further|new|open|pending|remaining)\s+)*(?:decisions?|rulings?|calls?|answers?|sign-?offs?|questions?)\s+(?:for|from)\s+you\b|\b(?:nothing|none)\b[^.,;:!?]{0,60}\b(?:needs?|(?:is\s+)?waiting\s+(?:for|on))\s+(?:your\s+(?:decision|ruling|call|sign-?off|answer|input|approval|go-?ahead)|you)\b|^[^:?.,]*\b(?:decisions?|rulings?|calls?|questions?|decide|you)\b[^:?.,]{0,30}:\s*(?:\*\*|__)?\s*(?:none|nothing)(?:\s+(?:right\s+now|for\s+now|now|yet|today|at\s+the\s+moment))?\s*[.!]?\s*(?:\*\*|__)?\s*$'

REASON='sync-me decide hook: your last reply leaves decisions for the user in prose, and this turn made no AskUserQuestion call. Before you stop, run the sync-me skill in decide mode. List each pending decision. If several hang on one that was never stated, ask that one first. Ask each decision through AskUserQuestion, one per call, recommended option first, with what happens next and what each option costs. If the reply holds no decision for the user, say so in one line and stop.'

# main_checkout <dir>: in a linked git worktree with no config of its own, print
# the main checkout, so that all worktrees share its setting. Else print <dir>.
main_checkout() {
    local dir="$1" main
    if [[ ! -e "$dir/.sync-me/config" ]] \
        && [[ "$(git -C "$dir" rev-parse --git-dir 2>/dev/null)" != "$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null)" ]]; then
        main="$(git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
        # A bare repo or a submodule has no .git there: keep the worktree.
        if [[ -n "$main" && -e "$main/.git" ]]; then dir="$main"; fi
    fi
    printf '%s\n' "$dir"
}

config_value() {
    # Print the decide_hook value from the first config file that has one.
    local repo="$1" user_cfg f v
    user_cfg="${SYNC_ME_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/sync-me/config}"
    for f in "$repo/.sync-me/config" "$user_cfg"; do
        if [[ -r "$f" ]]; then
            v="$(sed -n 's/^decide_hook=//p' "$f" 2>/dev/null | head -1 | tr -d '[:space:]')"
            if [[ -n "$v" ]]; then printf '%s\n' "$v"; return 0; fi
        fi
    done
    return 1
}

main() {
    [[ -z "${AGENTS_INC_WORKER:-}" ]] || return 0
    [[ "${SYNC_ME_DECIDE_HOOK:-}" != "off" ]] || return 0
    command -v jq > /dev/null 2>&1 || return 0

    local input active transcript cwd repo enabled lines text
    input="$(cat)"
    active="$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null)"
    [[ "$active" == "false" ]] || return 0

    if [[ "${SYNC_ME_DECIDE_HOOK:-}" == "on" ]]; then
        enabled="on"
    else
        cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)"
        [[ -n "$cwd" && -d "$cwd" ]] || cwd="$PWD"
        repo="${SYNC_ME_REPO:-$(main_checkout "$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$cwd")")}"
        enabled="$(config_value "$repo" || true)"
    fi
    [[ "$enabled" == "on" ]] || return 0

    transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)"
    [[ -n "$transcript" && -f "$transcript" && -r "$transcript" ]] || return 0

    # The last turn: assistant entries after the last user entry that is a
    # prompt. Tool results, text Claude Code injects (isMeta with no origin, such
    # as a loaded skill), compaction summaries and subagent entries (isSidechain)
    # are not prompts; a message from another session (isMeta with an origin) is.
    # If the turn called AskUserQuestion, print nothing. Otherwise print the
    # closing reply: the text blocks after the turn's last tool call or user
    # entry. Read a short tail first, more only when the turn began before it.
    for lines in 400 4000 +1; do
        text="$(tail -n "$lines" "$transcript" 2>/dev/null | jq -R -n -r --arg lines "$lines" '
            reduce (inputs | fromjson? | select(type == "object" and .isSidechain != true)) as $e
                ({start: false, asked: false, text: []};
                if $e.type == "user" then .text = []
                    | if ($e.isMeta == true and $e.origin == null) or $e.isCompactSummary == true
                          or ([$e.message.content[]? | select(type == "object" and .type == "tool_result")] | length > 0)
                      then . else .start = true | .asked = false end
                elif $e.type == "assistant" then
                    reduce ($e.message.content[]? | select(type == "object")) as $b (.;
                        if $b.type == "tool_use" then .text = [] | .asked = (.asked or $b.name == "AskUserQuestion")
                        elif $b.type == "text" then .text += [$b.text]
                        else . end)
                else . end)
            | if .asked then ""
              elif .start or $lines == "+1" then .text | join("\n")
              else error("the turn began before this tail") end
        ' 2>/dev/null)" && break
    done
    [[ -n "$text" ]] || return 0

    # Drop what the agent quotes rather than says: fenced code, block quotes,
    # inline code and short double-quoted spans. Then match line by line.
    # $open is a line that opens a fence, alone or as the first line of a list
    # item; ```x``` on one line is inline code. A fence closes on a line that
    # holds only its own character, at least as many as opened it.
    printf '%s' "$text" | jq -R -s -e --arg lead "$LABEL_RE" --arg phrase "$PHRASE_RE" --arg qitem "$QITEM_RE" --arg none "$NONE_RE" '
        "^\\s*(?:(?:[-*+]|\\d+[.)])\\s+)*(?<fence>`{3,}(?=[^`]*$)|~{3,})" as $open
        | split("\n")
        | reduce .[] as $l ({fence: "", out: []};
            if .fence != "" then
                .fence as $f | if ($l | test("^\\s*" + $f + "+\\s*$")) then .fence = "" else . end
            elif ($l | test($open)) then .fence = ($l | capture($open).fence)
            elif ($l | test("^\\s*>")) then .
            else .out += [$l | gsub("(`+)(?!`).*?[^`]\\1(?!`)"; "") | gsub("\"[^\"]{0,120}\""; "") | gsub("“[^”]{0,120}”"; "") | gsub($none; ""; "i")]
            end)
        | .out
        | (map(select(test($lead; "i") or test($phrase; "i"))) | length > 0)
          or (map(select(test($qitem; "i"))) | length >= 2)
    ' > /dev/null 2>&1 || return 0

    jq -n --arg reason "$REASON" '{decision: "block", reason: $reason}'
}

main "$@" 2>/dev/null || true
exit 0

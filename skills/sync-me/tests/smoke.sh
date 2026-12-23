#!/usr/bin/env bash
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${HERE}/../scripts/validate_runbook.sh"
NOTES="${HERE}/../scripts/notes_path.sh"
SKILL_MD="${HERE}/../SKILL.md"

PASS=0
FAIL=0

check() {
    if [[ "$3" -eq "$2" ]]; then
        echo "[PASS] $1"; PASS=$((PASS+1))
    else
        echo "[FAIL] $1 (expected $2 got $3)"; FAIL=$((FAIL+1))
    fi
}

# --- walk-mode runbook linter ---
"$SCRIPT" "${HERE}/fixtures/valid_runbook.json" > /dev/null 2>&1
check "valid_runbook.json" 0 "$?"
"$SCRIPT" "${HERE}/fixtures/invalid_schema.json" > /dev/null 2>&1
check "invalid_schema.json" 1 "$?"

# Fake token assembled at runtime so no secret-shaped literal is committed.
SECRET_FIXTURE="$(mktemp "${TMPDIR:-/tmp}/sync-me-smoke.XXXXXX")"
FAKE_KEY="sk-ant-""api03-$(printf 'A%.0s' {1..40})"
cat > "$SECRET_FIXTURE" <<JSON
{"title": "Broken runbook", "steps": [{"id": 1, "title": "Paste key",
 "instruction": "Use this token: ${FAKE_KEY} in the Client Secret field.",
 "success": {"label": "OK", "assert": "field shows a saved value"},
 "failures": [{"label": "Rejected", "diagnosis_hint": "trailing whitespace"}]}]}
JSON
"$SCRIPT" "$SECRET_FIXTURE" > /dev/null 2>&1
check "runtime secret fixture" 3 "$?"
rm -f "$SECRET_FIXTURE"

"$SCRIPT" "${HERE}/fixtures/does_not_exist.json" > /dev/null 2>&1
check "missing file" 2 "$?"
"$SCRIPT" > /dev/null 2>&1
check "no arguments" 2 "$?"

# --- notes location config ---
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-notes.XXXXXX")"
mkdir -p "$SANDBOX/myrepo"
export SYNC_ME_REPO="$SANDBOX/myrepo" SYNC_ME_CONFIG="$SANDBOX/user-config"

"$NOTES" > /dev/null 2>&1
check "no config yet asks the user (exit 4)" 4 "$?"

"$NOTES" --set relative/path > /dev/null 2>&1
check "relative central path refused" 2 "$?"

"$NOTES" --set local > /dev/null 2>&1
out="$("$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/myrepo/.sync-me" ]]; check "local choice resolves to <repo>/.sync-me" 0 "$?"

"$NOTES" --set "$SANDBOX/central" > /dev/null 2>&1
out="$("$NOTES" 2>/dev/null)"; root="$("$NOTES" --root 2>/dev/null)"
[[ "$out" == "$SANDBOX/central/myrepo" && "$root" == "$SANDBOX/central" ]]
check "central choice resolves to <path>/<repo>" 0 "$?"

rm -f "$SANDBOX/myrepo/.sync-me/config"
echo "notes_root=$SANDBOX/userwide" > "$SANDBOX/user-config"
out="$("$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/userwide/myrepo" ]]; check "user-level config is the fallback" 0 "$?"

"$NOTES" --hook on > /dev/null 2>&1 && "$NOTES" --set local > /dev/null 2>&1
grep -qx 'decide_hook=on' "$SANDBOX/myrepo/.sync-me/config" \
    && grep -qx 'notes_root=local' "$SANDBOX/myrepo/.sync-me/config"
check "--hook and --set keep each other's line" 0 "$?"

"$NOTES" --hook maybe > /dev/null 2>&1
check "--hook refuses a value other than on or off" 2 "$?"
rm -rf "$SANDBOX"
unset SYNC_ME_REPO SYNC_ME_CONFIG

# --- decide Stop hook (synthetic transcripts) ---
HOOK="${HERE}/../scripts/decide_stop_hook.sh"
HSB="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-hook.XXXXXX")"
mkdir -p "$HSB/repo"
unset AGENTS_INC_WORKER SYNC_ME_DECIDE_HOOK
export SYNC_ME_REPO="$HSB/repo" SYNC_ME_CONFIG="$HSB/user-config"

user_msg() { jq -cn --arg t "$1" '{type: "user", message: {role: "user", content: $t}}'; }
tool_call() { jq -cn --arg n "$1" '{type: "assistant", message: {role: "assistant", content: [{type: "tool_use", id: "t1", name: $n, input: {}}]}}'; }
tool_result() { jq -cn '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: "t1", content: "ok"}]}}'; }
reply() { jq -cn --arg t "$1" '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: $t}]}}'; }

DECISIONS=$'The build is green and the migration ran on the staging copy.\n\n**Your calls:**\n1. Keep the old endpoint for one more release, or remove it now.\n2. Ship on Friday, or wait for the load test.'
{ user_msg "Status?"; tool_call Bash; tool_result; reply "$DECISIONS"; } > "$HSB/decisions.jsonl"
{ user_msg "Status?"; reply "Tests pass. I need three decisions from you before I merge, listed in the plan file."; } > "$HSB/phrase.jsonl"
{ user_msg "Status?"; tool_call Bash; tool_result; reply "The build is green. All 41 tests pass and the changelog is updated. Next I will tag the draft. Want me to open a pull request?"; } > "$HSB/status.jsonl"
{ user_msg "How does the hook work?"; reply 'It fires on a line such as `Your calls:` when no question was asked.'; } > "$HSB/mention.jsonl"
{ user_msg "Status?"; tool_call AskUserQuestion; tool_result; reply "$DECISIONS"; } > "$HSB/asked.jsonl"

# Entries that are not a new turn: injected text, a compaction summary, subagent traffic.
as() { jq -c ". + $1"; }
asked() { user_msg "Status?"; tool_call AskUserQuestion; tool_result; }
{ asked; user_msg "Skill text." | as '{isMeta: true}'; reply "$DECISIONS"; } > "$HSB/injected.jsonl"
{ asked; user_msg "Earlier work, in short." | as '{isCompactSummary: true}'; reply "$DECISIONS"; } > "$HSB/compacted.jsonl"
{ asked; user_msg "Count the files." | as '{isSidechain: true}'; reply "$DECISIONS"; } > "$HSB/subagent-prompt.jsonl"
{ user_msg "Status?"; reply "Done."; reply "$DECISIONS" | as '{isSidechain: true}'; } > "$HSB/subagent-reply.jsonl"
filler() { printf '{"type": "progress"}\n%.0s' {1..4500}; }
{ asked; filler; reply "$DECISIONS"; } > "$HSB/long.jsonl"
{ user_msg "Status?"; filler; reply "$DECISIONS"; } > "$HSB/long-unasked.jsonl"
{ asked; user_msg "Go on."; reply "$DECISIONS"; } > "$HSB/asked-before.jsonl"
{ user_msg "Status?"; reply "$DECISIONS"; user_msg "Wake up." | as '{isMeta: true}'; reply "Nothing new."; } > "$HSB/answered.jsonl"
{ asked; reply "Done."; user_msg "Go on." | as '{isMeta: true, origin: {kind: "peer"}}'; reply "$DECISIONS"; } > "$HSB/peer.jsonl"
{ user_msg "Status?"; reply "$DECISIONS"; user_msg "" | as '{message: {content: [{type: "image"}]}}'; reply "Nothing new."; } > "$HSB/image.jsonl"
{ user_msg "Status?"; tool_call AskUserQuestion; tool_result | jq -c '.message.content += [{type: "text", text: "Note."}]'; reply "$DECISIONS"; } > "$HSB/noted.jsonl"
{ user_msg "Status?"; reply "$DECISIONS"; } | sed '2s/.\{40\}$//' > "$HSB/half.jsonl"

run_hook() {  # <transcript> [stop_hook_active]
    printf '{"transcript_path": "%s", "stop_hook_active": %s, "cwd": "%s"}' "$1" "${2:-false}" "$HSB/repo" | bash "$HOOK"
}
hook_fires() { local o; o="$(run_hook "$@")" && [[ "$o" == *'"decision": "block"'* ]]; }
hook_silent() { local o; o="$(run_hook "$@")" && [[ -z "$o" ]]; }
says() { { user_msg "Status?"; reply "$1"; } > "$HSB/says.jsonl"; }  # a turn with this reply only
says_fires() { says "$1"; hook_fires "$HSB/says.jsonl"; }
says_silent() { says "$1"; hook_silent "$HSB/says.jsonl"; }

hook_silent "$HSB/decisions.jsonl"; check "hook is off by default (no config line)" 0 "$?"
echo "decide_hook=on" > "$HSB/user-config"
hook_fires "$HSB/decisions.jsonl"; check "hook fires on a decision list" 0 "$?"
hook_fires "$HSB/phrase.jsonl"; check "hook fires on 'I need three decisions from you'" 0 "$?"
hook_silent "$HSB/status.jsonl"; check "hook silent on a plain status report" 0 "$?"
hook_silent "$HSB/mention.jsonl"; check "hook silent when the phrase is only quoted as code" 0 "$?"
hook_silent "$HSB/asked.jsonl"; check "hook silent when the turn used AskUserQuestion" 0 "$?"
hook_silent "$HSB/decisions.jsonl" true; check "hook silent when stop_hook_active is true" 0 "$?"
hook_silent "$HSB/missing.jsonl"; check "hook silent on a missing transcript" 0 "$?"
SYNC_ME_DECIDE_HOOK=off hook_silent "$HSB/decisions.jsonl"; check "hook silent when SYNC_ME_DECIDE_HOOK=off" 0 "$?"
AGENTS_INC_WORKER=1 hook_silent "$HSB/decisions.jsonl"; check "hook silent when AGENTS_INC_WORKER is set" 0 "$?"
hook_silent "$HSB/half.jsonl"; check "hook silent on a half-written transcript line" 0 "$?"

hook_silent "$HSB/injected.jsonl"; check "hook silent when injected text follows the AskUserQuestion call" 0 "$?"
hook_silent "$HSB/compacted.jsonl"; check "hook silent when a compaction summary follows the AskUserQuestion call" 0 "$?"
hook_silent "$HSB/subagent-prompt.jsonl"; check "hook silent when a subagent prompt follows the AskUserQuestion call" 0 "$?"
hook_silent "$HSB/subagent-reply.jsonl"; check "hook ignores a subagent's reply" 0 "$?"
hook_silent "$HSB/long.jsonl"; check "hook silent when the AskUserQuestion call is 4500 lines back in the turn" 0 "$?"
hook_fires "$HSB/long-unasked.jsonl"; check "hook fires when the turn began 4500 lines back" 0 "$?"
hook_fires "$HSB/asked-before.jsonl"; check "hook fires when only an earlier turn used AskUserQuestion" 0 "$?"
hook_silent "$HSB/answered.jsonl"; check "hook ignores decisions in an earlier reply" 0 "$?"
hook_fires "$HSB/peer.jsonl"; check "hook fires when a message from another session started the turn" 0 "$?"
hook_silent "$HSB/image.jsonl"; check "hook ignores decisions from before an image-only prompt" 0 "$?"
hook_silent "$HSB/noted.jsonl"; check "hook silent when text comes with the AskUserQuestion result" 0 "$?"

for lead in "Decide:" "Decisions for you" "The merge is on hold until you rule on the name." "Which do you want?"; do
    says_fires "$lead"; check "hook fires on '$lead'" 0 "$?"
done
says_fires $'- Merge now?\n- Tag now?'; check "hook fires on two list items that end with '?'" 0 "$?"
says_silent 'It fires on "Which do you want?" and “Your calls:”.'; check "hook silent on text in quotation marks" 0 "$?"
says_silent 'It fires on ``Which do you want?`` too.'; check "hook silent on code in double backticks" 0 "$?"

says_fires $'```make test```\nYour calls:\n- Ship it.'; check "one-line code in triple backticks opens no fence" 0 "$?"
says_silent $'```make test```\n```\nYour calls:\n```\nDone.'; check "a fence after one-line code still hides its text" 0 "$?"
says_fires $'````md\n```js\n````\nYour calls:\n- Ship it.'; check "a shorter fence does not close a longer one" 0 "$?"
says_silent $'```\n~~~\nYour calls:\n```\nDone.'; check "tildes do not close a backtick fence" 0 "$?"
says_silent $'```\n```js\nYour calls:\n```\nDone.'; check "a fence line with an info string closes nothing" 0 "$?"
says_fires $'- ```bash\n  make\n  ```\nYour calls:\n- Ship it.'; check "a fence that starts a list item closes" 0 "$?"

# jq 1.5 and 1.6 reject a keyword as a variable name, which silences the hook.
grep -qE -- '--arg(json)? (and|as|catch|def|elif|else|end|foreach|if|import|include|label|or|reduce|then|try) ' "$HOOK"
check "hook passes jq no variable named like a keyword" 1 "$?"

mkdir -p "$HSB/repo/.sync-me" && echo "decide_hook=off" > "$HSB/repo/.sync-me/config"
hook_silent "$HSB/decisions.jsonl"; check "repo config decide_hook=off overrides the user config" 0 "$?"
SYNC_ME_DECIDE_HOOK=on hook_fires "$HSB/decisions.jsonl"; check "SYNC_ME_DECIDE_HOOK=on overrides the config" 0 "$?"
echo "decide_hook=on" > "$HSB/repo/.sync-me/config"; echo "decide_hook=off" > "$HSB/user-config"
hook_fires "$HSB/decisions.jsonl"; check "repo config decide_hook=on overrides the user config" 0 "$?"
rm -rf "$HSB"
unset SYNC_ME_REPO SYNC_ME_CONFIG

PLUGIN_ROOT="${HERE}/../../../plugins/sync-me"
cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' "$PLUGIN_ROOT/hooks/hooks.json" 2>/dev/null)"
path="${cmd#bash \"\$\{CLAUDE_PLUGIN_ROOT\}/}"; path="${path%\"}"
[[ "$cmd" == *decide_stop_hook.sh* && -f "$PLUGIN_ROOT/$path" ]]
check "plugin hooks.json points at the hook script" 0 "$?"

# --- SKILL.md contract ---
contract_ok=0
for pat in '^name: sync-me$' '^## Unstick mode' '^## Catch-up mode' '^## Walk mode' \
           '^## Decide mode' 'Explain this first' '\(Recommended\)' 'decide_stop_hook.sh' \
           '^## Where notes go' 'legacy alias: explain' 'Card first' 'teach me' \
           'machine-teaching' 'notes_path.sh'; do
    if ! grep -qE "$pat" "$SKILL_MD"; then
        echo "       missing in SKILL.md: $pat"; contract_ok=1
    fi
done
check "SKILL.md contract" 0 "$contract_ok"

dep_ok=0
if grep -nE 'DomI|asd-ste100-lens|write-like-scientist|agent-doc-sweep|doc_provenance|\.teach-me|—' "$SKILL_MD"; then
    dep_ok=1
fi
check "SKILL.md has no external skill deps or em-dashes" 0 "$dep_ok"

echo "---"
echo "sync-me smoke: ${PASS} pass, ${FAIL} fail"
[[ "$FAIL" -eq 0 ]] || exit 1

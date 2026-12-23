#!/usr/bin/env bash
set -u

unset CDPATH  # an exported CDPATH makes cd print a path into HERE
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${HERE}/../scripts/validate_runbook.sh"
NOTES="${HERE}/../scripts/notes_path.sh"
SKILL_MD="${HERE}/../SKILL.md"

command -v jq > /dev/null 2>&1 || { echo "smoke.sh: jq not found; the scripts and these tests need it" >&2; exit 1; }

# Every section below puts its files under this one directory, removed on any
# exit. Stop if mktemp fails: an empty path would put the sandboxes in "/".
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-smoke.XXXXXX")" || { echo "smoke.sh: cannot create a temp directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK"

PASS=0
FAIL=0
SKIP=0

skip() { echo "[SKIP] $1"; SKIP=$((SKIP+1)); }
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

run_hook() {  # <transcript> [stop_hook_active]
    printf '{"transcript_path": "%s", "stop_hook_active": %s, "cwd": "%s"}' "$1" "${2:-false}" "$HSB/repo" | bash "$HOOK"
}
hook_fires() { local o; o="$(run_hook "$@")" && [[ "$o" == *'"decision": "block"'* ]]; }
hook_silent() { local o; o="$(run_hook "$@")" && [[ -z "$o" ]]; }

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
mkdir -p "$HSB/repo/.sync-me" && echo "decide_hook=off" > "$HSB/repo/.sync-me/config"
hook_silent "$HSB/decisions.jsonl"; check "repo config decide_hook=off overrides the user config" 0 "$?"
rm -rf "$HSB"
unset SYNC_ME_REPO SYNC_ME_CONFIG

# --- plugin wiring ---
# A repo checkout or release archive keeps the plugin in plugins/sync-me. An
# installed plugin is its own root, in a folder named sync-me (or a version
# folder inside it) somewhere under plugins/. Both must wire the hook. A copy of
# skills/sync-me alone has no plugin around it, so there the check is skipped.
TREE="$(cd -P "${HERE}/../../.." && pwd)"
if [[ -d "$TREE/plugins/sync-me" ]] || grep -qs '^title: sync-me$' "$TREE/CITATION.cff"; then
    PLUGIN_ROOT="$TREE/plugins/sync-me"
elif [[ "$TREE" =~ /plugins/(.+/)?sync-me[^/]*(/[^/.][^/]*)?$ ]] || grep -qs 'sync-me' "$TREE/hooks/hooks.json"; then
    PLUGIN_ROOT="$TREE"
else
    PLUGIN_ROOT=""
fi
if [[ -z "$PLUGIN_ROOT" ]]; then
    skip "plugin hooks.json points at the hook script (no plugin found around this copy)"
else
    cmd="$(jq -r '.hooks.Stop[0].hooks[0] | select(.type == "command") | .command' "$PLUGIN_ROOT/hooks/hooks.json" 2>/dev/null)"
    path="${cmd#bash \"\$\{CLAUDE_PLUGIN_ROOT\}/}"; path="${path%\"}"
    # Run the command as Claude Code would, on a reply that leaves a decision.
    jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "Your calls:\n1. Keep it.\n2. Drop it."}]}}' > "$WORK/wiring.jsonl"
    out="$(jq -cn --arg t "$WORK/wiring.jsonl" '{transcript_path: $t, stop_hook_active: false}' \
        | CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" SYNC_ME_DECIDE_HOOK=on AGENTS_INC_WORKER='' bash -c "$cmd" 2>/dev/null)"
    [[ "$cmd" == *decide_stop_hook.sh* && -f "$PLUGIN_ROOT/$path" && "$out" == *'"decision": "block"'* ]]
    check "plugin hooks.json points at the hook script" 0 "$?"
fi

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
# Claude picks the skill from the frontmatter alone, so the name and the legacy
# triggers must be there. A mention in the body does not trigger anything.
front="$(sed -n '2,/^---$/p' "$SKILL_MD")"
for pat in '^name: sync-me$' 'teach me' 'teach-me' 'explain' 'machine-teaching'; do
    if ! grep -qE "$pat" <<< "$front"; then
        echo "       missing in SKILL.md frontmatter: $pat"; contract_ok=1
    fi
done
check "SKILL.md contract" 0 "$contract_ok"

# grep exits 1 for "no match" and 2 for "cannot read", so expect exactly 1.
grep -nE 'DomI|asd-ste100-lens|write-like-scientist|agent-doc-sweep|doc_provenance|\.teach-me|/home/|/Users/|—' "$SKILL_MD"
check "SKILL.md has no external skill deps, private paths or em-dashes" 1 "$?"

echo "---"
summary="sync-me smoke: ${PASS} pass, ${FAIL} fail"
[[ "$SKIP" -eq 0 ]] || summary+=", ${SKIP} skipped"
echo "$summary"
[[ "$FAIL" -eq 0 ]] || exit 1

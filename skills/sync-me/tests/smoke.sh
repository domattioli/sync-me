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

LINT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-lint.XXXXXX")"
VALID="${HERE}/fixtures/valid_runbook.json"
lint_case() {  # <name> <expected exit> <jq edit of the valid runbook> [value of $v]
    jq --arg v "${4:-$FAKE_KEY}" "$3" "$VALID" > "$LINT_DIR/case.json"
    "$SCRIPT" "$LINT_DIR/case.json" > /dev/null 2>&1
    check "$1" "$2" "$?"
}

lint_case "secret in a step title" 3 '.steps[0].title = $v'
lint_case "secret in an order note" 3 '.steps[1].order_note = $v'
lint_case "secret in the runbook title" 3 '.title = $v'
lint_case "secret nested in an undocumented field" 3 '.steps[0].notes = {hint: [$v]}'
lint_case "secret as an object key" 3 '.steps[0].notes = {($v): true}'
lint_case "secret after a step without failures" 3 'del(.steps[0].failures) | .steps[1].instruction = $v'
lint_case "secret when .steps is not an array" 3 '.steps = $v'
printf '{"title": "%s", "title": "Repeated key", "steps": []}' "$FAKE_KEY" > "$LINT_DIR/case.json"
"$SCRIPT" "$LINT_DIR/case.json" > /dev/null 2>&1
check "secret hidden by a repeated JSON key" 3 "$?"

# Prefix plus 40 filler characters, joined at runtime for the same reason as above.
RUN40="$(printf 'A%.0s' {1..40})"
for prefix in "sk-ant-""admin01-" "sk-ant-""oat01-" "sk-""proj-a_b-" "sk-""svcacct-" "sk-""admin-" \
              "github""_pat_" "AS""IA"; do
    lint_case "secret shape ${prefix}" 3 '.steps[0].instruction = "Use " + $v' "${prefix}${RUN40}"
done
lint_case "resource id disk-<40 characters> is not a secret" 0 '.steps[0].instruction = "Open " + $v' "disk-${RUN40}"
lint_case "resource id desk-admin-<40 characters> is not a secret" 0 '.steps[0].instruction = "Open " + $v' "desk-""admin-${RUN40}"
lint_case "branch name task-ant-build42-... is not a secret" 0 '.steps[0].instruction = "Open " + $v' "task-""ant-build42-some-long-branch-name"
for prefix in "sk-" "sk-""proj-" "sk-ant-""admin01-"; do
    lint_case "secret shape ${prefix} glued to a word" 3 '.steps[0].instruction = "key" + $v' "${prefix}${RUN40}"
    lint_case "secret shape ${prefix} after a literal backslash-n" 3 '.steps[0].instruction = "KEY=\\n" + $v' "${prefix}${RUN40}"
done
lint_case "Anthropic API key glued to a vowel" 3 '.steps[0].instruction = "value" + $v'

lint_case "missing runbook title" 1 'del(.title)'
lint_case "id is not an integer" 1 '.steps[0].id = 1.5'
sed 's/"id": 2,/"id": 1.0,/' "$VALID" > "$LINT_DIR/case.json"
"$SCRIPT" "$LINT_DIR/case.json" > /dev/null 2>&1
check "ids 1 and 1.0 are duplicates" 1 "$?"
lint_case "order_critical as a string" 1 '.steps[1].order_critical = "true"'
lint_case "order_note as a number" 1 '.steps[0].order_note = 5'
lint_case "order_critical may be absent" 0 'del(.steps[0].order_critical)'
jq '.steps = "abc"' "$VALID" > "$LINT_DIR/case.json"
out="$("$SCRIPT" "$LINT_DIR/case.json" 2>&1)"
[[ "$out" == *"INVALID (schema)"* && "$out" != *"jq: error"* && "$out" != *"Step 0"* ]] && met=0 || met=1
check "steps as a string gives one clean schema error" 0 "$met"

: > "$LINT_DIR/case.json"
"$SCRIPT" "$LINT_DIR/case.json" > /dev/null 2>&1
check "empty file is not valid JSON" 2 "$?"
cat "$VALID" "$VALID" > "$LINT_DIR/case.json"
"$SCRIPT" "$LINT_DIR/case.json" > /dev/null 2>&1
check "two JSON documents in one file" 2 "$?"
cp "$VALID" "$LINT_DIR/-runbook.json"
(cd "$LINT_DIR" && "$SCRIPT" -runbook.json) > /dev/null 2>&1
check "file name with a leading dash" 0 "$?"

# Stubs that break the scan only: jq fails on --stream, grep always fails.
mkdir "$LINT_DIR/jq-stub" "$LINT_DIR/grep-stub"
printf '#!/usr/bin/env bash\n[[ " $* " == *" --stream "* ]] && exit 5\nexec "%s" "$@"\n' "$(command -v jq)" > "$LINT_DIR/jq-stub/jq"
printf '#!/usr/bin/env bash\nexit 2\n' > "$LINT_DIR/grep-stub/grep"
chmod +x "$LINT_DIR/jq-stub/jq" "$LINT_DIR/grep-stub/grep"
for tool in jq grep; do
    PATH="$LINT_DIR/${tool}-stub:$PATH" "$SCRIPT" "$VALID" > /dev/null 2>&1
    check "secret scan that fails in ${tool} is not reported as valid" 2 "$?"
done
rm -rf "$LINT_DIR"

# --- notes location config ---
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-notes.XXXXXX")" || SANDBOX=""
[ -n "$SANDBOX" ] && [ -d "$SANDBOX" ] || { echo "ERROR: mktemp -d failed; refusing to continue (#575)" >&2; exit 1; }
mkdir -p "$SANDBOX/myrepo"
export SYNC_ME_REPO="$SANDBOX/myrepo" SYNC_ME_CONFIG="$SANDBOX/user-config"

"$NOTES" > /dev/null 2>&1
check "no config yet asks the user (exit 4)" 4 "$?"

"$NOTES" --set relative/path > /dev/null 2>&1
check "relative central path refused" 2 "$?"

"$NOTES" --set local > /dev/null 2>&1
out="$("$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/myrepo/.sync-me" ]] && met=0 || met=1; check "local choice resolves to <repo>/.sync-me" 0 "$met"

"$NOTES" --set "$SANDBOX/central" > /dev/null 2>&1
out="$("$NOTES" 2>/dev/null)"; root="$("$NOTES" --root 2>/dev/null)"
[[ "$out" == "$SANDBOX/central/myrepo" && "$root" == "$SANDBOX/central" ]] && met=0 || met=1
check "central choice resolves to <path>/<repo>" 0 "$met"

rm -f "$SANDBOX/myrepo/.sync-me/config"
echo "notes_root=$SANDBOX/userwide" > "$SANDBOX/user-config"
out="$("$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/userwide/myrepo" ]] && met=0 || met=1; check "user-level config is the fallback" 0 "$met"

"$NOTES" --hook on > /dev/null 2>&1 && "$NOTES" --set local > /dev/null 2>&1
grep -qx 'decide_hook=on' "$SANDBOX/myrepo/.sync-me/config" \
    && grep -qx 'notes_root=local' "$SANDBOX/myrepo/.sync-me/config"
check "--hook and --set keep each other's line" 0 "$?"

"$NOTES" --hook maybe > /dev/null 2>&1
check "--hook refuses a value other than on or off" 2 "$?"

# Hand-edited config lines.
CFG="$SANDBOX/myrepo/.sync-me/config"
printf 'notes_root=local\r\n' > "$CFG"; out="$("$NOTES" 2>/dev/null)"
printf 'notes_root=%s/my notes \t\r\n' "$SANDBOX" > "$CFG"; root="$("$NOTES" --root 2>/dev/null)"
[[ "$out" == "$SANDBOX/myrepo/.sync-me" && "$root" == "$SANDBOX/my notes" ]] && met=0 || met=1
check "trailing CR or whitespace in notes_root is ignored" 0 "$met"

bad=0
for v in relative/path \~/notes Local; do
    echo "notes_root=$v" > "$CFG"
    out="$("$NOTES" 2>/dev/null)"; rc=$?
    [[ "$rc" -eq 2 && -z "$out" ]] || bad=1
done
check "notes_root that is neither local nor absolute is refused on read" 0 "$bad"

echo "notes_root=$SANDBOX/central/" > "$CFG"
[[ "$("$NOTES" 2>/dev/null)" == "$SANDBOX/central/myrepo" ]] && met=0 || met=1
check "trailing slash in the central path is not doubled" 0 "$met"

echo "notes_root=$SANDBOX/userwide" > "$SANDBOX/user-config"
[[ "$("$NOTES" --root 2>/dev/null)" == "$SANDBOX/central/" ]] && met=0 || met=1
check "repo config wins over the user-level config" 0 "$met"

"$NOTES" --root extra > /dev/null 2>&1
check "--root refuses extra arguments" 2 "$?"

"$NOTES" --set "$SANDBOX/central"$'\n'"decide_hook=on" > /dev/null 2>&1
check "--set refuses a path with a line break" 2 "$?"

bad=0
for v in "$SANDBOX/central " "$SANDBOX/central"$'\r'; do
    "$NOTES" --set "$v" > /dev/null 2>&1; [[ "$?" -eq 2 ]] || bad=1
done
check "--set refuses a path that ends in whitespace, which reading strips" 0 "$bad"

# Writes that go wrong must not cost the user the other config lines.
printf '# mine\nnotes_root=/old\ndecide_hook=on\n' > "$CFG"; before="$(cat "$CFG")"
{ (ulimit -f 0; "$NOTES" --set local); } > /dev/null 2>&1; rc=$?
[[ "$rc" -ne 0 && "$(cat "$CFG")" == "$before" && "$(ls -A "$SANDBOX/myrepo/.sync-me")" == "config" ]] && met=0 || met=1
check "failed write leaves the config as it was" 0 "$met"

# A grep that fails stands in for an unreadable file, which root can always read.
mkdir "$SANDBOX/bin"; printf '#!/bin/sh\nexit 2\n' > "$SANDBOX/bin/grep"; chmod +x "$SANDBOX/bin/grep"
printf '# mine\nnotes_root=/old\ndecide_hook=on\n' > "$CFG"
PATH="$SANDBOX/bin:$PATH" "$NOTES" --set local > /dev/null 2>&1; rc=$?
[[ "$rc" -ne 0 && "$(cat "$CFG")" == "$before" ]] && met=0 || met=1
check "config that cannot be read is not overwritten" 0 "$met"

printf '# caf\351\nnotes_root=/old\n' > "$CFG"
LC_ALL=C.UTF-8 "$NOTES" --set local > /dev/null 2>&1
printf '# caf\351\nnotes_root=local\n' | cmp -s - "$CFG"
check "--set keeps lines that are not valid UTF-8" 0 "$?"

echo "decide_hook=on" > "$SANDBOX/linked"; chmod 600 "$SANDBOX/linked"
rm -f "$CFG"; ln -s "$SANDBOX/linked" "$CFG"
"$NOTES" --set local > /dev/null 2>&1
[[ -L "$CFG" && "$(cat "$SANDBOX/linked")" == $'decide_hook=on\nnotes_root=local' ]] && met=0 || met=1
check "--set writes through a symlinked config" 0 "$met"

rm -f "$CFG"; echo "decide_hook=on" > "$CFG"; chmod 600 "$CFG"
"$NOTES" --set local > /dev/null 2>&1
[[ "$(ls -l "$CFG")" == -rw-------* ]] && met=0 || met=1; check "--set keeps the config file mode" 0 "$met"

"$NOTES" --hook off --user > /dev/null 2>&1
[[ "$(cat "$SANDBOX/user-config")" == "notes_root=$SANDBOX/userwide"$'\n'"decide_hook=off" ]] \
    && grep -qx 'decide_hook=on' "$CFG"
check "--hook --user writes the user-level config only" 0 "$?"

# How the repo and the user config are found.
echo "notes_root=$SANDBOX/central" > "$CFG"
out="$(cd "$SANDBOX/myrepo" && SYNC_ME_REPO=. "$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/central/myrepo" ]] && met=0 || met=1; check "relative SYNC_ME_REPO keeps the repo name" 0 "$met"

out="$(env -u HOME -u XDG_CONFIG_HOME -u SYNC_ME_CONFIG "$NOTES" 2>/dev/null)"
[[ "$out" == "$SANDBOX/central/myrepo" ]] && met=0 || met=1; check "repo config is read when HOME is unset" 0 "$met"

# The stub records the call and fails, so a broken guard cannot write in /.config.
mkdir "$SANDBOX/stub"; printf '#!/bin/sh\n: > "$0.called"\nexit 1\n' > "$SANDBOX/stub/mkdir"; chmod +x "$SANDBOX/stub/mkdir"
bad=0
env -u HOME -u XDG_CONFIG_HOME -u SYNC_ME_CONFIG PATH="$SANDBOX/stub:$PATH" \
    "$NOTES" --hook on --user > /dev/null 2>&1 && bad=1
env -u XDG_CONFIG_HOME -u SYNC_ME_CONFIG HOME="" PATH="$SANDBOX/stub:$PATH" \
    "$NOTES" --hook on --user > /dev/null 2>&1 && bad=1
[[ "$bad" -eq 0 && ! -e "$SANDBOX/stub/mkdir.called" ]] && met=0 || met=1
check "--hook --user stops when HOME is unset or empty" 0 "$met"

out="$(unset SYNC_ME_REPO GIT_DIR GIT_WORK_TREE
    git init -q "$SANDBOX/git repo" && mkdir "$SANDBOX/git repo/sub" && cd "$SANDBOX/git repo/sub" \
        && "$NOTES" --set local > /dev/null 2>&1 && "$NOTES" 2>/dev/null)"
[[ "$out" == "$(cd "$SANDBOX/git repo" && pwd -P)/.sync-me" ]] && met=0 || met=1
check "run from a subdirectory resolves to the git repo root" 0 "$met"

# Linked worktrees share the setting of the main checkout.
wt_out="$(unset SYNC_ME_REPO GIT_DIR GIT_WORK_TREE; rm -f "$SANDBOX/user-config"
    main="$SANDBOX/main repo"; wt="$SANDBOX/linked wt"
    git init -q "$main" && cd "$main" \
        && git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x \
        && git worktree add -q "$wt" -b wt > /dev/null 2>&1 && mkdir "$wt/sub" || exit 1
    main="$(pwd -P)"; cd "$wt/sub" || exit 1; wt="$(cd .. && pwd -P)"
    [[ "$("$NOTES" --set local)" == "saved: $main/.sync-me/config" && ! -e "$wt/.sync-me" ]] && echo set
    [[ "$("$NOTES")" == "$main/.sync-me" ]] && echo local
    echo "notes_root=$SANDBOX/central" > "$main/.sync-me/config"
    [[ "$("$NOTES")" == "$SANDBOX/central/main repo" ]] && echo central
    echo "decide_hook=on" >> "$main/.sync-me/config"
    jq -cn '{type: "assistant", message: {content: [{type: "text", text: "Your calls:"}]}}' > "$SANDBOX/wt.jsonl"
    [[ "$(jq -cn --arg t "$SANDBOX/wt.jsonl" --arg c "$wt/sub" '{transcript_path: $t, cwd: $c}' \
        | env -u AGENTS_INC_WORKER -u SYNC_ME_DECIDE_HOOK bash "${HERE}/../scripts/decide_stop_hook.sh")" == *'"block"'* ]] && echo hook
    mkdir "$wt/.sync-me" && echo "notes_root=local" > "$wt/.sync-me/config"
    [[ "$("$NOTES")" == "$wt/.sync-me" ]] && echo own
    git clone -q --bare "$main" "$SANDBOX/bare.git" 2> /dev/null && cd "$SANDBOX/bare.git" \
        && git worktree add -q "$SANDBOX/bare wt" -b bare-wt > /dev/null 2>&1 && cd "$SANDBOX/bare wt" || exit 1
    [[ "$("$NOTES" --set local)" == "saved: $(pwd -P)/.sync-me/config" ]] && echo bare)"
wt_check() { grep -qx "$2" <<< "$wt_out"; check "$1" 0 "$?"; }
wt_check "--set in a linked worktree saves in the main checkout" set
wt_check "linked worktree uses the local notes of the main checkout" local
wt_check "linked worktree uses the main repo name in a central store" central
wt_check "decide hook reads the main checkout's config from a linked worktree" hook
wt_check "a worktree's own config wins over the main checkout" own
wt_check "worktree of a bare repo keeps its own config" bare
rm -rf "$SANDBOX"
unset SYNC_ME_REPO SYNC_ME_CONFIG

# --- decide Stop hook (synthetic transcripts) ---
HOOK="${HERE}/../scripts/decide_stop_hook.sh"
HSB="$(mktemp -d "${TMPDIR:-/tmp}/sync-me-hook.XXXXXX")" || HSB=""
[ -n "$HSB" ] && [ -d "$HSB" ] || { echo "ERROR: mktemp -d failed; refusing to continue (#575)" >&2; exit 1; }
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
for none in "There are no decisions for you right now." "I do not need any decisions from you." "I don’t need any more answers from you." \
            "Nothing here needs your sign-off." "Nothing is waiting on you." "**Decisions for you:** none" "Your calls: none right now."; do
    says_silent "$none"; check "hook silent on '$none'" 0 "$?"
done
for some in "There are no decisions for you on the name, but I need your ruling on the date." "No decisions for you today. Which do you want?" \
            "Decisions for you: none on the name, one on the date." "Nothing merges until you approve." \
            "The merge is waiting on you. Blockers: none." \
            "There is no plan B, so I need three decisions from you."; do
    says_fires "$some"; check "hook fires on '$some'" 0 "$?"
done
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
    [[ "$cmd" == *decide_stop_hook.sh* && -f "$PLUGIN_ROOT/$path" && "$out" == *'"decision": "block"'* ]] && met=0 || met=1
    check "plugin hooks.json points at the hook script" 0 "$met"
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

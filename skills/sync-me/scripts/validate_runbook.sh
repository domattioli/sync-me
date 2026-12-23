#!/usr/bin/env bash
set -uo pipefail

# Validate a sync-me walk-mode runbook JSON file against schema and secret hygiene rules.

usage() {
    echo "Usage: $(basename "$0") <path-to-runbook.json>" >&2
    exit 2
}

if [[ $# -eq 0 ]]; then
    usage
fi

RUNBOOK="$1"
# A name such as "-e" would reach jq as an option
[[ "$RUNBOOK" == -* ]] && RUNBOOK="./$RUNBOOK"

# Check file exists
if [[ ! -f "$RUNBOOK" ]]; then
    echo "ERROR: File does not exist: $RUNBOOK" >&2
    exit 2
fi

# Check jq available
if ! command -v jq &> /dev/null; then
    echo "ERROR: jq required" >&2
    exit 2
fi

# Check valid JSON: exactly one document (jq alone accepts an empty file or several)
if ! jq -se 'length == 1' "$RUNBOOK" &>/dev/null; then
    echo "ERROR: Not valid JSON: $RUNBOOK" >&2
    exit 2
fi

# ============================================================================
# Schema validation
# ============================================================================

SCHEMA_ERRORS=0

# Check top-level .title exists and is a string
if ! jq -e '.title | type == "string"' "$RUNBOOK" &>/dev/null; then
    echo "SCHEMA: Top-level .title must be a string" >&2
    ((SCHEMA_ERRORS++))
fi

# Check .steps exists and is non-empty array
STEP_COUNT=0
if ! jq -e '.steps | type == "array" and length > 0' "$RUNBOOK" &>/dev/null; then
    echo "SCHEMA: Top-level .steps must exist and be a non-empty array" >&2
    ((SCHEMA_ERRORS++))
else
    STEP_COUNT=$(jq '.steps | length' "$RUNBOOK")
fi

# Check each step and collect all violations
SEEN_IDS=()
for ((i=0; i<STEP_COUNT; i++)); do
    STEP=$(jq ".steps[$i]" "$RUNBOOK")

    # Check .id exists and is an integer
    if ! jq -e '.id | type == "number" and . == floor' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .id must be an integer" >&2
        ((SCHEMA_ERRORS++))
    else
        # floor prints 1 and 1.0 the same way
        ID=$(jq '.id | floor' <<< "$STEP")
        # Check for duplicate IDs
        found_dup=0
        for seen_id in "${SEEN_IDS[@]:-}"; do
          if [[ "$seen_id" == "$ID" ]]; then
            found_dup=1
            break
          fi
        done
        if [[ $found_dup -eq 1 ]]; then
            echo "SCHEMA: Duplicate .id value: $ID" >&2
            ((SCHEMA_ERRORS++))
        fi
        SEEN_IDS+=("$ID")
    fi

    # Check .title exists and is non-empty string
    if ! jq -e '.title | type == "string" and length > 0' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .title must be a non-empty string" >&2
        ((SCHEMA_ERRORS++))
    fi

    # Check .instruction exists and is non-empty string
    if ! jq -e '.instruction | type == "string" and length > 0' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .instruction must be a non-empty string" >&2
        ((SCHEMA_ERRORS++))
    fi

    # Check .success object
    if ! jq -e '.success | type == "object"' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .success must be an object" >&2
        ((SCHEMA_ERRORS++))
    else
        if ! jq -e '.success.label | type == "string" and length > 0' <<< "$STEP" &>/dev/null; then
            echo "SCHEMA: Step $i: .success.label must be a non-empty string" >&2
            ((SCHEMA_ERRORS++))
        fi
        if ! jq -e '.success.assert | type == "string" and length > 0' <<< "$STEP" &>/dev/null; then
            echo "SCHEMA: Step $i: .success.assert must be a non-empty string" >&2
            ((SCHEMA_ERRORS++))
        fi
    fi

    # Check .failures is an array with at least 1 element
    if ! jq -e '.failures | type == "array" and length > 0' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .failures must be an array with at least 1 element" >&2
        ((SCHEMA_ERRORS++))
    else
        # Check each failure
        FAIL_COUNT=$(jq '.failures | length' <<< "$STEP")
        for ((j=0; j<FAIL_COUNT; j++)); do
            FAILURE=$(jq ".failures[$j]" <<< "$STEP")
            if ! jq -e '.label | type == "string" and length > 0' <<< "$FAILURE" &>/dev/null; then
                echo "SCHEMA: Step $i, failure $j: .label must be a non-empty string" >&2
                ((SCHEMA_ERRORS++))
            fi
            if ! jq -e '.diagnosis_hint | type == "string" and length > 0' <<< "$FAILURE" &>/dev/null; then
                echo "SCHEMA: Step $i, failure $j: .diagnosis_hint must be a non-empty string" >&2
                ((SCHEMA_ERRORS++))
            fi
        done
    fi

    # Check optional fields have the right type when present
    if ! jq -e '.order_critical | . == null or type == "boolean"' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .order_critical must be true or false" >&2
        ((SCHEMA_ERRORS++))
    fi
    if ! jq -e '.order_note | . == null or type == "string"' <<< "$STEP" &>/dev/null; then
        echo "SCHEMA: Step $i: .order_note must be a string" >&2
        ((SCHEMA_ERRORS++))
    fi

    # Check order_critical logic
    if jq -e '.order_critical == true' <<< "$STEP" &>/dev/null; then
        if ! jq -e '.order_note | type == "string" and length > 0' <<< "$STEP" &>/dev/null; then
            echo "SCHEMA: Step $i: .order_critical == true requires non-empty .order_note" >&2
            ((SCHEMA_ERRORS++))
        fi
    fi
done

# ============================================================================
# Secret hygiene check
# ============================================================================

SECRET_ERRORS=0

# A scan that did not run must not pass as "no secret found"
scan_failed() {
    echo "ERROR: Secret scan failed: $RUNBOOK" >&2
    exit 2
}

# Concatenate every string in the file, because the agent reads all of it. --stream also
# yields object keys and the values of repeated keys, and works when the schema is broken.
TEXT_BLOB=$(jq -r --stream '.. | strings' "$RUNBOOK" | tr '\n' ' ') || scan_failed

# Secret patterns (case-sensitive where applicable)
declare -a SECRET_PATTERNS=(
    # [^aeiou] below: "disk-", "task-", "desk-" and "kiosk-" have a vowel before "sk-", so
    # resource names do not match. Other letters do, to catch a key glued to a word or "\n".
    # Anthropic API key, then admin key (admin01) or OAuth token (oat01)
    'sk-ant-api[0-9]{2}-[A-Za-z0-9_-]{20,}'
    '(^|[^aeiou])sk-ant-[a-z]+[0-9]{2}-[A-Za-z0-9_-]{20,}'
    # OpenAI-style API key
    '(^|[^aeiou])sk-[A-Za-z0-9]{32,}'
    '(^|[^aeiou])sk-(proj|svcacct|admin)-[A-Za-z0-9_-]{32,}'
    # GitHub PAT (classic, fine-grained)
    'ghp_[A-Za-z0-9]{30,}'
    'github_pat_[A-Za-z0-9_]{30,}'
    # AWS access key id (long-term, temporary)
    '(AKIA|ASIA)[0-9A-Z]{16}'
)

declare -a MATCHED_PATTERNS=()

for pattern in "${SECRET_PATTERNS[@]}"; do
    grep -qE "$pattern" <<< "$TEXT_BLOB"
    case $? in
        0) MATCHED_PATTERNS+=("$pattern") ;;
        1) ;;
        *) scan_failed ;;
    esac
done

if [[ ${#MATCHED_PATTERNS[@]} -gt 0 ]]; then
    for pattern in "${MATCHED_PATTERNS[@]}"; do
        echo "SECRET: pattern $pattern detected in runbook text — the AI must never emit a real secret; tell the human to generate it locally instead (openssl rand, etc.)" >&2
    done
    SECRET_ERRORS=1
fi

# ============================================================================
# Final verdict
# ============================================================================

if [[ $SECRET_ERRORS -gt 0 ]]; then
    echo "BLOCKED (secret detected)"
    exit 3
elif [[ $SCHEMA_ERRORS -gt 0 ]]; then
    echo "INVALID (schema)"
    exit 1
else
    echo "VALID"
    exit 0
fi

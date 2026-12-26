#!/usr/bin/env bash
# Resolve or set where sync-me writes its notes.
#
# Usage:
#   notes_path.sh                 print the notes dir for the current repo
#   notes_path.sh --set local     save notes in <repo>/.sync-me/ (the default choice)
#   notes_path.sh --set <path>    save notes in <path>/<repo>/ (a central store)
#   notes_path.sh --root          print the notes root (where NOTES.md lives)
#   notes_path.sh --hook on|off [--user]
#                                 turn the optional decide Stop hook on or off
#                                 for this repo, or for every repo with --user
#
# Config lookup order (first hit wins):
#   1. <repo>/.sync-me/config
#   2. ${SYNC_ME_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/sync-me/config}
# <repo> is the git root. In a linked git worktree with no .sync-me/config of its
# own, it is the main checkout, so worktrees share one setting and one notes
# folder. SYNC_ME_REPO, when set, is used as it is.
# Config format: one key=value per line.
#   notes_root=local | notes_root=<absolute path>
#   decide_hook=on | decide_hook=off   (missing means off)
# --set writes the per-repo config (1); --hook writes (1), or (2) with --user.
# Each writes only its own line and keeps the others.
#
# Exit codes: 0 ok; 2 usage error, or a notes_root in the config that is neither
# local nor an absolute path; 4 no config yet (ask the user, then --set).
set -euo pipefail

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

REPO_DIR="${SYNC_ME_REPO:-$(main_checkout "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")}"
# Only SYNC_ME_REPO can be relative; "." or ".." would give a bogus <repo> name.
if [[ -n "${SYNC_ME_REPO:-}" && "$REPO_DIR" != /* ]]; then
    REPO_DIR="$(CDPATH='' cd -- "$REPO_DIR" && pwd)"
fi
REPO_NAME="$(basename "$REPO_DIR")"
LOCAL_CFG="$REPO_DIR/.sync-me/config"
USER_CFG="${SYNC_ME_CONFIG:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/sync-me/config}"

read_root() {
    local f
    for f in "$LOCAL_CFG" "$USER_CFG"; do
        if [[ -f "$f" ]]; then
            local v
            # Trailing whitespace goes first: a CRLF file leaves a CR there.
            v="$(LC_ALL=C sed -n 's/[[:space:]]*$//;s/^notes_root=//p' "$f" | head -1)"
            if [[ -n "$v" ]]; then printf '%s\n' "$v"; return 0; fi
        fi
    done
    return 1
}

# set_key <key> <value> <file>: replace one key's line, keep every other line.
# It builds a full copy first, so a failed write cannot lose the other lines.
set_key() {
    local key="$1" val="$2" file="$3"
    mkdir -p "$(dirname "$file")"
    : >> "$file"    # stops here if the file cannot be written
    tmp="$file.tmp.$$"
    trap 'rm -f "$tmp"' EXIT
    cp -p "$file" "$tmp"    # keeps the file mode
    # grep exits 1 when no line is left. -a and LC_ALL=C keep non-UTF-8 lines.
    LC_ALL=C grep -av "^${key}=" "$file" > "$tmp" || [[ $? -eq 1 ]]
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    # Write through a symlink or a mounted file, which mv would replace or refuse.
    if [[ -L "$file" ]] || ! mv -f "$tmp" "$file" 2>/dev/null; then
        trap - EXIT    # if this write fails, the full copy stays beside the config
        cat "$tmp" > "$file"
        rm -f "$tmp"
    fi
}

case "${1:-}" in
    --set)
        [[ $# -eq 2 && -n "$2" ]] || { echo "usage: --set local|<absolute path>" >&2; exit 2; }
        val="$2"
        if [[ "$val" != "local" && "$val" != /* ]]; then
            echo "ERROR: central path must be absolute: $val" >&2; exit 2
        fi
        if [[ "$val" == *$'\n'* || "$val" == *[[:space:]] ]]; then
            echo "ERROR: central path must be one line with no whitespace at the end" >&2; exit 2
        fi
        set_key notes_root "$val" "$LOCAL_CFG"
        echo "saved: $LOCAL_CFG"
        ;;
    --hook)
        [[ ($# -eq 2 || ($# -eq 3 && "${3:-}" == "--user")) && ("${2:-}" == "on" || "${2:-}" == "off") ]] \
            || { echo "usage: --hook on|off [--user]" >&2; exit 2; }
        target="$LOCAL_CFG"
        if [[ $# -eq 3 ]]; then
            # Without HOME this would write in /.config: stop.
            : "${SYNC_ME_CONFIG:-${XDG_CONFIG_HOME:-${HOME:?is not set}}}"
            target="$USER_CFG"
        fi
        set_key decide_hook "$2" "$target"
        echo "saved: $target (decide_hook=$2)"
        ;;
    ""|--root)
        [[ $# -le 1 ]] || { echo "usage: [--root]" >&2; exit 2; }
        if ! root="$(read_root)"; then
            echo "NO_CONFIG: ask the user where to save notes, then run --set" >&2
            exit 4
        fi
        if [[ "$root" == "local" ]]; then
            base="$REPO_DIR/.sync-me"; dir="$base"
        elif [[ "$root" == /* ]]; then
            base="$root"; dir="${root%/}/$REPO_NAME"
        else
            echo "ERROR: notes_root must be local or an absolute path: $root (edit the config or run --set)" >&2
            exit 2
        fi
        if [[ "${1:-}" == "--root" ]]; then echo "$base"; else echo "$dir"; fi
        ;;
    *)
        echo "usage: $(basename "$0") [--root | --set local|<path> | --hook on|off [--user]]" >&2; exit 2 ;;
esac

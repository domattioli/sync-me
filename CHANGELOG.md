# Changelog

## [Unreleased]

## [1.1.0] - 2026-12-26

sync-me 1.1.0 adds decide mode, the fourth mode, and fixes the runbook linter, the notes config and the plugin's Stop hook (skill version 3.3.0).

- Frontmatter description trimmed from 211 to 67 words. Modes, core triggers and legacy aliases kept.
- Decide mode, the fourth mode: pulls the decisions waiting on the user out of the agent's reply, asks the root decision first, then asks each one through `AskUserQuestion` with a recommendation, what each option leads to and costs, and an "Explain this first" option.
- Optional Stop hook `scripts/decide_stop_hook.sh`, wired in the plugin and off by default. It blocks the stop once when a reply leaves decisions in prose without an `AskUserQuestion` call. Turn it on with `notes_path.sh --hook on` or a `decide_hook=on` config line.
- Every question goes through `AskUserQuestion`, never prose (skill version 3.1.0).
- `notes_path.sh --set` now keeps other config lines instead of overwriting the file.
- Mode boundaries stated: unstick is one point, catch-up is the whole thread, decide is a question the user follows but cannot answer.
- Decide benchmark metric and a pre-release baseline; smoke suite grows from 12 to 127 checks.
- Fixed: the decide hook works on jq 1.5 and 1.6. It never fired there before.
- Fixed: the decide hook finds the start of the turn in long transcripts. It no longer takes injected text, compaction summaries or subagent messages for a user prompt. It reads code fences correctly.
- Fixed: the decide hook stays silent on a line that says no decision waits, such as "There are no decisions for you right now."
- Fixed: `validate_runbook.sh` scans the whole runbook for secrets, not only some step fields. It knows newer Anthropic, OpenAI, GitHub and AWS key shapes. If the scan cannot run, it exits 2 and does not report the runbook as valid.
- Stricter: `validate_runbook.sh` now rejects a runbook without a title, a file with several JSON documents, an `id` that is not an integer, and an `order_critical` or `order_note` of the wrong type. An empty file now exits 2, not 1.
- Fixed: `notes_path.sh` reads a config with Windows line endings or trailing whitespace. A failed write keeps the other config lines.
- Stricter: `notes_path.sh` now refuses a `notes_root` in the config that is neither `local` nor an absolute path, such as `notes` or `~/notes`. It also refuses extra arguments after `--root`, and a central path that ends in whitespace or contains a line break.
- Walk mode text matches the limits of `AskUserQuestion`: at most 3 failure options, and a retry is named in the question text, not in the 12-character header.
- Git worktrees share the notes setting, the notes folder and the decide hook setting of the main checkout. A worktree with its own `.sync-me/config` keeps it. With a central store, notes from a worktree now go to the folder of the main checkout, not to a folder with the name of the worktree.
- Fixed: the README commands for the notes location and the decide hook now work from your own repo.

### Roadmap at 1.1.0

- **Now:** decide mode with an optional Stop hook, and one notes setting for all git worktrees of a repo.
- **Next:** record round trips per walk step in live sessions, and measure the decide hook on and off.
- **Later:** an outcome measure for unstick and catch-up, such as recall accuracy in a later session.

### How to cite

> Cite as: DO Mattioli (2026). sync-me. Zenodo. https://doi.org/10.5281/zenodo.23459402

## [1.0.0] - 2026-10-18

First standalone release (skill version 3.0.0; earlier versions shipped as `teach-me`).

- Three modes: unstick (legacy alias explain), catch-up and walk.
- Notes location is asked once per repo and stored in `.sync-me/config`: local `.sync-me/` by default, or a central folder.
- Self-contained writing rules replace external writing skills.
- Walk-mode runbook linter with schema and secret checks; smoke suite with 12 checks; concept-DOI guard test.

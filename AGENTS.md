# AGENTS.md

Instructions for a coding agent working on this repo.

- The skill lives in `skills/sync-me/`. `plugins/sync-me/skills/sync-me` is a symlink to it; do not copy files there.
- Run `bash skills/sync-me/tests/smoke.sh` and `python -m pytest tests -q` before you commit.
- SKILL.md must stay self-contained (no dependency on another skill, no private paths, no em-dashes).
- Never put a real or realistic secret in a fixture. Build fake tokens at runtime, as `skills/sync-me/tests/smoke.sh` does.
- Releases are tag pushes (`.github/workflows/release.yml`). Do not tag or publish without the maintainer.
- The concept DOI is set in `tests/test_release_metadata.py`, `CITATION.cff` and the README. It covers every release, so a new release does not change it.
- Do not create a CLAUDE.md file.

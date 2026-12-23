"""Contracts between the files of this repo that no script test covers.

Release metadata against the changelog, SKILL.md frontmatter, links, the modes each index names, the
documented exit codes, and the smoke suite in each install layout. Expected values are read from the
files, never pinned here. stdlib only; runs under unittest and pytest.
"""
import concurrent.futures
import json
import pathlib
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
SKILL = REPO / "skills" / "sync-me"
PLUGIN = REPO / "plugins" / "sync-me"
SCRIPTS = sorted((SKILL / "scripts").glob("*.sh"))
DOCS = ("README.md", "CONTRIBUTING.md", "AGENTS.md", "llms.txt")
# A release archive leaves these out (export-ignore in .gitattributes).
IS_ARCHIVE = not any((REPO / name).exists() for name in (".github", ".claude-plugin", "AGENTS.md"))


def read(path):
    return (REPO / path).read_text(encoding="utf-8")


def frontmatter(field):
    """Read one SKILL.md frontmatter value. Raise ValueError if YAML could not load it."""
    block = read(SKILL / "SKILL.md").partition("\n---\n")[0]
    value = re.search(rf"(?m)^{field}: *(.*(?:\n +.*)*)", block).group(1)
    for style in (r"'((?:[^']|'')*)'", r'"((?:[^"\\]|\\.)*)"', r"[>|][+-]?\n(.*)"):
        match = re.fullmatch(style + r"(?:\s+#.*)?", value, re.S)
        if match:
            return match.group(1).strip()
    if value[:1] in ("", "'", '"') or re.search(r":(?:\s|$)", value):
        raise ValueError(f"{field}: the value has broken quotes or needs quotes")
    return value.partition(" #")[0].strip()


def mode_names():
    return [m.lower() for m in re.findall(r"(?m)^## (.+?) mode\b", read(SKILL / "SKILL.md"))]


class ReleaseVersionTests(unittest.TestCase):
    def test_citation_matches_the_newest_changelog_release(self):
        headings = re.findall(r"(?m)^## (.+?)\s*$", read("CHANGELOG.md"))
        newest = next(h for h in headings if h != "[Unreleased]")
        match = re.fullmatch(r"\[(\d+\.\d+\.\d+\S*)\] - (\d{4}-\d{2}-\d{2})", newest)
        self.assertIsNotNone(match, f"CHANGELOG.md heading is not '[version] - date': {newest}")
        cited = dict(re.findall(r"(?m)^(version|date-released):\s*[\"']?([^\"'\s]+)", read("CITATION.cff")))
        self.assertEqual(cited, {"version": match.group(1), "date-released": match.group(2)})
        # Zenodo publishes this text with the release, so a version it names must be this one.
        named = set(re.findall(r"This release \(([^)]+)\)", read(".zenodo.json")))
        self.assertLessEqual(named, {match.group(1)}, ".zenodo.json describes another release")


class SkillFileTests(unittest.TestCase):
    def setUp(self):
        self.text = read(SKILL / "SKILL.md")

    def test_frontmatter_is_valid(self):
        self.assertRegex(self.text, r"\A---\n(?:(?:[\w-]+:(?=\s)|[ #]|- ).*\n|\n)+---\n")
        for field in re.findall(r"(?m)^([\w-]+): *['\"]", self.text.partition("\n---\n")[0]):
            frontmatter(field)  # raises on a lost quote
        self.assertEqual(frontmatter("name"), SKILL.name)
        # The Agent Skills specification allows 1024 characters. Claude Code cuts the text at 1536.
        self.assertTrue(0 < len(frontmatter("description")) <= 1024, len(frontmatter("description")))

    def test_version_has_a_history_entry(self):
        history = re.findall(r"(?m)^- \*\*v([\d.]+)\*\*", self.text.partition("\n## Version history")[2])
        self.assertEqual(frontmatter("version"), history[0])

    def test_files_it_names_exist(self):
        names = set(re.findall(r"(?<![\w/.-])(?:scripts|tests|references)/[\w./-]*\w", self.text))
        self.assertTrue(names)
        self.assertEqual([n for n in sorted(names) if not (SKILL / n).exists()], [])

    def test_documented_exit_codes_match_the_scripts(self):
        documented = re.findall(r"(?m)^`(\w+\.sh)` exit codes:(.*)$", self.text)
        self.assertTrue(documented)
        for name, codes in documented:
            with self.subTest(script=name):
                code = re.sub(r"(?m)^\s*#.*$", "", read(SKILL / "scripts" / name))
                used = set(re.findall(r"\bexit (\d+)", code)) | {"0"}
                stated = set(re.findall(r"(?:^|[,;])\s*(\d+) ", codes))
                # Under "set -e" a failed command ends the script with 1, with no "exit 1" to find.
                implied = {"1"} if re.search(r"(?m)^set -\w*e", code) else set()
                self.assertLessEqual(used, stated, "undocumented exit code")
                self.assertLessEqual(stated, used | implied, "documented exit code the script lacks")


class IndexTests(unittest.TestCase):
    def assert_names_every_mode(self, where, text):
        # "decide mode" in passing (the Stop hook sentence) does not introduce the mode.
        missing = [m for m in mode_names() if not re.search(rf"\b{re.escape(m)}\b(?! mode)", text, re.I)]
        self.assertEqual(missing, [], f"{where} does not name every mode in SKILL.md")

    def test_every_mode_is_named_in_every_index(self):
        self.assertTrue(mode_names())
        self.assert_names_every_mode("SKILL.md description", frontmatter("description"))
        self.assert_names_every_mode("llms.txt summary", re.search(r"(?m)^> .*$", read("llms.txt")).group())
        cells = [c.strip(" *`") for row in re.findall(r"(?m)^\|.*$", read("README.md")) for c in row.split("|")]
        self.assertLessEqual(set(mode_names()), {c.lower() for c in cells}, "README.md usage table")

    @unittest.skipIf(IS_ARCHIVE, "a release archive has no marketplace.json")
    def test_marketplace_names_every_mode(self):
        for plugin in json.loads(read(".claude-plugin/marketplace.json"))["plugins"]:
            self.assert_names_every_mode("marketplace.json", plugin["description"])

    @unittest.skipIf(IS_ARCHIVE, "a release archive has no marketplace.json")
    def test_readme_install_command_finds_the_plugin(self):
        market = json.loads(read(".claude-plugin/marketplace.json"))
        plugin, name = re.search(r"claude plugin install .*?([\w-]+)@([\w-]+)", read("README.md")).groups()
        self.assertEqual(name, market["name"])
        source = {p["name"]: p["source"] for p in market["plugins"]}[plugin]
        self.assertTrue((REPO / source / "skills" / "sync-me").samefile(SKILL))

    @unittest.skipIf(IS_ARCHIVE, "a release archive has no AGENTS.md, which llms.txt links to")
    def test_links_and_paths_resolve(self):
        broken = []
        for name in DOCS + ("skills/sync-me/SKILL.md", "skills/sync-me/references/upstream-teach.md"):
            text = read(name)
            prose = re.sub(r"(?ms)^```.*?^```", "", text)
            slugs = {re.sub(r"[^\w\- ]", "", h.lower()).replace(" ", "-")
                     for h in re.findall(r"(?m)^#+ (.+?)\s*$", prose)}
            for link in re.findall(r"\]\(([^)\s]+)\)", prose):
                target, _, anchor = link.partition("#")
                if re.match(r"[a-z]+:", link):
                    continue
                if target and not ((REPO / name).parent / target).exists():
                    broken.append(f"{name}: {link}")
                if not target and anchor not in slugs:
                    broken.append(f"{name}: {link}")
            for path in re.findall(r"skills/sync-me/[\w./-]*\w", text):
                if not (REPO / path).exists():
                    broken.append(f"{name}: {path}")
        self.assertEqual(broken, [])


class ScriptTests(unittest.TestCase):
    def test_scripts_are_executable(self):
        # SKILL.md and README.md run them by path, without "bash" in front.
        self.assertTrue(SCRIPTS)
        self.assertEqual([p.name for p in SCRIPTS if not p.stat().st_mode & stat.S_IXUSR], [])

    @unittest.skipUnless(shutil.which("shellcheck"), "shellcheck is not installed")
    def test_shellcheck(self):
        for args in (SCRIPTS, ["--severity=warning", SKILL / "tests" / "smoke.sh"]):
            run = subprocess.run(["shellcheck", *map(str, args)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


def run_smoke(skill):
    run = subprocess.run(["bash", str(skill / "tests" / "smoke.sh")], capture_output=True, text=True)
    return run.returncode, run.stdout + run.stderr


@unittest.skipUnless(shutil.which("bash") and shutil.which("jq"), "the smoke suite needs bash and jq")
class SmokeLayoutTests(unittest.TestCase):
    """The smoke suite ships with the skill, so it must give a true verdict wherever the skill lands."""

    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix="sync-me layout ")
        cls.addClassCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        skills = {"repo": SKILL, "manual copy": root / "home" / ".claude" / "skills" / "sync-me"}
        shutil.copytree(SKILL, skills["manual copy"])

        for place in ("cache/sync-me/sync-me/1", "synced/id/sync-me"):
            for state in ("good", "broken"):
                plugin = root / state / "plugins" / place
                shutil.copytree(PLUGIN, plugin)  # like Claude Code, copies the symlinked skill as real files
                skills[f"{place}, {state}"] = plugin / "skills" / "sync-me"
        (root / "broken" / "plugins" / "cache/sync-me/sync-me/1" / "hooks" / "hooks.json").unlink()
        (root / "broken" / "plugins" / "synced/id/sync-me" / "hooks" / "hooks.json").write_text("")

        for tree in ("source, lost quote", "source, no plugin"):
            shutil.copytree(SKILL, root / tree / "skills" / "sync-me")
            shutil.copy(REPO / "CITATION.cff", root / tree)
            skills[tree] = root / tree / "skills" / "sync-me"
        plugin = root / "source, lost quote" / "plugins" / "sync-me"
        shutil.copytree(PLUGIN, plugin, symlinks=True)
        wiring = json.loads((plugin / "hooks" / "hooks.json").read_text(encoding="utf-8"))
        entry = wiring["hooks"]["Stop"][0]["hooks"][0]
        entry["command"] = entry["command"].rstrip('"')
        (plugin / "hooks" / "hooks.json").write_text(json.dumps(wiring), encoding="utf-8")

        with concurrent.futures.ThreadPoolExecutor() as pool:
            cls.results = dict(zip(skills, pool.map(run_smoke, skills.values())))

    def assert_smoke(self, layout, code, wiring):
        got, output = self.results[layout]
        self.assertEqual(got, code, output)
        self.assertIn(f"[{wiring}] plugin hooks.json", output)

    def test_repo_passes(self):
        self.assert_smoke("repo", 0, "PASS")

    def test_readme_states_the_real_check_count(self):
        real = len(re.findall(r"(?m)^\[(?:PASS|FAIL|SKIP)\] ", self.results["repo"][1]))
        stated = re.findall(r"\bruns (\d+) (?:\w+ )?checks\b", read("README.md"))
        self.assertEqual({int(n) for n in stated} or {real}, {real}, "README.md states another smoke check count")

    def test_manual_copy_skips_only_the_wiring(self):
        self.assert_smoke("manual copy", 0, "SKIP")

    def test_installed_plugin_checks_its_own_wiring(self):
        for place in ("cache/sync-me/sync-me/1", "synced/id/sync-me"):
            with self.subTest(place=place):
                self.assert_smoke(f"{place}, good", 0, "PASS")
                self.assert_smoke(f"{place}, broken", 1, "FAIL")

    def test_source_tree_fails_on_broken_wiring(self):
        self.assert_smoke("source, lost quote", 1, "FAIL")
        self.assert_smoke("source, no plugin", 1, "FAIL")


if __name__ == "__main__":
    unittest.main()

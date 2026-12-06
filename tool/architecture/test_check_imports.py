import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = Path(__file__).with_name("check_imports.py")


def write(path: Path, text: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def fixture(root: Path):
    write(
        root / "apps/host/lib/src/foo/a.dart",
        "import '../bar/b.dart';\n"
        "// import '../bar/commented.dart';\n",
    )
    write(
        root / "apps/host/lib/src/foo/c.dart",
        "import 'package:jingyu_host/src/bar/b.dart';\n",
    )
    write(
        root / "apps/host/lib/src/foo/no_external.dart",
        "import 'dart:io';\n"
        "import 'package:other/x.dart';\n"
        "import '../security/guard.dart';\n"
        "import './helper.dart';\n"
        "/*\n"
        "import '../bar/not_real.dart';\n"
        "*/\n"
        "const embedded = '''\n"
        "import '../bar/also_not_real.dart';\n"
        "''';\n",
    )
    write(
        root / "apps/host/lib/src/foo/conditional.dart",
        "import 'helper.dart'\n"
        "  if (dart.library.io) '../bar/conditional.dart';\n",
    )
    write(
        root / "apps/host/lib/src/foo/adjacent.dart",
        "import '../b' 'ar/b.dart';\n",
    )
    write(
        root / "apps/host/lib/src/foo/percent.dart",
        "import '..%2fbar%2fb.dart';\n",
    )
    write(
        root / "apps/host/lib/src/bar/conditional.dart",
        "const conditional = true;\n",
    )
    write(
        root / "apps/host/lib/src/foo/helper.dart",
        "const helper = 1;\n",
    )
    write(
        root / "apps/host/lib/src/bar/b.dart",
        "import '../security/guard.dart';\n",
    )
    write(
        root / "apps/host/lib/src/security/guard.dart",
        "const guard = true;\n",
    )
    write(
        root / "apps/host/lib/jingyu_host.dart",
        "import 'src/foo/a.dart';\nimport 'src/bar/b.dart';\n",
    )
    policy = {
        "schemaVersion": 1,
        "hostLibRoot": "apps/host/lib",
        "sharedPaths": [
            "apps/host/lib/src/security",
        ],
    }
    write(root / "policy.json", json.dumps(policy))
    write(root / "baseline.json", json.dumps({"schemaVersion": 1, "edges": []}))


def run(root: Path, *extra):
    return subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "--repo-root",
            str(root),
            "--policy",
            str(root / "policy.json"),
            "--baseline",
            str(root / "baseline.json"),
            *extra,
        ],
        text=True,
        capture_output=True,
        check=False,
    )


def git(root: Path, *args):
    return subprocess.run(
        ["git", "-C", str(root), *args],
        text=True,
        encoding="utf-8",
        capture_output=True,
        check=False,
    )


def commit_baseline(root: Path):
    def require(result):
        if result.returncode != 0:
            raise AssertionError(result.stderr)

    require(git(root, "init", "-q"))
    require(git(root, "add", "."))
    require(
        git(
            root,
            "-c",
            "user.name=Architecture Test",
            "-c",
            "user.email=architecture@test.invalid",
            "commit",
            "-q",
            "-m",
            "baseline",
        )
    )
    head = git(root, "rev-parse", "HEAD")
    require(head)
    return head.stdout.strip()


class CheckImportsTest(unittest.TestCase):
    def test_new_cross_module_edges_fail_but_shared_and_same_module_do_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)

            result = run(root, "--fail-on-new")

            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("5 new cross-module edges", result.stdout)
            self.assertIn("foo/a.dart", result.stdout)
            self.assertIn("foo/c.dart", result.stdout)
            self.assertIn("foo/conditional.dart", result.stdout)
            self.assertIn("foo/adjacent.dart", result.stdout)
            self.assertIn("foo/percent.dart", result.stdout)
            self.assertNotIn("security", result.stdout)
            self.assertNotIn("jingyu_host.dart", result.stdout)
            self.assertNotIn("no_external", result.stdout)
            self.assertNotIn("not_real", result.stdout)

    def test_write_baseline_then_allow_freezes_edges_and_detects_additions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)

            written = run(root, "--write-baseline")
            self.assertEqual(written.returncode, 0, written.stderr)
            self.assertNotIn(b"\r\n", (root / "baseline.json").read_bytes())
            baseline = json.loads((root / "baseline.json").read_text(encoding="utf-8"))
            self.assertEqual(baseline["schemaVersion"], 1)
            self.assertEqual(len(baseline["edges"]), 5)

            clean = run(root, "--fail-on-new")
            self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
            self.assertIn("0 new cross-module edges", clean.stdout)

            write(
                root / "apps/host/lib/src/foo/new_edge.dart",
                "import 'package:jingyu_host/src/bar/b.dart';\n",
            )
            added = run(root, "--fail-on-new")
            self.assertEqual(added.returncode, 1)
            self.assertIn("1 new cross-module edges", added.stdout)
            self.assertIn("new_edge.dart", added.stdout)

    def test_removing_an_edge_passes_and_reports_stale_baseline(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            run(root, "--write-baseline")
            write(root / "apps/host/lib/src/foo/c.dart", "import 'dart:io';\n")

            result = run(root, "--fail-on-new")

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("baseline still records 1 removed edge", result.stdout)

    def test_missing_policy_fails_cleanly(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            (root / "policy.json").unlink()

            result = run(root, "--fail-on-new")

            self.assertEqual(result.returncode, 2)
            self.assertIn("policy", result.stderr.lower())
            self.assertNotIn("Traceback", result.stderr)

    def test_protected_base_baseline_blocks_same_pr_baseline_rewrite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            freezes = run(root, "--write-baseline")
            self.assertEqual(freezes.returncode, 0, freezes.stderr)
            base = commit_baseline(root)
            write(
                root / "apps/host/lib/src/foo/new_edge.dart",
                "import 'package:jingyu_host/src/bar/b.dart';\n",
            )
            rewrite = run(root, "--write-baseline")
            self.assertEqual(rewrite.returncode, 0, rewrite.stderr)

            result = run(
                root,
                "--baseline-git-ref",
                base,
                "--fail-on-new",
            )

            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("1 new cross-module edges", result.stdout)
            self.assertIn("new_edge.dart", result.stdout)

    def test_missing_protected_baseline_requires_explicit_bootstrap(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            (root / "baseline.json").unlink()
            base = commit_baseline(root)
            frozen = run(root, "--write-baseline")
            self.assertEqual(frozen.returncode, 0, frozen.stderr)

            refused = run(root, "--baseline-git-ref", base, "--fail-on-new")
            self.assertEqual(refused.returncode, 2)
            self.assertIn("baseline", refused.stderr.lower())

            bootstrap = run(
                root,
                "--baseline-git-ref",
                base,
                "--allow-missing-baseline-ref",
                "--fail-on-new",
            )
            self.assertEqual(bootstrap.returncode, 0, bootstrap.stdout + bootstrap.stderr)

    def test_escaped_import_uri_fails_closed_instead_of_hiding_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            write(
                root / "apps/host/lib/src/foo/escaped.dart",
                r"import '..\x2fbar\x2fb.dart';" + "\n",
            )

            result = run(root, "--fail-on-new")

            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("escaped", result.stderr.lower())

    def test_invalid_percent_escape_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            write(
                root / "apps/host/lib/src/foo/bad_percent.dart",
                "import '../bar/%ZZ.dart';\n",
            )

            result = run(root, "--fail-on-new")

            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("percent", result.stderr.lower())

    def test_composition_root_outbound_is_allowed_but_reverse_dependency_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture(root)
            frozen = run(root, "--write-baseline")
            self.assertEqual(frozen.returncode, 0, frozen.stderr)
            write(
                root / "apps/host/lib/src/composition/models_modules.dart",
                "import '../models/budget_gate.dart';\n",
            )
            write(
                root / "apps/host/lib/src/models/budget_gate.dart",
                "class BudgetGate {}\n",
            )
            write(
                root / "apps/host/lib/src/composition/host_dependencies.dart",
                "class HostDependencies {}\n",
            )
            allowed = run(root, "--fail-on-new")
            self.assertEqual(allowed.returncode, 0, allowed.stdout + allowed.stderr)
            self.assertIn("0 new cross-module edges", allowed.stdout)

            write(
                root / "apps/host/lib/src/models/bad.dart",
                "import '../composition/host_dependencies.dart';\n",
            )
            rejected = run(root, "--fail-on-new")
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("1 new cross-module edges", rejected.stdout)
            self.assertIn("bad.dart", rejected.stdout)

    def test_repository_baseline_has_no_new_edges(self):
        result = subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--repo-root",
                str(REPO_ROOT),
                "--policy",
                str(REPO_ROOT / "tool/architecture/import_policy.json"),
                "--baseline",
                str(REPO_ROOT / "tool/architecture/import_baseline.json"),
                "--fail-on-new",
            ],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0 new cross-module edges", result.stdout)


if __name__ == "__main__":
    unittest.main()

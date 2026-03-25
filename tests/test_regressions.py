import subprocess
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "uv-add-safe.sh"
README = ROOT / "README.md"


class RegressionChecks(unittest.TestCase):
    def test_script_is_valid_bash(self):
        result = subprocess.run(
            ["bash", "-n", str(SCRIPT)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_help_works(self):
        result = subprocess.run(
            [str(SCRIPT), "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Usage: uv-add-safe.sh", result.stdout)

    def test_artifact_cache_uses_fingerprint(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("def artifact_cache_key(kind, artifact):", text)
        self.assertIn('target = artifact_dir / f"{artifact_cache_key(kind, artifact)}-{filename}"', text)

    def test_restore_includes_venv(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('TMP_REAL_VENV_BACKUP="$TMP_DIR/original-venv"', text)
        self.assertIn('rm -rf "$PROJECT_DIR/.venv"', text)
        self.assertIn('rsync -a "$TMP_REAL_VENV_BACKUP/" "$PROJECT_DIR/.venv/"', text)

    def test_readme_uses_relative_license_link(self):
        text = README.read_text(encoding="utf-8")
        self.assertIn("See [LICENSE](LICENSE).", text)
        self.assertNotIn("/Users/pavelveter/", text)


if __name__ == "__main__":
    unittest.main()

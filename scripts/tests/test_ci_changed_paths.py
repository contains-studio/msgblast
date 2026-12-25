import subprocess
import sys
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
CLASSIFIER = ROOT / "scripts/ci_changed_paths.py"


def classify(*paths):
    result = subprocess.run(
        [sys.executable, str(CLASSIFIER)], input="\n".join(paths), text=True,
        capture_output=True, check=True)
    return result.stdout


class ChangedPathsTests(unittest.TestCase):
    def test_documentation_only_paths_skip_macos_jobs(self):
        self.assertEqual(
            classify("docs/testing.md", "README.md"),
            "code=false\nmobile=false\n")

    def test_release_notes_run_native(self):
        self.assertEqual(classify("release-notes/0.1.0.md"), "code=true\nmobile=false\n")

    def test_unknown_path_runs_native(self):
        self.assertEqual(classify("scripts/release.py"), "code=true\nmobile=false\n")

    def test_empty_path_list_runs_native(self):
        self.assertEqual(classify(), "code=true\nmobile=false\n")

    def test_mobile_sources_and_dependencies_run_mobile(self):
        for path in (
            "msgblastMobile/Views/InboxView.swift",
            "msgblastMobileTests/ReducerTests.swift",
            "msgblast/RemoteProtocol/Framing.swift",
            "msgblast/Core/Wants.swift",
            "msgblast/Windows/StartWantListSheet.swift",
            "msgblast/AppIcon.icon/icon.json",
            "msgblast.xcodeproj/project.pbxproj",
            "scripts/generate_project.py",
            "Package.swift",
            "Package.resolved",
            ".github/workflows/validate.yml",
            "scripts/ci_changed_paths.py",
        ):
            with self.subTest(path=path):
                self.assertEqual(classify(path), "code=true\nmobile=true\n")

    def test_markdown_inside_app_sources_is_not_documentation(self):
        self.assertEqual(classify("msgblast/Resources/Onboarding.md"), "code=true\nmobile=false\n")
        self.assertEqual(classify("msgblastMobile/Assets.xcassets/README.md"), "code=true\nmobile=true\n")


if __name__ == "__main__":
    unittest.main()

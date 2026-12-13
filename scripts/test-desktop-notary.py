import importlib.util
import os
import plistlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

path = Path(__file__).with_name("desktop-notary.py")
spec = importlib.util.spec_from_file_location("desktop_notary", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class NotaryStateTests(unittest.TestCase):
    def test_signing_requirement_is_inline(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mod, "run") as run:
            app = Path(tmp)
            (app / "Contents").mkdir()
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "1.2.3"}))
            mod.verify_app(app, "1.2.3", "TEAM123")
            args = run.call_args.args[0]
            requirement = args[args.index("-R") + 1]
            self.assertTrue(requirement.startswith("=anchor apple generic"))
            self.assertIn('certificate leaf[subject.OU] = "TEAM123"', requirement)

    def test_only_exact_signed_candidate_can_resume(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/app"}):
            root = Path(tmp)
            archive, cask = root / "candidate.zip", root / "cask.rb"
            archive.write_bytes(b"original signed app")
            cask.write_text("cask")
            source = "a" * 40
            mod.record(root, "v1.2.3", source, archive, cask, "00000000-0000-0000-0000-000000000000")
            mod.validate_state(root, "v1.2.3", source)
            with self.assertRaisesRegex(SystemExit, "provenance"):
                mod.validate_state(root, "v1.2.4", source)
            with self.assertRaisesRegex(SystemExit, "provenance"):
                mod.validate_state(root, "v1.2.3", "b" * 40)
            archive.write_bytes(b"different app")
            with self.assertRaisesRegex(SystemExit, "checksum"):
                mod.validate_state(root, "v1.2.3", source)


if __name__ == "__main__":
    unittest.main()

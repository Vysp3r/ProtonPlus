import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile


class PackageTest(unittest.TestCase):
    def test_failed_packaging_preserves_the_previous_zip(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            plugin = root / "decky"
            (plugin / "dist").mkdir(parents=True)
            (plugin / "py_modules").mkdir()
            shutil.copyfile(Path(__file__).resolve().parents[1] / "package.py", plugin / "package.py")
            files = {
                "plugin.json": '{"name": "ProtonPlus"}',
                "package.json": '{"version": "1.0"}',
                "main.py": "",
                "py_modules/protonplus_updater.py": "",
                "dist/index.js": "",
                "README.md": "",
            }
            for name, contents in files.items():
                (plugin / name).write_text(contents)
            license_file = root / "LICENSE.md"
            license_file.write_text("fixture license")
            command = (sys.executable, str(plugin / "package.py"))

            subprocess.run(command, check=True, capture_output=True)
            archive = plugin / "dist" / "ProtonPlus-Decky-v1.0.zip"
            with ZipFile(archive) as zipped:
                self.assertEqual(zipped.read("ProtonPlus/LICENSE"), b"fixture license")
            previous = archive.read_bytes()

            license_file.unlink()
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual(archive.read_bytes(), previous)
            self.assertEqual({path.name for path in archive.parent.iterdir()}, {archive.name, "index.js"})

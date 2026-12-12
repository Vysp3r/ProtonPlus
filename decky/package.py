"""Assemble the files Decky Loader expects in a plugin ZIP."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parent
plugin = json.loads((ROOT / "plugin.json").read_text())
package = json.loads((ROOT / "package.json").read_text())
output = ROOT / "dist" / f"ProtonPlus-Decky-v{package['version']}.zip"
with TemporaryDirectory(dir=output.parent) as directory:
    staged = Path(directory) / output.name
    with ZipFile(staged, mode="w", compression=ZIP_DEFLATED) as archive:
        for name in ("plugin.json", "package.json", "main.py", "py_modules/protonplus_updater.py", "dist/index.js", "README.md"):
            archive.write(ROOT / name, f"{plugin['name']}/{name}")
        archive.write(ROOT.parent / "LICENSE.md", f"{plugin['name']}/LICENSE")
    staged.replace(output)
print(output)

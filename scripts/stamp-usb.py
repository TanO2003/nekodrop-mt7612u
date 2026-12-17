"""Stamp the build checkout, leaving the upstream three-part source version intact in git."""
import re
import sys
from pathlib import Path

version = sys.argv[1]
if not re.fullmatch(r"\d+\.\d+\.\d+\.\d+", version):
    raise ValueError(version)
base = version.rsplit(".", 1)[0]
for name, prefix in [
    ("installer/nekodrop.iss", '#define AppVersion "'),
    ("rust/crates/nekodrop-core/src/platform_hooks.rs", 'pub const APP_VERSION: &str = "'),
    ("rust/crates/nekodrop-cli/src/lib.rs", 'if nekodrop_core::APP_VERSION != "'),
]:
    path = Path(name)
    data = path.read_bytes()
    old = (prefix + base + '"').encode()
    if data.count(old) != 1:
        raise RuntimeError(f"Check the version in {name}")
    path.write_bytes(data.replace(old, (prefix + version + '"').encode()))

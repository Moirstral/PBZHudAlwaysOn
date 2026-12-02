#!/usr/bin/env python3
"""Install PBZHudAlwaysOn into the UE4SS Mods folder.

Dry run by default. Pass --apply to write files; --sync is required when the
target directory already exists. Only runtime files are copied; the player
config is created once and never overwritten, and no other mod is touched.
"""

import argparse
import hashlib
import shutil
from pathlib import Path

SOURCE = Path(__file__).resolve().parent
DEFAULT_MODS = Path(
    "E:/SteamLibrary/steamapps/common/PBZ/platform/steam/ue4ss/Mods"
)
MOD_NAME = "PBZHudAlwaysOn"
RUNTIME = [Path("enabled.txt")] + [
    path.relative_to(SOURCE) for path in sorted((SOURCE / "Scripts").glob("*.lua"))
]
# Players edit this one; --sync must never reset it.
CONFIG = Path("Scripts/Settings.ini")
# Earlier builds used this name; migrate it instead of leaving a dead file behind.
LEGACY_CONFIG = Path("Scripts/PBZHudAlwaysOn.ini")


def digest(path: Path) -> str:
    return hashlib.md5(path.read_bytes()).hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mods-dir", type=Path, default=DEFAULT_MODS)
    parser.add_argument("--apply", action="store_true", help="write files")
    parser.add_argument("--sync", action="store_true", help="allow overwriting an existing install")
    args = parser.parse_args()

    target = args.mods_dir / MOD_NAME
    if target.exists() and not args.sync:
        parser.error(f"{target} already exists; pass --sync to update it")

    print(f"{'INSTALL' if args.apply else 'DRY RUN'} -> {target}")
    legacy = target / LEGACY_CONFIG
    if legacy.is_file() and not (target / CONFIG).is_file():
        print(f"  move    {LEGACY_CONFIG.as_posix()} -> {CONFIG.as_posix()} (keeps player settings)")
        if args.apply:
            legacy.replace(target / CONFIG)
    files = RUNTIME + [CONFIG]
    for relative in files:
        source = SOURCE / relative
        destination = target / relative
        if not source.is_file():
            parser.error(f"missing runtime file: {source}")
        if relative == CONFIG and destination.is_file():
            print(f"  keep    {relative.as_posix()} (player config)")
            continue
        same = destination.is_file() and digest(source) == digest(destination)
        if same:
            print(f"  keep    {relative.as_posix()}")
            continue
        print(f"  copy    {relative.as_posix()}")
        if args.apply:
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, destination)

    if not args.apply:
        print(f"{len(files)} files would be installed; nothing was written")


if __name__ == "__main__":
    main()

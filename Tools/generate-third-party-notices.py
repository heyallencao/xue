"""Collect notices from the locked SwiftPM checkouts and the Rust notice file.

Run with python3 -I and pass the checkout directory, Package.resolved and output.
The output is bundled in the app; --check verifies it after dependency updates.
"""

import argparse
import json
import subprocess
from pathlib import Path


def notices(checkouts: Path, resolved: Path) -> str:
    pins = json.loads(resolved.read_text(encoding="utf-8"))["pins"]
    directories = {item.name.lower(): item for item in checkouts.iterdir() if item.is_dir()}
    parts = [
        "xue — Third-party notices\n",
        "Generated from Package.resolved and the maintained Rust notice source. Some SwiftPM packages are platform-specific "
        "and are not linked into the iOS app. Their notices are included for completeness.\n",
    ]
    for pin in sorted(pins, key=lambda item: item["identity"]):
        identity = pin["identity"].lower()
        directory = directories.get(identity)
        if directory is None:
            raise ValueError(f"Missing checkout: {identity}")
        revision = subprocess.check_output(
            ["git", "-C", str(directory), "rev-parse", "HEAD"], text=True
        ).strip()
        if revision != pin["state"]["revision"]:
            raise ValueError(f"Checkout {identity} does not match Package.resolved.")
        parts.append(f"\n{'=' * 72}\n{pin['identity']}\n{pin['location']}\n"
                     f"Revision: {revision}\n")
        files = sorted(
            item for item in directory.iterdir()
            if item.is_file() and not item.is_symlink()
            and item.name.upper().startswith(("LICENSE", "COPYING", "NOTICE"))
        )
        if not files:
            readme = directory / "README.md"
            declarations = [line for line in readme.read_text(encoding="utf-8").splitlines()
                            if "license" in line.lower()]
            if not declarations:
                raise ValueError(f"No license declaration: {identity}")
            parts.append("Upstream has no standalone license file at this revision. "
                         "Its README contains the following license declaration:\n"
                         + "\n".join(declarations) + "\n")
        for item in files:
            parts.append(f"\n--- {item.name} ---\n{item.read_text(encoding='utf-8')}\n")
    parts.append(Path(__file__).with_name("rust-third-party-notices.txt").read_text(encoding="utf-8"))
    return "\n".join(parts)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkouts", type=Path)
    parser.add_argument("resolved", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--check", action="store_true")
    arguments = parser.parse_args()
    try:
        content = notices(arguments.checkouts, arguments.resolved)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")
    if arguments.check:
        if arguments.output.read_text(encoding="utf-8") != content:
            raise SystemExit("Third-party notices do not match the SwiftPM and Rust notice sources.")
        print("Third-party notices match the SwiftPM and Rust notice sources.")
    else:
        if arguments.output.exists():
            raise SystemExit("Output already exists; review it before regenerating.")
        arguments.output.write_text(content, encoding="utf-8")
        print("Generated SwiftPM and Rust third-party notices.")


if __name__ == "__main__":
    main()

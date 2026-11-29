# SPDX-FileCopyrightText: 2026 Claire Tam <claire2026t@posteo.net>
#
# SPDX-License-Identifier: GPL-3.0-only

import argparse
import re
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser(description="Set a manual version in nvfetcher.toml")
    parser.add_argument("pin", choices=("crossover-source", "wine-mono-crossover"))
    parser.add_argument("version")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", args.version):
        parser.error(f"Invalid version: {args.version}")

    config = Path("nvfetcher.toml")
    pattern = rf'(^\[{re.escape(args.pin)}\]\n(?:(?!\[).*\n)*?src\.manual = )"[^"]*"'
    text, count = re.subn(pattern, rf'\g<1>"{args.version}"', config.read_text(), flags=re.M)
    if count != 1:
        parser.error(f"Expected one manual version for {args.pin}")
    config.write_text(text)


if __name__ == "__main__":
    main()

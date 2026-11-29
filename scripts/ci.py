#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Claire Tam <claire2026t@posteo.net>
#
# SPDX-License-Identifier: GPL-3.0-only

"""Choose the Wine Nix targets to build and smoke-test in CI.

| Event                         | Flavours             | Does      | Releases   |
|-------------------------------|----------------------|-----------|------------|
| push to main with a change    | changed              | full build| yes        |
| any other push, pull request  | changed, else latest | configure | no         |
| /build comment on a PR        | changed, else latest | full build| no         |
| manual dispatch               | CI_FLAVOUR           | full build| CI_RELEASE |

A flavour counts as changed when its Wine or Mono pin or another build input
differs from CI_BASE.

Every full build ends with a WineTest smoke run (CI_WINETESTS, both arches). A
test failing inside it is expected and only logged; Wine not producing a report
at all fails that flavour.

Inputs (environment, so it runs the same locally and on GitHub):
  CI_EVENT    push | pull_request | issue_comment | workflow_dispatch
  CI_REF      git ref being built; refs/heads/main allows auto-release
  CI_BASE     commit to diff pins against; empty or all-zero means "no bump"
  CI_FLAVOUR  workflow_dispatch only
  CI_RELEASE  workflow_dispatch only, "true" to release
  CI_WINETESTS  WineTest smoke tests, space separated; "" skips them
  CI_DRY_RUN  "1" prints the plan and stops

Outputs in output/: <tag>.zip and <tag>-winetest{32,64}.report per full build,
releases.txt with the tags to release, and `built` / `to_release` in $GITHUB_OUTPUT when set.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

PINS = Path("_sources/generated.json")
OUT = Path("output")
MAIN = "refs/heads/main"

PINS_BY_FLAVOUR = {
    "latest": ("wine-latest", "wine-mono-latest"),
    "crossover": ("crossover-source", "wine-mono-crossover"),
}
PACKAGES = {"latest": "wine", "crossover": "wine-crossover"}
DEFAULT_FLAVOUR = "latest"
DEFAULT_WINETESTS = "version mscoree"


@dataclass(frozen=True)
class Plan:
    flavours: tuple[str, ...]
    build: bool
    release: bool


# --- pure core ---------------------------------------------------------------


def bumped(old: dict, new: dict) -> tuple[str, ...]:
    def inputs(pin: dict) -> tuple:
        return pin.get("version"), pin.get("src")

    return tuple(
        flavour
        for flavour, pins in PINS_BY_FLAVOUR.items()
        if any(inputs(old.get(pin, {})) != inputs(new.get(pin, {})) for pin in pins)
    )


def touched(paths: list[str]) -> tuple[str, ...]:
    if any(path in {"flake.nix", "flake.lock"} or path.startswith(("nix/", "nix-dylibbundler/")) for path in paths):
        return tuple(PACKAGES)
    if any(path.startswith("patches/wine-latest/") for path in paths):
        return ("latest",)
    return ()


def merge(*groups: tuple[str, ...]) -> tuple[str, ...]:
    return tuple(dict.fromkeys(flavour for group in groups for flavour in group))


def decide(event: str, ref: str, bumps: tuple[str, ...], flavour: str, release: bool) -> Plan:
    fallback = bumps or (DEFAULT_FLAVOUR,)
    match event:
        case "push" if ref == MAIN and bumps:
            return Plan(bumps, build=True, release=True)
        case "push" | "pull_request":
            return Plan(fallback, build=False, release=False)
        case "issue_comment":
            return Plan(fallback, build=True, release=False)
        case "workflow_dispatch":
            return Plan((flavour,), build=True, release=release)
        case _:
            raise SystemExit(f"Unknown CI_EVENT: {event!r}")


# --- effects -----------------------------------------------------------------


def run(*cmd: str | Path) -> None:
    print("+", *cmd, flush=True)
    subprocess.run(cmd, check=True)


def git(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", *args], check=False, capture_output=True, text=True)


def pins_at(base: str, current: dict) -> dict:
    if not base.strip("0"):
        return current  # no base (manual run, new branch): nothing counts as bumped
    if git("cat-file", "-e", f"{base}^{{commit}}").returncode != 0:
        raise SystemExit(f"Base commit {base} is not in this checkout (fetch more history)")
    shown = git("show", f"{base}:{PINS}")
    return json.loads(shown.stdout) if shown.returncode == 0 else {}


def changed_paths(base: str) -> list[str]:
    if not base.strip("0"):
        return []
    diff = git("diff", "--name-only", base, "HEAD")
    if diff.returncode != 0:
        raise SystemExit(f"git diff {base} failed: {diff.stderr.strip()}")
    return diff.stdout.split()


def configure(flavour: str) -> None:
    run("nix", "build", "--no-link", "-L", f".#{PACKAGES[flavour]}.configure")


def build(flavour: str) -> str:
    package = PACKAGES[flavour]
    tag = subprocess.check_output(["nix", "eval", "--raw", f".#{package}.releaseTag"], text=True).strip()
    archive = build_path(f"{package}-archive")
    OUT.mkdir(exist_ok=True)
    shutil.copyfile(archive, OUT / f"{tag}.zip")
    smoke_test(archive, tag)
    return tag


def build_path(attribute: str) -> Path:
    cmd = ["nix", "build", "--no-link", "--print-out-paths", "-L", f".#{attribute}"]
    print("+", *cmd, flush=True)
    return Path(subprocess.check_output(cmd, text=True).strip())


def winetest(wine: Path, arch: str, args: list[str], env: dict[str, str] | None = None) -> int:
    executable = "winetest.exe" if arch == "32" else "winetest64.exe"
    url = f"https://gitlab.winehq.org/wine/wine/-/jobs/artifacts/master/raw/{executable}?job=build-daily-winetest"
    with tempfile.TemporaryDirectory(prefix="winetest-") as temp:
        download = Path(temp) / executable
        run("curl", "-fsSL", "--retry", "3", "-o", download, url)
        cmd = [wine, download, *args]
        print("+", *cmd, flush=True)
        return subprocess.run(cmd, env=env, check=False).returncode


def smoke_test(archive: Path, tag: str) -> None:
    """Run a few WineTest tests against the fresh build, in a throwaway prefix."""
    tests = os.environ.get("CI_WINETESTS", DEFAULT_WINETESTS).split()
    if not tests:
        return
    with tempfile.TemporaryDirectory(prefix="wine-prefix-") as temp:
        run("unzip", "-q", archive, "-d", temp)
        bin_dir = Path(temp) / tag / "usr/local/bin"
        env = {**os.environ, "WINEPREFIX": str(Path(temp) / "prefix")}
        try:
            for arch in ("32", "64"):
                report = (OUT / f"{tag}-winetest{arch}.report").absolute()
                report.unlink(missing_ok=True)
                args = ["-c", "-t", "ci", "-o", str(report), *tests]
                status = winetest(bin_dir / "wine", arch, args, env)
                # Test failures are allowed. Wine must produce a fresh report.
                if not report.is_file():
                    raise subprocess.CalledProcessError(status or 1, f"winetest{arch}", f"Missing report: {report}")
                summary = [line for line in report.read_text(errors="replace").splitlines() if "tests executed" in line]
                print(f"[ci] winetest{arch}:", *summary, sep="\n  ", flush=True)
        finally:
            subprocess.run([bin_dir / "wineserver", "-k"], env=env, check=False)


def attempt[T](step: Callable[[str], T], flavour: str) -> T | Literal[False]:
    """Run one flavour; a failure is reported but doesn't stop the others."""
    try:
        return step(flavour)
    except subprocess.CalledProcessError as err:
        print(f"[ci] {flavour} failed: {err}", flush=True)
        return False


def report(plan: Plan, tags: list[str]) -> None:
    to_release = plan.release and bool(tags)
    OUT.mkdir(exist_ok=True)
    (OUT / "releases.txt").write_text("".join(f"{tag}\n" for tag in tags) if to_release else "")

    if github_output := os.environ.get("GITHUB_OUTPUT"):
        with open(github_output, "a") as fh:
            fh.write(f"built={str(plan.build).lower()}\n")
            fh.write(f"to_release={str(to_release).lower()}\n")


def main() -> None:
    env = os.environ.get
    event = env("CI_EVENT", "push")

    base = env("CI_BASE", "")
    current = json.loads(PINS.read_text())
    bumps = merge(bumped(pins_at(base, current), current), touched(changed_paths(base)))
    plan = decide(
        event,
        ref=env("CI_REF", ""),
        bumps=bumps,
        flavour=env("CI_FLAVOUR", DEFAULT_FLAVOUR),
        release=env("CI_RELEASE") == "true",
    )
    print(f"[ci] {event}: changed={list(bumps)} -> {plan}", flush=True)
    if env("CI_DRY_RUN") == "1":
        return

    step = build if plan.build else configure
    results = {flavour: attempt(step, flavour) for flavour in plan.flavours}

    # Release whatever succeeded, then fail the job if anything didn't
    report(plan, [tag for tag in results.values() if isinstance(tag, str)])
    if failed := [flavour for flavour, result in results.items() if result is False]:
        raise SystemExit(f"[ci] failed: {failed}")


if __name__ == "__main__":
    if sys.argv[1:2] == ["winetest"]:
        if len(sys.argv) < 4 or sys.argv[3] not in {"32", "64"}:
            raise SystemExit("Usage: python3 scripts/ci.py winetest <path-to-wine> <32|64> [WineTest arguments]")
        raise SystemExit(winetest(Path(sys.argv[2]).absolute(), sys.argv[3], sys.argv[4:]))
    main()

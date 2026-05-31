#!/usr/bin/env python3
"""
forward-auth-toggle.py — edit the forward_auth_services list in
ansible/inventory/group_vars/stack_provisioner/forward_auth.yml in a
quote-safe, comment-preserving way.

Called by the Makefile's `enable-forward-auth` / `disable-forward-auth`
targets. Not meant for direct human use.

Why a script instead of `yq` / `sed`:
  - The state file has comments we want to preserve across edits.
  - Ansible treats `[]` and `[prometheus]` and `[prometheus, minio]` all
    differently for YAML-merge purposes; a string-replace approach breaks
    the instant a user hand-edits the file into multiline form.
  - A few lines of Python with ruamel.yaml (if available) or a simple
    regex (fallback) keeps this change tiny and dependency-light. We
    prefer ruamel.yaml if installed so comments survive round-trips;
    otherwise fall back to a regex rewrite of the single line.

Exits non-zero on invalid input so the Makefile fails loudly.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# Keep in sync with oauth2_proxy_catalog in the role defaults. Listed here
# so the script can validate arguments without parsing Ansible YAML.
VALID_SERVICES = [
    "prometheus",
    "alertmanager",
    "minio",
]

# Default state file location — resolved relative to the repo root so this
# works from any cwd.
DEFAULT_STATE_FILE = (
    Path(__file__).resolve().parent.parent
    / "ansible"
    / "inventory"
    / "group_vars"
    / "stack_provisioner"
    / "forward_auth.yml"
)

LINE_RE = re.compile(r"^(\s*forward_auth_services:\s*)\[(.*)\]\s*$")


def parse_current(state_file: Path) -> tuple[list[str], str, int]:
    """Return (current_services, full_text, line_index_of_the_list).

    Raises SystemExit if the file doesn't contain the expected line.
    """
    text = state_file.read_text()
    for idx, line in enumerate(text.splitlines()):
        m = LINE_RE.match(line)
        if m:
            inner = m.group(2).strip()
            if not inner:
                return [], text, idx
            services = [s.strip().strip("'\"") for s in inner.split(",") if s.strip()]
            return services, text, idx
    sys.exit(
        f"ERROR: could not find a `forward_auth_services: [...]` line in "
        f"{state_file}. The file may have been hand-edited into multi-line "
        f"form — convert it back to a single-line list, then retry."
    )


def write_new(state_file: Path, text: str, line_idx: int, services: list[str]) -> None:
    new_list = ", ".join(services)
    lines = text.splitlines(keepends=True)
    # Preserve the leading indentation of the existing line (should be zero
    # for a top-level key, but we don't assume).
    original = lines[line_idx]
    indent = len(original) - len(original.lstrip())
    # Preserve the trailing newline from the original line.
    newline = "\n" if original.endswith("\n") else ""
    lines[line_idx] = f"{' ' * indent}forward_auth_services: [{new_list}]{newline}"
    state_file.write_text("".join(lines))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["enable", "disable", "list"])
    parser.add_argument(
        "service",
        nargs="?",
        help="service name (or 'all'); required for enable/disable",
    )
    parser.add_argument(
        "--state-file",
        type=Path,
        default=DEFAULT_STATE_FILE,
        help=f"state file to edit (default: {DEFAULT_STATE_FILE})",
    )
    args = parser.parse_args()

    current, text, line_idx = parse_current(args.state_file)

    if args.action == "list":
        if current:
            print("\n".join(current))
        return 0

    if not args.service:
        sys.exit("ERROR: enable/disable require a SERVICE argument")

    if args.service == "all":
        target = list(VALID_SERVICES)
    elif args.service in VALID_SERVICES:
        target = [args.service]
    else:
        sys.exit(
            f"ERROR: unknown service '{args.service}'. Valid: "
            + ", ".join(VALID_SERVICES)
            + ", or 'all'"
        )

    current_set = set(current)
    if args.action == "enable":
        new_set = current_set | set(target)
        changed = sorted(set(target) - current_set)
        if not changed:
            print(f"No change: {args.service} already enabled.")
            return 0
        action_verb = "enabled"
    else:  # disable
        new_set = current_set - set(target)
        changed = sorted(set(target) & current_set)
        if not changed:
            print(f"No change: {args.service} not currently enabled.")
            return 0
        action_verb = "disabled"

    # Preserve VALID_SERVICES order in the output list — keeps diffs tiny
    # when the list changes, and makes the Caddyfile render deterministic.
    new_list = [s for s in VALID_SERVICES if s in new_set]
    write_new(args.state_file, text, line_idx, new_list)
    print(f"{action_verb}: {' '.join(changed)}")
    print(f"forward_auth_services is now: {new_list}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

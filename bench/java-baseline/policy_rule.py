#!/usr/bin/env python3
"""Insert the same combination escalation rule into an Aura policy S-expr.

Usage: policy_rule.py <in.sexpr> <out.sexpr>
Prints the new version number.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

RULE = '''    (rule group-pressure
      (when (and (contains-any ("围堵" "拉横幅")) (not (contains "只是咨询"))))
      (then (escalate "urgent") (tag "group") (priority 90)))
'''


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: policy_rule.py <in.sexpr> <out.sexpr>", file=sys.stderr)
        return 2
    text = Path(sys.argv[1]).read_text(encoding="utf-8")
    m = re.search(r"\(version\s+(\d+)\)", text)
    if not m:
        print("no version clause", file=sys.stderr)
        return 1
    old = int(m.group(1))
    new = old + 1
    text = text[:m.start()] + f"(version {new})" + text[m.end():]
    pos = text.rfind("  )\n)")
    if pos < 0:
        print("unexpected policy layout (missing final clause close)", file=sys.stderr)
        return 1
    text = text[:pos] + RULE + text[pos:]
    Path(sys.argv[2]).write_text(text, encoding="utf-8")
    print(new)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

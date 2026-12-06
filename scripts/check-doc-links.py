#!/usr/bin/env python3
"""Usage: check-doc-links.py FILE.md [FILE.md ...]
Every repository path (docs/, scripts/, scenarios/, evidence/, k8s/, ledger/) named in the files must exist.
Exit 0 = all exist, 1 = something is missing, 2 = usage."""
import os
import re
import sys

PAT = re.compile(r'(?<![A-Za-z0-9_./-])((?:docs|scripts|scenarios|evidence|k8s|ledger)/[A-Za-z0-9._/-]*[A-Za-z0-9_/])')


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    missing, total = [], 0
    for f in sys.argv[1:]:
        for n, line in enumerate(open(f, encoding="utf-8"), 1):
            for m in PAT.finditer(line):
                total += 1
                if not os.path.exists(m.group(1)):
                    missing.append((f, n, m.group(1)))
    for f, n, p in missing:
        print(f"MISSING {p}  (named in {f}:{n})")
    print(f"paths checked: {total}, missing: {len(missing)}")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())

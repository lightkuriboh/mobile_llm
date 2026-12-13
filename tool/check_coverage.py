#!/usr/bin/env python3
"""Check handwritten Dart line coverage from Flutter's LCOV report."""

import argparse
from collections import defaultdict
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", nargs="?", type=Path, default=Path("coverage/lcov.info"))
    parser.add_argument("--minimum", type=float, default=90)
    args = parser.parse_args()

    if not args.report.is_file():
        parser.exit(1, f"Coverage report not found: {args.report}\n")

    root = Path(__file__).resolve().parent.parent
    sources = {
        path.relative_to(root)
        for path in (root / "lib").rglob("*.dart")
        if not (path.parent.name == "l10n" and path.name.startswith("app_localizations"))
    }
    counts = defaultdict(dict)
    current = None
    for line in args.report.read_text(encoding="utf-8").splitlines():
        if line.startswith("SF:"):
            path = (root / line[3:]).resolve()
            current = path.relative_to(root) if path.is_relative_to(root) else None
        elif line == "end_of_record":
            current = None
        elif line.startswith("DA:") and current in sources:
            number, hits, *_ = line[3:].split(",")
            counts[current][number] = counts[current].get(number, 0) + int(hits)

    missing = sources - counts.keys()
    if missing:
        parser.exit(1, "Missing coverage for: " + ", ".join(map(str, sorted(missing))) + "\n")

    covered = total = 0
    for path, lines in sorted(counts.items()):
        hits = sum(value > 0 for value in lines.values())
        print(f"{hits:4}/{len(lines):<4} {100 * hits / len(lines):6.2f}%  {path}")
        covered += hits
        total += len(lines)
    if not total:
        parser.exit(1, "No handwritten Dart lines found in the report.\n")
    percent = 100 * covered / total
    print(f"Total {covered}/{total} ({percent:.2f}%), required {args.minimum:g}%")
    return int(percent < args.minimum)


if __name__ == "__main__":
    raise SystemExit(main())

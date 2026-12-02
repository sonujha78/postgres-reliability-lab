#!/usr/bin/env python3
"""Compare the ledger ack file with the table.

Lost acknowledged write = seq in the ack file but not in the table (the real RPO).
Write gap = time between consecutive acknowledgements (the real write outage).
Exit code: 0 = nothing lost, 1 = acknowledged writes are missing, 2 = could not compare.
"""
import argparse
import collections
import datetime as dt
import json
import sys

import psycopg


def iso(t):
    return t.isoformat(timespec="microseconds").replace("+00:00", "Z")


def load_acks(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                seq, ts = line.split(",", 1)
                rows.append((int(seq), dt.datetime.fromisoformat(ts)))
    return rows


def load_err_stages(path):
    c = collections.Counter()
    if not path:
        return c
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.strip().split(",", 3)
                if len(parts) >= 3:
                    c[parts[2]] += 1
    except FileNotFoundError:
        pass
    return c


def ranges(nums, limit=20):
    out, start, prev = [], None, None
    for n in nums:
        if start is None:
            start = prev = n
        elif n == prev + 1:
            prev = n
        else:
            out.append([start, prev])
            start = prev = n
    if start is not None:
        out.append([start, prev])
    return out[:limit]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ack", required=True)
    ap.add_argument("--err")
    ap.add_argument("--report")
    ap.add_argument("--gap-threshold", type=float, default=1.0)
    args = ap.parse_args()

    acks = load_acks(args.ack)
    if not acks:
        print("no acknowledged writes in the ack file")
        return 2
    try:
        with psycopg.connect(connect_timeout=5) as c:
            table = {r[0] for r in c.execute("SELECT seq FROM ledger")}
    except Exception as e:
        print(f"cannot read the ledger table: {' '.join(str(e).split())[:200]}")
        return 2

    acked = {s for s, _ in acks}
    lost = sorted(acked - table)
    unacked_in_table = len(table - acked)

    diffs, gaps = [], []
    for (s0, t0), (s1, t1) in zip(acks, acks[1:]):
        d = (t1 - t0).total_seconds()
        diffs.append(d)
        if d > args.gap_threshold:
            gaps.append({"after_seq": s0, "before_seq": s1, "from_utc": iso(t0),
                         "to_utc": iso(t1), "gap_seconds": round(d, 3)})

    report = {
        "generated_utc": iso(dt.datetime.now(dt.timezone.utc)),
        "acked_count": len(acks),
        "table_rows": len(table),
        "lost_acked_count": len(lost),
        "lost_acked_ranges_first20": ranges(lost),
        "committed_but_unacked_rows": unacked_in_table,
        "first_ack_utc": iso(acks[0][1]),
        "last_ack_utc": iso(acks[-1][1]),
        "gap_threshold_seconds": args.gap_threshold,
        "gap_count": len(gaps),
        "max_gap_seconds": round(max(diffs), 3) if diffs else 0,
        "gaps": gaps,
        "error_stages": dict(load_err_stages(args.err)),
    }
    if args.report:
        with open(args.report, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2)
            f.write("\n")

    print(f"acked={report['acked_count']} table_rows={report['table_rows']} "
          f"LOST_ACKED={report['lost_acked_count']} gaps>{args.gap_threshold}s={report['gap_count']} "
          f"max_gap={report['max_gap_seconds']}s errors={report['error_stages']}")
    if lost:
        print(f"LOST acknowledged seq ranges (first 20): {report['lost_acked_ranges_first20']}")
    return 1 if lost else 0


if __name__ == "__main__":
    sys.exit(main())

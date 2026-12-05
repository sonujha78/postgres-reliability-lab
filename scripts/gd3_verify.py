#!/usr/bin/env python3
"""Usage: gd3_verify.py ACK TARGET_ISO DROP_T0_ISO OUT_JSON [--tamper]
Reads the PG* variables from the environment (the recovered cluster). Exit 0 = verified, 1 = mismatch, 2 = cannot read."""
import datetime as dt
import hashlib
import json
import sys
import time

import psycopg

UTC = dt.timezone.utc
MARGIN = 1.0  # seconds: allowed difference between the host clock (ack file) and the database clock (target)


def p(s):
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(UTC)


def md5(parts):
    return hashlib.md5(",".join(parts).encode()).hexdigest()


def main():
    ack, target_s, t0_s, out = sys.argv[1:5]
    tamper = "--tamper" in sys.argv
    target, t0 = p(target_s), p(t0_s)
    acks = []
    for line in open(ack):
        line = line.strip()
        if line:
            s, t = line.split(",", 1)
            acks.append((int(s), p(t)))
    if tamper:
        acks.append((999999999, target - dt.timedelta(seconds=5)))
    rows, err, missing_table = None, "", False
    for _ in range(6):
        try:
            with psycopg.connect(connect_timeout=5) as c:
                rows = c.execute("SELECT seq, customer, amount_cents, ts FROM orders ORDER BY seq").fetchall()
            break
        except psycopg.errors.UndefinedTable:
            missing_table = True
            rows = []
            break
        except Exception as e:  # noqa: BLE001
            err = " ".join(str(e).split())[:160]
            time.sleep(2)
    if rows is None:
        print("cannot read orders:", err)
        return 2
    acked = {s for s, _ in acks}
    restored = {r[0] for r in rows}
    must = {s for s, t in acks if t <= target - dt.timedelta(seconds=MARGIN)}
    lost = sorted(must - restored)
    m = max(restored) if restored else 0
    expected = sorted(s for s in acked if s <= m)
    unexpected = sorted(restored - acked)
    holes = sorted(set(expected) - restored)
    bad_vals = [r[0] for r in rows if r[1] != r[0] % 100 or r[2] != (r[0] % 1000) * 10]
    later = [r[0] for r in rows if r[3] > target]
    got = md5(f"{r[0]}:{r[1]}:{r[2]}" for r in rows)
    exp = md5(f"{s}:{s % 100}:{(s % 1000) * 10}" for s in expected)
    excluded = [s for s, t in acks if target < t <= t0 and s not in restored]
    ok = bool(rows) and not (lost or unexpected or holes or bad_vals or later) and got == exp and not missing_table
    res = {
        "verified": ok, "tamper_run": tamper, "orders_table_missing": missing_table,
        "target_utc": target_s, "drop_t0_utc": t0_s, "margin_seconds": MARGIN,
        "acked_total": len(acks), "acked_that_must_be_present": len(must),
        "restored_rows": len(rows), "restored_max_seq": m,
        "lost_acknowledged": len(lost), "lost_examples": lost[:5], "unexpected_rows": len(unexpected), "holes": len(holes),
        "rows_with_wrong_values": len(bad_vals), "rows_with_ts_after_target": len(later),
        "restored_md5": got, "expected_md5": exp, "md5_match": got == exp,
        "acked_in_last_second_before_drop_excluded_by_the_target": len(excluded),
        "first_row_ts": rows[0][3].astimezone(UTC).isoformat() if rows else None,
        "last_row_ts": rows[-1][3].astimezone(UTC).isoformat() if rows else None,
    }
    json.dump(res, open(out, "w"), indent=2)
    print(json.dumps({k: res[k] for k in ("verified", "tamper_run", "restored_rows", "lost_acknowledged", "unexpected_rows", "holes",
                                          "rows_with_wrong_values", "rows_with_ts_after_target", "md5_match",
                                          "acked_in_last_second_before_drop_excluded_by_the_target")}))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

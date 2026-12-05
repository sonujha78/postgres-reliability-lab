#!/usr/bin/env python3
"""Canary ledger writer.

Inserts one row with an increasing sequence number about every --interval seconds.
Only AFTER commit() returns does it append "seq,utc" to the local ack file (fsynced).
A sequence number is never reused: if the outcome of a commit is unknown (connection lost
mid-commit) the number is burned and logged in err.log, so "in the ack file but not in
the table" can only mean a lost acknowledged write.

Connection settings come from the standard libpq environment variables
(PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE). Nothing secret is written to disk.
"""
import argparse
import datetime as dt
import os
import signal
import time

import psycopg

DDL = ("CREATE TABLE IF NOT EXISTS ledger ("
       "seq bigint PRIMARY KEY, "
       "writer text NOT NULL, "
       "ts timestamptz NOT NULL DEFAULT clock_timestamp())")
INSERT = "INSERT INTO ledger (seq, writer) VALUES (%s, %s)"
INSERT_ORDER = "INSERT INTO orders (seq, customer, amount_cents) VALUES (%s, %s, %s)"
STOP = False


def utc_now():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


def clean(e):
    return " ".join(str(e).split())[:200].replace(",", ";")


def connect():
    c = _connect()
    if os.environ.get("DBL_NO_PREPARE"):
        c.prepare_threshold = None  # transaction-mode poolers cannot keep server-side prepared statements
    return c


def _connect():
    return psycopg.connect(
        connect_timeout=2, autocommit=False, application_name="dbl-ledger",
        keepalives=1, keepalives_idle=2, keepalives_interval=1, keepalives_count=3,
        tcp_user_timeout=3000,
    )


def close_quietly(conn):
    try:
        conn.close()
    except Exception:
        pass


def on_signal(signum, frame):
    global STOP
    STOP = True


def last_seq(path):
    last = 0
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                head = line.split(",", 1)[0].strip()
                if head.isdigit():
                    last = max(last, int(head))
    except FileNotFoundError:
        pass
    return last


class Log:
    def __init__(self, path):
        self.path = path
        self.f = open(path, "a", encoding="utf-8")

    def write(self, line):
        self.f.write(line + "\n")
        self.f.flush()
        os.fsync(self.f.fileno())


def main():
    ap = argparse.ArgumentParser(description="canary ledger writer")
    ap.add_argument("--init", action="store_true", help="create the ledger table and exit")
    ap.add_argument("--out", help="directory for ack.log and err.log")
    ap.add_argument("--interval", type=float, default=0.1)
    ap.add_argument("--writer", default="ledger-1")
    ap.add_argument("--duration", type=float, default=0, help="stop after N seconds (0 = until signal)")
    args = ap.parse_args()

    if args.init:
        with connect() as c:
            c.execute(DDL)
        print("ledger table ready")
        return 0
    if not args.out:
        ap.error("--out is required unless --init is given")

    os.makedirs(args.out, exist_ok=True)
    ack = Log(os.path.join(args.out, "ack.log"))
    err = Log(os.path.join(args.out, "err.log"))
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    file_last = max(last_seq(ack.path), last_seq(err.path))
    seq = None
    conn = None
    acked = errors = 0
    started = time.monotonic()
    next_t = time.monotonic()

    while not STOP:
        if args.duration and time.monotonic() - started >= args.duration:
            break
        if conn is None:
            try:
                conn = connect()
                if seq is None:
                    row = conn.execute("SELECT coalesce(max(seq), 0) FROM ledger").fetchone()
                    conn.rollback()
                    seq = max(file_last, row[0]) + 1
            except Exception as e:
                errors += 1
                err.write(f"-,{utc_now()},connect,{clean(e)}")
                if conn is not None:
                    close_quietly(conn)
                conn = None
                time.sleep(0.2)
                next_t = time.monotonic()
                continue

        s = seq
        seq += 1  # burned even if this attempt fails: never reuse a number
        stage = "insert"
        try:
            conn.execute(INSERT, (s, args.writer))
            if os.environ.get("DBL_ORDERS"):
                conn.execute(INSERT_ORDER, (s, s % 100, (s % 1000) * 10))
            stage = "commit"
            conn.commit()
        except Exception as e:
            errors += 1
            err.write(f"{s},{utc_now()},{stage},{clean(e)}")
            try:
                conn.rollback()
            except Exception:
                pass
            if conn.closed or conn.broken:
                close_quietly(conn)
                conn = None
        else:
            ack.write(f"{s},{utc_now()}")  # timestamp taken AFTER commit returned
            acked += 1

        next_t += args.interval
        delay = next_t - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        else:
            next_t = time.monotonic()

    if conn is not None:
        close_quietly(conn)
    print(f"stopped: acked={acked} errors={errors} next_seq={seq}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

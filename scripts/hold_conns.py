#!/usr/bin/env python3
"""Usage: hold_conns.py COUNT SECONDS. Opens COUNT idle connections (PG* from the environment) and holds them. Prints 'OPENED n of COUNT'."""
import sys
import time

import psycopg


def main():
    n, secs = int(sys.argv[1]), float(sys.argv[2])
    if n < 1 or n > 95:
        print("REFUSING: COUNT must be between 1 and 95")
        return 2
    conns = []
    for _ in range(n):
        try:
            c = psycopg.connect(connect_timeout=5, autocommit=True, application_name="dbl-hold")
            c.execute("select 1")
            conns.append(c)
        except Exception as e:  # noqa: BLE001
            print("connect failed:", " ".join(str(e).split())[:100])
            break
    print(f"OPENED {len(conns)} of {n}", flush=True)
    end = time.time() + secs
    while time.time() < end:
        time.sleep(1)
    for c in conns:
        c.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())

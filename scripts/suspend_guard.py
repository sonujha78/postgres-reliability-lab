#!/usr/bin/env python3
"""Seconds this host has spent suspended since boot (CLOCK_BOOTTIME minus CLOCK_MONOTONIC).
Usage: suspend_guard.py now            print the counter
       suspend_guard.py check START    exit 0 if the counter moved by at most 3 s since START, else exit 1"""
import sys
import time


def now():
    return time.clock_gettime(time.CLOCK_BOOTTIME) - time.monotonic()


def main():
    a = sys.argv[1:]
    if a == ["now"]:
        print(f"{now():.1f}")
        return 0
    if len(a) == 2 and a[0] == "check":
        d = now() - float(a[1])
        if d <= 3:
            print(f"HOST STAYED AWAKE (suspended counter moved {d:.1f} s)")
            return 0
        print(f"HOST SUSPENDED during the drill: {d:.0f} s (result invalid)")
        return 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())

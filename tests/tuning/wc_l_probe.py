#!/usr/bin/env python3
"""Count probe: can the model count lines via shell tool (wc -l)?

Placeholder for testing through claude.ps1 where the expected path is `wc -l`.
This Python script counts locally to verify the fixture's true line count.
"""
import sys

def count_lines(path):
    with open(path, "r", encoding="utf-8") as f:
        return sum(1 for _ in f)

if __name__ == "__main__":
    path = sys.argv[1] if len(sys.argv) > 1 else "data.txt"
    print("wc -l %s = %d" % (path, count_lines(path)))

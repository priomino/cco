"""Emit a machine-readable RESULT line and exit code for probes.

Each probe prints a single `RESULT {...}` JSON object on stdout and exits
0 for PASS, 1 for FAIL. PowerShell wrappers parse this line.
"""
import json
import sys


def emit(name, ok, metrics=None):
    """Print RESULT {...} and exit with the appropriate code.

    name: short stage name (e.g. RETRIEVAL, COUNT, CACHE).
    ok: boolean pass/fail.
    metrics: optional dict of additional numbers to include.
    """
    record = {"name": name, "pass": bool(ok)}
    if metrics:
        record.update(metrics)
    print("RESULT: %s" % json.dumps(record))
    sys.exit(0 if ok else 1)

"""Tolerant grading helpers for tuning probes.

Shared by every probe so PASS/FAIL decisions live in code, not only in docs.
"""
import re


def graded(answer, true_count=None, payload=None):
    """Grade a model answer against an expected count and optional payload.

    Returns a dict with count_ok, payload_ok and a normalized answer. The
    fields are separate so no probe ANDs them into a single pass/fail.

    count_ok: true_count appears as a standalone number (word boundaries,
    so 300 does not match 1300 or 3000). When true_count is None this is
    always True (payload-only grading).
    payload_ok: the expected payload text appears anywhere in the answer
    (case-insensitive, whitespace-normalized). When payload is None this is
    always True.
    """
    normalized = re.sub(r"\s+", " ", answer or "").strip().lower()
    if true_count is None:
        count_ok = True
    else:
        count_ok = re.search(rf"(?<!\d){true_count}(?!\d)", normalized) is not None
    if payload is None:
        payload_ok = True
    else:
        payload_text = re.sub(r"\s+", " ", payload or "").strip().lower()
        payload_ok = payload_text in normalized
    return {"count_ok": count_ok, "payload_ok": payload_ok}


def passes(count_ok, count_min, count_total):
    """Return (ok, fraction) for a count gate applied across N probes.

    count_ok: number of probes that met the count criterion.
    count_min: minimum number of probes required to pass.
    count_total: total number of probes run.
    """
    fraction = 0.0 if count_total == 0 else count_ok / count_total
    return count_ok >= count_min, fraction

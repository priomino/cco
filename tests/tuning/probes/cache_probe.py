#!/usr/bin/env python3
"""Cache probe: measure prefix reuse and re-eval after a middle edit.

Merges the corrected history-edit cache test (cache_test_fixed.py) and the
prompt-eval timing approach (test-history-edit-cache.ps1). One case per
invocation:

    python tests/tuning/probes/cache_probe.py [--side]

Turn 1: system + long user (cold, builds KV cache)
Turn 2: same system + same long user except last question (cache hit expected)
Turn 3: same system but middle user message changed (re-eval from edit point)

Computes the expected reusable token count from the first differing token
between turn1 and turn3 prompts and compares it with the server's
cache_read / prompt timings, within gates.cache_tolerance_tokens.

Runs inside the engine container. Restart the engine between invocations for
a clean KV cache.

Prints RESULT {...} and exits 0/1.
"""
import glob
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "lib"))
from cache_expect import first_diff_token
from grading import graded
from result import emit

BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"
GATES_PATH = os.path.join(os.path.dirname(__file__), "..", "..", "..", "config", "gates.json")


def read_key():
    for p in glob.glob(KEY_GLOB):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("cache_probe: no API key found")


KEY = read_key()


def load_gates():
    try:
        with open(GATES_PATH) as f:
            return json.load(f)
    except Exception:
        return {"cache_tolerance_tokens": 64}


def latest_log():
    logs = glob.glob(LOG_GLOB)
    if not logs:
        return None
    return max(logs, key=os.path.getmtime)


def post(messages, timeout=120):
    body = json.dumps({
        "model": "claude", "max_tokens": 10, "messages": messages,
        "temperature": 0.0,
    }).encode()
    req = urllib.request.Request(BASE + "/v1/messages", data=body,
        headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        return {"error": e.code, "body": e.read().decode("utf-8", "replace")[:500]}


def log_line_count(log_path):
    if not log_path or not os.path.exists(log_path):
        return 0
    try:
        with open(log_path, errors="replace") as f:
            return sum(1 for _ in f)
    except Exception:
        return 0


def new_print_timing_blocks(log_path, from_line):
    if not log_path or not os.path.exists(log_path):
        return []
    blocks = []
    with open(log_path, errors="replace") as f:
        for i, line in enumerate(f, start=1):
            if i < from_line:
                continue
            if "print_timing" in line:
                blocks.append(line)
    return blocks


def parse_timing_block(blocks):
    for block in reversed(blocks):
        m_pt = re.search(r"prompt eval time =\s*([\d.]+) ms /\s*(\d+) tokens", block)
        if m_pt:
            return {"prompt_ms": float(m_pt.group(1)),
                    "prompt_tokens": int(m_pt.group(2))}
    return {}


def usage(msg):
    u = msg.get("usage", {})
    return {
        "input_tokens": u.get("input_tokens", 0),
        "output_tokens": u.get("output_tokens", 0),
        "cache_read_input_tokens": u.get("cache_read_input_tokens", 0),
        "cache_creation_input_tokens": u.get("cache_creation_input_tokens", 0),
    }


system_block = (
    "You are a careful coding assistant. Always answer precisely and show your work.\n"
    + ("x" * 3000)
    + "\nRemember: when the user asks about a number, reply with just that number."
)

long_user_1 = ("A" * 2000) + " What is the capital of France?"
long_user_2 = ("A" * 2000) + " What is the capital of Germany?"
middle_changed = ("B" * 2000) + " What is the capital of France?"
side_request = [{"role": "user", "content": "Say ping."}]


def render_prompt(messages):
    """Concatenate all message contents for token-diff comparison."""
    return "\n".join(m.get("content", "") for m in messages)


def run_case(side_between_2_and_3, tolerance):
    log = latest_log()
    results = {}

    turn1_msgs = [{"role": "system", "content": system_block},
                  {"role": "user", "content": long_user_1}]
    turn2_msgs = [{"role": "system", "content": system_block},
                  {"role": "user", "content": long_user_2}]
    turn3_msgs = [{"role": "system", "content": system_block},
                  {"role": "user", "content": middle_changed}]

    from_line = log_line_count(log) + 1
    time.sleep(0.2)
    r1 = post(turn1_msgs)
    time.sleep(0.5)
    blocks = new_print_timing_blocks(log, from_line)
    t1 = parse_timing_block(blocks)
    u1 = usage(r1)
    results["turn1"] = {"usage": u1, "timing": t1}
    print("  turn1: input=%s cache_read=%s prompt_tokens=%s prompt_ms=%s" % (
        u1["input_tokens"], u1["cache_read_input_tokens"],
        t1.get("prompt_tokens", "?"), t1.get("prompt_ms", "?")))

    from_line = log_line_count(log) + 1
    time.sleep(0.2)
    r2 = post(turn2_msgs)
    time.sleep(0.5)
    blocks = new_print_timing_blocks(log, from_line)
    t2 = parse_timing_block(blocks)
    u2 = usage(r2)
    results["turn2"] = {"usage": u2, "timing": t2}
    print("  turn2: input=%s cache_read=%s prompt_tokens=%s prompt_ms=%s" % (
        u2["input_tokens"], u2["cache_read_input_tokens"],
        t2.get("prompt_tokens", "?"), t2.get("prompt_ms", "?")))

    if side_between_2_and_3:
        post(side_request)
        time.sleep(0.5)

    from_line = log_line_count(log) + 1
    time.sleep(0.2)
    r3 = post(turn3_msgs)
    time.sleep(0.5)
    blocks = new_print_timing_blocks(log, from_line)
    t3 = parse_timing_block(blocks)
    u3 = usage(r3)
    results["turn3"] = {"usage": u3, "timing": t3}
    print("  turn3: input=%s cache_read=%s prompt_tokens=%s prompt_ms=%s" % (
        u3["input_tokens"], u3["cache_read_input_tokens"],
        t3.get("prompt_tokens", "?"), t3.get("prompt_ms", "?")))

    # Expected reusable tokens from the first differing token between turn1
    # and turn3 prompts (the edit point).
    p1 = render_prompt(turn1_msgs)
    p3 = render_prompt(turn3_msgs)
    expected_reusable = first_diff_token(p1, p3)
    print("  expected reusable tokens (first diff): %s" % expected_reusable)

    # Cache reuse gate: turn3 cache_read should be within tolerance of the
    # expected reusable prefix (cache hit on the unchanged prefix), or below
    # it (full re-eval). We flag a FAIL only when cache_read is far above the
    # expected value (meaning the server reused more than the unchanged prefix
    # would allow, i.e. stale cache) — or when turn2 shows no reuse at all.
    t2_cache_hit = u2["cache_read_input_tokens"] > 0
    t3_cache_read = u3["cache_read_input_tokens"]

    reuse_ok = True
    if expected_reusable is not None:
        if t3_cache_read > expected_reusable + tolerance:
            reuse_ok = False
        if not t2_cache_hit:
            reuse_ok = False

    print("  turn2 cache hit: %s  turn3 cache_read=%s expected<=%s+tol=%d reuse_ok=%s" % (
        t2_cache_hit, t3_cache_read, expected_reusable, tolerance, reuse_ok))

    emit("CACHE", reuse_ok, {
        "turn1_cache_read": u1["cache_read_input_tokens"],
        "turn2_cache_read": u2["cache_read_input_tokens"],
        "turn3_cache_read": t3_cache_read,
        "expected_reusable": expected_reusable,
        "tolerance": tolerance,
        "side_request": side_between_2_and_3,
        "reuse_ok": reuse_ok,
    })


if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--side", action="store_true", help="side request between turn 2 and 3")
    args = ap.parse_args()
    gates = load_gates()
    tolerance = int(gates.get("cache_tolerance_tokens", 64))
    print("=== CACHE PROBE: side=%s ===" % args.side)
    run_case(args.side, tolerance)

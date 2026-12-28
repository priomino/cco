#!/usr/bin/env python3
"""Corrected history-edit cache test.
Measures cache re-eval from llama-server `print_timing` lines (prompt eval
time / tokens), not Anthropic-style usage. One case per invocation:
  Turn 1: system + long user (cold, builds KV cache)
  Turn 2: same system + same long user except last question (cache hit expected)
  Turn 3: same system but middle user message changed (re-eval from edit point)
Usage:
  python cache_test_fixed.py --side    (side request between turn 2 and turn 3)
  python cache_test_fixed.py           (no side request)
Restart the engine between invocations for clean KV cache.
"""
import json, re, sys, time, glob, os, urllib.request, argparse

BASE = "http://127.0.0.1:8888"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"


def read_key():
    for p in glob.glob("/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("no API key found")


KEY = read_key()


def latest_log():
    logs = glob.glob(LOG_GLOB)
    if not logs:
        return None
    return max(logs, key=os.path.getmtime)


def post(messages):
    body = json.dumps({
        "model": "claude", "max_tokens": 10, "messages": messages,
        "temperature": 0.0,
    }).encode()
    req = urllib.request.Request(BASE + "/v1/messages", data=body,
        headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    resp = urllib.request.urlopen(req, timeout=120)
    return json.loads(resp.read().decode())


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


def run_case(side_between_2_and_3):
    log = latest_log()
    results = {}
    for turn_name, messages in [
        ("turn1", [{"role": "system", "content": system_block},
                   {"role": "user", "content": long_user_1}]),
        ("turn2", [{"role": "system", "content": system_block},
                   {"role": "user", "content": long_user_2}]),
    ]:
        from_line = log_line_count(log) + 1
        time.sleep(0.2)
        r = post(messages)
        time.sleep(0.5)
        blocks = new_print_timing_blocks(log, from_line)
        timing = parse_timing_block(blocks) if blocks else {}
        u = usage(r)
        results[turn_name] = {"usage": u, "timing": timing}
        print(f"  {turn_name}: input={u['input_tokens']} output={u['output_tokens']} "
              f"cache_read={u['cache_read_input_tokens']} "
              f"prompt_tokens={timing.get('prompt_tokens','?')} "
              f"prompt_ms={timing.get('prompt_ms','?')}")
    if side_between_2_and_3:
        post(side_request)
        time.sleep(0.5)
    from_line = log_line_count(log) + 1
    time.sleep(0.2)
    r3 = post([{"role": "system", "content": system_block},
               {"role": "user", "content": middle_changed}])
    time.sleep(0.5)
    blocks = new_print_timing_blocks(log, from_line)
    timing3 = parse_timing_block(blocks) if blocks else {}
    u3 = usage(r3)
    results["turn3"] = {"usage": u3, "timing": timing3}
    print(f"  turn3: input={u3['input_tokens']} output={u3['output_tokens']} "
          f"cache_read={u3['cache_read_input_tokens']} "
          f"prompt_tokens={timing3.get('prompt_tokens','?')} "
          f"prompt_ms={timing3.get('prompt_ms','?')}")
    return results


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--side", action="store_true", help="side request between turn 2 and 3")
    args = ap.parse_args()
    print(f"=== CASE: side={args.side} ===")
    run_case(args.side)

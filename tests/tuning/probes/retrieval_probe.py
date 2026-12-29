#!/usr/bin/env python3
"""Retrieval probe: can the model read a specific line at various depths?

Builds seeded files at two sizes (~2K and ~10K tokens) and asks for lines at
10%, 50% and 90% of each file, giving 6 probes per model. The file is sent as
a tool_result message because some templates (e.g. Granite) handle tool roles
differently from plain user messages.

Runs inside the engine container:
    python tests/tuning/probes/retrieval_probe.py

Reads gates from config/gates.json (retrieval_min, retrieval_total).
Prints RESULT {...} and exits 0/1.
"""
import glob
import json
import os
import re
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "lib"))
from fixtures import numbered_file, token_count, size_for_tokens
from grading import graded, passes
from result import emit

BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
GATES_PATH = os.path.join(os.path.dirname(__file__), "..", "..", "..", "config", "gates.json")


def read_key():
    for p in glob.glob(KEY_GLOB):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("retrieval_probe: no API key found")


KEY = read_key()


def http(path, payload, timeout=300):
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method="POST",
                                 headers={"Authorization": "Bearer " + KEY,
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        return {"error": e.code, "body": e.read().decode("utf-8", "replace")[:500]}


def load_gates():
    try:
        with open(GATES_PATH) as f:
            return json.load(f)
    except Exception:
        return {"retrieval_min": 5, "retrieval_total": 6}


def probe_line(text, line_no, use_tool_role):
    """Ask what line line_no says; return payload_ok."""
    lines = text.split("\n")
    expected = lines[line_no - 1] if 1 <= line_no <= len(lines) else ""
    payload = re.sub(r"\s+", " ", expected).strip().lower()

    user_content = ("Here is a file with %d numbered lines.\n\n%s\n\n"
                    "What does line %d say exactly? Reply with just that line's text."
                    % (len(lines), text, line_no))

    if use_tool_role:
        messages = [
            {"role": "assistant", "content": "",
             "tool_calls": [{"id": "call_1", "type": "function",
                             "function": {"name": "read_file",
                                          "arguments": {"path": "data.txt"}}}]},
            {"role": "tool", "tool_call_id": "call_1",
             "content": user_content},
        ]
    else:
        messages = [{"role": "user", "content": user_content}]

    r = http("/v1/chat/completions", {
        "model": "default", "messages": messages,
        "max_tokens": 200, "temperature": 0.0,
    })
    content = ""
    try:
        content = r.get("choices", [{}])[0].get("message", {}).get("content", "")
    except Exception:
        content = str(r)
    return graded(content, 0, payload=payload)["payload_ok"], content[:200]


def main():
    gates = load_gates()
    retrieval_min = int(gates.get("retrieval_min", 5))
    retrieval_total = int(gates.get("retrieval_total", 6))

    sizes = [2000, 10000]  # target tokens ~2K and ~10K
    positions = [0.10, 0.50, 0.90]
    use_tool_role = True

    results = []
    for target in sizes:
        n_lines = size_for_tokens(target)
        text = numbered_file(n_lines)
        total_lines = len(text.split("\n"))
        for pos in positions:
            line_no = max(1, round(total_lines * pos))
            ok, snippet = probe_line(text, line_no, use_tool_role)
            results.append((target, line_no, ok, snippet))

    passed = sum(1 for _, _, ok, _ in results if ok)
    ok, fraction = passes(passed, retrieval_min, retrieval_total)

    print("=== RETRIEVAL PROBE ===")
    print(" gates: retrieval_min=%d retrieval_total=%d" % (retrieval_min, retrieval_total))
    print(" tool_role=%s" % use_tool_role)
    for target, line_no, ok, snippet in results:
        print("  ~%dtok line %d: %s  %s" % (target, line_no, "PASS" if ok else "FAIL",
              snippet.replace("\n", " ")[:100]))
    print("  passed %d/%d (fraction %.2f)" % (passed, retrieval_total, fraction))

    emit("RETRIEVAL", ok, {"passed": passed, "total": retrieval_total,
                           "fraction": round(fraction, 2),
                           "min": retrieval_min})


if __name__ == "__main__":
    main()

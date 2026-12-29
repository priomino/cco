#!/usr/bin/env python3
"""cache_reuse.py - test prefix cache reuse between two requests sharing a prefix.
Runs inside the engine container: python /tmp/cache_reuse.py
Reads the engine key internally (never prints it).
"""
import glob
import json
import re
import sys
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8888"

KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"


def read_key():
    for p in glob.glob(KEY_GLOB):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("no API key found")


KEY = read_key()


def http(method, path, payload=None, timeout=900):
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + KEY,
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace")
            return json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %s from %s: %s" % (e.code, path,
                        e.read().decode("utf-8", "replace")[:1000]))


def newest_log():
    files = glob.glob("/home/cco/.unsloth/studio/logs/llama-server/llama-*.log")
    return max(files, key=lambda x: __import__("os").path.getmtime(x)) if files else None


def chat(messages, max_tokens, log_size, label):
    body = {"model": "default", "messages": messages, "max_tokens": max_tokens,
            "temperature": 0, "stream": False}
    t0 = time.time()
    r = http("POST", "/v1/chat/completions", body, timeout=900)
    wall = time.time() - t0
    time.sleep(1.5)
    log = newest_log()
    new = ""
    if log:
        with open(log, errors="replace") as f:
            f.seek(log_size)
            new = f.read()
    import re as _re
    p = _re.findall(r"\|\s+prompt eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    g = _re.findall(r"\|\s+eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    pm = float(p[-1][0]) / 1000.0 if p else None
    pn = int(p[-1][1]) if p else None
    gm = float(g[-1][0]) / 1000.0 if g else None
    gn = int(g[-1][1]) if g else None
    print("=== %s ===" % label, flush=True)
    print("  wall=%.2fs prompt_tokens=%s prompt_tps=%s gen_tokens=%s gen_tps=%s" % (
        wall, pn, (round(pn / pm, 1) if (pn and pm) else None),
        gn, (round(gn / gm, 1) if (gn and gm) else None)), flush=True)
    return r, wall, pn, gn


def main():
    system = ("You are a helpful coding assistant. " +
              "Read and follow these instructions carefully: " +
              " ".join(["instruction number %d: be precise and concise" % i for i in range(1, 40)]))
    shared_prefix = [{"role": "system", "content": system}]
    user_a = [{"role": "user", "content": "Create a file called hello.txt with the text 'hello world'."}]
    user_b = [{"role": "user", "content": "Now edit hello.txt to say 'hello universe' instead."}]

    log = newest_log()
    log_size = 0
    if log:
        import os
        log_size = os.path.getsize(log)

    # Request 1: cold prefix
    r1, w1, p1, g1 = chat(shared_prefix + user_a, 64, log_size, "Request 1 (cold, shared prefix)")

    # Request 2: warm prefix (shares system prompt + first user turn)
    r2, w2, p2, g2 = chat(shared_prefix + user_a + [{"role": "assistant", "content": "Done."}] + user_b, 64, log_size, "Request 2 (warm, shared prefix)")

    print("=== RESULT ===", flush=True)
    print("  cold prompt_tokens=%s warm prompt_tokens=%s" % (p1, p2), flush=True)
    if p1 and p2:
        print("  warm prompt is %.1f%% of cold (cache reuse expected)" % (100.0 * p2 / p1), flush=True)
    print("  cold wall=%.2fs warm wall=%.2fs speedup=%.1fx" % (
        w1, w2, (w1 / w2) if (w1 and w2) else None), flush=True)
    # Look for cache lines in log
    if log:
        import os
        txt = open(log, errors="replace").read()
        import re as _re
        cache_lines = [l.strip() for l in txt.splitlines()
                       if _re.search(r"(?i)cache|reuse|slot", l)]
        if cache_lines:
            print("  recent cache lines:", flush=True)
            for l in cache_lines[-5:]:
                print("    %s" % l[:160], flush=True)


main()

#!/usr/bin/env python3
"""Depth test + cache reuse on the live engine (runs inside container via stdin).
Usage: docker exec -i cco-engine-cpu /home/cco/.unsloth/studio/unsloth_studio/bin/python - < depth_test.py
Reads the engine key internally (never prints it). Measures prompt/gen t/s at
depths 0, ~2000, ~12000 plus cache reuse at ~1.1K and ~11K shared prefixes.
"""
import glob
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"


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
    files = glob.glob(LOG_GLOB)
    return max(files, key=os.path.getmtime) if files else None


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
    p = re.findall(r"\|\s+prompt eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    g = re.findall(r"\|\s+eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    pm = float(p[-1][0]) / 1000.0 if p else None
    pn = int(p[-1][1]) if p else None
    gm = float(g[-1][0]) / 1000.0 if g else None
    gn = int(g[-1][1]) if g else None
    text = ""
    try:
        text = r.get("choices", [{}])[0].get("message", {}).get("content", "")
    except Exception:
        pass
    print("=== %s ===" % label, flush=True)
    print("  wall=%.2fs prompt_tokens=%s prompt_tps=%s gen_tokens=%s gen_tps=%s" % (
        wall, pn, (round(pn / pm, 1) if (pn and pm) else None),
        gn, (round(gn / gm, 1) if (gn and gm) else None)), flush=True)
    return r, wall, pn, gn, text, new


def engine_facts():
    log = newest_log()
    info = {}
    if log:
        txt = open(log, errors="replace").read()
        m = re.search(r"llama_context: n_ctx\s*=\s*(\d+)", txt)
        if m:
            info["n_ctx"] = m.group(1)
        m = re.search(r"K \((\w+)\)", txt)
        if m:
            info["kv"] = m.group(1)
        m = re.search(r"n_threads = (\d+) \(n_threads_batch = (\d+)\)", txt)
        if m:
            info["threads"] = m.group(1)
            info["threads_batch"] = m.group(2)
        m = re.search(r"n_ubatch\s*=\s*(\d+)", txt)
        if m:
            info["n_ubatch"] = m.group(1)
        m = re.search(r"speculative implementation '([^']+)'", txt)
        if m:
            info["spec"] = m.group(1)
        if re.search(r"flash", txt, re.I):
            info["flash"] = "on"
        else:
            info["flash"] = "?"
    try:
        m = http("GET", "/v1/models", timeout=60)
        info["model_id"] = m.get("data", [{}])[0].get("id", "?")
    except Exception:
        info["model_id"] = "?"
    print("=== ENGINE FACTS ===", flush=True)
    for k, v in info.items():
        print("  %s: %s" % (k, v), flush=True)
    return info


def main():
    engine_facts()

    PARA = ("The quick brown fox jumps over the lazy dog while the engineers "
            "measure how many tokens per second a small language model can "
            "process on a laptop processor with shared memory. ")

    def make_prompt(target_tokens):
        n = max(1, target_tokens // len(PARA.split()) * 10)
        return PARA * max(1, target_tokens // 35)

    log = newest_log()
    log_size = os.path.getsize(log) if log else 0

    # Depth 0: tiny request
    chat([{"role": "user", "content": "Say OK."}], 8, log_size, "Depth 0 (tiny)")

    # Depth ~2000
    p2k = make_prompt(2000)
    chat([{"role": "user", "content": p2k + "\nNow answer in one short sentence: what is this text about?"}], 48,
         log_size, "Depth ~2000")

    # Depth ~12000
    p12k = make_prompt(12000)
    chat([{"role": "user", "content": p12k + "\nNow answer in one short sentence: what is this text about?"}], 48,
         log_size, "Depth ~12000")

    # Cache reuse at ~1.1K shared prefix
    prefix_1k = PARA * 30  # ~1K tokens
    log = newest_log()
    log_size = os.path.getsize(log) if log else 0
    r1, w1, p1, g1, t1, new1 = chat(
        [{"role": "user", "content": prefix_1k + " Create a file called hello.txt with the text 'hello world'."}],
        64, log_size, "Cache 1.1K Request 1 (cold)")
    r2, w2, p2, g2, t2, new2 = chat(
        [{"role": "user", "content": prefix_1k + " Create a file called hello.txt with the text 'hello world'."},
         {"role": "assistant", "content": "Done."},
         {"role": "user", "content": "Now edit hello.txt to say 'hello universe' instead."}],
        64, log_size, "Cache 1.1K Request 2 (warm)")

    # Cache reuse at ~11K shared prefix
    prefix_11k = PARA * 300  # ~11K tokens
    log = newest_log()
    log_size = os.path.getsize(log) if log else 0
    r3, w3, p3, g3, t3, new3 = chat(
        [{"role": "user", "content": prefix_11k + " Create a file called hello.txt with the text 'hello world'."}],
        64, log_size, "Cache 11K Request 1 (cold)")
    r4, w4, p4, g4, t4, new4 = chat(
        [{"role": "user", "content": prefix_11k + " Create a file called hello.txt with the text 'hello world'."},
         {"role": "assistant", "content": "Done."},
         {"role": "user", "content": "Now edit hello.txt to say 'hello universe' instead."}],
        64, log_size, "Cache 11K Request 2 (warm)")

    print("=== RESULT ===", flush=True)
    if p1 and p2:
        print("  Cache 1.1K: warm prompt %.1f%% of cold (tokens %s -> %s), cold wall %.2fs, warm wall %.2fs, speedup %.1fx" % (
            100.0 * p2 / p1, p1, p2, w1, w2, (w1 / w2) if (w1 and w2) else None), flush=True)
    if p3 and p4:
        print("  Cache 11K: warm prompt %.1f%% of cold (tokens %s -> %s), cold wall %.2fs, warm wall %.2fs, speedup %.1fx" % (
            100.0 * p4 / p3, p3, p4, w3, w4, (w3 / w4) if (w3 and w4) else None), flush=True)


main()

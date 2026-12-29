#!/usr/bin/env python3
"""bench_api.py (v2) - load the model through Unsloth's API with a variant and measure speed.
Runs inside the running engine container: python - <variant> [<variant> ...]   (script on stdin)
Environment: CCO_MODEL_PATH (model file in the container), CCO_CTX (context, default 32768).
Every load sends explicit values for all fields it controls: Unsloth keeps the previous load's extra arguments when a load omits them."""
import glob
import json
import os
import random
import re
import sys
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8888"
MODEL = os.environ.get("CCO_MODEL_PATH", "/models/Qwen2.5-7B-Instruct-Q4_K_M.gguf")
CTX = int(os.environ.get("CCO_CTX", "32768"))
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"

# Explicit defaults sent with every load (a load that omits a field may inherit the previous value).
BASE_FIELDS = {"cache_type_kv": "f16", "n_batch": 2048, "n_ubatch": 512, "speculative_type": "off", "load_mode": "auto"}
DEFAULT_EXPECT = {"threads": "6", "threads_batch": "6", "n_batch": "2048", "n_ubatch": "512", "kv_k": "f16", "slots": "1"}

# fields = LoadRequest fields; extras = llama_extra_args; drop = base fields to leave out; expect = values the log must show;
# bench = which benchmarks to run (default: story and copy).
VARIANTS = {
    "base": {"fields": {}, "extras": [], "expect": {}},
    "tb12": {"fields": {}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12"}},
    "tb12_ub1024": {"fields": {"n_ubatch": 1024}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "n_ubatch": "1024"}},
    "tb12_ub256": {"fields": {"n_ubatch": 256}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "n_ubatch": "256"}},
    "base_check": {"fields": {}, "extras": [], "expect": {}, "bench": []},
    "ngram_simple": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-simple"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "ngram_map_k": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-map-k"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "ngram_mod": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-mod"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "ngram_mod_n2": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-mod", "--spec-draft-n-max", "2"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "ngram_mod_n4": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-mod", "--spec-draft-n-max", "4"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "ngram_mod_n8": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "ngram-mod", "--spec-draft-n-max", "8"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "prio2": {"fields": {}, "extras": ["-tb", "12", "--prio", "2"], "expect": {"threads_batch": "12"}},
    "kvq8": {"fields": {"cache_type_kv": "q8_0"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q8_0"}},
    "kvq4_0": {"fields": {"cache_type_kv": "q4_0"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q4_0"}},
    "kvq4_1": {"fields": {"cache_type_kv": "q4_1"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q4_1"}},
    "kvq5_0": {"fields": {"cache_type_kv": "q5_0"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q5_0"}},
    "kvq5_1": {"fields": {"cache_type_kv": "q5_1"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q5_1"}},
    "kviq4_nl": {"fields": {"cache_type_kv": "iq4_nl"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "iq4_nl"}},
    "t8": {"fields": {}, "extras": ["-t", "8"], "expect": {"threads": "8", "threads_batch": "6"}},
    "t8_tb8": {"fields": {}, "extras": ["-t", "8", "-tb", "8"], "expect": {"threads": "8", "threads_batch": "8"}},
    "t8_tb10": {"fields": {}, "extras": ["-t", "8", "-tb", "10"], "expect": {"threads": "8", "threads_batch": "10"}},
    "t8_tb12": {"fields": {}, "extras": ["-t", "8", "-tb", "12"], "expect": {"threads": "8", "threads_batch": "12"}},
    "t6_tb6": {"fields": {}, "extras": ["-t", "6", "-tb", "6"], "expect": {"threads": "6", "threads_batch": "6"}},
    "t6_tb12": {"fields": {}, "extras": ["-t", "6", "-tb", "12"], "expect": {"threads": "6", "threads_batch": "12"}},
    "lm_none": {"fields": {"load_mode": "none"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12"}, "bench": ["story"]},
    "lm_mmap": {"fields": {"load_mode": "mmap"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12"}, "bench": ["story"]},
    "lm_dio": {"fields": {"load_mode": "dio"}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12"}, "bench": ["story"]},
    "kv8_ctx16": {"fields": {"cache_type_kv": "q8_0", "max_seq_length": 16384}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12", "kv_k": "q8_0"}},
    "ctx16": {"fields": {"max_seq_length": 16384}, "extras": ["-tb", "12"], "expect": {"threads_batch": "12"}},
    "draft05_n4": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf", "--spec-draft-n-max", "4"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "draft05_n8": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf", "--spec-draft-n-max", "8"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "draft05_n16": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf", "--spec-draft-n-max", "16"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "draft05_mod": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple,ngram-mod", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf", "--spec-draft-n-max", "8"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
    "draft03_n3_q3": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q3_K_M.gguf", "--spec-draft-n-max", "3"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
"draft03_n3_q3_tb8": {"fields": {}, "extras": ["-tb", "8", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q3_K_M.gguf", "--spec-draft-n-max", "3"], "drop": ["speculative_type"], "expect": {"threads_batch": "8"}},
    "draft03_n4_q3": {"fields": {}, "extras": ["-tb", "12", "--spec-type", "draft-simple", "--spec-draft-model", "/models/Qwen2.5-0.5B-Instruct-Q3_K_M.gguf", "--spec-draft-n-max", "4"], "drop": ["speculative_type"], "expect": {"threads_batch": "12"}},
}

CODE = """def process(items):
    result = []
    for item in items:
        if item.get("active"):
            result.append(item["name"].strip().lower())
    return result


def summarize(items):
    names = process(items)
    counts = {}
    for name in names:
        counts[name] = counts.get(name, 0) + 1
    return counts


def report(items):
    counts = summarize(items)
    lines = []
    for name in sorted(counts):
        lines.append(name + ": " + str(counts[name]))
    return "\\n".join(lines)
"""
COPY_PROMPT = "Rewrite the following Python code, renaming the function process to handle_items everywhere. Output only the complete code, nothing else.\n\n" + CODE
WORDS = "river stone amber quiet harbor violet engine meadow copper lantern orbit pebble canvas thunder marble velvet anchor whisper summit cobalt".split()


def story_prompt(seed):
    rnd = random.Random(seed)
    codes = " ".join(rnd.choice(WORDS) + str(rnd.randint(10, 99)) for _ in range(150))
    return "Here is a list of codes: " + codes + ". Write a short story of at least 80 words that mentions the first three codes."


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
                                 headers={"Authorization": "Bearer " + KEY, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode("utf-8", "replace")
            return json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %s from %s: %s" % (e.code, path, e.read().decode("utf-8", "replace")[:1000]))


def newest_log():
    files = glob.glob(LOG_GLOB)
    return max(files, key=os.path.getmtime) if files else None


def server_cmdline():
    """Return the cmdline of the running llama-server child process, if any."""
    try:
        for p in os.listdir("/proc"):
            if not p.isdigit():
                continue
            try:
                cmd = open("/proc/%s/cmdline" % p, "rb").read().replace(b"\0", b" ").decode("utf-8", "replace")
            except Exception:
                continue
            if "/llama-server " in cmd and "llama-server" in cmd:
                return cmd.strip()[:200]
    except Exception:
        pass
    return "?"


def applied(log):
    txt = open(log, errors="replace").read()

    def first(pat, group=1):
        m = re.search(pat, txt)
        return m.group(group) if m else "?"
    spec = re.search(r"(?i)((?:speculative|spec-type|spec_type|ngram|draft)[^\n]{0,110})", txt)
    return {"threads": first(r"n_threads = (\d+) \(n_threads_batch = (\d+)\)", 1),
            "threads_batch": first(r"n_threads = (\d+) \(n_threads_batch = (\d+)\)", 2),
            "n_batch": first(r"n_batch\s*=\s*(\d+)"), "n_ubatch": first(r"n_ubatch\s*=\s(\d+)"),
            "kv_k": first(r"K \((\w+)\)"), "slots": first(r"n_slots = (\d+)"),
            "spec": spec.group(1).strip()[:110] if spec else "-"}


def check(ap, expect):
    want = dict(DEFAULT_EXPECT)
    want.update(expect or {})
    bad = ["%s expected %s got %s" % (k, v, ap.get(k)) for k, v in want.items() if str(ap.get(k)) != str(v)]
    return bad


def load(name):
    v = VARIANTS[name]
    payload = {"model_path": MODEL, "max_seq_length": CTX, "n_parallel": 1, "force_reload": True}
    payload.update(BASE_FIELDS)
    payload.update(v["fields"])
    for k in v.get("drop", []):
        payload.pop(k, None)
    payload["llama_extra_args"] = list(v["extras"])
    t0 = time.time()
    http("POST", "/api/inference/load", payload, timeout=900)
    return time.time() - t0


def model_id():
    try:
        return http("GET", "/v1/models", timeout=60)["data"][0]["id"]
    except Exception:
        return "default"


def trial(log, mid, content, max_tokens):
    size = os.path.getsize(log)
    body = {"model": mid, "messages": [{"role": "user", "content": content}], "max_tokens": max_tokens, "temperature": 0, "stream": False}
    t0 = time.time()
    http("POST", "/v1/chat/completions", body, timeout=900)
    wall = time.time() - t0
    time.sleep(1.5)
    with open(log, errors="replace") as f:
        f.seek(size)
        new = f.read()
    p = re.findall(r"\|\s+prompt eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    g = re.findall(r"\|\s+eval time =\s*([\d.]+) ms /\s*(\d+) tokens", new)
    if not p or not g:
        return None
    pm, pn = float(p[-1][0]), int(p[-1][1])
    gm, gn = float(g[-1][0]), int(g[-1][1])
    acc = [ln.strip()[:150] for ln in new.splitlines() if re.search(r"(?i)accept|draft", ln)][-2:]
    return {"prompt_tokens": pn, "prompt_tps": pn / pm * 1000.0, "gen_tokens": gn, "gen_tps": gn / gm * 1000.0, "wall_s": wall, "acc": acc}


def avg(xs, key):
    return sum(x[key] for x in xs) / len(xs) if xs else 0.0


def meminfo():
    out = {}
    try:
        for ln in open("/proc/meminfo"):
            k, v = ln.split(":", 1)
            if k in ("MemTotal", "MemAvailable", "Cached"):
                out[k] = round(int(v.split()[0]) / 1048576.0, 2)
    except Exception:
        pass
    rss = "?"
    try:
        for p in os.listdir("/proc"):
            if not p.isdigit():
                continue
            try:
                cmd = open("/proc/%s/cmdline" % p, "rb").read().replace(b"\0", b" ").decode("utf-8", "replace")
            except Exception:
                continue
            if "/llama-server " in cmd:
                for ln in open("/proc/%s/status" % p):
                    if ln.startswith("VmRSS:"):
                        rss = round(int(ln.split()[1]) / 1048576.0, 2)
                break
    except Exception:
        pass
    out["llama_server_rss"] = rss
    return out


def main():
    for name in (sys.argv[1:] or ["base"]):
        if name not in VARIANTS:
            print("unknown variant", name, "(known: %s)" % ", ".join(sorted(VARIANTS)))
            continue
        v = VARIANTS[name]
        print("VARIANT %s: extras=%s fields=%s" % (name, v["extras"], v["fields"]), flush=True)
        try:
            secs = load(name)
        except Exception as e:
            print("LOAD_FAILED %s: %s" % (name, e), flush=True)
            print("RESULT_JSON " + json.dumps({"variant": name, "error": str(e)[:300]}), flush=True)
            continue
        time.sleep(2)
        log = newest_log()
        ap = applied(log)
        bad = check(ap, v.get("expect"))
        mid = model_id()
        print("  loaded in %.0f s; applied: %s" % (secs, {k: ap[k] for k in ap if k != "spec"}), flush=True)
        print("  spec in log: %s" % ap["spec"], flush=True)
        print("  CHECK_OK" if not bad else "  CHECK_MISMATCH: " + "; ".join(bad), flush=True)
        print("  vm memory (GiB): %s" % meminfo(), flush=True)
        bench = v.get("bench", ["story", "copy"])
        story, copy = [], []
        if "story" in bench:
            for seed in (1, 2):
                try:
                    r = trial(log, mid, story_prompt(seed), 48)
                except Exception as e:
                    print("  story trial %d failed: %s" % (seed, e), flush=True)
                    continue
                if r:
                    story.append(r)
                    print("  story %d: prompt %d tokens at %.1f t/s | generated %d tokens at %.1f t/s" % (seed, r["prompt_tokens"], r["prompt_tps"], r["gen_tokens"], r["gen_tps"]), flush=True)
                else:
                    print("  story %d: no timing lines in the log" % seed, flush=True)
        if "copy" in bench:
            for i in (1, 2):
                try:
                    r = trial(log, mid, COPY_PROMPT, 200)
                except Exception as e:
                    print("  copy trial %d failed: %s" % (i, e), flush=True)
                    continue
                if r:
                    copy.append(r)
                    print("  copy %d: prompt %d tokens at %.1f t/s | generated %d tokens at %.1f t/s %s" % (i, r["prompt_tokens"], r["prompt_tps"], r["gen_tokens"], r["gen_tps"], r["acc"] if r["acc"] else ""), flush=True)
                else:
                    print("  copy %d: no timing lines in the log" % i, flush=True)
        res = {"variant": name, "load_s": round(secs, 1), "applied": ap, "check": "ok" if not bad else "; ".join(bad),
               "cmdline": server_cmdline(),
               "story_prompt_tps": round(avg(story, "prompt_tps"), 2), "story_gen_tps": round(avg(story, "gen_tps"), 2),
               "copy_gen_tps": round(avg(copy, "gen_tps"), 2)}
        print("  RESULT %s: story prompt %.1f / gen %.1f t/s; copy gen %.1f t/s" % (name, res["story_prompt_tps"], res["story_gen_tps"], res["copy_gen_tps"]), flush=True)
        print("RESULT_JSON " + json.dumps(res), flush=True)


main()
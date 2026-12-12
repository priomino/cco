#!/usr/bin/env python3
"""apply_profile.py - apply an engine profile through Unsloth's API (runs inside the engine container).
Usage: python - /tmp/cco-profile.json   (script on stdin). Prints PROFILE_APPLIED on success.
Every load sends explicit values: Unsloth keeps the previous load's extra arguments when a load omits them."""
import glob
import json
import re
import sys
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"

profile = json.load(open(sys.argv[1], encoding="utf-8"))
name = profile.get("name", "?")
model_file = profile["model"]["file"]
extras = [str(x) for x in profile.get("extra_args", [])]
payload = {"model_path": "/models/" + model_file, "max_seq_length": int(profile.get("context", 32768)),
           "n_parallel": int(profile.get("parallel", 1)), "force_reload": True,
           "cache_type_kv": "f16", "n_batch": 2048, "n_ubatch": 512, "speculative_type": "off", "load_mode": "auto"}
payload.update(profile.get("load", {}))
if "--spec-type" in extras:
    payload.pop("speculative_type", None)  # the extras own the speculative setting
payload["llama_extra_args"] = extras

key = None
for p in glob.glob(KEY_GLOB):
    m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
    if m:
        key = m.group(0)
        break
if not key:
    sys.exit("no API key found")

req = urllib.request.Request(BASE + "/api/inference/load", data=json.dumps(payload).encode("utf-8"), method="POST",
                             headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
t0 = time.time()
try:
    with urllib.request.urlopen(req, timeout=900) as r:
        r.read()
except urllib.error.HTTPError as e:
    sys.exit("LOAD_FAILED HTTP %s: %s" % (e.code, e.read().decode("utf-8", "replace")[:600]))
except Exception as e:
    sys.exit("LOAD_FAILED %r" % (e,))
time.sleep(2)
logs = glob.glob(LOG_GLOB)
info = {}
if logs:
    import os
    txt = open(max(logs, key=os.path.getmtime), errors="replace").read()

    def first(pat, group=1):
        m = re.search(pat, txt)
        return m.group(group) if m else "?"
    info = {"threads": first(r"n_threads = (\d+) \(n_threads_batch = (\d+)\)", 1), "threads_batch": first(r"n_threads = (\d+) \(n_threads_batch = (\d+)\)", 2),
            "n_ctx": first(r"llama_context: n_ctx\s*=\s*(\d+)"), "kv": first(r"K \((\w+)\)"), "n_ubatch": first(r"n_ubatch\s*=\s*(\d+)")}
    spec = re.search(r"speculative implementation '([^']+)'", txt)
    info["spec"] = spec.group(1) if spec else "-"
print("PROFILE_APPLIED name=%s model=%s in %.0f s; applied: %s" % (name, model_file, time.time() - t0, info))
#!/bin/bash
# inspect-unsloth-live.sh - runs inside the RUNNING engine container (docker exec -i cco-engine-cpu bash -s).
SITE=$(find "$HOME/.unsloth/studio/unsloth_studio/lib" -maxdepth 3 -type d -name site-packages 2>/dev/null | head -1)
PY="$HOME/.unsloth/studio/unsloth_studio/bin/python"
[ -x "$PY" ] || PY=python3
K=$(cat /home/cco/.unsloth/studio/auth/.cli_api_key_cli_* 2>/dev/null | grep -o 'sk-unsloth-[A-Za-z0-9_-]*' | head -1)
export SITE K
echo "key found: $([ -n "$K" ] && echo yes || echo NO)"
"$PY" - <<'PYEOF'
import json, os, re, urllib.request
site = os.environ["SITE"]
key = os.environ.get("K", "")
base = "http://127.0.0.1:8888/api/inference"
src = open(site + "/studio/backend/routes/inference.py", encoding="utf-8").read()
def route_for(model):
    i = src.find("response_model = " + model)
    if i < 0:
        return None
    seg = src[max(0, i - 400):i + 40]
    found = re.findall(r'@router\.(get|post)\(\s*"([^"]+)"', seg)
    return found[-1] if found else None
def call(path):
    req = urllib.request.Request(base + path, headers={"Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.loads(r.read().decode("utf-8", "replace"))
    except Exception as e:
        return {"_error": repr(e)}
st_route = route_for("InferenceStatusResponse")
print("status route:", st_route)
if st_route:
    print("status (first 1800 chars):", json.dumps(call(st_route[1]))[:1800])
cat_route = route_for("LlamaFlagCatalogResponse")
print("flag catalog route:", cat_route)
if cat_route:
    cat = call(cat_route[1])
    if "_error" in cat:
        print("catalog call failed:", cat["_error"])
    else:
        flags = cat.get("flags", {})
        managed = cat.get("managed", [])
        print("flags documented: %d; managed (owned by Unsloth, rejected in extras): %d; switch flags: %d" % (len(flags), len(managed), len(cat.get("switch_flags", []))))
        print("max_bytes=%s windows_command_budget=%s default_parallel_slots=%s parallel_slots_clamped=%s probe_ok=%s" % (cat.get("max_bytes"), cat.get("windows_command_budget"), cat.get("default_parallel_slots"), cat.get("parallel_slots_clamped"), cat.get("probe_ok")))
        line = "  "
        for m in sorted(managed):
            if len(line) + len(m) + 1 > 112:
                print(line)
                line = "  "
            line += m + " "
        print(line)
        for f in ("-t", "--threads", "-tb", "--threads-batch", "--poll", "--prio", "--cpu-mask", "--cpu-strict", "--spec-type", "--parallel", "--cache-ram", "--numa"):
            print("  %-16s documented=%-5s managed=%s" % (f, f in flags, f in managed))
PYEOF
S="$SITE/unsloth_cli/commands/start.py"
echo "=== start.py: option declarations for the model and load knobs ==="
grep -n -E '"--model"|"--hf-repo"|"-hf"|"--speculative-type"|"--spec-draft-n-max"|"--parallel"|"--context-length"|"--max-seq-length"' "$S" | cut -c1-170 | head -14
echo "=== start.py lines 640-700 (load knobs) ==="
sed -n '640,700p' "$S" | cut -c1-170
echo "=== start.py lines 1225-1262 (load request construction) ==="
sed -n '1225,1262p' "$S" | cut -c1-170
echo LIVE_SCAN_DONE
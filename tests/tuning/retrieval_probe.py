#!/usr/bin/env python3
"""Retrieval probe: can the model read a specific line at various depths?

Runs inside the engine container via stdin:
    python - < depth lines...
"""
import json, re, sys, time, urllib.request, urllib.error

BASE = "http://127.0.0.1:8888"
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"


def read_key():
    import glob
    for p in glob.glob(KEY_GLOB):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("no API key found")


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


def line_in_file(lines, n):
    """Return the expected content of line n (1-indexed) from lines list."""
    if 1 <= n <= len(lines):
        return lines[n - 1]
    return None


def main():
    # Build fixture: 300 numbered lines
    lines = ["Record %04d: alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega." % i for i in range(1, 301)]
    text = "\n".join(lines)

    # Depths: line 30 (shallow), 150 (middle), 290 (deep)
    probes = [(30, lines[29]), (150, lines[149]), (290, lines[289])]

    results = []
    for depth_line, expected in probes:
        prompt = ("Here is a file with 300 numbered lines.\n\n%s\n\n"
                  "What does line %d say exactly? Reply with just that line's text." % (text, depth_line))
        r = http("/v1/chat/completions", {
            "model": "default", "messages": [{"role": "user", "content": prompt}],
            "max_tokens": 120, "temperature": 0.0,
        })
        content = ""
        try:
            content = r.get("choices", [{}])[0].get("message", {}).get("content", "")
        except Exception:
            content = str(r)
        ok = expected.lower() in content.lower() if expected else False
        results.append((depth_line, ok, content[:200]))

    print("=== RETRIEVAL PROBE ===")
    for depth_line, ok, snippet in results:
        print("  line %d: %s  %s" % (depth_line, "PASS" if ok else "FAIL", snippet.replace("\n", " ")[:120]))


main()

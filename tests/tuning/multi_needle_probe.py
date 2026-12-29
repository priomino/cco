#!/usr/bin/env python3
"""Multi-needle probe: can the model find records containing specific words?

Places ERROR/WARN/OK markers at known positions in the 300-line file, then asks
which records contain each marker. Runs inside the engine container via stdin.
"""
import json, re, sys, urllib.request, urllib.error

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


def main():
    lines = ["Record %04d: alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega." % i for i in range(1, 301)]

    # Place needles at known positions
    lines[29] = lines[29].replace("omega.", "OMEGA-needle.")          # line 30
    lines[149] = lines[149].replace("omega.", "ERROR-needle.")        # line 150
    lines[289] = lines[289].replace("omega.", "OK-needle.")           # line 290

    text = "\n".join(lines)

    prompts = {
        "ERROR": ("Here is a file with 300 numbered lines.\n\n%s\n\n"
                  "Which line numbers contain the word ERROR? Reply with just the numbers." % text),
        "OK": ("Here is a file with 300 numbered lines.\n\n%s\n\n"
               "Which line numbers contain the word OK? Reply with just the numbers." % text),
        "OMEGA": ("Here is a file with 300 numbered lines.\n\n%s\n\n"
                  "Which line numbers contain the word OMEGA? Reply with just the numbers." % text),
    }

    print("=== MULTI-NEEDLE PROBE ===")
    for marker, prompt in prompts.items():
        expected = {"ERROR": 150, "OK": 290, "OMEGA": 30}[marker]
        r = http("/v1/chat/completions", {
            "model": "default", "messages": [{"role": "user", "content": prompt}],
            "max_tokens": 120, "temperature": 0.0,
        })
        content = ""
        try:
            content = r.get("choices", [{}])[0].get("message", {}).get("content", "")
        except Exception:
            content = str(r)
        ok = str(expected) in content
        print("  %s (expect line %d): %s  %s" % (marker, expected, "PASS" if ok else "FAIL", content.replace("\n", " ")[:120]))


main()

#!/usr/bin/env python3
"""Check whether Qwen3.5-4B emits reasoning/thinking tokens via the real endpoint."""
import glob, json, re, sys, urllib.error, urllib.request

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
            return r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %s from %s: %s" % (e.code, path,
                        e.read().decode("utf-8", "replace")[:1000]))


body = {"model": "default", "messages": [{"role": "user", "content": "What is 2+2? Answer in one word."}],
        "max_tokens": 64, "temperature": 0, "stream": False}
r = http("POST", "/v1/chat/completions", body, timeout=900)
obj = json.loads(r)
content = obj.get("choices", [{}])[0].get("message", {}).get("content", "")
print("RESPONSE_CONTENT_START>>>")
print(content)
print("<<<RESPONSE_CONTENT_END")
print("FULL_RESPONSE_KEYS:", list(obj.keys()))
print("USAGE:", obj.get("usage", {}))
# Check for thinking tags
for tag in ["<thinking>", "</thinking>", "<reasoning>", "</reasoning>", "thinking", "reasoning"]:
    if tag.lower() in content.lower():
        print("WARNING: found '%s' in response content" % tag)

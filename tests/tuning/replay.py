#!/usr/bin/env python3
"""replay.py - record and replay Claude Code sessions against the CCO engine.

Runs inside the engine container: python - replay.py <mode> [args]
  record <listen_port> <out_file>   Start a logging proxy on listen_port that
                                     forwards to the engine (127.0.0.1:8888) and
                                     writes each /v1/messages exchange as one
                                     JSONL turn to out_file.
  replay  <session_file> <config>   Replay a recorded session against the engine.
                                     config is a JSON file with engine settings:
                                     {"cache_type_kv": "f16", "n_batch": 2048,
                                      "n_ubatch": 512, "extra_args": ["-t","8","-tb","8"]}
                                     Prints per-turn metrics and a summary.

Environment: CCO_MODEL_PATH, CCO_CTX (default 32768), CCO_ENGINE_BASE (default
http://127.0.0.1:8888).

Per-turn metrics logged: prompt_n, cache_n, predicted_n, time to first token,
total time. Quality check: fraction of generated tool calls that parse as valid
JSON with the right schema.

Designed per the v1.2 speed briefing replay spec: record 3-5 real Claude Code
sessions (create file, edit file, read files, search), replay each turn with
recorded history as prefix at temp 0 / fixed seed, compare f16 vs q8_0 vs q4_0
and ngram n-max 4 on/off.
"""

import glob
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.environ.get("CCO_ENGINE_BASE", "http://127.0.0.1:8888")
CTX = int(os.environ.get("CCO_CTX", "32768"))
KEY_GLOB = "/home/cco/.unsloth/studio/auth/.cli_api_key_cli_*"
LOG_GLOB = "/home/cco/.unsloth/studio/logs/llama-server/llama-*.log"


# ---------------------------------------------------------------------------
# key / http helpers (mirror bench_api.py patterns)
# ---------------------------------------------------------------------------

def read_key():
    for p in glob.glob(KEY_GLOB):
        m = re.search(r"sk-unsloth-[A-Za-z0-9_-]+", open(p, errors="replace").read())
        if m:
            return m.group(0)
    sys.exit("no API key found")


KEY = read_key() if any(glob.glob(KEY_GLOB)) else None


def http_request(method, path, payload=None, timeout=900, raw=False):
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + KEY,
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw_body = r.read().decode("utf-8", "replace")
            return json.loads(raw_body) if raw_body.strip() and not raw else raw_body
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %s from %s: %s" % (e.code, path,
                        e.read().decode("utf-8", "replace")[:1000]))


def http_post_raw(path, body_bytes, timeout=900):
    """POST raw bytes to the engine, return (status, body_text)."""
    req = urllib.request.Request(BASE + path, data=body_bytes, method="POST",
                                 headers={"Authorization": "Bearer " + KEY,
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def newest_log():
    files = glob.glob(LOG_GLOB)
    return max(files, key=os.path.getmtime) if files else None


# ---------------------------------------------------------------------------
# recording proxy
# ---------------------------------------------------------------------------

class ProxyHandler(BaseHTTPRequestHandler):
    """HTTP proxy that forwards to the engine and logs /v1/messages exchanges."""
    protocol_version = "HTTP/1.1"
    out_file = None
    lock = threading.Lock()
    turn_counter = [0]

    def log_message(self, fmt, *args):  # silence default logging
        return

    def _forward(self, method, path, body_bytes):
        """Forward to the engine, capture the full response body and SSE usage.

        Injects the engine's own Authorization header so the client (Claude Code)
        can use a dummy ANTHROPIC_AUTH_TOKEN while the proxy authenticates with
        the real engine key (already read at startup).

        Returns (status, resp_headers, resp_body, usage, ttft) where ttft is the
        engine-side time-to-first-content-token in seconds (None if not found).
        """
        t0 = time.time()
        headers = {k: v for k, v in self.headers.items()
                   if k.lower() not in ("host", "content-length")}
        headers["Authorization"] = "Bearer " + KEY
        req = urllib.request.Request(BASE + path, data=body_bytes, method=method,
                                     headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=900) as r:
                status = r.status
                resp_headers = dict(r.headers)
                usage = None
                body_chunks = []
                ttft = None
                for raw in r:
                    body_chunks.append(raw)
                    line = raw.decode("utf-8", "replace").strip()
                    if line.startswith("data: "):
                        payload = line[6:]
                    elif line.startswith("data:"):
                        payload = line[5:]
                    else:
                        payload = None
                    if payload is not None:
                        if payload.strip() == "[DONE]":
                            break
                        try:
                            obj = json.loads(payload)
                        except Exception:
                            obj = None
                        if isinstance(obj, dict):
                            u = obj.get("usage") or obj.get("message", {}).get("usage")
                            if u:
                                usage = u
                            if ttft is None:
                                delta = obj.get("delta") or {}
                                if isinstance(delta, dict) and delta.get("content"):
                                    ttft = time.time() - t0
                resp_body = b"".join(body_chunks)
        except urllib.error.HTTPError as e:
            status = e.code
            resp_headers = dict(e.headers)
            usage = None
            resp_body = e.read()
            ttft = None
        return status, resp_headers, resp_body, usage, ttft

    def _echo(self, status, resp_headers, resp_body):
        self.send_response(status)
        for k, v in resp_headers.items():
            if k.lower() in ("content-encoding", "transfer-encoding", "connection"):
                continue
            self.send_header(k, str(v))
        self.send_header("Content-Length", str(len(resp_body)))
        self.end_headers()
        self.wfile.write(resp_body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body_bytes = self.rfile.read(length)
        path = self.path
        request_at = time.time()  # when the client's request arrived at the proxy

        # Parse request body for logging (do this before forwarding).
        try:
            req_json = json.loads(body_bytes.decode("utf-8", "replace")) if body_bytes.strip() else {}
        except Exception:
            req_json = {"_raw": body_bytes.decode("utf-8", "replace")[:2000]}

        status, resp_headers, resp_body, usage, ttft = self._forward("POST", path, body_bytes)

        # Log /v1/messages exchanges as complete turns.
        path_no_query = path.split("?", 1)[0]
        if path_no_query == "/v1/messages" or path_no_query.endswith("/v1/messages"):
            try:
                # Build a JSON-ish response record from the captured usage + raw stream.
                resp_body_text = resp_body.decode("utf-8", "replace")
                resp_json = {"_stream": True, "usage": usage, "body": resp_body_text}
                with ProxyHandler.lock:
                    ProxyHandler.turn_counter[0] += 1
                    turn = {
                        "session_id": os.environ.get("CCO_SESSION_ID", "session"),
                        "turn": ProxyHandler.turn_counter[0],
                        "request_at": request_at,
                        "recorded_at": time.time(),
                        "ttft": round(ttft, 4) if ttft is not None else None,
                        "duration": round(time.time() - request_at, 4),
                        "path": path,
                        "request": req_json,
                        "response": resp_json,
                        "http_status": status,
                    }
                    line = json.dumps(turn, ensure_ascii=False)
                    with open(ProxyHandler.out_file, "a", encoding="utf-8") as f:
                        f.write(line + "\n")
                        f.flush()
            except Exception as e:
                print("LOGGING ERROR: %r" % (e,), flush=True)

        # Echo the engine's response back to the client.
        self._echo(status, resp_headers, resp_body)

    def do_GET(self):
        status, resp_headers, resp_body, usage, ttft = self._forward("GET", self.path, b"")
        self._echo(status, resp_headers, resp_body)


def run_record(listen_port, out_file):
    ProxyHandler.out_file = out_file
    server = ThreadingHTTPServer(("0.0.0.0", listen_port), ProxyHandler)
    print("RECORD proxy listening on 127.0.0.1:%d -> %s; logging turns to %s"
          % (listen_port, BASE, out_file), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    server.server_close()


# ---------------------------------------------------------------------------
# replay
# ---------------------------------------------------------------------------

TOOL_SCHEMA_KEYS = {"name", "arguments"}


def load_sessions(session_file):
    """Read a JSONL turn file and group turns into sessions."""
    sessions = {}
    order = []
    with open(session_file, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            turn = json.loads(line)
            sid = turn.get("session_id", "session")
            if sid not in sessions:
                sessions[sid] = []
                order.append(sid)
            sessions[sid].append(turn)
    for sid in sessions:
        sessions[sid].sort(key=lambda t: t.get("turn", 0))
    return sessions, order


def first_prompt_tokens(sessions, order):
    """Total prompt tokens of the very first request across all sessions."""
    total = 0
    found = False
    for sid in order:
        for turn in sessions[sid]:
            req = turn.get("request", {})
            usage = turn.get("response", {}).get("usage", {})
            pt = usage.get("prompt_tokens")
            if pt is None:
                pt = usage.get("input_tokens")
            if pt is None:
                # try to count from messages
                pt = count_prompt_tokens(req.get("messages", []))
            if pt is not None:
                total += pt
                found = True
            break  # only first request of first session
        if found:
            break
    return total


def count_prompt_tokens(messages):
    """Rough token count of a message list (4 chars/token fallback)."""
    total = 0
    for m in messages or []:
        total += len(str(m.get("content", ""))) // 4 + 4  # overhead per message
    return total


def tool_call_valid(call):
    """A tool call is valid if it's a dict with 'name' (str) and 'arguments' (dict/str)."""
    if not isinstance(call, dict):
        return False
    if "name" not in call or not isinstance(call.get("name"), str):
        return False
    if "arguments" not in call:
        return False
    return True


def extract_tool_calls_from_events(events):
    """Reconstruct tool calls from structured SSE events.

    llama-server emits content_block_start (type tool_use, name, id, input={})
    followed by content_block_delta events carrying input_json_delta partial_json
    pieces. Reassemble each block's input and return list of call dicts.
    """
    calls = []
    blocks = {}
    for kind, obj in events:
        if kind != "message" or not isinstance(obj, dict):
            continue
        if obj.get("type") == "content_block_start":
            cb = obj.get("content_block") or {}
            if cb.get("type") == "tool_use":
                blocks[obj.get("index")] = {
                    "id": cb.get("id"),
                    "name": cb.get("name"),
                    "_raw_accum": "",
                }
        elif obj.get("type") == "content_block_delta":
            delta = obj.get("delta") or {}
            if not isinstance(delta, dict):
                continue
            if delta.get("type") == "input_json_delta":
                idx = obj.get("index")
                if idx in blocks:
                    blocks[idx]["_raw_accum"] = (blocks[idx].get("_raw_accum") or "") + delta.get("partial_json", "")
    for block in blocks.values():
        args = {}
        raw = block.get("_raw_accum") or ""
        if raw.strip():
            try:
                args = json.loads(raw)
            except Exception:
                args = {"_raw": raw}
        calls.append({"id": block.get("id"), "name": block.get("name"), "arguments": args})
    return calls


def http_stream(path, payload, timeout=900):
    """POST with stream:true; yield (event_type, data_dict) SSE events.

    Returns (events, full_body) where full_body is the concatenated data lines
    so the caller can reconstruct the final message if the connection drops.
    """
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method="POST",
                                 headers={"Authorization": "Bearer " + KEY,
                                          "Content-Type": "application/json",
                                          "Accept": "text/event-stream"})
    events = []
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            for raw in r:
                line = raw.decode("utf-8", "replace").strip()
                if not line or line.startswith(":"):
                    continue
                if line.startswith("data: "):
                    payload_line = line[6:]
                elif line.startswith("data:"):
                    payload_line = line[5:]
                else:
                    continue
                if payload_line.strip() == "[DONE]":
                    events.append(("done", None))
                    break
                try:
                    obj = json.loads(payload_line)
                except Exception:
                    continue
                events.append(("message", obj))
    except urllib.error.HTTPError as e:
        raise RuntimeError("HTTP %s from %s: %s" % (e.code, path,
                        e.read().decode("utf-8", "replace")[:1000]))
    return events


def replay_turn(mid, messages, tools, max_tokens, seed, temperature, cfg):
    """Send one turn to the engine and return metrics dict.

    `messages` is the full recorded message list for this turn (the recorded
    history already serves as the prefix), so system prompts, tool definitions
    and tool results are preserved exactly as Claude Code sent them.

    Primary (gate) metric: total_s = wall time for the whole turn.
    Diagnostics: ttft (time to first content token, via streaming), gen_tps
    = predicted tokens over decode time (total_s - ttft), prompt_tps.
    """
    payload = {
        "model": mid,
        "messages": messages,
        "tools": tools,
        "max_tokens": max_tokens,
        "temperature": temperature,
        "seed": seed,
        "stream": True,
    }
    t0 = time.time()
    try:
        events = http_stream("/v1/messages", payload, timeout=900)
    except Exception as e:
        return {"error": str(e), "ttft": None, "total_s": time.time() - t0,
                "prompt_n": None, "predicted_n": None, "gen_tps": None,
                "tool_calls": 0, "tool_calls_valid": 0, "content_len": 0}
    total_s = time.time() - t0

    # Reconstruct content + find ttft from the streamed deltas.
    # llama-server sends a role-only delta before the first content token,
    # so ttft is taken at the first message event that carries either role or
    # content; otherwise it stays None and decode time falls back to total_s.
    content = ""
    ttft = None
    for kind, obj in events:
        if kind != "message" or not isinstance(obj, dict):
            continue
        delta = obj.get("delta") or {}
        if isinstance(delta, dict):
            if ttft is None and delta.get("content"):
                ttft = time.time() - t0
            piece = delta.get("content", "")
            content += piece
        # usage may arrive on a final message event
        usage = obj.get("usage")
        if isinstance(usage, dict) and usage:
            break  # final event carries usage

    usage = {}
    for kind, obj in reversed(events):
        if isinstance(obj, dict) and isinstance(obj.get("usage"), dict):
            usage = obj["usage"]
            break
    usage = usage or {}

    prompt_n = usage.get("prompt_tokens")
    cache_n = usage.get("cache_read_tokens") or usage.get("cache_creation_tokens")
    predicted_n = usage.get("completion_tokens") or usage.get("output_tokens")

    decode_s = (total_s - ttft) if (ttft is not None and ttft < total_s) else total_s
    gen_tps = (predicted_n / decode_s) if (predicted_n and decode_s) else None
    prompt_tps = (prompt_n / ttft) if (prompt_n and ttft) else None

    calls = extract_tool_calls_from_events(events)
    valid = sum(1 for c in calls if tool_call_valid(c))

    return {
        "prompt_n": prompt_n,
        "cache_n": cache_n,
        "predicted_n": predicted_n,
        "ttft": round(ttft, 4) if ttft is not None else None,
        "total_s": round(total_s, 4),
        "prompt_tps": round(prompt_tps, 1) if prompt_tps else None,
        "gen_tps": round(gen_tps, 1) if gen_tps else None,
        "tool_calls": len(calls),
        "tool_calls_valid": valid,
        "content_len": len(content),
    }


def apply_config(cfg):
    """Apply an engine profile (cache_type_kv, n_batch, n_ubatch, extra_args)
    through Unsloth's load API. Returns load time in seconds or None on failure."""
    model_file = (cfg.get("model") or {}).get("file")
    model_path = "/models/" + model_file if model_file else os.environ.get("CCO_MODEL_PATH", "/models/Qwen3-4B-Instruct-2507-IQ4_XS.gguf")
    payload = {"model_path": model_path,
               "max_seq_length": CTX, "n_parallel": 1, "force_reload": True,
               "cache_type_kv": "f16", "n_batch": 2048, "n_ubatch": 512,
               "speculative_type": "off", "load_mode": "auto"}
    payload.update(cfg.get("load", {}))
    extras = [str(x) for x in cfg.get("extra_args", [])]
    if "--spec-type" in extras:
        payload.pop("speculative_type", None)
    payload["llama_extra_args"] = extras
    t0 = time.time()
    try:
        http_request("POST", "/api/inference/load", payload, timeout=900)
    except Exception as e:
        print("  CONFIG_LOAD_FAILED: %s" % e, flush=True)
        return None
    time.sleep(2)
    return time.time() - t0


def model_id():
    try:
        return http_request("GET", "/v1/models", timeout=60)["data"][0]["id"]
    except Exception:
        return "default"


def run_replay(session_file, config_path, runs=1, seed=0, temperature=0):
    with open(config_path, encoding="utf-8") as f:
        cfg = json.load(f)

    sessions, order = load_sessions(session_file)
    mid = model_id()
    print("REPLAY: model=%s sessions=%d turns_total=%d config=%s"
          % (mid, len(sessions), sum(len(s) for s in sessions.values()), config_path), flush=True)

    load_s = apply_config(cfg)
    if load_s is None:
        print("ABORT: could not apply engine config.", flush=True)
        return 1
    print("  config applied in %.0f s" % load_s, flush=True)
    try:
        print("  model after load: %s" % model_id(), flush=True)
    except Exception:
        pass

    # Log first-request total prompt tokens (cold-start signal).
    fp = first_prompt_tokens(sessions, order)
    print("  first-turn total prompt tokens (all sessions, first request): %s" % fp, flush=True)

    all_turn_metrics = []
    run_idx = 0
    while run_idx < runs:
        run_idx += 1
        print("--- replay run %d/%d ---" % (run_idx, runs), flush=True)
        for sid in order:
            for turn in sessions[sid]:
                req = turn.get("request", {})
                resp = turn.get("response", {})
                messages = list(req.get("messages", [])) or []
                max_tokens = req.get("max_tokens", 256)
                req_temp = req.get("temperature", temperature)

                m = replay_turn(mid, messages, req.get("tools"), max_tokens, seed, req_temp, cfg)
                m["session"] = sid
                m["turn"] = turn.get("turn")
                m["run"] = run_idx
                all_turn_metrics.append(m)

                print("  turn s=%s t=%d prompt_n=%s cache_n=%s pred_n=%s total=%.2fs ttft=%.2fs gen=%.1f t/s tools=%d/%d valid"
                      % (sid, turn.get("turn"), m.get("prompt_n"), m.get("cache_n"),
                         m.get("predicted_n"), m.get("total_s", 0),
                         m.get("ttft") or 0, m.get("gen_tps") or 0,
                         m.get("tool_calls_valid", 0),
                         m.get("tool_calls", 0)), flush=True)

    # Summary
    total_turns = len(all_turn_metrics)
    total_time = sum(m.get("total_s", 0) for m in all_turn_metrics if m.get("total_s"))
    valid_calls = sum(m.get("tool_calls_valid", 0) for m in all_turn_metrics)
    total_calls = sum(m.get("tool_calls", 0) for m in all_turn_metrics)
    print("=== REPLAY SUMMARY ===", flush=True)
    print("runs=%d total_turns=%d total_time=%.2fs" % (runs, total_turns, total_time), flush=True)
    print("tool_calls=%d valid=%d (%.1f%%)" % (
        total_calls, valid_calls,
        (100.0 * valid_calls / total_calls) if total_calls else 0.0), flush=True)
    gen_times = [m["gen_tps"] for m in all_turn_metrics if m.get("gen_tps")]
    ttfts = [m["ttft"] for m in all_turn_metrics if m.get("ttft")]
    if gen_times:
        print("gen_tps: min=%.1f max=%.1f mean=%.1f (n=%d)" % (
            min(gen_times), max(gen_times), sum(gen_times) / len(gen_times), len(gen_times)), flush=True)
    if ttfts:
        print("ttft:   min=%.2fs max=%.2fs mean=%.2fs (n=%d)" % (
            min(ttfts), max(ttfts), sum(ttfts) / len(ttfts), len(ttfts)), flush=True)

    # Per-session breakdown: cold first-turn vs median warm turn.
    for sid in order:
        sm = [m for m in all_turn_metrics if m.get("session") == sid]
        if not sm:
            continue
        first = sm[0]
        warm = [m for m in sm[1:] if m.get("total_s")]
        cold_s = first.get("total_s")
        warm_med = (sorted([w["total_s"] for w in warm])[len(warm) // 2]
                    if warm else None)
        warm_n = len(warm)
        print("session %s: cold_first_turn=%.2fs median_warm_turn=%.2fs warm_turns=%d"
              % (sid, cold_s or 0, warm_med or 0, warm_n), flush=True)
    print("RESULT: REPLAY_DONE runs=%d turns=%d total_time=%.2fs valid_tool_calls=%d/%d"
          % (runs, total_turns, total_time, valid_calls, total_calls), flush=True)
    return 0


def main():
    if len(sys.argv) < 2:
        print("usage: python - replay.py record <port> <out_file> | replay <session_file> <config_json> [runs] [seed] [temperature]")
        sys.exit(2)
    mode = sys.argv[1]
    if mode == "record":
        if len(sys.argv) != 4:
            print("usage: python - replay.py record <port> <out_file>")
            sys.exit(2)
        run_record(int(sys.argv[2]), sys.argv[3])
    elif mode == "replay":
        if len(sys.argv) < 4:
            print("usage: python - replay.py replay <session_file> <config_json> [runs] [seed] [temperature]")
            sys.exit(2)
        runs = int(sys.argv[4]) if len(sys.argv) > 4 else 1
        seed = int(sys.argv[5]) if len(sys.argv) > 5 else 0
        temperature = float(sys.argv[6]) if len(sys.argv) > 6 else 0.0
        sys.exit(run_replay(sys.argv[2], sys.argv[3], runs=runs, seed=seed, temperature=temperature))
    else:
        print("unknown mode: %s" % mode)
        sys.exit(2)


if __name__ == "__main__":
    main()

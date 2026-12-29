#!/usr/bin/env python3
"""model_traits.py - read a GGUF header (no weights loaded) and emit a JSON
record describing the model architecture, MoE/MTP/hybrid traits, and thinking
+ tool-call markers. Used by Apply-CcoProfile / tune-profiles to refuse or
adjust unsafe flag combinations before a model is loaded.

Runs inside the engine container:
    python tests/tuning/model_traits.py /models/<file>.gguf [profile.json]

Prints one JSON object on stdout and a one-line summary to stderr.
"""
import json
import re
import sys

try:
    from gguf import GGUFReader  # only needed when reading real GGUF files
except Exception:
    GGUFReader = None  # tests patch this with a mock

if GGUFReader is None:
    def _missing_gguf(*a, **k):
        sys.exit("model_traits: gguf package unavailable")
    GGUFReader = _missing_gguf


def kv(r, key, default=None):
    f = r.get_field(key)
    if f is None:
        return default
    try:
        return f.contents()  # newer gguf-py
    except AttributeError:  # older: decode manually
        v = f.parts[f.data[0]]
        return bytes(v).decode() if f.types[0].name == "STRING" else v[0].item()


def _arch_key(arch, k):
    return arch + "." + k if arch else k


def detect(path):
    r = GGUFReader(path)
    arch = kv(r, "general.architecture")
    g = lambda k, d=None: kv(r, _arch_key(arch, k), d)

    names = [t.name for t in r.tensors]
    n_blocks = g("block_count", 0) or 0
    nextn = g("nextn_predict_layers", 0) or 0
    main_layers = n_blocks - nextn

    n_exp = g("expert_count", 0) or 0
    n_used = g("expert_used_count", 0) or 0

    nextn_bytes = sum(t.n_bytes for t in r.tensors if ".nextn." in t.name)
    exp_bytes = sum(t.n_bytes for t in r.tensors if "_exps" in t.name)
    all_bytes = sum(t.n_bytes for t in r.tensors)
    shared = all_bytes - exp_bytes - nextn_bytes
    active_bytes = shared + (exp_bytes * n_used / n_exp if n_exp else 0)

    hk = g("attention.head_count_kv")
    if isinstance(hk, (list, tuple)):
        attn_layers = sum(1 for x in hk[:main_layers] if x)
    else:
        # Count layers that have either a separate attn_k.weight or a fused
        # attn_qkv.weight tensor (both mean the layer is an attention layer).
        attn_idx = set()
        for n in names:
            if n.endswith(".attn_k.weight") or n.endswith(".attn_qkv.weight"):
                parts = n.split(".")
                if len(parts) > 1 and parts[1].isdigit():
                    attn_idx.add(int(parts[1]))
        attn_layers = len(attn_idx) or main_layers

    ctx = g("context_length", g("general.context_length"))
    emb = g("embedding_length", g("general.embedding_length"))
    chat_template = kv(r, "tokenizer.chat_template") or ""
    thinking = any(m in chat_template for m in ("enable_thinking", "<think>", "<|think|>"))
    tool_markers = [m for m in ("<tool_call>", "<|tool_call_start|>") if m in chat_template]
    needs_reasoning_replay = bool(re.search(r"<\|channel\|>", chat_template) or "reasoning_replay" in chat_template.lower())

    return {
        "path": path,
        "arch": arch,
        "name": kv(r, "general.name"),
        "license": kv(r, "general.license"),
        "main_layers": int(main_layers),
        "mtp_layers": int(nextn),
        "has_mtp": bool(nextn > 0 or any(".nextn." in n for n in names)),
        "mtp_only_file": bool(nextn > 0 and not any(n.startswith("blk.0.") for n in names)),
        "is_moe": bool(n_exp > 1),
        "expert_count": int(n_exp),
        "expert_used": int(n_used),
        "shared_bytes": int(shared),
        "expert_bytes": int(exp_bytes),
        "mtp_head_bytes": int(nextn_bytes),
        "active_bytes": float(active_bytes),
        "all_bytes": int(all_bytes),
        "attn_layers": int(attn_layers),
        "hybrid": bool(attn_layers < main_layers),
        "sliding_window": int(g("attention.sliding_window", 0) or 0),
        "ssm_state_size": int(g("ssm.state_size", 0) or 0),
        "ctx_train": int(ctx) if ctx else None,
        "embedding_length": int(emb) if emb else None,
        "thinking": bool(thinking),
        "tool_markers": tool_markers,
        "needs_reasoning_replay": bool(needs_reasoning_replay),
    }


def summary_line(t):
    return ("arch=%s moe=%s/%s active=%.2fGiB mtp=%d hybrid=%s/%d sliding=%s thinking=%s reasoning_replay=%s"
            % (t["arch"], t["expert_used"], t["expert_count"],
               t["active_bytes"] / (1024 ** 3), t["mtp_layers"],
               t["attn_layers"], t["main_layers"], t["sliding_window"], t["thinking"], t["needs_reasoning_replay"]))


def _spec_type(extra_args, load):
    for i, a in enumerate(extra_args):
        if a in ("--spec-type", "-st") and i + 1 < len(extra_args):
            return extra_args[i + 1]
    return load.get("speculative_type", "off")


def _np_value(extra_args):
    for i, a in enumerate(extra_args):
        if a in ("-np", "--num-prompts") and i + 1 < len(extra_args):
            try:
                return int(extra_args[i + 1])
            except ValueError:
                return 1
    return 1


def policy(t, profile):
    """Return (errors, warnings) for a traits record + profile dict."""
    errors = []
    warnings = []
    extra_args = list(profile.get("extra_args", []) or [])
    load = profile.get("load", {}) or {}
    spec_type = _spec_type(extra_args, load)

    # MTP-only file as the main model -> error
    if t["mtp_only_file"]:
        errors.append("mtp_only_file: %s is an MTP draft head only, not a main model" % t["path"])

    # draft-mtp requested but no MTP head -> error
    if spec_type == "draft-mtp" and not t["has_mtp"]:
        errors.append("draft-mtp requested but model %s has no MTP head" % t["path"])

    # draft-mtp with -np above 1 or --mmproj -> error (llama.cpp doesn't pair them)
    np_val = _np_value(extra_args)
    mmproj = "--mmproj" in extra_args
    if spec_type == "draft-mtp" and (np_val > 1 or mmproj):
        errors.append("draft-mtp cannot be paired with -np/--num-prompts > 1 or --mmproj in this build")

    # has_mtp but no speculation requested -> default off; mtp_head_bytes not in load estimate
    if t["has_mtp"] and spec_type == "off":
        warnings.append("model %s has an MTP head (%d layers) but speculation is off; "
                        "mtp_head_bytes=%.1f MiB (add to memory estimate when enabling)"
                        % (t["path"], t["mtp_layers"], t["mtp_head_bytes"] / (1024 * 1024)))

    # MoE + speculation -> warn, require allow_spec_on_moe: true
    if t["is_moe"] and spec_type != "off":
        warnings.append("MoE model %s with speculation %s: verified-token traffic grows; "
                        "set allow_spec_on_moe: true in the profile" % (t["path"], spec_type))
        if not profile.get("allow_spec_on_moe"):
            errors.append("MoE model %s: speculation requested but allow_spec_on_moe is not true" % t["path"])

    # MoE -> requires Phase 0 speed screen + VM memory-fit before shippable
    if t["is_moe"]:
        warnings.append("MoE model %s: requires Phase 0 speed screen result and VM memory-fit "
                        "check before the profile is shippable" % t["path"])

    # Hybrid -> require cache tests; speculation off by default
    if t["hybrid"]:
        warnings.append("hybrid model %s (%d/%d attention layers): requires history-mutation + "
                        "side-request cache tests; speculation off by default"
                        % (t["path"], t["attn_layers"], t["main_layers"]))
        if spec_type != "off":
            errors.append("hybrid model %s: speculation must be disabled by default (found %s)"
                          % (t["path"], spec_type))

    # Thinking-capable -> disable thinking at load, log output tokens per turn
    if t["thinking"]:
        warnings.append("thinking-capable model %s: disable thinking at load and log output tokens per turn" % t["path"])

    # Interleaved-reasoning models (e.g. gpt-oss Harmony) must round-trip
    # reasoning through tool-turns or llama.cpp rejects the call with a
    # "does not match the expected peg-native format" error. Refuse to mark
    # the profile shippable until a multi-turn tool loop passes cleanly.
    if t["needs_reasoning_replay"]:
        errors.append("interleaved-reasoning model %s: needs_reasoning_replay; refuse to mark shippable until a multi-turn tool loop passes with no parse errors" % t["path"])

    return errors, warnings


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: model_traits.py <gguf-path> [out-json] [profile-json]")
    path = sys.argv[1]
    t = detect(path)
    # arg2 (if present) is the output path where the caller wants the JSON record;
    # arg3 (if present) is an optional profile to evaluate against.
    out_path = sys.argv[2] if len(sys.argv) >= 3 else None
    profile = {}
    if len(sys.argv) >= 4:
        try:
            with open(sys.argv[3], encoding="utf-8") as f:
                profile = json.load(f)
        except Exception:
            profile = {}
    errors, warnings = policy(t, profile)
    out = {"traits": t, "errors": errors, "warnings": warnings,
           "summary_line": summary_line(t)}
    text = json.dumps(out, ensure_ascii=False, indent=2)
    if out_path:
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(text)
    else:
        print(text)
    print(summary_line(t), file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())

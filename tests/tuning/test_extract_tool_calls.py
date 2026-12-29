#!/usr/bin/env python3
"""Regression test for extract_tool_calls_from_events in tests/tuning/replay.py.

Feeds a recorded SSE sample (tool_use blocks reassembled from input_json_delta
pieces, exactly as llama-server emits them) through the extractor and asserts
the tool calls are recovered with correct names and argument keys.

Usage: python - tests/tuning/test_extract_tool_calls.py
"""
import json
import sys

sys.path.insert(0, "tests/tuning")
from replay import extract_tool_calls_from_events, tool_call_valid  # noqa: E402


def make_events():
    """Build a synthetic SSE event stream mirroring the recorded baseline."""
    events = []
    events.append(("message", {"type": "content_block_start", "index": 0,
                               "content_block": {"type": "tool_use",
                                                "id": "toolu_1",
                                                "name": "Bash",
                                                "input": {}}}))
    for piece in ['{', '"command": ', '"cat /tmp/x"', '}']:
        events.append(("message", {"type": "content_block_delta", "index": 0,
                                   "delta": {"type": "input_json_delta",
                                             "partial_json": piece}}))
    events.append(("message", {"type": "content_block_stop", "index": 0}))
    events.append(("message", {"type": "message_delta", "delta": {},
                               "usage": {"output_tokens": 40}}))
    return events


def main():
    events = make_events()
    calls = extract_tool_calls_from_events(events)

    assert len(calls) == 1, "expected 1 tool call, got %d" % len(calls)
    call = calls[0]
    assert call["id"] == "toolu_1", "wrong id: %r" % (call["id"],)
    assert call["name"] == "Bash", "wrong name: %r" % (call["name"],)
    assert call["arguments"] == {"command": "cat /tmp/x"}, "wrong args: %r" % (call["arguments"],)
    assert tool_call_valid(call), "call should be valid"

    # Empty stream yields no calls, not an error.
    assert extract_tool_calls_from_events([]) == []

    print("RESULT: EXTRACT_TOOL_CALLS_OK PASS")


if __name__ == "__main__":
    main()

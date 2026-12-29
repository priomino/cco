"""Fixture tests for model_traits.py trait detection and policy.

Needs no GGUF files: patches GGUFReader with a mock returning a controlled
chat template. Covers:
  - plain Qwen template -> needs_reasoning_replay False
  - <|channel|> template -> needs_reasoning_replay True
  - reasoning_replay template -> needs_reasoning_replay True
  - policy refuses shippable when needs_reasoning_replay is True
"""
import sys
from unittest.mock import MagicMock, patch

sys.path.insert(0, "tests/tuning")
import model_traits


class _Field:
    def __init__(self, value):
        self.value = value

    def contents(self):
        return self.value


def _make_reader(chat_template, arch="llama"):
    r = MagicMock()
    store = {
        "general.architecture": arch,
        "tokenizer.chat_template": chat_template,
    }

    def get_field(key):
        return _Field(store.get(key))

    r.get_field.side_effect = get_field
    r.tensors = []
    return r


def test_plain_qwen_template_no_reasoning_replay():
    tmpl = "{% for message in messages %}{{ message.content }}{% endfor %}"
    with patch("model_traits.GGUFReader", return_value=_make_reader(tmpl)):
        t = model_traits.detect("/fake/qwen.gguf")
    assert t["needs_reasoning_replay"] is False


def test_channel_template_sets_reasoning_replay():
    tmpl = "{% set channel = '<|channel|>' %}{{ channel }}"
    with patch("model_traits.GGUFReader", return_value=_make_reader(tmpl)):
        t = model_traits.detect("/fake/gpt-oss.gguf")
    assert t["needs_reasoning_replay"] is True


def test_reasoning_replay_template_sets_reasoning_replay():
    tmpl = "{% if reasoning_replay %}{{ reasoning_replay }}{% endif %}"
    with patch("model_traits.GGUFReader", return_value=_make_reader(tmpl)):
        t = model_traits.detect("/fake/gpt-oss.gguf")
    assert t["needs_reasoning_replay"] is True


def test_needs_reasoning_replay_refuses_shippable():
    t = {
        "needs_reasoning_replay": True,
        "path": "/fake/gpt-oss.gguf",
        "is_moe": False,
        "has_mtp": False,
        "mtp_only_file": False,
        "hybrid": False,
        "thinking": False,
        "mtp_layers": 0,
        "mtp_head_bytes": 0,
    }
    errors, warnings = model_traits.policy(t, {})
    assert any("needs_reasoning_replay" in e for e in errors), errors


def test_plain_template_shippable_by_policy():
    t = {
        "needs_reasoning_replay": False,
        "path": "/fake/qwen.gguf",
        "is_moe": False,
        "has_mtp": False,
        "mtp_only_file": False,
        "hybrid": False,
        "thinking": False,
        "mtp_layers": 0,
        "mtp_head_bytes": 0,
    }
    errors, warnings = model_traits.policy(t, {})
    assert errors == [], errors

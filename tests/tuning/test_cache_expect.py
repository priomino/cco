"""Unit tests for tests/tuning/lib/cache_expect.py."""
import sys

sys.path.insert(0, "tests/tuning/lib")
import cache_expect


def test_first_diff_at_start():
    assert cache_expect.first_diff_token("hello world", "goodbye world") == 0


def test_first_diff_in_middle():
    assert cache_expect.first_diff_token("a b c d", "a b x d") == 2


def test_first_diff_at_end():
    assert cache_expect.first_diff_token("a b c", "a b c d") == 3


def test_identical_returns_full_length():
    assert cache_expect.first_diff_token("a b c", "a b c") == 3


def test_first_empty_returns_none():
    assert cache_expect.first_diff_token("", "a b c") is None


def test_second_empty_returns_none():
    assert cache_expect.first_diff_token("a b c", "") is None

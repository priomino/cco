"""Unit tests for tests/tuning/lib/grading.py.

No model or engine needed: pure grading logic.
"""
import sys

sys.path.insert(0, "tests/tuning/lib")
import grading


def test_count_standalone_matches_exact():
    assert grading.graded("The answer is 300", 300)["count_ok"] is True


def test_count_rejects_1300_and_3000():
    assert grading.graded("The answer is 1300", 300)["count_ok"] is False
    assert grading.graded("The answer is 3000", 300)["count_ok"] is False


def test_count_rejects_wrong_number():
    assert grading.graded("The answer is 150", 300)["count_ok"] is False


def test_payload_matches_without_label():
    answer = "300. Line 0150 says alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega."
    payload = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega."
    g = grading.graded(answer, 300, payload=payload)
    assert g["count_ok"] is True
    assert g["payload_ok"] is True


def test_payload_fails_when_only_label_present():
    answer = "300. Line 0150 is Record 0150: some other text."
    payload = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega."
    g = grading.graded(answer, 300, payload=payload)
    assert g["count_ok"] is True
    assert g["payload_ok"] is False


def test_payload_none_always_true():
    assert grading.graded("300 anything", 300)["payload_ok"] is True


def test_count_none_is_always_true():
    assert grading.graded("anything at all", None)["count_ok"] is True


def test_count_ok_false_when_payload_fails():
    answer = "300 alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega."
    payload = "completely different payload text"
    g = grading.graded(answer, 300, payload=payload)
    assert g["count_ok"] is True
    assert g["payload_ok"] is False


def test_passes_threshold():
    ok, frac = grading.passes(5, 4, 6)
    assert ok is True
    assert frac == 5 / 6


def test_passes_below_threshold():
    ok, frac = grading.passes(3, 4, 6)
    assert ok is False
    assert frac == 0.5

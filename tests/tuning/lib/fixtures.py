"""Seeded fixture generators for tuning probes.

Builds deterministic text files (numbered records) used by the retrieval,
multi-needle, count and steering probes so every model is evaluated against
identical input.
"""
import re

WORD_SEQUENCE = (
    "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu "
    "xi omicron pi rho sigma tau upsilon phi chi psi omega"
)


def record_line(n):
    return "Record %04d: %s." % (n, WORD_SEQUENCE)


def numbered_file(n_lines=300):
    """Return a newline-joined file of n_lines numbered records (1-indexed)."""
    return "\n".join(record_line(i) for i in range(1, n_lines + 1))


def numbered_file_with_needles(n_lines=300, needles=None):
    """Return a numbered file with marker words replacing 'omega.' at given lines.

    needles: dict mapping line number (1-indexed) -> marker word.
    Returns (text, {marker: line_number}).
    """
    needles = needles or {}
    lines = []
    marker_line = {}
    for i in range(1, n_lines + 1):
        line = record_line(i)
        if i in needles:
            marker = needles[i]
            line = re.sub(r"\bomega\.\s*$", marker + ".", line)
            marker_line[marker] = i
        lines.append(line)
    return "\n".join(lines), marker_line


def token_count(text):
    """Approximate token count: ~4 chars per token, matching the fixture math."""
    return len(text) // 4


def size_for_tokens(target_tokens):
    """Return a line count whose rendered file is approximately target_tokens."""
    return max(1, target_tokens * 4 // len(record_line(1)))

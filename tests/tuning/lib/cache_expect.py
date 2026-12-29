"""Compute the expected reusable KV tokens from the first differing token.

Tokenizes two rendered prompts with a simple whitespace tokenizer (matching
the fixture's ~4 chars/token approximation) and finds the first differing
token index. Everything before that index is reusable; everything after is
re-evaluated.
"""


def _tokens(text):
    return text.split()


def first_diff_token(prompt_a, prompt_b):
    """Return the index of the first differing token between two prompts.

    Tokens are compared positionally. Returns the number of tokens that are
    identical before the first difference (i.e. the expected reusable prefix
    length), or None if one prompt is empty.
    """
    ta = _tokens(prompt_a)
    tb = _tokens(prompt_b)
    if not ta or not tb:
        return None
    n = min(len(ta), len(tb))
    for i in range(n):
        if ta[i] != tb[i]:
            return i
    return n

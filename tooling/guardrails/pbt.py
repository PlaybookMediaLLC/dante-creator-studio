"""Zero-dependency deterministic seeded property-based testing & shrinking engine.

Provides reproducible randomized generation and deterministic shrinking so
Python security, parser, and migration suites run without third-party packages.
"""

from __future__ import annotations

import random
import string
from typing import Callable, TypeVar

T = TypeVar("T")


def shrink_string(value: str, predicate_fails: Callable[[str], bool]) -> str:
    """Deterministically shrink a failing string toward a minimal counterexample."""
    current = value
    improved = True
    while improved and len(current) > 0:
        improved = False
        # Try halving first for fast O(log N) reduction.
        if len(current) >= 2:
            mid = len(current) // 2
            for candidate in (current[:mid], current[mid:]):
                if predicate_fails(candidate):
                    current = candidate
                    improved = True
                    break
            if improved:
                continue
        # Try single-character deletions.
        for idx in range(len(current)):
            candidate = current[:idx] + current[idx + 1 :]
            if predicate_fails(candidate):
                current = candidate
                improved = True
                break
    return current


def forall(
    generator: Callable[[random.Random], T],
    prop: Callable[[T], None],
    *,
    examples: int = 150,
    seed: int = 20261207,
    shrink: Callable[[T, Callable[[T], bool]], T] | None = None,
) -> None:
    """Execute a property across deterministic seeded inputs, shrinking on failure."""
    rng = random.Random(seed)
    for case_idx in range(examples):
        sample = generator(rng)
        try:
            prop(sample)
        except AssertionError as exc:
            minimal = sample
            if shrink is not None:
                def _fails(cand: T) -> bool:
                    try:
                        prop(cand)
                        return False
                    except AssertionError:
                        return True
                minimal = shrink(sample, _fails)
            raise AssertionError(
                f"Property failed on seed={seed}, case={case_idx}, minimal={minimal!r}: {exc}"
            ) from exc


def gen_adversarial_url_suffix(rng: random.Random) -> str:
    alphabet = string.ascii_letters + string.digits + "/.-_%@:?#\\&;"
    tokens = [
        "..",
        "%2e%2e",
        "%2f",
        "%5c",
        "\\",
        ":8443",
        ":99999",
        ":abc",
        "user:pass@",
        "&#46;&#46;",
        "<script>",
        "\u202e",
        "evil.example.com",
    ]
    if rng.random() < 0.6:
        return "".join(rng.choices(tokens, k=rng.randint(1, 3)))
    return "".join(rng.choices(alphabet, k=rng.randint(1, 32)))

#!/usr/bin/env python3
"""Z3 SMT Formal Proofs for Dante for Creators critical policies & timeline arithmetic.

Proves mathematical invariants across infinite domains (not bounded finite-state search):
1. RoughCutBuilder interval ordering, strict non-overlap & rational FCPXML positive duration.
2. SectionRuntimeBudget bar-layout width conservation & non-negativity.
3. DirectorServer two-tier authorization matrix (proves hardened policy UNSAT for
   privilege escalation AND synthesizes a concrete SAT counterexample for unhardened RISK-011).
"""

from __future__ import annotations

import json
from typing import Any

import z3  # type: ignore[import-untyped]


def prove_rough_cut_intervals() -> dict[str, Any]:
    """Prove frame-quantized RoughCutBuilder intervals are strictly non-overlapping and FCPXML rational durations > 0."""
    s = z3.Solver()
    source_frames = z3.Int("source_frames")
    fps_num = z3.Int("fps_num")
    fps_den = z3.Int("fps_den")
    # Model 3 consecutive kept intervals quantized to integer frame indices (exact FCPXML k*fps_den/fps_num)
    start_frames = [z3.Int(f"start_frame_{i}") for i in range(3)]
    end_frames = [z3.Int(f"end_frame_{i}") for i in range(3)]

    s.add(source_frames >= 3)
    s.add(fps_num > 0, fps_den > 0)
    frame_dur = z3.ToReal(fps_den) / z3.ToReal(fps_num)
    source_duration = z3.ToReal(source_frames) * frame_dur

    # Preconditions enforced by RoughCutBuilder.build() after clamping & frame quantization
    for i in range(3):
        s.add(start_frames[i] >= 0)
        s.add(end_frames[i] <= source_frames)
        s.add(end_frames[i] - start_frames[i] >= 1)  # minimum 1 quantized frame per kept clip
    for i in range(2):
        s.add(end_frames[i] <= start_frames[i + 1])  # sorted & non-overlapping

    starts = [z3.ToReal(sf) * frame_dur for sf in start_frames]
    ends = [z3.ToReal(ef) * frame_dur for ef in end_frames]
    total_kept = z3.Sum([ends[i] - starts[i] for i in range(3)])
    total_kept_frames = z3.Sum([end_frames[i] - start_frames[i] for i in range(3)])

    # Negate safety property: seek counterexample where overlap, non-positive rational duration, or total > source
    violation = z3.Or(
        *[ends[i] <= starts[i] for i in range(3)],
        *[starts[i + 1] < ends[i] for i in range(2)],
        total_kept_frames <= 0,
        total_kept_frames > source_frames,
        total_kept <= 0,
        total_kept > source_duration,
    )
    s.add(violation)
    result = s.check()
    passed = result == z3.unsat
    return {
        "proof": "rough_cut_intervals_and_fcpxml_rational_duration",
        "expected": "unsat",
        "actual": str(result),
        "passed": passed,
    }


def prove_section_runtime_budget_layout() -> dict[str, Any]:
    """Prove SectionRuntimeBudget normalized bar widths are non-negative and conserve container width."""
    s = z3.Solver()
    container_w = z3.Real("container_w")
    durs = [z3.Real(f"dur_{i}") for i in range(4)]

    s.add(container_w > 0)
    for d in durs:
        s.add(d >= 0)
    total_dur = z3.Sum(durs)
    s.add(total_dur > 0)

    widths = [(d / total_dur) * container_w for d in durs]
    sum_w = z3.Sum(widths)

    # Negate safety property: any negative width, any width > container, or sum != container_w
    violation = z3.Or(
        *[w < 0 for w in widths],
        *[w > container_w for w in widths],
        sum_w != container_w,
    )
    s.add(violation)
    result = s.check()
    passed = result == z3.unsat
    return {
        "proof": "section_runtime_budget_width_conservation",
        "expected": "unsat",
        "actual": str(result),
        "passed": passed,
    }


def prove_director_auth_matrix() -> dict[str, Any]:
    """Prove hardened DirectorServer two-tier policy UNSAT for escalation + unhardened RISK-011 SAT counterexample."""
    # Tiers: 0 = disconnected, 1 = unauth, 2 = webDirector, 3 = studioRemotePIN
    # Commands: 0 = webAllowed (setText/updateText), 1 = pinOnly (syncScripts/listScripts/startScript/speakProducerCue)
    s_safe = z3.Solver()
    tier = z3.Int("tier")
    cmd = z3.Int("cmd")
    http_included = z3.Bool("http_included")
    executed = z3.Bool("executed")

    s_safe.add(tier >= 0, tier <= 3)
    s_safe.add(cmd >= 0, cmd <= 1)

    # Hardened DirectorServer authorization predicate:
    # - cmd == 1 (PIN-only) requires tier == 3 (studioRemotePIN)
    # - cmd == 0 (webAllowed) requires (tier == 3) OR (tier == 2 AND http_included)
    allowed_hardened = z3.If(
        cmd == 1,
        tier == 3,
        z3.Or(tier == 3, z3.And(tier == 2, http_included)),
    )
    s_safe.add(executed == allowed_hardened)

    # Negate security invariants:
    # 1) Unauthenticated (tier <= 1) executes any command
    # 2) webDirector (tier == 2) executes PIN-only command (cmd == 1)
    # 3) webDirector executes any command while http_included is False
    security_breach = z3.And(
        executed,
        z3.Or(
            tier <= 1,
            z3.And(tier == 2, cmd == 1),
            z3.And(tier == 2, z3.Not(http_included)),
        ),
    )
    s_safe.add(security_breach)
    res_safe = s_safe.check()

    # Deliberately unhardened matrix (RISK-011: omits `http_included` check on webDirector):
    s_buggy = z3.Solver()
    tier_b = z3.Int("tier")
    cmd_b = z3.Int("cmd")
    http_b = z3.Bool("http_included")
    exec_b = z3.Bool("executed")
    s_buggy.add(tier_b >= 0, tier_b <= 3, cmd_b >= 0, cmd_b <= 1)
    allowed_buggy = z3.If(cmd_b == 1, tier_b == 3, z3.Or(tier_b == 3, tier_b == 2))
    s_buggy.add(exec_b == allowed_buggy)
    s_buggy.add(z3.And(exec_b, tier_b == 2, z3.Not(http_b)))
    res_buggy = s_buggy.check()
    counterexample = str(s_buggy.model()) if res_buggy == z3.sat else None

    return {
        "proof": "director_server_two_tier_auth_matrix",
        "hardened_expected": "unsat",
        "hardened_actual": str(res_safe),
        "risk_011_buggy_expected": "sat",
        "risk_011_buggy_actual": str(res_buggy),
        "risk_011_counterexample": counterexample,
        "passed": (res_safe == z3.unsat and res_buggy == z3.sat),
    }


def run_all_smt_proofs() -> dict[str, Any]:
    proofs = [
        prove_rough_cut_intervals(),
        prove_section_runtime_budget_layout(),
        prove_director_auth_matrix(),
    ]
    passed = all(p["passed"] for p in proofs)
    return {
        "suite": "z3_smt_proofs",
        "passed": passed,
        "proofs": proofs,
    }


def main() -> int:
    report = run_all_smt_proofs()
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

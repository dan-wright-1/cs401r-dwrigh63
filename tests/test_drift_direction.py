"""Local check of drift_direction() before paying for a processing job (Lab 6).

Runs without Evidently installed: the module's evidently imports are stubbed,
because only the pure comparison logic is under test here.

    python -m pytest tests/test_drift_direction.py -v
"""

import math
import sys
import types
from pathlib import Path

import pytest

# Stub the evidently imports at the top of evidently_drift.py.
_ev = types.ModuleType("evidently")
_ev.Dataset = _ev.DataDefinition = _ev.Report = object
_ev_metrics = types.ModuleType("evidently.metrics")
_ev_metrics.ValueDrift = _ev_metrics.DriftedColumnsCount = object
sys.modules.setdefault("evidently", _ev)
sys.modules.setdefault("evidently.metrics", _ev_metrics)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "monitoring"))

from evidently_drift import DRIFT_PLAN, DISTANCE_METHODS, PVALUE_METHODS, drift_direction  # noqa: E402

# The handout's synthetic measurements (n_ref=2000, n_cur=800):
# (mean shift, ks p-value, psi statistic, drifted at the handout's 0.2 / 0.05)
SYNTHETIC = [
    (0,  0.272552, 0.0235, False),
    (2,  0.000000, 0.0472, None),   # KS says drift, PSI says not yet
    (5,  0.000000, 0.2757, True),
    (15, 0.000000, 2.3176, True),
]


@pytest.mark.parametrize("shift,ks_p,psi,_", SYNTHETIC)
def test_ks_is_a_pvalue_drift_when_below(shift, ks_p, psi, _):
    assert drift_direction("ks", ks_p, 0.05) is (shift > 0)


@pytest.mark.parametrize("shift,ks_p,psi,_", SYNTHETIC)
def test_psi_is_a_statistic_drift_when_above(shift, ks_p, psi, _):
    assert drift_direction("psi", psi, 0.2) is (shift >= 5)


def test_the_trap_maximal_drift_is_not_reported_clean():
    # p = 0.0 is maximal KS drift; a single `value > threshold` calls it clean.
    assert drift_direction("ks", 0.0, 0.05) is True
    assert drift_direction("ks", 0.0, 0.01) is True


def test_our_thresholds():
    assert drift_direction("ks", 0.02, 0.01) is False   # significant at 0.05, not at 0.01
    assert drift_direction("ks", 0.005, 0.01) is True
    assert drift_direction("psi", 0.19, 0.2) is False
    assert drift_direction("psi", 0.21, 0.2) is True


def test_method_name_is_case_insensitive():
    assert drift_direction("PSI", 0.3, 0.2) is True
    assert drift_direction("KS", 0.001, 0.01) is True


def test_unknown_method_refuses_to_guess():
    with pytest.raises(ValueError, match="unknown drift method"):
        drift_direction("chisquare", 0.001, 0.05)


def test_nan_is_an_error_not_a_clean_result():
    with pytest.raises(ValueError, match="NaN"):
        drift_direction("psi", math.nan, 0.2)


def test_every_planned_method_has_a_direction():
    for feature, (method, threshold) in DRIFT_PLAN.items():
        assert method in DISTANCE_METHODS | PVALUE_METHODS, feature
        assert 0 < threshold < 1, feature

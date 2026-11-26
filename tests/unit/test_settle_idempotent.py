"""Regression: the settle job must not re-score predictions that already have an outcome.

Production symptom (found by external audit): WatchPredictions rows are never marked
settled, so ``status='pending' ORDER BY created_at LIMIT 200`` re-selected the same 200
rows on every run, inserting ~4,400 duplicate PredictionOutcomes rows per day.
"""
from __future__ import annotations

import re
from datetime import UTC, datetime, timedelta
from types import SimpleNamespace

import pytest

from jobs import settle_watch_predictions as job
from schemas.navigation_signal import NavigationSignal
from tests.unit.payloads import navigation_signal_payload
from tests.unit.test_watch_settlement import (
    AFTER_WINDOW,
    PRED_CREATED,
    _prediction,
    _source_signal,
)


def _row(n: int, created: datetime) -> dict:
    p = _prediction(
        id=f"watchpred_{n:03d}",
        source_signal_id=f"navsig_{n:03d}",
        idempotency_key=f"key{n:03d}",
        created_at=created.isoformat(),
    )
    row = p.model_dump(mode="json")
    row["status"] = "pending"
    return row


class FakeReader:
    """Emulates the three SELECTs the job issues, against in-memory tables."""

    def __init__(self, watch_rows, outcomes_ids):
        self.watch_rows = watch_rows          # list[dict], append-only, never marked settled
        self.outcome_ids = outcomes_ids       # shared mutable list standing in for PredictionOutcomes.id

    def select(self, sql):
        if "FROM WatchPredictions" in sql:
            limit = int(re.search(r"LIMIT (\d+)", sql).group(1))
            m = re.search(r"OFFSET (\d+)", sql)
            off = int(m.group(1)) if m else 0
            rows = sorted(self.watch_rows, key=lambda r: (r["created_at"], r["id"]))
            return rows[off: off + limit]
        if "FROM PredictionOutcomes" in sql:
            wanted = set(re.findall(r"'([^']+)'", sql))
            return [{"id": i} for i in set(self.outcome_ids) if i in wanted]
        if "FROM NavigationSignals" in sql:
            ids = re.findall(r"'([^']+)'", sql)
            return [
                navigation_signal_payload(id=i, origin="stablecoins", destination="ETH_DEFI",
                                          created_at=PRED_CREATED.isoformat())
                for i in ids
            ]
        if "FROM ConsumerAttestations" in sql:
            return []
        raise AssertionError(sql)


@pytest.fixture
def world(monkeypatch):
    outcome_ids: list[str] = []
    inserted: list = []

    class FakeWriter:
        def __init__(self, **kw): pass
        def insert_prediction_outcomes(self, outcomes):
            for o in outcomes:
                outcome_ids.append(o.id)
                inserted.append(o)
            return len(inserted)

    def make(n_rows):
        rows = [_row(i, PRED_CREATED + timedelta(minutes=i)) for i in range(n_rows)]
        reader = FakeReader(rows, outcome_ids)
        monkeypatch.setattr(job.MapsRunnerSettings, "from_env", classmethod(lambda cls: SimpleNamespace(
            clickhouse_host="h", clickhouse_port=1, clickhouse_database="d", clickhouse_username="u",
            clickhouse_password="p", clickhouse_secure=False, clickhouse_timeout=1,
            e3d_base_url="x", e3d_api_prefix="/", e3d_api_key="k")))
        monkeypatch.setattr(job, "ClickHouseReadClient", lambda **kw: reader)
        monkeypatch.setattr(job, "ClickHouseClient", FakeWriter)
        monkeypatch.setattr(job, "E3DAPIClient", lambda **kw: SimpleNamespace(
            get_exchange_flows_within_window=lambda **k: [],
            get_stablecoin_activity_within_window=lambda **k: []))
        monkeypatch.setattr(job, "_list_stories_from_ch", lambda *a, **k: [])
        monkeypatch.setattr(job, "normalize_navigation_signal_row", NavigationSignal.model_validate)
        return reader, outcome_ids, inserted
    return make


def test_outcome_id_matches_what_settlement_emits():
    p = _prediction()
    d = job.settle_watch_prediction(
        prediction=p, source_signal=_source_signal(), stories=[], exchange_flows=[],
        stablecoin_activity=[], now=AFTER_WINDOW,
    )
    assert d.outcome.id == job.outcome_id_for_prediction(p)


def test_second_run_inserts_nothing(world):
    _, outcome_ids, inserted = world(5)
    assert job.run(now=AFTER_WINDOW + timedelta(hours=1)) == 5
    assert len(inserted) == 5
    assert job.run(now=AFTER_WINDOW + timedelta(hours=2)) == 0
    assert len(inserted) == 5
    assert len(set(outcome_ids)) == len(outcome_ids)


def test_settled_rows_do_not_starve_newer_predictions(world):
    """With limit=2 and 2 already settled, the next run must reach prediction #2, not re-pick #0/#1."""
    _, outcome_ids, inserted = world(5)
    now = AFTER_WINDOW + timedelta(hours=1)
    assert job.run(prediction_limit=2, now=now) == 2
    assert job.run(prediction_limit=2, now=now) == 2
    assert job.run(prediction_limit=2, now=now) == 1
    assert job.run(prediction_limit=2, now=now) == 0
    assert len(set(outcome_ids)) == 5 == len(outcome_ids)


def test_unelapsed_windows_are_not_settled_early(world):
    _, _, inserted = world(3)
    assert job.run(now=PRED_CREATED + timedelta(hours=1)) == 0
    assert inserted == []

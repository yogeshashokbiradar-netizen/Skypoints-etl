from datetime import date
from pathlib import Path

from skypoints.pipeline import run_members, run_redemptions
from skypoints.redemptions import flatten, upsert

SAMPLE = {"member_id": "223457", "feed_date": "20240115", "redemptions": [
    {"txn_id": "RX10091", "txn_date": "20240110", "partner": "AeroLink", "miles_redeemed": 12000, "status": "COMPLETED"},
    {"txn_id": "RX10092", "txn_date": "20240113", "partner": "SkyPoints", "miles_redeemed": 5000, "status": "PENDING"}]}
DATA = Path(__file__).resolve().parents[1] / "data" / "sample"


def test_flatten_one_row_per_transaction():
    rows = flatten([SAMPLE])
    assert [r.txn_id for r in rows] == ["RX10091", "RX10092"]
    assert rows[0].member_id == "223457" and rows[0].miles_redeemed == 12000
    assert rows[0].txn_date == date(2024, 1, 10) and rows[0].feed_date == date(2024, 1, 15)


def test_empty_and_missing_arrays_yield_no_rows():
    assert flatten([{"member_id": "1", "feed_date": "20240115", "redemptions": []},
                    {"member_id": "2", "feed_date": "20240115"}]) == []


def test_bad_values_become_none_not_exceptions():
    r = flatten([{"member_id": "1", "feed_date": "20240115",
                  "redemptions": [{"txn_id": "T", "txn_date": "20241345", "partner": "P", "miles_redeemed": "abc", "status": "completed"}]}])[0]
    assert r.txn_date is None and r.miles_redeemed is None and r.status == "COMPLETED"


def test_later_feed_updates_status_and_older_feed_cannot_roll_back():
    fact = {}
    upsert(fact, flatten([SAMPLE]))
    later = {**SAMPLE, "feed_date": "20240116", "redemptions": [{**SAMPLE["redemptions"][1], "status": "COMPLETED"}]}
    upsert(fact, flatten([later]))
    assert fact["RX10092"].status == "COMPLETED"
    stats = upsert(fact, flatten([SAMPLE]))                     # replay the older feed
    # RX10092 (stored from the 16th) is protected; RX10091 is same-feed so re-applies idempotently
    assert fact["RX10092"].status == "COMPLETED" and stats["skipped_stale"] == 1


def test_pipeline_filters_rejects_and_flags_orphans():
    state, _, _ = run_members(sorted(DATA.glob("members_*.txt")), date(2024, 1, 20))
    fact, issues, _ = run_redemptions(sorted(DATA.glob("redemptions_*.json")), set(state.route))
    assert "RX10093" not in fact                                 # negative miles rejected
    assert fact["RX10092"].status == "COMPLETED"
    rules = {i.rule for _, i in issues}
    assert {"R02_MILES_POSITIVE", "R06_ORPHAN_MEMBER"} <= rules

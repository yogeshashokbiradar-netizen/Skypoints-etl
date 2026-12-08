"""End-to-end local run (demo + integration tests). Snowflake runs the same logic via sql/."""
from __future__ import annotations

import argparse
import json
from datetime import date, datetime
from pathlib import Path

from . import redemptions as rd
from .country import load_country_dim
from .country_files import read_country_file
from .parsing import parse_member_file
from .staging import stage
from .transform import CoreState, apply_batch
from .validation import apply_status, validate_members, validate_redemptions

ERROR_RULES_FOR_REDEMPTIONS = {"R01_MANDATORY", "R02_MILES_POSITIVE", "R03_STATUS_DOMAIN", "R04_TXN_AFTER_FEED"}


def process_raw(raw, as_of: date, state: CoreState, dim):
    """Stage, validate and upsert one batch of RawMember rows (shared by every source)."""
    staged = [stage(r, as_of, dim) for r in raw]
    issues = validate_members(raw, staged, as_of)
    apply_status(staged, issues)
    return issues, apply_batch(state, staged)


def run_members(files: list[Path], as_of: date, state: CoreState | None = None, dim=None):
    """Process member files in file-date order so 'latest wins' is deterministic."""
    dim = dim or load_country_dim()
    state = state or CoreState()
    all_issues, stats = [], []
    for path in sorted(files):
        raw = parse_member_file(path.read_text().splitlines(), path.name)
        issues, st = process_raw(raw, as_of, state, dim)
        all_issues += [(path.name, i) for i in issues]
        stats.append((path.name, st))
    return state, all_issues, stats


def run_country_files(files: list[Path], as_of: date, state: CoreState | None = None, dim=None):
    """Per-country source workbooks (AUS/IND/USA). file_date defaults to the run date."""
    dim = dim or load_country_dim()
    state = state or CoreState()
    all_issues, stats, notes = [], [], []
    for path in sorted(files):
        raw, n = read_country_file(path, as_of, dim)
        notes += n
        issues, st = process_raw(raw, as_of, state, dim)
        all_issues += [(path.name, i) for i in issues]
        stats.append((path.name, st))
    return state, all_issues, stats, notes


def run_redemptions(files: list[Path], known_ids: set[str], fact=None):
    fact = fact if fact is not None else {}
    issues, stats = [], []
    for path in sorted(files):
        rows = rd.load_json_file(str(path))
        found = validate_redemptions(rows, known_ids)
        issues += [(path.name, i) for i in found]
        bad = {i.detail.split(":")[0] for i in found if i.rule in ERROR_RULES_FOR_REDEMPTIONS}
        good = [r for r in rows if f"txn {r.txn_id}" not in bad]
        stats.append((path.name, rd.upsert(fact, good)))
    return fact, issues, stats


def main() -> None:
    ap = argparse.ArgumentParser(description="Run the SkyPoints ETL locally on sample data")
    ap.add_argument("--data", default="data/sample")
    ap.add_argument("--as-of", default=date.today().isoformat(), help="YYYY-MM-DD for Age / Stale_Member")
    ap.add_argument("--countries", default="data/countries", help="folder with AUS/IND/USA .xlsx/.csv")
    ap.add_argument("--out", default="out")
    a = ap.parse_args()
    as_of = datetime.strptime(a.as_of, "%Y-%m-%d").date()
    d, out = Path(a.data), Path(a.out); out.mkdir(exist_ok=True)

    state, m_issues, m_stats = run_members(list(d.glob("members_*.txt")), as_of)
    c_files = [p for p in Path(a.countries).glob("*") if p.suffix.lower() in (".xlsx", ".csv")] if Path(a.countries).exists() else []
    state, c_issues, c_stats, c_notes = run_country_files(c_files, as_of, state)
    m_issues += c_issues
    fact, r_issues, r_stats = run_redemptions(list(d.glob("redemptions_*.json")), set(state.route))

    for cc, tbl in state.tables.items():
        (out / f"members_{cc}.json").write_text(json.dumps(
            [{k: str(v) if isinstance(v, date) else v for k, v in vars(m).items()} for m in tbl.values()], indent=2))
    (out / "redemption_fact.json").write_text(json.dumps(
        [{k: str(v) if isinstance(v, date) else v for k, v in vars(r).items()} for r in fact.values()], indent=2))
    (out / "dq_issues.json").write_text(json.dumps(
        [{"file": f, **vars(i)} for f, i in m_issues + r_issues], indent=2))

    print("member batches:", m_stats)
    print("country-file batches:", c_stats)
    for n in c_notes:
        print("note:", n)
    print("redemption batches:", r_stats)
    print({cc: len(t) for cc, t in sorted(state.tables.items())}, "members per country")
    print(len(fact), "redemptions;", len(m_issues) + len(r_issues), "dq issues ->", out)


if __name__ == "__main__":
    main()

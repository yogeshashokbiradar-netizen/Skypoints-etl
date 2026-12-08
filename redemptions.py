"""Flatten the nested redemption JSON into one row per transaction and upsert by txn_id."""
from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import date
from typing import Iterable, Optional

from .parsing import file_date_from_name, parse_date


@dataclass
class Redemption:
    txn_id: Optional[str]
    member_id: Optional[str]
    txn_date: Optional[date]
    partner: Optional[str]
    miles_redeemed: Optional[int]
    status: Optional[str]
    feed_date: Optional[date]
    src_file_name: str = ""


def _s(v) -> Optional[str]:
    return str(v).strip() if v is not None and str(v).strip() != "" else None


def _int(v) -> Optional[int]:
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def flatten(payloads: Iterable[dict], src_file_name: str = "") -> list[Redemption]:
    """Members with an empty/missing 'redemptions' array yield no rows (nothing redeemed)."""
    out: list[Redemption] = []
    for p in payloads:
        feed = parse_date(_s(p.get("feed_date")), "%Y%m%d")
        for r in p.get("redemptions") or []:
            status = _s(r.get("status"))
            out.append(Redemption(
                txn_id=_s(r.get("txn_id")), member_id=_s(p.get("member_id")),
                txn_date=parse_date(_s(r.get("txn_date")), "%Y%m%d"),
                partner=_s(r.get("partner")), miles_redeemed=_int(r.get("miles_redeemed")),
                status=status.upper() if status else None, feed_date=feed, src_file_name=src_file_name))
    return out


def load_json_file(path: str) -> list[Redemption]:
    with open(path) as f:
        data = json.load(f)
    return flatten(data if isinstance(data, list) else [data], path.rsplit("/", 1)[-1])


def upsert(fact: dict[str, Redemption], rows: Iterable[Redemption]) -> dict[str, int]:
    """Key = txn_id. Newer feed_date wins (PENDING -> COMPLETED); an older feed never rolls back."""
    stats = {"inserted": 0, "updated": 0, "skipped_stale": 0}
    for r in rows:
        cur = fact.get(r.txn_id)
        if cur is None:
            fact[r.txn_id] = r; stats["inserted"] += 1
        elif r.feed_date >= cur.feed_date:
            fact[r.txn_id] = r; stats["updated"] += 1
        else:
            stats["skipped_stale"] += 1
    return stats

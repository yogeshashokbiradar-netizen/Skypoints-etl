"""Per-country split with 'latest record wins' and country moves.

State is a dict member_id -> (country_code, src_file_date) (the routing table) plus
tables: dict country_code -> {member_id: StagedMember}. This is the in-memory twin of
CORE.MEMBER_COUNTRY_MAP + CORE.MEMBERS_<CC>.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Iterable

from .staging import StagedMember


@dataclass
class CoreState:
    route: dict[str, tuple[str, object]] = field(default_factory=dict)
    tables: dict[str, dict[str, StagedMember]] = field(default_factory=dict)

    def all_members(self) -> list[StagedMember]:
        return [m for t in self.tables.values() for m in t.values()]


def pick_winners(batch: Iterable[StagedMember]) -> dict[str, StagedMember]:
    """Latest wins: greatest (src_file_date, src_row_number) per member. REJECT rows are ignored."""
    best: dict[str, StagedMember] = {}
    for m in batch:
        if m.dq_status == "REJECT" or not m.member_id:
            continue
        cur = best.get(m.member_id)
        if cur is None or (m.src_file_date, m.src_row_number) > (cur.src_file_date, cur.src_row_number):
            best[m.member_id] = m
    return best


def apply_batch(state: CoreState, batch: Iterable[StagedMember]) -> dict[str, int]:
    """Upsert winners into country tables, moving members whose country changed.
    A winner older than what is already stored is ignored (late/replayed file)."""
    stats = {"inserted": 0, "updated": 0, "moved": 0, "skipped_stale": 0}
    for mid, w in pick_winners(batch).items():
        prev = state.route.get(mid)
        if prev is not None and w.src_file_date < prev[1]:
            stats["skipped_stale"] += 1
            continue
        if prev is not None and prev[0] != w.country_code:
            del state.tables[prev[0]][mid]                  # remove from OLD country
            stats["moved"] += 1
        elif prev is not None:
            stats["updated"] += 1
        else:
            stats["inserted"] += 1
        state.tables.setdefault(w.country_code, {})[mid] = w
        state.route[mid] = (w.country_code, w.src_file_date)
    return stats

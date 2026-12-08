"""Data-quality rules. Mirrors sql/05_validations.sql. ERROR rows are rejected; WARN rows load."""
from __future__ import annotations

import re
from collections import Counter
from dataclasses import dataclass
from datetime import date
from typing import Iterable, Optional

from .parsing import FIELDS, RawMember
from .staging import StagedMember

TIERS = {"GLD", "SLV", "PLT"}
ACTIVE = {"A", "I"}
STATUSES = {"COMPLETED", "PENDING", "CANCELLED", "FAILED"}


@dataclass(frozen=True)
class Issue:
    rule: str
    severity: str            # ERROR | WARN
    member_id: Optional[str]
    src_row_number: Optional[int]
    detail: str


def validate_members(raw: list[RawMember], staged: list[StagedMember], as_of: date) -> list[Issue]:
    issues: list[Issue] = []
    add = lambda rule, sev, s, d: issues.append(Issue(rule, sev, s.member_id, s.src_row_number, d))
    raw_by_row = {r.src_row_number: r for r in raw}
    dup_ids = {k for k, v in Counter(s.member_id for s in staged if s.member_id).items() if v > 1}

    for s in staged:
        r = raw_by_row[s.src_row_number]
        if r.field_count != len(FIELDS):
            add("V14_FIELD_COUNT", "ERROR", s, f"expected {len(FIELDS)} fields, got {r.field_count}")
        if not s.member_name:
            add("V01_NAME_MANDATORY", "ERROR", s, "Member_Name is blank")
        if not s.member_id:
            add("V02_ID_MANDATORY", "ERROR", s, "Member_Id is blank")
        if s.enrollment_date is None:
            add("V03_ENROLL_DATE", "ERROR", s, f"Enrollment_Date missing/invalid: {r.enrollment_date}")
        if s.member_id in dup_ids:
            add("V04_DUP_MEMBER_ID", "WARN", s, "duplicate Member_Id in batch; latest wins")
        if s.country_code is None:
            add("V05_COUNTRY_UNMAPPED", "ERROR", s, f"country {s.country_raw!r} not in DIM_COUNTRY")
        if r.dob and s.dob is None:
            add("V06_DOB_INVALID", "WARN", s, f"DOB not parseable as DDMMYYYY: {r.dob}")
        if s.age is not None and not (0 <= s.age <= 120):
            add("V07_DOB_RANGE", "WARN", s, f"implausible age {s.age}")
        if (s.last_flight_date and s.enrollment_date and s.last_flight_date < s.enrollment_date) \
                or (s.enrollment_date and s.enrollment_date > as_of) \
                or (s.last_flight_date and s.last_flight_date > as_of):
            add("V08_DATE_ORDER", "WARN", s, "flight before enrollment, or date in the future")
        if s.is_active and s.is_active not in ACTIVE:
            add("V09_ACTIVE_DOMAIN", "WARN", s, f"Is_Active {s.is_active!r} not in {sorted(ACTIVE)}")
        if s.tier_code and s.tier_code not in TIERS:
            add("V10_TIER_DOMAIN", "WARN", s, f"Tier_Code {s.tier_code!r} not in {sorted(TIERS)}")
        # country-file ids are namespaced "XX-<n>" (ids are only unique within a country file)
        if s.member_id and not re.fullmatch(r"\d{6,18}|[A-Z]{2}-\d{1,16}", s.member_id):
            add("V11_ID_FORMAT", "WARN", s, "Member_Id not 6-18 digits (or XX-n for country files)")
        if s.member_type and s.member_type not in {"I", "C"}:
            add("V15_MEMBER_TYPE", "WARN", s, f"member type {s.member_type!r} not in ['C', 'I']")
        if any(v and len(v) > lim for v, lim in [(r.member_name, 255), (r.member_id, 18), (r.tier_code, 5),
                                                  (r.state, 5), (r.country, 5), (r.is_active, 1)]):
            add("V12_FIELD_LENGTH", "ERROR", s, "field exceeds spec length")
        if r.has_agent and not s.agent_name:
            add("V13_AGENT_MISSING", "WARN", s, "Agent_Name blank")
    return issues


def apply_status(staged: list[StagedMember], issues: Iterable[Issue]) -> None:
    """Set dq_status on staged rows: REJECT beats WARN beats PASS."""
    worst: dict[int, str] = {}
    for i in issues:
        if i.src_row_number is None:
            continue
        if i.severity == "ERROR":
            worst[i.src_row_number] = "REJECT"
        elif worst.get(i.src_row_number) != "REJECT":
            worst[i.src_row_number] = "WARN"
    for s in staged:
        s.dq_status = worst.get(s.src_row_number, "PASS")


def validate_redemptions(rows, known_member_ids: set[str]) -> list[Issue]:
    issues: list[Issue] = []
    dup = {k for k, v in Counter(r.txn_id for r in rows if r.txn_id).items() if v > 1}
    for r in rows:
        add = lambda rule, sev, d: issues.append(Issue(rule, sev, r.member_id, None, f"txn {r.txn_id}: {d}"))
        if None in (r.txn_id, r.member_id, r.txn_date, r.partner, r.miles_redeemed, r.status, r.feed_date):
            add("R01_MANDATORY", "ERROR", "mandatory field null/unparseable")
        if r.miles_redeemed is not None and r.miles_redeemed <= 0:
            add("R02_MILES_POSITIVE", "ERROR", f"miles_redeemed={r.miles_redeemed}")
        if r.status is not None and r.status not in STATUSES:
            add("R03_STATUS_DOMAIN", "ERROR", f"status {r.status}")
        if r.txn_date and r.feed_date and r.txn_date > r.feed_date:
            add("R04_TXN_AFTER_FEED", "ERROR", "txn_date after feed_date")
        if r.txn_id in dup:
            add("R05_DUP_TXN", "WARN", "duplicate txn_id in batch; latest feed wins")
        if r.member_id and r.member_id not in known_member_ids:
            add("R06_ORPHAN_MEMBER", "WARN", "member not found")
    return issues

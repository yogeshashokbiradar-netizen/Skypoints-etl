"""RAW -> STG: typing and derived columns (Age, Stale_Member)."""
from __future__ import annotations

from dataclasses import dataclass
from datetime import date
from typing import Optional

from .country import normalise_country
from .parsing import RawMember, parse_date, parse_dob

STALE_DAYS = 90


@dataclass
class StagedMember:
    member_id: Optional[str]
    member_name: Optional[str]
    enrollment_date: Optional[date]
    last_flight_date: Optional[date]
    tier_code: Optional[str]
    agent_name: Optional[str]
    state: Optional[str]
    country_raw: Optional[str]
    country_code: Optional[str]
    dob: Optional[date]
    is_active: Optional[str]
    age: Optional[int]
    stale_member: Optional[bool]
    src_file_name: str
    src_file_date: date
    src_row_number: int
    dq_status: str = "PASS"
    member_type: Optional[str] = None


def compute_age(dob: Optional[date], as_of: date) -> Optional[int]:
    """Birthday-aware: whole years completed. Feb-29 birthdays count on Mar 1 in non-leap years."""
    if dob is None:
        return None
    years = as_of.year - dob.year
    if (as_of.month, as_of.day) < (dob.month, dob.day):
        years -= 1
    return years


def is_stale(last_flight: Optional[date], as_of: date, threshold: int = STALE_DAYS) -> Optional[bool]:
    """True when days since last flight > threshold (strictly). None when never flown/unknown."""
    if last_flight is None:
        return None
    return (as_of - last_flight).days > threshold


def stage(raw: RawMember, as_of: date, dim) -> StagedMember:
    dob = parse_dob(raw.dob)
    flight = parse_date(raw.last_flight_date, "%Y%m%d")
    return StagedMember(
        member_id=raw.member_id,
        member_name=raw.member_name,
        enrollment_date=parse_date(raw.enrollment_date, "%Y%m%d"),
        last_flight_date=flight,
        tier_code=raw.tier_code.upper() if raw.tier_code else None,
        agent_name=raw.agent_name,
        state=raw.state.upper() if raw.state else None,
        country_raw=raw.country.upper() if raw.country else None,
        country_code=normalise_country(raw.country, dim),
        dob=dob,
        is_active=raw.is_active.upper() if raw.is_active else None,
        age=compute_age(dob, as_of),
        stale_member=is_stale(flight, as_of),
        src_file_name=raw.src_file_name,
        src_file_date=raw.src_file_date,
        src_row_number=raw.src_row_number,
        member_type=raw.member_type.upper() if raw.member_type else None,
    )

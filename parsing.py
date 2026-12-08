"""Parsing of the pipe-delimited member file and small date helpers."""
from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import date, datetime
from typing import Iterable, Optional

FIELDS = [
    "member_name", "member_id", "enrollment_date", "last_flight_date", "tier_code",
    "agent_name", "state", "country", "dob", "is_active",
]


@dataclass
class RawMember:
    """One data row exactly as received (all text) plus lineage."""
    member_name: Optional[str]
    member_id: Optional[str]
    enrollment_date: Optional[str]
    last_flight_date: Optional[str]
    tier_code: Optional[str]
    agent_name: Optional[str]
    state: Optional[str]
    country: Optional[str]
    dob: Optional[str]
    is_active: Optional[str]
    src_file_name: str
    src_file_date: date
    src_row_number: int
    field_count: int = len(FIELDS)
    member_type: Optional[str] = None      # I / C, only present in some country files
    has_agent: bool = True                 # False for sources that have no Agent_Name column


def file_date_from_name(name: str) -> date:
    """members_20240115.txt -> 2024-01-15 (first 8-digit run in the name)."""
    m = re.search(r"(\d{8})", name)
    if not m:
        raise ValueError(f"no YYYYMMDD in file name: {name}")
    return datetime.strptime(m.group(1), "%Y%m%d").date()


def _logical_lines(lines: Iterable[str]) -> Iterable[tuple[int, str]]:
    """Yield (line_no, text). The source wraps the long header over two physical lines
    (see spec), so a line that does not start with |H| or |D| continues the previous one."""
    buf, start = None, 0
    for no, raw in enumerate(lines, start=1):
        line = raw.rstrip("\r\n")
        if not line.strip():
            continue
        if line.startswith("|H|") or line.startswith("|D|"):
            if buf is not None:
                yield start, buf
            buf, start = line, no
        elif buf is not None:
            buf += line.strip()
        else:
            raise ValueError(f"line {no}: data before any record marker")
    if buf is not None:
        yield start, buf


def parse_member_file(lines: Iterable[str], file_name: str) -> list[RawMember]:
    """Parse detail rows; header validated for column order. Short/long rows are kept with
    their field_count so validation can report them rather than the parser failing."""
    fdate = file_date_from_name(file_name)
    rows: list[RawMember] = []
    header_seen = False
    for no, text in _logical_lines(lines):
        parts = text.split("|")[1:]            # drop leading empty before first '|'
        kind, vals = parts[0], parts[1:]
        if kind == "H":
            expected = ["Member_Name", "Member_Id", "Enrollment_Date", "Last_Flight_Date",
                        "Tier_Code", "Agent_Name", "State", "Country", "DOB", "Is_Active"]
            if [v.strip() for v in vals] != expected:
                raise ValueError(f"unexpected header layout: {vals}")
            header_seen = True
            continue
        n = len(vals)
        vals = (vals + [None] * len(FIELDS))[: len(FIELDS)]
        vals = [v.strip() if isinstance(v, str) and v.strip() != "" else None for v in vals]
        rows.append(RawMember(*vals, src_file_name=file_name, src_file_date=fdate,
                              src_row_number=no, field_count=n))
    if not header_seen:
        raise ValueError("missing header record")
    return rows


def parse_date(value: Optional[str], fmt: str) -> Optional[date]:
    """Strict date parse; returns None when empty or invalid (never raises)."""
    if not value:
        return None
    try:
        return datetime.strptime(value, fmt).date()
    except ValueError:
        return None


def parse_dob(value: Optional[str]) -> Optional[date]:
    """DOB is DDMMYYYY. The staging extract dropped the leading zero (3051985), so
    left-pad to 8 digits first. Impossible dates (31021985) return None."""
    if not value or not value.isdigit():
        return None
    return parse_date(value.zfill(8), "%d%m%Y")

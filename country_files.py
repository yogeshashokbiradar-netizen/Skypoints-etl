"""Adapter for the per-country source workbooks (AUS.xlsx, IND.xlsx, USA.xlsx / .csv).

The three files have different layouts (different column names and order, IND has an extra
Individual/Corporate column, USA has no DOB, dates arrive as real Excel dates, ISO text, or
unpadded M/D/YYYY integers). The adapter maps each to the canonical RawMember so the same
staging, validation and country-split code runs on them.

Design choices
* Country comes from the file name (AUS, IND, USA); the files carry no country column.
* IDs are only unique inside one file (all three have 1, 2, 3), so the member id is namespaced
  as "<CC>-<id>" (IN-1, AU-1, US-1). Without this the three "member 1"s would be treated as one
  member who keeps moving countries.
* Invalid values are passed through as text so the existing validation rules report them
  (for example AUS enrollment "2021-13-13") instead of being silently dropped here.
"""
from __future__ import annotations

import csv
import re
from datetime import date, datetime
from pathlib import Path
from typing import Any, Optional

from .country import load_country_dim
from .parsing import RawMember

ALIASES = {
    "member_id": {"id", "uniqueid", "memberid"},
    "member_name": {"name", "membername"},
    "tier_code": {"tiercode", "tiertype", "tier"},
    "dob": {"dob", "dateofbirth"},
    "enrollment_date": {"enrollmentdate", "dateofenrollment", "enrolldate"},
    "last_flight_date": {"flightdate", "dateofflight", "lastflightdate"},
    "member_type": {"individualorcorporate", "membertype"},
}
NULL_TOKENS = {"", "NULL", "NONE", "N/A", "NA", "NAN"}


def _norm_header(h: Any) -> str:
    return re.sub(r"[^a-z0-9]", "", str(h).lower())


def map_headers(headers: list[Any]) -> tuple[dict[int, str], list[str]]:
    """column index -> canonical field; also returns unrecognised headers."""
    out, unknown = {}, []
    for i, h in enumerate(headers):
        key = _norm_header(h)
        field = next((f for f, names in ALIASES.items() if key in names), None)
        if field:
            out[i] = field
        else:
            unknown.append(str(h))
    return out, unknown


def _clean(v: Any) -> Any:
    if v is None:
        return None
    if isinstance(v, str):
        s = v.strip()
        return None if s.upper() in NULL_TOKENS else s
    return v


def _compact_us(digits: str) -> Optional[date]:
    """Unpadded M/D/YYYY integers: 6152022, 12282021. Left-pad to 8 and read as MMDDYYYY.
    7-digit values are ambiguous when both readings are real dates (1152022 = 1/15/2022 or
    11/5/2022); the single-digit-month reading is used, matching the other rows in the file."""
    if not digits.isdigit() or len(digits) not in (7, 8):
        return None
    try:
        return datetime.strptime(digits.zfill(8), "%m%d%Y").date()
    except ValueError:
        return None


def _parse_any(v: Any) -> Optional[date]:
    """Real date objects, ISO text, M/D/YYYY text, or compact US integers -> date, else None."""
    if isinstance(v, datetime):
        return v.date()
    if isinstance(v, date):
        return v
    s = str(v).strip()
    if s.endswith(".0") and s[:-2].isdigit():     # Excel numbers read back as floats
        s = s[:-2]
    for fmt in ("%Y-%m-%d", "%m/%d/%Y", "%Y%m%d" if len(s) == 8 and s[:2] in ("19", "20") else None):
        if fmt:
            try:
                return datetime.strptime(s, fmt).date()
            except ValueError:
                pass
    return _compact_us(s)


def _fmt(v: Any, out_fmt: str) -> Optional[str]:
    """Normalise to the canonical text format; unparseable input is kept verbatim for validation."""
    v = _clean(v)
    if v is None:
        return None
    d = _parse_any(v)
    return d.strftime(out_fmt) if d else str(v)


def ambiguous_compact_dates(v: Any) -> bool:
    """True for 7-digit values with two valid readings: M/DD/YYYY and MM/D/YYYY."""
    s = str(_clean(v) or "")
    if not (s.isdigit() and len(s) == 7):
        return False

    year = s[-4:]
    try:
        datetime.strptime(s[0].zfill(2) + s[1:3] + year, "%m%d%Y")       # M / DD
        datetime.strptime(s[0:2] + s[2].zfill(2) + year, "%m%d%Y")       # MM / D
    except ValueError:
        return False
    return True


def _read_rows(path: Path) -> list[list[Any]]:
    if path.suffix.lower() in (".xlsx", ".xlsm"):
        try:
            import openpyxl
        except ImportError as e:                                  # pragma: no cover
            raise RuntimeError("reading .xlsx needs openpyxl (pip install openpyxl)") from e
        ws = openpyxl.load_workbook(path, data_only=True).worksheets[0]
        return [list(r) for r in ws.iter_rows(values_only=True)]
    with open(path, newline="", encoding="utf-8-sig") as f:
        return [row for row in csv.reader(f)]


def read_country_file(path: Path, file_date: date, dim=None) -> tuple[list[RawMember], list[str]]:
    """Return (rows, notes). notes records schema observations (unknown columns, ambiguity)."""
    dim = dim or load_country_dim()
    path = Path(path)
    alias = path.stem.upper()
    if alias not in dim:
        raise ValueError(f"cannot infer country from file name {path.name!r}")
    cc = dim[alias][0]
    rows = _read_rows(path)
    colmap, unknown = map_headers(rows[0])
    notes = [f"{path.name}: unrecognised column ignored: {u}" for u in unknown]
    if "member_id" not in colmap.values():
        raise ValueError(f"{path.name}: no id column found in {rows[0]}")
    notes += [f"{path.name}: no {f} column; loaded as NULL"
              for f in ("dob", "tier_code", "last_flight_date") if f not in colmap.values()]

    out: list[RawMember] = []
    for n, row in enumerate(rows[1:], start=2):                   # row 1 is the header
        if not any(_clean(c) is not None for c in row):
            continue
        rec = {f: _clean(row[i]) if i < len(row) else None for i, f in colmap.items()}
        mid = rec.get("member_id")
        if isinstance(mid, float) and mid.is_integer():
            mid = int(mid)
        if rec.get("enrollment_date") is not None and ambiguous_compact_dates(rec["enrollment_date"]):
            notes.append(f"{path.name} row {n}: 7-digit date {rec['enrollment_date']} is ambiguous; read as single-digit month")
        if rec.get("last_flight_date") is not None and ambiguous_compact_dates(rec["last_flight_date"]):
            notes.append(f"{path.name} row {n}: 7-digit date {rec['last_flight_date']} is ambiguous; read as single-digit month")
        out.append(RawMember(
            member_name=rec.get("member_name"),
            member_id=f"{cc}-{mid}" if mid is not None else None,
            enrollment_date=_fmt(rec.get("enrollment_date"), "%Y%m%d"),
            last_flight_date=_fmt(rec.get("last_flight_date"), "%Y%m%d"),
            tier_code=rec.get("tier_code"), agent_name=None, state=None,
            country=alias, dob=_fmt(rec.get("dob"), "%d%m%Y"), is_active=None,
            src_file_name=path.name, src_file_date=file_date, src_row_number=n,
            field_count=10, member_type=rec.get("member_type"), has_agent=False,
        ))
    return out, notes

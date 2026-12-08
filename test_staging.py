from datetime import date

import pytest

from skypoints.country import load_country_dim, normalise_country
from skypoints.parsing import file_date_from_name, parse_dob, parse_member_file
from skypoints.staging import compute_age, is_stale

SAMPLE = """|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Agent_Name|State|Country
|DOB|Is_Active
|D|Elena|223457|20101012|20121013|GLD|Sam|CA|USA|03051985|A
|D|Ravi|223458|20101012|20121013|SLV||TN|IND|03051985|A
"""


def test_wrapped_header_is_joined_and_rows_parsed():
    rows = parse_member_file(SAMPLE.splitlines(), "members_20240115.txt")
    assert [r.member_id for r in rows] == ["223457", "223458"]
    assert rows[1].agent_name is None            # empty field -> None
    assert rows[0].src_file_date == date(2024, 1, 15)
    assert rows[0].field_count == 10


def test_bad_header_rejected():
    with pytest.raises(ValueError):
        parse_member_file(["|H|Wrong|Header", "|D|a"], "members_20240101.txt")


def test_file_date_requires_yyyymmdd():
    with pytest.raises(ValueError):
        file_date_from_name("members.txt")


@pytest.mark.parametrize("raw,expected", [
    ("03051985", date(1985, 5, 3)),
    ("3051985", date(1985, 5, 3)),     # leading zero dropped by the source
    ("31021985", None),                # 31 Feb
    ("abc", None), (None, None), ("", None),
])
def test_dob(raw, expected):
    assert parse_dob(raw) == expected


@pytest.mark.parametrize("dob,as_of,age", [
    (date(1985, 5, 3), date(2024, 5, 2), 38),    # day before birthday
    (date(1985, 5, 3), date(2024, 5, 3), 39),    # on birthday
    (date(1985, 5, 3), date(2024, 12, 31), 39),
    (date(2000, 2, 29), date(2023, 2, 28), 22),  # leap-day birthday
    (date(2000, 2, 29), date(2023, 3, 1), 23),
    (None, date(2024, 1, 1), None),
])
def test_age_is_birthday_aware(dob, as_of, age):
    assert compute_age(dob, as_of) == age


@pytest.mark.parametrize("flight,expected", [
    (date(2023, 12, 17), False),   # exactly 90 days -> not stale (strictly >)
    (date(2023, 12, 16), True),    # 91 days
    (date(2024, 1, 15), False),
    (None, None),                  # never flown -> unknown, not stale
])
def test_stale_threshold(flight, expected):
    assert is_stale(flight, date(2024, 3, 16)) is expected


def test_country_aliases_collapse_to_one_code():
    dim = load_country_dim()
    assert {normalise_country(x, dim) for x in ("AU", "AUS", "au ")} == {"AU"}
    assert normalise_country("PHIL", dim) == "PH"
    assert normalise_country("ZZZ", dim) is None

import csv
from datetime import date
from pathlib import Path

import pytest

from skypoints.country_files import ambiguous_compact_dates, map_headers, read_country_file
from skypoints.pipeline import run_country_files

openpyxl = pytest.importorskip("openpyxl")
COUNTRIES = Path(__file__).resolve().parents[1] / "data" / "countries"
AS_OF = date(2024, 1, 20)


def test_header_aliases_cover_all_three_layouts():
    aus, _ = map_headers(["Unique ID", "Member Name", "Tier Type", "Date of Birth", "Date of Enrollment", "Date of Flight"])
    ind, _ = map_headers(["ID", "Name", "DOB", "TierCode", "EnrollmentDate", "Individual or Corporate", "Flight Date"])
    usa, unknown = map_headers(["ID", "Name", "TierCode", "EnrollmentDate", "FlightDate", "Surprise"])
    assert set(aus.values()) >= {"member_id", "member_name", "tier_code", "dob", "enrollment_date", "last_flight_date"}
    assert "member_type" in ind.values()
    assert unknown == ["Surprise"]


def test_usa_compact_dates_and_missing_dob():
    rows, notes = read_country_file(COUNTRIES / "USA.xlsx", AS_OF)
    sam, john, mike = rows
    assert (sam.enrollment_date, sam.last_flight_date) == ("20220615", "20220802")
    assert (john.enrollment_date, john.last_flight_date) == ("20220105", "20220115")
    assert (mike.enrollment_date, mike.last_flight_date) == ("20211228", "20211230")
    assert all(r.dob is None for r in rows)
    assert any("no dob column" in n for n in notes)
    assert any("1052022" in n and "ambiguous" in n for n in notes)


def test_ids_are_namespaced_per_country():
    ids = {r.member_id for f in ("AUS", "IND", "USA") for r in read_country_file(COUNTRIES / f"{f}.xlsx", AS_OF)[0]}
    assert ids == {f"{cc}-{n}" for cc in ("AU", "IN", "US") for n in (1, 2, 3)}      # 9, no collisions


def test_aus_null_dob_and_bad_enrollment_text_passthrough():
    rows, _ = read_country_file(COUNTRIES / "AUS.xlsx", AS_OF)
    assert rows[0].dob is None                       # text 'NULL' -> None
    assert rows[1].enrollment_date == "2021-13-13"   # impossible date kept verbatim for validation
    assert rows[1].dob == "13121997"                 # Excel date -> DDMMYYYY


def test_ind_member_type_is_carried():
    rows, _ = read_country_file(COUNTRIES / "IND.xlsx", AS_OF)
    assert [r.member_type for r in rows] == ["I", "C", "I"]


def test_ambiguity_detector():
    assert [ambiguous_compact_dates(v) for v in (6152022, 8202022, 1052022, 1152022, 12282021)] == \
           [False, False, True, True, False]


def test_end_to_end_country_files_split_and_reject():
    st, issues, _, _ = run_country_files(sorted(COUNTRIES.glob("*.xlsx")), AS_OF)
    assert {c: len(t) for c, t in st.tables.items()} == {"AU": 2, "IN": 3, "US": 3}
    assert "AU-2" not in st.tables["AU"]             # bad enrollment date rejected
    rules = {(i.member_id, i.rule) for _, i in issues}
    assert ("AU-2", "V03_ENROLL_DATE") in rules
    assert not any(r == "V13_AGENT_MISSING" for _, r in rules)     # sources have no agent column
    assert not any(r == "V11_ID_FORMAT" for _, r in rules)         # namespaced ids are accepted


def test_csv_variant_is_supported(tmp_path):
    p = tmp_path / "USA.csv"
    with open(p, "w", newline="") as f:
        csv.writer(f).writerows([["ID", "Name", "TierCode", "EnrollmentDate", "FlightDate"],
                                 ["1", "Sam", "PLT", "6152022", "8202022"]])
    rows, _ = read_country_file(p, AS_OF)
    assert rows[0].enrollment_date == "20220615" and rows[0].member_id == "US-1"


def test_unknown_country_file_name_is_an_error(tmp_path):
    p = tmp_path / "MARS.csv"
    p.write_text("ID,Name\n1,X\n")
    with pytest.raises(ValueError):
        read_country_file(p, AS_OF)

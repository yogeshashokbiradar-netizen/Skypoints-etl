from datetime import date
from pathlib import Path

from skypoints.country import load_country_dim
from skypoints.parsing import parse_member_file
from skypoints.pipeline import run_members
from skypoints.staging import stage
from skypoints.transform import CoreState, apply_batch, pick_winners

DIM = load_country_dim()
AS_OF = date(2024, 1, 20)
HDR = "|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Agent_Name|State|Country|DOB|Is_Active"


def batch(name, *rows):
    raw = parse_member_file([HDR, *rows], name)
    return [stage(r, AS_OF, DIM) for r in raw]


def test_member_moving_country_is_in_exactly_one_table():
    st = CoreState()
    apply_batch(st, batch("members_20240115.txt", "|D|Ravi|223458|20101012|20121013|SLV|Sam|TN|IND|03051985|A"))
    stats = apply_batch(st, batch("members_20240116.txt", "|D|Ravi|223458|20101012|20240110|PLT|Sam|ON|CAN|03051985|A"))
    assert stats["moved"] == 1
    assert "223458" not in st.tables["IN"]
    assert st.tables["CA"]["223458"].tier_code == "PLT"
    assert sum(m.member_id == "223458" for m in st.all_members()) == 1


def test_latest_row_in_same_file_wins():
    w = pick_winners(batch("members_20240115.txt",
                           "|D|Dup|223462|20240101|20240105|GLD|Sam|CA|USA|03051985|A",
                           "|D|Dup Later|223462|20240101|20240106|SLV|Sam|CA|USA|03051985|A"))
    assert w["223462"].member_name == "Dup Later"


def test_older_file_replayed_later_does_not_overwrite():
    st = CoreState()
    apply_batch(st, batch("members_20240116.txt", "|D|Ravi|223458|20101012|20240110|PLT|Sam|ON|CAN|03051985|A"))
    stats = apply_batch(st, batch("members_20240115.txt", "|D|Ravi|223458|20101012|20121013|SLV|Sam|TN|IND|03051985|A"))
    assert stats["skipped_stale"] == 1
    assert "223458" in st.tables["CA"] and "IN" not in st.tables


def test_rerun_is_idempotent():
    st = CoreState()
    b = batch("members_20240115.txt", "|D|Elena|223457|20101012|20121013|GLD|Sam|CA|USA|03051985|A")
    apply_batch(st, b)
    snapshot = {k: dict(v) for k, v in st.tables.items()}
    apply_batch(st, b)
    assert st.tables == snapshot


def test_aliases_land_in_the_same_country_table():
    st = CoreState()
    apply_batch(st, batch("members_20240115.txt",
                          "|D|A|100001|20200101|20230101|GLD|S|X|AU|03051985|A",
                          "|D|B|100002|20200101|20230101|GLD|S|X|AUS|03051985|A"))
    assert set(st.tables) == {"AU"} and len(st.tables["AU"]) == 2


def test_end_to_end_on_sample_data():
    files = sorted(Path(__file__).resolve().parents[1].glob("data/sample/members_*.txt"))
    st, issues, _ = run_members(files, AS_OF)
    ids = {m.member_id for m in st.all_members()}
    assert "223460" not in ids            # blank name -> rejected
    assert "223461" not in ids            # unmapped country -> rejected
    assert st.tables["CA"]["223458"].tier_code == "PLT"      # Ravi moved IN -> CA
    assert "IN" not in st.tables or "223458" not in st.tables["IN"]
    assert st.tables["US"]["223462"].member_name == "Dup Later"

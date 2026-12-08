from datetime import date

from skypoints.country import load_country_dim
from skypoints.parsing import parse_member_file
from skypoints.staging import stage
from skypoints.validation import apply_status, validate_members, validate_redemptions
from skypoints.redemptions import Redemption

DIM = load_country_dim()
AS_OF = date(2024, 1, 20)
HDR = "|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Agent_Name|State|Country|DOB|Is_Active"


def run(*rows):
    raw = parse_member_file([HDR, *rows], "members_20240115.txt")
    staged = [stage(r, AS_OF, DIM) for r in raw]
    issues = validate_members(raw, staged, AS_OF)
    apply_status(staged, issues)
    return staged, {i.rule for i in issues}


def test_clean_row_passes():
    staged, rules = run("|D|Elena|223457|20101012|20121013|GLD|Sam|CA|USA|03051985|A")
    assert rules == set() and staged[0].dq_status == "PASS"


def test_missing_name_is_rejected():
    staged, rules = run("|D||223460|20240101|20240105|GLD|Sam|CA|USA|03051985|A")
    assert "V01_NAME_MANDATORY" in rules and staged[0].dq_status == "REJECT"


def test_unmapped_country_is_rejected():
    staged, rules = run("|D|Z|223461|20240101|20240105|GLD|Sam|CA|ZZZ|03051985|A")
    assert "V05_COUNTRY_UNMAPPED" in rules and staged[0].dq_status == "REJECT"


def test_invalid_dob_and_active_flag_warn_but_load():
    staged, rules = run("|D|Z|223461|20240101|20240105|GLD|Sam|CA|USA|31021985|X")
    assert {"V06_DOB_INVALID", "V09_ACTIVE_DOMAIN"} <= rules and staged[0].dq_status == "WARN"


def test_short_ids_from_sample_are_flagged():
    _, rules = run("|D|Nora|22345|20101012|20121013|PLT|Sam|ONT|CAN|03051985|A",
                   "|D|Jacob|2256|20101012|20121013|SLV|Sam|VIC|AU|03051985|A")
    assert "V11_ID_FORMAT" in rules


def test_missing_agent_warns():
    _, rules = run("|D|Ravi|223458|20101012|20121013|SLV||TN|IND|03051985|A")
    assert "V13_AGENT_MISSING" in rules


def test_duplicate_key_and_date_order():
    _, rules = run("|D|A|223462|20240101|20230101|GLD|S|CA|USA|03051985|A",
                   "|D|B|223462|20240101|20240106|SLV|S|CA|USA|03051985|A")
    assert {"V04_DUP_MEMBER_ID", "V08_DATE_ORDER"} <= rules


def test_row_with_missing_trailing_fields_is_rejected():
    staged, rules = run("|D|Elena|223457|20101012|20121013|GLD|Sam|CA|USA")
    assert "V14_FIELD_COUNT" in rules and staged[0].dq_status == "REJECT"


def test_redemption_rules():
    d = date(2024, 1, 15)
    ok = Redemption("T1", "223457", date(2024, 1, 10), "AeroLink", 100, "COMPLETED", d)
    neg = Redemption("T2", "999999", date(2024, 1, 10), "AeroLink", -50, "COMPLETED", d)
    future = Redemption("T3", "223457", date(2024, 2, 1), "AeroLink", 10, "BOGUS", d)
    dup = Redemption("T1", "223457", date(2024, 1, 10), "AeroLink", 100, "COMPLETED", d)
    rules = {i.rule for i in validate_redemptions([ok, neg, future, dup], {"223457"})}
    assert {"R02_MILES_POSITIVE", "R03_STATUS_DOMAIN", "R04_TXN_AFTER_FEED", "R05_DUP_TXN", "R06_ORPHAN_MEMBER"} <= rules

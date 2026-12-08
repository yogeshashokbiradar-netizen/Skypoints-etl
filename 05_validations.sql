-- =============================================================================
-- 05_validations.sql | Data-quality rules. Run AFTER 02 and BEFORE 03/04 merges.
-- ERROR rows are flagged DQ_STATUS='REJECT' (excluded from CORE). WARN rows load
-- but are logged. Every finding lands in DQ.DQ_ISSUE. Rules are set-based.
-- Each rule notes the issue in the sample data that motivated it.
-- =============================================================================
SET run_id = TO_VARCHAR(CURRENT_TIMESTAMP(), 'YYYYMMDDHH24MISS');

-- Helper: log rule hits from STG
-- (written as INSERT...SELECT per rule so each is easy to read, test and disable.)

-- V01 mandatory: Member Name (mandatory per spec)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE (RUN_ID, RULE_ID, SEVERITY, MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER, DETAIL)
SELECT $run_id, 'V01_NAME_MANDATORY', 'ERROR', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER, 'Member_Name is null/blank'
FROM SKYPOINTS.STG.MEMBER_STG WHERE MEMBER_NAME IS NULL;

-- V02 mandatory: Member ID present
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V02_ID_MANDATORY', 'ERROR', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER, 'Member_Id null/blank', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE MEMBER_ID IS NULL OR MEMBER_ID = '';

-- V03 mandatory + valid date: Enrollment_Date
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V03_ENROLL_DATE', 'ERROR', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER, 'Enrollment_Date missing or not a valid YYYYMMDD', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE ENROLLMENT_DATE IS NULL;

-- V04 key uniqueness: duplicate MEMBER_ID inside the batch (the latest wins in 03, but
--     duplicates mean the source is misbehaving, so surface it).
--     NOTE spec marks MEMBER_NAME as "key column" and MEMBER_ID as not; names are not
--     unique (two "Sam"s), so MEMBER_ID is treated as the key. Confirm with the data owner.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V04_DUP_MEMBER_ID', 'WARN', MEMBER_ID, MIN(SRC_FILE_NAME), MIN(SRC_ROW_NUMBER),
       'Member_Id appears ' || COUNT(*) || ' times in batch; latest record wins', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG GROUP BY MEMBER_ID HAVING COUNT(*) > 1;

-- V05 country must map to DIM_COUNTRY. Sample mixes USA / AU / PHIL (3-letter, 2-letter,
--     abbreviation), so unmapped values must not silently create junk tables.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V05_COUNTRY_UNMAPPED', 'ERROR', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Country "' || COALESCE(COUNTRY_RAW, '<null>') || '" not in DIM_COUNTRY', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE COUNTRY_CODE IS NULL;

-- V06 DOB parse. Source drops leading zero (3051985) and can hold impossible dates (31021985).
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V06_DOB_INVALID', 'WARN', s.MEMBER_ID, s.SRC_FILE_NAME, s.SRC_ROW_NUMBER,
       'DOB not parseable as DDMMYYYY: ' || l.DOB, CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG s
JOIN SKYPOINTS.RAW.MEMBER_LANDING l ON l.SRC_FILE_NAME = s.SRC_FILE_NAME AND l.SRC_ROW_NUMBER = s.SRC_ROW_NUMBER
WHERE s.DOB IS NULL AND l.DOB IS NOT NULL;

-- V07 DOB plausibility (future date, or age > 120)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V07_DOB_RANGE', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'DOB outside plausible range (age=' || AGE || ')', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE DOB IS NOT NULL AND (AGE < 0 OR AGE > 120);

-- V08 date logic: flight before enrollment, or enrollment/flight in the future
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V08_DATE_ORDER', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Last_Flight_Date before Enrollment_Date, or a date is in the future', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG
WHERE LAST_FLIGHT_DATE < ENROLLMENT_DATE OR ENROLLMENT_DATE > PROCESSED_DATE OR LAST_FLIGHT_DATE > PROCESSED_DATE;

-- V09 Is_Active domain. Observed 'A'; allow A/I (active/inactive), anything else is suspect.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V09_ACTIVE_DOMAIN', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Is_Active "' || COALESCE(IS_ACTIVE, '<null>') || '" not in (A, I)', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE IS_ACTIVE IS NOT NULL AND IS_ACTIVE NOT IN ('A', 'I');

-- V10 Tier domain (GLD / SLV / PLT seen in the sample)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V10_TIER_DOMAIN', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Tier_Code "' || COALESCE(TIER_CODE, '<null>') || '" not in (GLD, SLV, PLT)', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE TIER_CODE IS NOT NULL AND TIER_CODE NOT IN ('GLD', 'SLV', 'PLT');

-- V11 Member_Id format. IDs 22345 and 2256 are 5 and 4 digits next to 6-digit IDs, which
--     smells like truncated or zero-stripped IDs. Spec allows VARCHAR(18), so WARN only.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V11_ID_FORMAT', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Member_Id not 6-18 digits (or XX-n for country files)', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG
WHERE NOT REGEXP_LIKE(MEMBER_ID, '[0-9]{6,18}|[A-Z]{2}-[0-9]{1,16}');   -- country-file ids are namespaced

-- V15 member type domain (I = individual, C = corporate; only the IND file carries it)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V15_MEMBER_TYPE', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'member type "' || MEMBER_TYPE || '" not in (I, C)', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG WHERE MEMBER_TYPE IS NOT NULL AND MEMBER_TYPE NOT IN ('I', 'C');

-- V12 Field length vs spec (State/Country/Tier <= 5, Is_Active = 1). Landing is VARCHAR so overflow is detectable here.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V12_FIELD_LENGTH', 'ERROR', l.MEMBER_ID, l.SRC_FILE_NAME, l.SRC_ROW_NUMBER,
       'A field exceeds its spec length', CURRENT_TIMESTAMP()
FROM SKYPOINTS.RAW.MEMBER_LANDING l
WHERE l.REC_TYPE = 'D' AND l.SRC_FILE_DATE = (SELECT MAX(SRC_FILE_DATE) FROM SKYPOINTS.STG.MEMBER_STG) AND (LENGTH(l.MEMBER_NAME) > 255 OR LENGTH(l.MEMBER_ID) > 18 OR LENGTH(l.TIER_CODE) > 5
   OR LENGTH(l.STATE) > 5 OR LENGTH(l.COUNTRY) > 5 OR LENGTH(l.IS_ACTIVE) > 1);

-- V13 Missing Agent_Name: Ravi/Mateo/Nora rows in the staging sample have none. Optional per spec -> WARN, tracked for trend.
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'V13_AGENT_MISSING', 'WARN', MEMBER_ID, SRC_FILE_NAME, SRC_ROW_NUMBER,
       'Agent_Name blank', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.MEMBER_STG
WHERE AGENT_NAME IS NULL AND NOT REGEXP_LIKE(MEMBER_ID, '[A-Z]{2}-[0-9]+');   -- country files have no agent column

-- V14 Column-count / structural: rows with the wrong number of fields. Sample layout has 10
--     fields but spec lists 11 (Post Code missing), so a count mismatch should be loud.
--     Checked at load time: COPY ... VALIDATION_MODE = RETURN_ERRORS, and RAW.MEMBER_LANDING row count vs trailer/expected.

-- Apply rejects to staging so 03 skips them.
UPDATE SKYPOINTS.STG.MEMBER_STG s SET DQ_STATUS = 'REJECT'
WHERE EXISTS (SELECT 1 FROM SKYPOINTS.DQ.DQ_ISSUE i
              WHERE i.RUN_ID = $run_id AND i.SEVERITY = 'ERROR'
                AND i.SRC_FILE_NAME = s.SRC_FILE_NAME AND i.SRC_ROW_NUMBER = s.SRC_ROW_NUMBER);

UPDATE SKYPOINTS.STG.MEMBER_STG s SET DQ_STATUS = 'WARN'
WHERE DQ_STATUS = 'PASS' AND EXISTS (SELECT 1 FROM SKYPOINTS.DQ.DQ_ISSUE i
              WHERE i.RUN_ID = $run_id AND i.SEVERITY = 'WARN'
                AND i.SRC_FILE_NAME = s.SRC_FILE_NAME AND i.SRC_ROW_NUMBER = s.SRC_ROW_NUMBER);

-- -------------------------- Redemption rules --------------------------------
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R01_MANDATORY', 'ERROR', MEMBER_ID, SRC_FILE_NAME, NULL,
       'txn ' || COALESCE(TXN_ID, '<null>') || ': a mandatory field is null or unparseable', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG
WHERE TXN_ID IS NULL OR MEMBER_ID IS NULL OR TXN_DATE IS NULL OR PARTNER IS NULL OR MILES_REDEEMED IS NULL OR STATUS IS NULL OR FEED_DATE IS NULL;

INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R02_MILES_POSITIVE', 'ERROR', MEMBER_ID, SRC_FILE_NAME, NULL,
       'txn ' || TXN_ID || ': miles_redeemed=' || MILES_REDEEMED, CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG WHERE MILES_REDEEMED <= 0;

INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R03_STATUS_DOMAIN', 'ERROR', MEMBER_ID, SRC_FILE_NAME, NULL,
       'txn ' || TXN_ID || ': status ' || STATUS, CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG WHERE STATUS NOT IN ('COMPLETED', 'PENDING', 'CANCELLED', 'FAILED');

INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R04_TXN_AFTER_FEED', 'ERROR', MEMBER_ID, SRC_FILE_NAME, NULL,
       'txn ' || TXN_ID || ': txn_date after feed_date', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG WHERE TXN_DATE > FEED_DATE;

-- R05 txn_id duplicated within the batch (WARN: latest feed wins)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R05_DUP_TXN', 'WARN', MIN(MEMBER_ID), MIN(SRC_FILE_NAME), NULL,
       'txn ' || TXN_ID || ' x' || COUNT(*), CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG GROUP BY TXN_ID HAVING COUNT(*) > 1;

-- R06 orphan: redemption for a member that does not exist in any country table
--     (WARN, not reject: the member file may simply be late. Re-checked daily.)
INSERT INTO SKYPOINTS.DQ.DQ_ISSUE SELECT $run_id, 'R06_ORPHAN_MEMBER', 'WARN', r.MEMBER_ID, r.SRC_FILE_NAME, NULL,
       'txn ' || r.TXN_ID || ': member not found', CURRENT_TIMESTAMP()
FROM SKYPOINTS.STG.REDEMPTION_STG r
LEFT JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = r.MEMBER_ID
WHERE m.MEMBER_ID IS NULL;

-- Post-load invariants (should all return 0 rows). Wire to alerting.
-- I1: key uniqueness in every country table
-- SELECT MEMBER_ID, COUNT(*) FROM SKYPOINTS.CORE.V_MEMBERS_ALL GROUP BY 1 HAVING COUNT(*) > 1;
-- I2: routing table agrees with where the row actually lives
-- SELECT m.MEMBER_ID FROM SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m
-- LEFT JOIN SKYPOINTS.CORE.V_MEMBERS_ALL v ON v.MEMBER_ID = m.MEMBER_ID AND v.COUNTRY_CODE = m.COUNTRY_CODE
-- WHERE v.MEMBER_ID IS NULL;
-- I3: reconciliation: distinct accepted staging IDs == rows upserted

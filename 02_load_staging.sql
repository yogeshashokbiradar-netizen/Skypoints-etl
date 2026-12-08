-- =============================================================================
-- 02_load_staging.sql  |  RAW -> STG with Age + Stale_Member
-- Run in ONE worksheet, top to bottom. Session variables (change per run):
--   run_date : as-of date for Age / Stale_Member (injectable for backfills and tests)
--   batch_dt : the SRC_FILE_DATE being processed
-- =============================================================================
SET run_date = CURRENT_DATE();
SET batch_dt = '2024-01-15'::DATE;

-- 2a. Land the pipe-delimited member file(s).
--   * Each line starts with '|', so $1 is empty, $2 is the record type (H/D), $3.. are the fields.
--   * COPY transformations cannot use WHERE, so header rows are landed too and filtered out in 2b
--     (REC_TYPE = 'D'). The header wrapped onto a 2nd line lands as a harmless non-'D' row.
--   * COPY remembers loaded files, so re-running does not duplicate.
COPY INTO SKYPOINTS.RAW.MEMBER_LANDING
  (REC_TYPE, MEMBER_NAME, MEMBER_ID, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE,
   AGENT_NAME, STATE, COUNTRY, DOB, IS_ACTIVE, SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER)
FROM (
  SELECT t.$2, t.$3, t.$4, t.$5, t.$6, t.$7, t.$8, t.$9, t.$10, t.$11, t.$12,
         METADATA$FILENAME,
         TO_DATE(REGEXP_SUBSTR(METADATA$FILENAME, '[0-9]{8}'), 'YYYYMMDD'),
         METADATA$FILE_ROW_NUMBER
  FROM @SKYPOINTS.RAW.INBOUND/members/ t
)
FILE_FORMAT = (FORMAT_NAME = 'SKYPOINTS.RAW.FF_MEMBER_PIPE')
PATTERN = '.*members_.*[.]txt'
ON_ERROR = 'CONTINUE';

-- 2b. Typed + derived staging load.
--   * TRY_TO_DATE never throws: a bad value becomes NULL and validation (05) reports it.
--   * DOB is DDMMYYYY but the extract dropped the leading zero (3051985); LPAD restores 8 digits.
--   * AGE is birthday-aware: DATEDIFF('year') alone over-counts anyone whose birthday has not
--     happened yet this year.
--   * STALE_MEMBER is NULL (unknown) with no flight date: "never flown" is not the same as "stale".
TRUNCATE TABLE SKYPOINTS.STG.MEMBER_STG;

INSERT INTO SKYPOINTS.STG.MEMBER_STG
  (MEMBER_ID, MEMBER_NAME, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE, AGENT_NAME, STATE,
   COUNTRY_RAW, COUNTRY_CODE, POST_CODE, DOB, IS_ACTIVE, AGE, STALE_MEMBER, DQ_STATUS,
   SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER, PROCESSED_DATE, MEMBER_TYPE)
SELECT
    NULLIF(TRIM(l.MEMBER_ID), '')                                       AS MEMBER_ID,
    NULLIF(TRIM(l.MEMBER_NAME), '')                                     AS MEMBER_NAME,
    TRY_TO_DATE(l.ENROLLMENT_DATE, 'YYYYMMDD')                          AS ENROLLMENT_DATE,
    l.FLIGHT_DT                                                         AS LAST_FLIGHT_DATE,
    UPPER(NULLIF(TRIM(l.TIER_CODE), ''))                                AS TIER_CODE,
    NULLIF(TRIM(l.AGENT_NAME), '')                                      AS AGENT_NAME,
    UPPER(NULLIF(TRIM(l.STATE), ''))                                    AS STATE,
    UPPER(TRIM(l.COUNTRY))                                              AS COUNTRY_RAW,
    d.COUNTRY_CODE                                                      AS COUNTRY_CODE,
    NULL                                                                AS POST_CODE,
    l.DOB_DT                                                            AS DOB,
    UPPER(NULLIF(TRIM(l.IS_ACTIVE), ''))                                AS IS_ACTIVE,
    IFF(l.DOB_DT IS NULL, NULL,
        DATEDIFF('year', l.DOB_DT, $run_date)
        - IFF(DATEADD('year', DATEDIFF('year', l.DOB_DT, $run_date), l.DOB_DT) > $run_date, 1, 0))
                                                                        AS AGE,
    IFF(l.FLIGHT_DT IS NULL, NULL, DATEDIFF('day', l.FLIGHT_DT, $run_date) > 90)
                                                                        AS STALE_MEMBER,
    'PASS'                                                              AS DQ_STATUS,
    l.SRC_FILE_NAME, l.SRC_FILE_DATE, l.SRC_ROW_NUMBER, $run_date,
    UPPER(NULLIF(TRIM(l.MEMBER_TYPE), ''))                              AS MEMBER_TYPE
FROM (
    SELECT r.*,
           TRY_TO_DATE(r.LAST_FLIGHT_DATE, 'YYYYMMDD')                  AS FLIGHT_DT,
           TRY_TO_DATE(LPAD(TRIM(r.DOB), 8, '0'), 'DDMMYYYY')           AS DOB_DT
    FROM SKYPOINTS.RAW.MEMBER_LANDING r
    WHERE r.REC_TYPE = 'D'
      AND r.SRC_FILE_DATE = $batch_dt
) l
LEFT JOIN SKYPOINTS.CORE.DIM_COUNTRY d ON d.ALIAS = UPPER(TRIM(l.COUNTRY));

-- Quick check
SELECT COUNT(*) AS staged_rows, COUNT_IF(DOB IS NULL) AS null_dob, COUNT_IF(COUNTRY_CODE IS NULL) AS unmapped_country
FROM SKYPOINTS.STG.MEMBER_STG;

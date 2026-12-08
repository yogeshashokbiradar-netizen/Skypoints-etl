-- =============================================================================
-- 02_load_staging.sql  |  RAW -> STG with Age + Stale_Member
-- Parameters (Snowflake session variables):
--   SET run_date  = CURRENT_DATE();           -- as-of date, injectable for backfills/tests
--   SET batch_dt  = '2024-01-15'::DATE;       -- SRC_FILE_DATE being processed
-- =============================================================================
SET run_date = CURRENT_DATE();
SET batch_dt = '2024-01-15'::DATE;

-- 2a. Land the file. METADATA$ columns give lineage for free; file date is parsed
--     from the name (members_YYYYMMDD*.txt). Idempotent: COPY skips loaded files.
COPY INTO SKYPOINTS.RAW.MEMBER_LANDING
  (REC_TYPE, MEMBER_NAME, MEMBER_ID, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE,
   AGENT_NAME, STATE, COUNTRY, DOB, IS_ACTIVE, SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER)
FROM (
  SELECT $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12,
         METADATA$FILENAME,
         TO_DATE(REGEXP_SUBSTR(METADATA$FILENAME, '[0-9]{8}'), 'YYYYMMDD'),
         METADATA$FILE_ROW_NUMBER
  FROM @SKYPOINTS.RAW.INBOUND/members/ ( FILE_FORMAT => 'SKYPOINTS.RAW.FF_MEMBER_PIPE', PATTERN => '.*members_.*[.]txt' ) t
  WHERE $1 = 'D'              -- data rows only; header handled by record type
)
ON_ERROR = 'CONTINUE';

-- 2b. Typed + derived staging load.
--   * TRY_TO_DATE / TRY_TO_NUMBER never throw; a bad value becomes NULL and is then
--     reported by the validation rules (script 05) via comparison with RAW.
--   * DOB arrives as DDMMYYYY but the staging extract dropped the leading zero
--     (3051985). LPAD restores 8 digits before parsing.
--   * AGE uses a birthday-aware calc: DATEDIFF('year') alone over-counts by 1
--     for anyone whose birthday has not yet occurred this year.
--   * STALE_MEMBER is NULL (unknown) when there is no flight date. "Never flown" is
--     a different business state from "stale"; do not silently coerce it.
TRUNCATE TABLE SKYPOINTS.STG.MEMBER_STG;

INSERT INTO SKYPOINTS.STG.MEMBER_STG
SELECT
    TRIM(l.MEMBER_ID)                                                   AS MEMBER_ID,
    NULLIF(TRIM(l.MEMBER_NAME), '')                                     AS MEMBER_NAME,
    TRY_TO_DATE(l.ENROLLMENT_DATE, 'YYYYMMDD')                          AS ENROLLMENT_DATE,
    TRY_TO_DATE(l.LAST_FLIGHT_DATE, 'YYYYMMDD')                         AS LAST_FLIGHT_DATE,
    UPPER(NULLIF(TRIM(l.TIER_CODE), ''))                                AS TIER_CODE,
    NULLIF(TRIM(l.AGENT_NAME), '')                                      AS AGENT_NAME,
    UPPER(NULLIF(TRIM(l.STATE), ''))                                    AS STATE,
    UPPER(TRIM(l.COUNTRY))                                              AS COUNTRY_RAW,
    d.COUNTRY_CODE                                                      AS COUNTRY_CODE,
    NULL                                                                AS POST_CODE,   -- not present in sample layout (10 of 11 fields)
    p.DOB                                                               AS DOB,
    UPPER(NULLIF(TRIM(l.IS_ACTIVE), ''))                                AS IS_ACTIVE,
    IFF(p.DOB IS NULL, NULL,
        DATEDIFF('year', p.DOB, $run_date)
        - IFF(DATEADD('year', DATEDIFF('year', p.DOB, $run_date), p.DOB) > $run_date, 1, 0))
                                                                        AS AGE,
    IFF(TRY_TO_DATE(l.LAST_FLIGHT_DATE, 'YYYYMMDD') IS NULL, NULL,
        DATEDIFF('day', TRY_TO_DATE(l.LAST_FLIGHT_DATE, 'YYYYMMDD'), $run_date) > 90)
                                                                        AS STALE_MEMBER,
    'PASS'                                                              AS DQ_STATUS,   -- set by script 05
    l.SRC_FILE_NAME, l.SRC_FILE_DATE, l.SRC_ROW_NUMBER, $run_date,
    UPPER(NULLIF(TRIM(l.MEMBER_TYPE), ''))                              AS MEMBER_TYPE
FROM SKYPOINTS.RAW.MEMBER_LANDING l
LEFT JOIN SKYPOINTS.CORE.DIM_COUNTRY d ON d.ALIAS = UPPER(TRIM(l.COUNTRY))
, LATERAL (
    -- DDMMYYYY with leading zero restored; impossible dates (31021985) become NULL
    SELECT TRY_TO_DATE(LPAD(TRIM(l.DOB), 8, '0'), 'DDMMYYYY') AS DOB
) p
WHERE l.REC_TYPE = 'D'
  AND l.SRC_FILE_DATE = $batch_dt;

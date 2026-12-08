-- =============================================================================
-- 04_redemptions.sql | JSON feed -> flattened REDEMPTION_FACT, and join to members
-- Feed shape: one object per member per day, with a nested "redemptions" array.
-- =============================================================================
SET batch_dt = '2024-01-15'::DATE;

-- 4a. Land: whole JSON object into one VARIANT column (schema-on-read; a new field
--     from the partner never breaks the load).
COPY INTO SKYPOINTS.RAW.REDEMPTION_LANDING (PAYLOAD, SRC_FILE_NAME, SRC_FILE_DATE)
FROM (
  SELECT t.$1, METADATA$FILENAME,
         TO_DATE(REGEXP_SUBSTR(METADATA$FILENAME, '[0-9]{8}'), 'YYYYMMDD')
  FROM @SKYPOINTS.RAW.INBOUND/redemptions/ t
)
FILE_FORMAT = (FORMAT_NAME = 'SKYPOINTS.RAW.FF_REDEMPTION_JSON')
PATTERN = '.*redemptions_.*[.]json'
ON_ERROR = 'CONTINUE';

-- 4b. Flatten: LATERAL FLATTEN explodes the array to one row per transaction.
--     Members with an empty array produce no rows (correct: nothing to redeem).
--     TRY_ casts: a bad value becomes NULL and is reported by validations, not a failure.
TRUNCATE TABLE SKYPOINTS.STG.REDEMPTION_STG;

INSERT INTO SKYPOINTS.STG.REDEMPTION_STG
    (TXN_ID, MEMBER_ID, TXN_DATE, PARTNER, MILES_REDEEMED, STATUS, FEED_DATE, SRC_FILE_NAME)
SELECT
    TRIM(r.VALUE:txn_id::STRING),
    TRIM(l.PAYLOAD:member_id::STRING),
    TRY_TO_DATE(r.VALUE:txn_date::STRING, 'YYYYMMDD'),
    TRIM(r.VALUE:partner::STRING),
    TRY_TO_NUMBER(r.VALUE:miles_redeemed::STRING),
    UPPER(TRIM(r.VALUE:status::STRING)),
    TRY_TO_DATE(l.PAYLOAD:feed_date::STRING, 'YYYYMMDD'),
    l.SRC_FILE_NAME
FROM SKYPOINTS.RAW.REDEMPTION_LANDING l,
     LATERAL FLATTEN(INPUT => l.PAYLOAD:redemptions) r
WHERE l.SRC_FILE_DATE = $batch_dt;

-- 4c. Upsert. Key = TXN_ID. A txn re-sent in a later feed (PENDING -> COMPLETED)
--     updates in place; an OLDER feed replayed later must not roll status back.
--     Only rows passing the checks in script 05 (miles > 0, valid status/dates) load.
MERGE INTO SKYPOINTS.CORE.REDEMPTION_FACT t
USING (
    SELECT * FROM SKYPOINTS.STG.REDEMPTION_STG
    WHERE TXN_ID IS NOT NULL AND MEMBER_ID IS NOT NULL AND TXN_DATE IS NOT NULL
      AND PARTNER IS NOT NULL AND MILES_REDEEMED > 0
      AND STATUS IN ('COMPLETED', 'PENDING', 'CANCELLED', 'FAILED')
      AND FEED_DATE IS NOT NULL AND TXN_DATE <= FEED_DATE
    QUALIFY ROW_NUMBER() OVER (PARTITION BY TXN_ID ORDER BY FEED_DATE DESC) = 1
) s
ON t.TXN_ID = s.TXN_ID
WHEN MATCHED AND s.FEED_DATE >= t.FEED_DATE THEN UPDATE SET
     MEMBER_ID = s.MEMBER_ID, TXN_DATE = s.TXN_DATE, PARTNER = s.PARTNER,
     MILES_REDEEMED = s.MILES_REDEEMED, STATUS = s.STATUS, FEED_DATE = s.FEED_DATE,
     UPDATED_TS = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT (TXN_ID, MEMBER_ID, TXN_DATE, PARTNER, MILES_REDEEMED, STATUS, FEED_DATE)
     VALUES (s.TXN_ID, s.MEMBER_ID, s.TXN_DATE, s.PARTNER, s.MILES_REDEEMED, s.STATUS, s.FEED_DATE);

-- =============================================================================
-- 4d. Joining redemptions back to member profile.
--     Join key: MEMBER_ID (same VARCHAR type + TRIM on both sides).
--     Because members live in per-country tables there are two options:
--       (1) via the routing table  -> point lookup, hits ONE country table's pruned micro-partitions
--       (2) via V_MEMBERS_ALL      -> simple, but scans every country table
--     Use (1) for large analytics, (2) for ad-hoc.
--     LEFT JOIN from the fact: an unknown member is an orphan to report, not to drop.
-- =============================================================================
CREATE OR REPLACE VIEW SKYPOINTS.CORE.V_REDEMPTION_WITH_MEMBER AS
SELECT f.TXN_ID, f.TXN_DATE, f.PARTNER, f.MILES_REDEEMED, f.STATUS,
       f.MEMBER_ID, m.MEMBER_NAME, m.TIER_CODE, m.COUNTRY_CODE, m.STALE_MEMBER,
       (m.MEMBER_ID IS NULL) AS IS_ORPHAN
FROM SKYPOINTS.CORE.REDEMPTION_FACT f
LEFT JOIN SKYPOINTS.CORE.V_MEMBERS_ALL m ON m.MEMBER_ID = f.MEMBER_ID;

-- Example: miles redeemed (completed only) by tier and country.
-- SELECT COUNTRY_CODE, TIER_CODE, SUM(MILES_REDEEMED)
-- FROM SKYPOINTS.CORE.V_REDEMPTION_WITH_MEMBER
-- WHERE STATUS = 'COMPLETED' AND NOT IS_ORPHAN GROUP BY 1, 2;

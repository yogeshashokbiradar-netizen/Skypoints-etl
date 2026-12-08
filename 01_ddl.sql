-- =============================================================================
-- 01_ddl.sql  |  SkyPoints loyalty ETL  |  Snowflake
-- Layers:  RAW (landing, all text)  ->  STG (typed + derived)  ->  CORE (per-country)
-- =============================================================================
CREATE DATABASE IF NOT EXISTS SKYPOINTS;
CREATE SCHEMA   IF NOT EXISTS SKYPOINTS.RAW;
CREATE SCHEMA   IF NOT EXISTS SKYPOINTS.STG;
CREATE SCHEMA   IF NOT EXISTS SKYPOINTS.CORE;
CREATE SCHEMA   IF NOT EXISTS SKYPOINTS.DQ;

-- ----------------------------------------------------------------------------
-- File formats / stage
--   Pipe-delimited, first column is the record type (H/D), so a leading empty
--   field exists. Header rows are skipped via record-type filter, not SKIP_HEADER,
--   because the header may be wrapped over two physical lines by the source.
-- ----------------------------------------------------------------------------
CREATE FILE FORMAT IF NOT EXISTS SKYPOINTS.RAW.FF_MEMBER_PIPE
  TYPE = CSV FIELD_DELIMITER = '|' SKIP_HEADER = 0
  FIELD_OPTIONALLY_ENCLOSED_BY = NONE TRIM_SPACE = TRUE
  EMPTY_FIELD_AS_NULL = TRUE NULL_IF = ('', 'NULL')
  ERROR_ON_COLUMN_COUNT_MISMATCH = FALSE;

CREATE FILE FORMAT IF NOT EXISTS SKYPOINTS.RAW.FF_REDEMPTION_JSON
  TYPE = JSON STRIP_OUTER_ARRAY = TRUE;

CREATE STAGE IF NOT EXISTS SKYPOINTS.RAW.INBOUND;   -- s3://.../skypoints/{members|redemptions}/

-- ----------------------------------------------------------------------------
-- RAW: landing. Everything VARCHAR so a bad value can never fail the load;
-- bad rows are caught by validation, not by COPY. Immutable, append-only.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SKYPOINTS.RAW.MEMBER_LANDING (
    REC_TYPE         VARCHAR,           -- H / D (wrapped header lines land as other text)
    MEMBER_NAME      VARCHAR,
    MEMBER_ID        VARCHAR,
    ENROLLMENT_DATE  VARCHAR,
    LAST_FLIGHT_DATE VARCHAR,
    TIER_CODE        VARCHAR,
    AGENT_NAME       VARCHAR,
    STATE            VARCHAR,
    COUNTRY          VARCHAR,
    DOB              VARCHAR,
    IS_ACTIVE        VARCHAR,
    MEMBER_TYPE      VARCHAR,           -- I / C, only in some country files
    -- lineage
    SRC_FILE_NAME    VARCHAR   NOT NULL,
    SRC_FILE_DATE    DATE      NOT NULL,   -- business date parsed from file name
    SRC_ROW_NUMBER   NUMBER    NOT NULL,
    LOAD_TS          TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (SRC_FILE_DATE);

CREATE TABLE IF NOT EXISTS SKYPOINTS.RAW.REDEMPTION_LANDING (
    PAYLOAD        VARIANT NOT NULL,       -- one JSON object per member per feed
    SRC_FILE_NAME  VARCHAR NOT NULL,
    SRC_FILE_DATE  DATE    NOT NULL,
    LOAD_TS        TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (SRC_FILE_DATE);

-- ----------------------------------------------------------------------------
-- DIM: country alias -> canonical code. Fixes USA/US, AU/AUS, PHIL/PH drift.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.DIM_COUNTRY (
    ALIAS         VARCHAR(5)   NOT NULL PRIMARY KEY,
    COUNTRY_CODE  VARCHAR(2)   NOT NULL,
    COUNTRY_NAME  VARCHAR(100) NOT NULL,
    TABLE_NAME    VARCHAR(30)  NOT NULL
);

-- Seed (same rows as data/country_dim.csv). Re-runnable: only inserts aliases not yet present.
INSERT INTO SKYPOINTS.CORE.DIM_COUNTRY (ALIAS, COUNTRY_CODE, COUNTRY_NAME, TABLE_NAME)
SELECT v.ALIAS, v.COUNTRY_CODE, v.COUNTRY_NAME, v.TABLE_NAME
FROM (VALUES
    ('USA', 'US', 'United States', 'MEMBERS_US'),
    ('US', 'US', 'United States', 'MEMBERS_US'),
    ('IND', 'IN', 'India', 'MEMBERS_IN'),
    ('IN', 'IN', 'India', 'MEMBERS_IN'),
    ('PHIL', 'PH', 'Philippines', 'MEMBERS_PH'),
    ('PH', 'PH', 'Philippines', 'MEMBERS_PH'),
    ('PHL', 'PH', 'Philippines', 'MEMBERS_PH'),
    ('CAN', 'CA', 'Canada', 'MEMBERS_CA'),
    ('AU', 'AU', 'Australia', 'MEMBERS_AU'),
    ('AUS', 'AU', 'Australia', 'MEMBERS_AU')
) v (ALIAS, COUNTRY_CODE, COUNTRY_NAME, TABLE_NAME)
WHERE NOT EXISTS (SELECT 1 FROM SKYPOINTS.CORE.DIM_COUNTRY d WHERE d.ALIAS = v.ALIAS);

-- ----------------------------------------------------------------------------
-- STG: typed, cleaned, derived columns. Truncate-and-load per batch (transient).
-- ----------------------------------------------------------------------------
-- Staging must ACCEPT bad data so validation (05) can report it: no NOT NULL, no length limits.
-- (CREATE OR REPLACE: it is a transient scratch table, truncated every batch anyway.)
CREATE OR REPLACE TRANSIENT TABLE SKYPOINTS.STG.MEMBER_STG (
    MEMBER_ID        VARCHAR,
    MEMBER_NAME      VARCHAR,
    ENROLLMENT_DATE  DATE,
    LAST_FLIGHT_DATE DATE,
    TIER_CODE        VARCHAR,
    AGENT_NAME       VARCHAR,
    STATE            VARCHAR,
    COUNTRY_RAW      VARCHAR,
    COUNTRY_CODE     VARCHAR,             -- canonical (via DIM_COUNTRY); NULL = unmapped
    POST_CODE        NUMBER(5,0),
    DOB              DATE,
    IS_ACTIVE        VARCHAR,
    AGE              NUMBER(3,0),         -- derived
    STALE_MEMBER     BOOLEAN,             -- derived: days since flight > 90
    DQ_STATUS        VARCHAR DEFAULT 'PASS',   -- PASS | WARN | REJECT
    SRC_FILE_NAME    VARCHAR,
    SRC_FILE_DATE    DATE,
    SRC_ROW_NUMBER   NUMBER,
    PROCESSED_DATE   DATE,                -- as-of date used for AGE / STALE
    MEMBER_TYPE      VARCHAR              -- I / C (NULL when the source has none)
);

-- ----------------------------------------------------------------------------
-- DQ: rejects + issue log
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SKYPOINTS.DQ.DQ_ISSUE (
    RUN_ID         VARCHAR,
    RULE_ID        VARCHAR NOT NULL,
    SEVERITY       VARCHAR(6) NOT NULL,   -- ERROR (reject) | WARN
    MEMBER_ID      VARCHAR,
    SRC_FILE_NAME  VARCHAR,
    SRC_ROW_NUMBER NUMBER,
    DETAIL         VARCHAR,
    LOGGED_TS      TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- ----------------------------------------------------------------------------
-- CORE: routing table (member -> current country) + per-country targets.
-- The routing table is what makes "member moved countries" cheap: we know
-- exactly which old table to delete from without scanning every country table.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBER_COUNTRY_MAP (
    MEMBER_ID      VARCHAR(18) NOT NULL PRIMARY KEY,
    COUNTRY_CODE   VARCHAR(2)  NOT NULL,
    SRC_FILE_DATE  DATE        NOT NULL,
    UPDATED_TS     TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (MEMBER_ID);

-- Template for every country table. Created by CORE.ENSURE_COUNTRY_TABLE (script 03)
-- e.g. MEMBERS_IN is the "Table_India" from the brief.
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_TEMPLATE (
    MEMBER_ID        VARCHAR(18)  NOT NULL PRIMARY KEY,
    MEMBER_NAME      VARCHAR(255) NOT NULL,
    ENROLLMENT_DATE  DATE         NOT NULL,
    LAST_FLIGHT_DATE DATE,
    TIER_CODE        CHAR(5),
    AGENT_NAME       VARCHAR(255),
    STATE            VARCHAR(5),
    COUNTRY_CODE     VARCHAR(2)   NOT NULL,
    POST_CODE        NUMBER(5,0),
    DOB              DATE,
    IS_ACTIVE        CHAR(1),
    AGE              NUMBER(3,0),
    STALE_MEMBER     BOOLEAN,
    SRC_FILE_DATE    DATE         NOT NULL,   -- version used for latest-wins
    UPDATED_TS       TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
    MEMBER_TYPE      CHAR(1)
)
CLUSTER BY (MEMBER_ID);

-- Seed the five countries from the brief so the demo works out of the box.
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_IN LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE;
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_US LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE;
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_PH LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE;
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_CA LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE;
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.MEMBERS_AU LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE;

-- ----------------------------------------------------------------------------
-- Redemptions: flattened fact. One row per transaction; txn_id is the key and the
-- latest feed wins (PENDING -> COMPLETED updates arrive as a re-sent txn).
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.REDEMPTION_FACT (
    TXN_ID          VARCHAR(30)  NOT NULL PRIMARY KEY,
    MEMBER_ID       VARCHAR(18)  NOT NULL,
    TXN_DATE        DATE         NOT NULL,
    PARTNER         VARCHAR(100) NOT NULL,
    MILES_REDEEMED  NUMBER(12,0) NOT NULL,
    STATUS          VARCHAR(20)  NOT NULL,
    FEED_DATE       DATE         NOT NULL,
    UPDATED_TS      TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (TXN_DATE, MEMBER_ID);

-- Not LIKE the fact table: LIKE would copy its NOT NULLs and one bad row would abort the load.
CREATE OR REPLACE TRANSIENT TABLE SKYPOINTS.STG.REDEMPTION_STG (
    TXN_ID         VARCHAR,
    MEMBER_ID      VARCHAR,
    TXN_DATE       DATE,
    PARTNER        VARCHAR,
    MILES_REDEEMED NUMBER(38,0),
    STATUS         VARCHAR,
    FEED_DATE      DATE,
    SRC_FILE_NAME  VARCHAR
);

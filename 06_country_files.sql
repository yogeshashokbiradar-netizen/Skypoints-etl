-- =============================================================================
-- 06_country_files.sql | Per-country source files (AUS / IND / USA) -> RAW.MEMBER_LANDING
-- The three files have different layouts, so each gets its own landing table that mirrors
-- the file exactly (all VARCHAR). A mapping INSERT then reshapes them into MEMBER_LANDING;
-- from there scripts 02 -> 05 run unchanged.
--
-- Convert .xlsx to CSV before staging (Snowflake cannot COPY xlsx): one CSV per file,
-- header row kept, named AUS.csv / IND.csv / USA.csv. Dates must be exported as text.
--
-- Rules mirrored from src/skypoints/country_files.py:
--   * country comes from the file name; there is no country column
--   * member ids are only unique inside one file, so they are namespaced '<CC>-<id>'
--   * dates arrive as ISO text, M/D/YYYY text, or unpadded M/D/YYYY integers (6152022)
--   * unparseable text is passed through verbatim so validation (05) reports it
-- =============================================================================
CREATE FILE FORMAT IF NOT EXISTS SKYPOINTS.RAW.FF_COUNTRY_CSV
  TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '"' TRIM_SPACE = TRUE
  NULL_IF = ('', 'NULL', 'null') EMPTY_FIELD_AS_NULL = TRUE;

CREATE TABLE IF NOT EXISTS SKYPOINTS.RAW.COUNTRY_FILE_AUS (
    UNIQUE_ID VARCHAR, MEMBER_NAME VARCHAR, TIER_TYPE VARCHAR, DATE_OF_BIRTH VARCHAR,
    DATE_OF_ENROLLMENT VARCHAR, DATE_OF_FLIGHT VARCHAR,
    SRC_FILE_NAME VARCHAR, SRC_ROW_NUMBER NUMBER, SRC_FILE_DATE DATE);
CREATE TABLE IF NOT EXISTS SKYPOINTS.RAW.COUNTRY_FILE_IND (
    ID VARCHAR, NAME VARCHAR, DOB VARCHAR, TIERCODE VARCHAR, ENROLLMENTDATE VARCHAR,
    INDIVIDUAL_OR_CORPORATE VARCHAR, FLIGHT_DATE VARCHAR,
    SRC_FILE_NAME VARCHAR, SRC_ROW_NUMBER NUMBER, SRC_FILE_DATE DATE);
CREATE TABLE IF NOT EXISTS SKYPOINTS.RAW.COUNTRY_FILE_USA (
    ID VARCHAR, NAME VARCHAR, TIERCODE VARCHAR, ENROLLMENTDATE VARCHAR, FLIGHTDATE VARCHAR,
    SRC_FILE_NAME VARCHAR, SRC_ROW_NUMBER NUMBER, SRC_FILE_DATE DATE);

-- Land (repeat per country; shown for AUS)
COPY INTO SKYPOINTS.RAW.COUNTRY_FILE_AUS
FROM (SELECT $1, $2, $3, $4, $5, $6, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER + 1, CURRENT_DATE()
      FROM @SKYPOINTS.RAW.INBOUND/countries/ (FILE_FORMAT => 'SKYPOINTS.RAW.FF_COUNTRY_CSV', PATTERN => '.*AUS[.]csv') t)
ON_ERROR = 'CONTINUE';

-- Date normaliser: ISO text -> M/D/YYYY text -> compact US digits (left-pad to 8, MMDDYYYY).
-- Returns YYYYMMDD text; falls back to the raw value so a bad date reaches validation.
CREATE OR REPLACE FUNCTION SKYPOINTS.RAW.NORM_DATE(V VARCHAR, OUT_FMT VARCHAR)
RETURNS VARCHAR AS
$$
  COALESCE(
    TO_VARCHAR(COALESCE(TRY_TO_DATE(V, 'YYYY-MM-DD'),
                        TRY_TO_DATE(V, 'MM/DD/YYYY'),
                        IFF(REGEXP_LIKE(V, '[0-9]{7,8}'), TRY_TO_DATE(LPAD(V, 8, '0'), 'MMDDYYYY'), NULL)),
               OUT_FMT),
    V)
$$;

-- Map each layout to the canonical landing shape. MEMBER_TYPE only exists for IND.
INSERT INTO SKYPOINTS.RAW.MEMBER_LANDING
 (REC_TYPE, MEMBER_NAME, MEMBER_ID, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE, AGENT_NAME,
  STATE, COUNTRY, DOB, IS_ACTIVE, MEMBER_TYPE, SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER)
SELECT 'D', MEMBER_NAME, 'AU-' || UNIQUE_ID,
       SKYPOINTS.RAW.NORM_DATE(DATE_OF_ENROLLMENT, 'YYYYMMDD'),
       SKYPOINTS.RAW.NORM_DATE(DATE_OF_FLIGHT, 'YYYYMMDD'),
       TIER_TYPE, NULL, NULL, 'AUS',
       SKYPOINTS.RAW.NORM_DATE(DATE_OF_BIRTH, 'DDMMYYYY'), NULL, NULL,
       SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER
FROM SKYPOINTS.RAW.COUNTRY_FILE_AUS
UNION ALL
SELECT 'D', NAME, 'IN-' || ID,
       SKYPOINTS.RAW.NORM_DATE(ENROLLMENTDATE, 'YYYYMMDD'),
       SKYPOINTS.RAW.NORM_DATE(FLIGHT_DATE, 'YYYYMMDD'),
       TIERCODE, NULL, NULL, 'IND',
       SKYPOINTS.RAW.NORM_DATE(DOB, 'DDMMYYYY'), NULL, INDIVIDUAL_OR_CORPORATE,
       SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER
FROM SKYPOINTS.RAW.COUNTRY_FILE_IND
UNION ALL
SELECT 'D', NAME, 'US-' || ID,
       SKYPOINTS.RAW.NORM_DATE(ENROLLMENTDATE, 'YYYYMMDD'),
       SKYPOINTS.RAW.NORM_DATE(FLIGHTDATE, 'YYYYMMDD'),
       TIERCODE, NULL, NULL, 'USA',
       NULL, NULL, NULL,
       SRC_FILE_NAME, SRC_FILE_DATE, SRC_ROW_NUMBER
FROM SKYPOINTS.RAW.COUNTRY_FILE_USA;

-- Known limitation: 7-digit US dates such as 1052022 are ambiguous (1/05 vs 10/5). The
-- single-digit-month reading is used; confirm with the data owner.

-- =============================================================================
-- 03_split_by_country.sql | STG -> per-country CORE tables, "latest record wins"
--
-- Rule: per MEMBER_ID the winner is the record with the greatest (SRC_FILE_DATE, SRC_ROW_NUMBER).
--       A winner older than what CORE already holds (late/replayed file) must NOT overwrite it.
-- Moves: if the winner's country differs from MEMBER_COUNTRY_MAP the row is deleted from the old
--        country table and inserted into the new one inside ONE transaction, so a member is never
--        in two country tables or in none.
-- Snowflake notes:
--   * CREATE TABLE is DDL and commits implicitly, so every table is created BEFORE the transaction.
--   * All data changes are set-based. The only loops are over the distinct countries (tens).
-- Run order: 01 -> 02 -> 05 (validations) -> this script.
-- =============================================================================

CREATE OR REPLACE PROCEDURE SKYPOINTS.CORE.ENSURE_COUNTRY_TABLE(P_TABLE VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
BEGIN
    EXECUTE IMMEDIATE 'CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.' || :P_TABLE ||
                      ' LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE';
    RETURN 'ok';
END;
$$;

CREATE OR REPLACE PROCEDURE SKYPOINTS.CORE.SPLIT_MEMBERS_BY_COUNTRY()
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
    c_ensure CURSOR FOR SELECT DISTINCT COUNTRY_CODE, TABLE_NAME FROM SKYPOINTS.CORE.DIM_COUNTRY;
    c_move   CURSOR FOR SELECT DISTINCT COUNTRY_CODE, TABLE_NAME FROM SKYPOINTS.CORE.DIM_COUNTRY;
    c_upsert CURSOR FOR SELECT DISTINCT COUNTRY_CODE, TABLE_NAME FROM SKYPOINTS.CORE.DIM_COUNTRY;
    v_cc    VARCHAR;
    v_tbl   VARCHAR;
    v_sql   VARCHAR;
    v_total NUMBER DEFAULT 0;
BEGIN
    -- 1. Make sure every country table exists (DDL, outside the transaction).
    FOR rec IN c_ensure DO
        v_tbl := rec.TABLE_NAME;
        CALL SKYPOINTS.CORE.ENSURE_COUNTRY_TABLE(:v_tbl);
    END FOR;

    -- 2. Winners: one row per member (QUALIFY), ignoring REJECTed rows and anything older than CORE.
    CREATE OR REPLACE TEMPORARY TABLE WINNERS AS
    SELECT s.*
    FROM SKYPOINTS.STG.MEMBER_STG s
    LEFT JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = s.MEMBER_ID
    WHERE s.DQ_STATUS <> 'REJECT'
      AND s.MEMBER_ID IS NOT NULL
      AND (m.MEMBER_ID IS NULL OR s.SRC_FILE_DATE >= m.SRC_FILE_DATE)
    QUALIFY ROW_NUMBER() OVER (PARTITION BY s.MEMBER_ID
                               ORDER BY s.SRC_FILE_DATE DESC, s.SRC_ROW_NUMBER DESC) = 1;

    BEGIN TRANSACTION;

    -- 3. Movers: delete the member from the OLD country table (the routing table tells us which).
    FOR rec IN c_move DO
        v_cc := rec.COUNTRY_CODE;
        v_tbl := rec.TABLE_NAME;
        v_sql := 'DELETE FROM SKYPOINTS.CORE.' || v_tbl || ' WHERE MEMBER_ID IN (' ||
                 ' SELECT w.MEMBER_ID FROM WINNERS w' ||
                 ' JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = w.MEMBER_ID' ||
                 ' WHERE m.COUNTRY_CODE = ''' || v_cc || ''' AND w.COUNTRY_CODE <> m.COUNTRY_CODE)';
        EXECUTE IMMEDIATE :v_sql;
    END FOR;

    -- 4. Upsert the winners into their country table.
    FOR rec IN c_upsert DO
        v_cc := rec.COUNTRY_CODE;
        v_tbl := rec.TABLE_NAME;
        v_sql := 'MERGE INTO SKYPOINTS.CORE.' || v_tbl || ' t ' ||
          'USING (SELECT * FROM WINNERS WHERE COUNTRY_CODE = ''' || v_cc || ''') s ' ||
          'ON t.MEMBER_ID = s.MEMBER_ID ' ||
          'WHEN MATCHED THEN UPDATE SET MEMBER_NAME = s.MEMBER_NAME, ENROLLMENT_DATE = s.ENROLLMENT_DATE, ' ||
          'LAST_FLIGHT_DATE = s.LAST_FLIGHT_DATE, TIER_CODE = s.TIER_CODE, AGENT_NAME = s.AGENT_NAME, ' ||
          'STATE = s.STATE, COUNTRY_CODE = s.COUNTRY_CODE, POST_CODE = s.POST_CODE, DOB = s.DOB, ' ||
          'IS_ACTIVE = s.IS_ACTIVE, AGE = s.AGE, STALE_MEMBER = s.STALE_MEMBER, ' ||
          'SRC_FILE_DATE = s.SRC_FILE_DATE, MEMBER_TYPE = s.MEMBER_TYPE, UPDATED_TS = CURRENT_TIMESTAMP() ' ||
          'WHEN NOT MATCHED THEN INSERT (MEMBER_ID, MEMBER_NAME, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE, ' ||
          'AGENT_NAME, STATE, COUNTRY_CODE, POST_CODE, DOB, IS_ACTIVE, AGE, STALE_MEMBER, SRC_FILE_DATE, MEMBER_TYPE) ' ||
          'VALUES (s.MEMBER_ID, s.MEMBER_NAME, s.ENROLLMENT_DATE, s.LAST_FLIGHT_DATE, s.TIER_CODE, s.AGENT_NAME, ' ||
          's.STATE, s.COUNTRY_CODE, s.POST_CODE, s.DOB, s.IS_ACTIVE, s.AGE, s.STALE_MEMBER, s.SRC_FILE_DATE, s.MEMBER_TYPE)';
        EXECUTE IMMEDIATE :v_sql;
    END FOR;

    -- 5. Routing table last, so step 3 still saw the OLD country.
    MERGE INTO SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m
    USING WINNERS w ON m.MEMBER_ID = w.MEMBER_ID
    WHEN MATCHED THEN UPDATE SET COUNTRY_CODE = w.COUNTRY_CODE,
                                 SRC_FILE_DATE = w.SRC_FILE_DATE,
                                 UPDATED_TS = CURRENT_TIMESTAMP()
    WHEN NOT MATCHED THEN INSERT (MEMBER_ID, COUNTRY_CODE, SRC_FILE_DATE)
                          VALUES (w.MEMBER_ID, w.COUNTRY_CODE, w.SRC_FILE_DATE);

    SELECT COUNT(*) INTO :v_total FROM WINNERS;
    COMMIT;
    RETURN 'members upserted: ' || :v_total;
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;

-- Unified read view across the seeded country tables (add a UNION ALL line for each new country).
CREATE OR REPLACE VIEW SKYPOINTS.CORE.V_MEMBERS_ALL AS
          SELECT * FROM SKYPOINTS.CORE.MEMBERS_IN
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_US
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_PH
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_CA
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_AU;

-- Run it, then inspect:
CALL SKYPOINTS.CORE.SPLIT_MEMBERS_BY_COUNTRY();
SELECT COUNTRY_CODE, COUNT(*) AS members FROM SKYPOINTS.CORE.V_MEMBERS_ALL GROUP BY 1 ORDER BY 1;

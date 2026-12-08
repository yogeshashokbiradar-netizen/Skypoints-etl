-- =============================================================================
-- 03_split_by_country.sql | STG -> per-country CORE tables, "latest record wins"
--
-- Rule: for each MEMBER_ID the winning record is the one with the greatest
--       (SRC_FILE_DATE, SRC_ROW_NUMBER). Newer file beats older file; within one
--       file the later line beats the earlier line. A winning record can be older
--       than what is already in CORE (late/replayed file) -> it must NOT overwrite.
--
-- Moves: if the winner's country differs from MEMBER_COUNTRY_MAP, the row is deleted
--        from the old country table and inserted into the new one, in ONE transaction,
--        so a member is never in two country tables or in none.
--
-- Scale: all set-based. No row-by-row loops; the only loop is over distinct countries
--        (tens, not billions). Each country MERGE touches only that country's table and
--        prunes on the MEMBER_ID clustering key.
-- =============================================================================

-- 3a. Create a country table on first sight of a new country (no code change per country).
CREATE OR REPLACE PROCEDURE SKYPOINTS.CORE.ENSURE_COUNTRY_TABLE(P_TABLE VARCHAR)
RETURNS VARCHAR LANGUAGE SQL AS
$$
BEGIN
    EXECUTE IMMEDIATE
      'CREATE TABLE IF NOT EXISTS SKYPOINTS.CORE.' || :P_TABLE ||
      ' LIKE SKYPOINTS.CORE.MEMBERS_TEMPLATE';
    RETURN 'ok';
END;
$$;

-- 3b. Main procedure.
CREATE OR REPLACE PROCEDURE SKYPOINTS.CORE.SPLIT_MEMBERS_BY_COUNTRY()
RETURNS VARCHAR LANGUAGE SQL AS
$$
DECLARE
    c CURSOR FOR SELECT DISTINCT d.COUNTRY_CODE, d.TABLE_NAME
                 FROM SKYPOINTS.STG.MEMBER_STG s
                 JOIN SKYPOINTS.CORE.DIM_COUNTRY d ON d.ALIAS = s.COUNTRY_RAW
                 WHERE s.DQ_STATUS <> 'REJECT';
    v_cc VARCHAR; v_tbl VARCHAR; v_total NUMBER DEFAULT 0;
BEGIN
    BEGIN TRANSACTION;

    -- Winners: dedupe the batch (QUALIFY) and drop anything older than what CORE holds.
    CREATE OR REPLACE TEMPORARY TABLE WINNERS AS
    SELECT s.*
    FROM SKYPOINTS.STG.MEMBER_STG s
    LEFT JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = s.MEMBER_ID
    WHERE s.DQ_STATUS <> 'REJECT'
      AND (m.MEMBER_ID IS NULL OR s.SRC_FILE_DATE >= m.SRC_FILE_DATE)   -- stale replay guard
    QUALIFY ROW_NUMBER() OVER (PARTITION BY s.MEMBER_ID
                               ORDER BY s.SRC_FILE_DATE DESC, s.SRC_ROW_NUMBER DESC) = 1;

    -- Movers: members whose country changed. Remove from the OLD table first.
    FOR rec IN (SELECT DISTINCT d_old.TABLE_NAME AS OLD_TBL
                FROM WINNERS w
                JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = w.MEMBER_ID
                JOIN SKYPOINTS.CORE.DIM_COUNTRY d_old ON d_old.COUNTRY_CODE = m.COUNTRY_CODE
                WHERE m.COUNTRY_CODE <> w.COUNTRY_CODE) DO
        EXECUTE IMMEDIATE
          'DELETE FROM SKYPOINTS.CORE.' || rec.OLD_TBL || ' t USING WINNERS w ' ||
          'JOIN SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m ON m.MEMBER_ID = w.MEMBER_ID ' ||
          'WHERE t.MEMBER_ID = w.MEMBER_ID AND m.COUNTRY_CODE <> w.COUNTRY_CODE ' ||
          'AND m.COUNTRY_CODE = (SELECT ANY_VALUE(COUNTRY_CODE) FROM SKYPOINTS.CORE.DIM_COUNTRY WHERE TABLE_NAME = ''' || rec.OLD_TBL || ''')';
    END FOR;

    -- Upsert into each country's table.
    OPEN c;
    FOR rec IN c DO
        v_cc := rec.COUNTRY_CODE;  v_tbl := rec.TABLE_NAME;
        CALL SKYPOINTS.CORE.ENSURE_COUNTRY_TABLE(:v_tbl);
        EXECUTE IMMEDIATE
          'MERGE INTO SKYPOINTS.CORE.' || :v_tbl || ' t ' ||
          'USING (SELECT * FROM WINNERS WHERE COUNTRY_CODE = ''' || :v_cc || ''') s ' ||
          'ON t.MEMBER_ID = s.MEMBER_ID ' ||
          'WHEN MATCHED THEN UPDATE SET MEMBER_NAME=s.MEMBER_NAME, ENROLLMENT_DATE=s.ENROLLMENT_DATE, ' ||
          '  LAST_FLIGHT_DATE=s.LAST_FLIGHT_DATE, TIER_CODE=s.TIER_CODE, AGENT_NAME=s.AGENT_NAME, ' ||
          '  STATE=s.STATE, COUNTRY_CODE=s.COUNTRY_CODE, POST_CODE=s.POST_CODE, DOB=s.DOB, ' ||
          '  IS_ACTIVE=s.IS_ACTIVE, AGE=s.AGE, STALE_MEMBER=s.STALE_MEMBER, ' ||
          '  SRC_FILE_DATE=s.SRC_FILE_DATE, MEMBER_TYPE=s.MEMBER_TYPE, UPDATED_TS=CURRENT_TIMESTAMP() ' ||
          'WHEN NOT MATCHED THEN INSERT (MEMBER_ID, MEMBER_NAME, ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE, ' ||
          '  AGENT_NAME, STATE, COUNTRY_CODE, POST_CODE, DOB, IS_ACTIVE, AGE, STALE_MEMBER, SRC_FILE_DATE, MEMBER_TYPE) ' ||
          'VALUES (s.MEMBER_ID, s.MEMBER_NAME, s.ENROLLMENT_DATE, s.LAST_FLIGHT_DATE, s.TIER_CODE, s.AGENT_NAME, ' ||
          '  s.STATE, s.COUNTRY_CODE, s.POST_CODE, s.DOB, s.IS_ACTIVE, s.AGE, s.STALE_MEMBER, s.SRC_FILE_DATE, s.MEMBER_TYPE)';
    END FOR;
    CLOSE c;

    -- Routing table last, so the mover-delete above still saw the OLD country.
    MERGE INTO SKYPOINTS.CORE.MEMBER_COUNTRY_MAP m
    USING WINNERS w ON m.MEMBER_ID = w.MEMBER_ID
    WHEN MATCHED THEN UPDATE SET COUNTRY_CODE = w.COUNTRY_CODE,
                                 SRC_FILE_DATE = w.SRC_FILE_DATE, UPDATED_TS = CURRENT_TIMESTAMP()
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

-- CALL SKYPOINTS.CORE.SPLIT_MEMBERS_BY_COUNTRY();

-- Unified read view across all countries (e.g. for the redemption join). Regenerate
-- when a new country table appears (or build it from INFORMATION_SCHEMA in the procedure).
CREATE OR REPLACE VIEW SKYPOINTS.CORE.V_MEMBERS_ALL AS
          SELECT * FROM SKYPOINTS.CORE.MEMBERS_IN
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_US
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_PH
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_CA
UNION ALL SELECT * FROM SKYPOINTS.CORE.MEMBERS_AU;

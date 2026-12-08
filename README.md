# SkyPoints Loyalty ETL

Splits a daily member flat file into per-country tables (latest record wins when a member moves
country) and flattens the partner airlines' JSON redemption feed. Built for billions of rows/day.

* **`sql/`** is the production implementation (Snowflake).
* **`src/skypoints/`** is a small Python reference implementation of the same rules, used for the
  unit tests and a local demo. It is not the billion-row engine.

```
sql/01_ddl.sql                RAW landing, STG staging, CORE country tables, DQ tables      (deliverable 1)
sql/02_load_staging.sql       COPY into RAW, typed load into STG with AGE + STALE_MEMBER    (deliverable 2)
sql/03_split_by_country.sql   per-country MERGE, latest-record-wins, country moves          (deliverable 3)
sql/04_redemptions.sql        JSON -> LATERAL FLATTEN -> REDEMPTION_FACT, join-back view    (deliverable 4)
sql/05_validations.sql        data-quality rules + post-load invariants                     (deliverable 5)
sql/06_country_files.sql      AUS / IND / USA source files -> canonical landing shape
```

## Run locally

```bash
python -m pytest -q                                              # 49 tests
PYTHONPATH=src python -m skypoints.pipeline --as-of 2024-01-20   # writes ./out/ (needs openpyxl for the .xlsx files)
```

`data/sample/` holds the five sample rows from the brief plus a second file that exercises a country
move, a duplicate key, a blank name, an unmapped country, a bad DOB and a bad Is_Active flag.

## Architecture

```
 members_YYYYMMDD.txt ─COPY─▶ RAW.MEMBER_LANDING (all VARCHAR, append-only, lineage cols)
                                   │  TRY_ casts, DOB fix, country alias map, AGE, STALE_MEMBER
                                   ▼
                              STG.MEMBER_STG ──validations──▶ DQ.DQ_ISSUE (ERROR rows => REJECT)
                                   │  QUALIFY ROW_NUMBER() latest-wins, stale-replay guard
                                   ▼
        CORE.MEMBER_COUNTRY_MAP  ◀── routing ──▶  CORE.MEMBERS_IN / _US / _PH / _CA / _AU ...

 redemptions_YYYYMMDD.json ─COPY─▶ RAW.REDEMPTION_LANDING (VARIANT) ─FLATTEN─▶ STG ─MERGE─▶ CORE.REDEMPTION_FACT
```

### Key decisions

| Decision | Why |
|---|---|
| Land everything as VARCHAR/VARIANT | A bad value can never fail the load; bad rows are reported by rules, and raw stays replayable. |
| `TRY_*` casts in staging | Bad data becomes NULL and is caught by validation instead of aborting a billion-row job. |
| **Latest wins = max(SRC_FILE_DATE, SRC_ROW_NUMBER)** per member | Newer file beats older; within a file the later line wins. Deterministic and independent of load order. |
| Stale-replay guard | A re-delivered old file cannot overwrite newer data. |
| `MEMBER_COUNTRY_MAP` routing table | A move needs one delete from the known old table plus one insert, in one transaction, instead of scanning every country table. |
| Country alias dimension | The sample mixes `USA`, `AU`, `PHIL`. Without a mapping you get `Table_AU` and `Table_AUS`. Unmapped countries are rejected, not turned into new tables. |
| Country tables created from a template | A new country needs a dimension row, not a code change. |
| Set-based SQL only | The only loop is over distinct countries. Each MERGE prunes on the `MEMBER_ID` clustering key. |
| Redemption key = `TXN_ID`, newest feed wins | A PENDING txn is re-sent as COMPLETED; an older replay cannot roll status back. |

### Scaling to billions per day

* Load through `COPY INTO` (or Snowpipe for continuous arrival); it is idempotent per file, so reruns do not duplicate.
* Process by `SRC_FILE_DATE` batch so each run touches one day of data. Raw and fact tables are clustered by date and member.
* Dedupe within the batch with `QUALIFY`, then MERGE on the clustered key. Avoid `DISTINCT`/self-joins over the full history.
* Use a large warehouse for the daily load and a small one for validations and reads. Split very large files at the source (about 100-250 MB compressed) for parallel COPY.
* Validations are set-based `INSERT ... SELECT` statements, one per rule, so they scale with the warehouse.

## Derived columns

* **Age** is birthday-aware (whole years completed). `DATEDIFF('year')` alone over-counts anyone whose birthday has not happened yet this year.
* **Stale_Member** is `TRUE` when days since `Last_Flight_Date` is strictly greater than 90. If there is no flight date the value is `NULL` (unknown), not `FALSE`, because "never flown" is a different state from "recently flew". Easy to flip if the business wants otherwise.
* Both are computed against an injectable `run_date`, so backfills and tests are reproducible.

## Joining redemptions to members

Join key is `MEMBER_ID`. Members live in per-country tables, so either join through `MEMBER_COUNTRY_MAP`
(a point lookup that reads one country table) or use `V_MEMBERS_ALL` (simple, scans every country). The
view `V_REDEMPTION_WITH_MEMBER` uses a `LEFT JOIN` from the fact so an unknown member shows up as an
orphan instead of silently disappearing.

## Data issues found in the supplied sample, and how they are handled

| Observation | Handling |
|---|---|
| Country is `USA`, `IND`, `PHIL`, `CAN`, `AU` (3-letter, abbreviation and 2-letter mixed) | `DIM_COUNTRY` alias table to canonical ISO-2; unmapped = ERROR. |
| State `CA` (California) and country code `CA` (Canada) collide as strings | Country and state are never compared or merged; noted for the data owner. |
| DOB `3051985`: leading zero lost in the staging extract; DDMMYYYY vs MMDDYYYY is ambiguous | Left-pad to 8 digits, parse as DDMMYYYY, WARN on unparseable. **Assumption to confirm.** |
| Member IDs `22345` and `2256` are shorter than the 6-digit rest | V11 WARN (possible truncation or zero-stripping). Spec allows VARCHAR(18), so not rejected. |
| Agent_Name blank for most rows in the staging sample | Optional per spec: WARN V13, tracked for trend. |
| Spec has 11 columns (incl. Post Code, INT) but sample rows have 10 fields | Parser keeps the field count; short/long rows are ERROR V14. Post Code is loaded as NULL until the layout is clarified. |
| Spec marks **Member Name** as the key column, not Member ID | Names are not unique, so `MEMBER_ID` is used as the key. **Confirm with the data owner.** |
| Staging header says `County`, `Flag`, `Mem_Id` vs file `Country`, `Is_Active`, `Member_Id` | Staging uses the file's names. |
| The header is wrapped over two physical lines in the spec | Parser joins continuation lines. |
| `Last_Flight_Date` 2012 against any current date | Everything in the sample is stale. Expected. |

## The per-country source files (AUS.xlsx, IND.xlsx, USA.xlsx)

The assessment also ships one small file per country. They do not share a layout, so
`src/skypoints/country_files.py` (and `sql/06_country_files.sql`) map each onto the canonical record and
reuse the same staging, validation and split code.

| File | Columns | What is unusual |
|---|---|---|
| AUS | Unique ID, Member Name, Tier Type, Date of Birth, Date of Enrollment, Date of Flight | DOB is the text `NULL` for one member; one enrollment date is the impossible text `2021-13-13`; the rest are real Excel dates. |
| IND | ID, Name, DOB, TierCode, EnrollmentDate, Individual or Corporate, Flight Date | Extra `I`/`C` column, kept as `MEMBER_TYPE`. |
| USA | ID, Name, TierCode, EnrollmentDate, FlightDate | No DOB (Age is NULL); dates are unpadded M/D/YYYY integers such as `6152022`. |

* **IDs collide.** All three files use IDs 1, 2, 3. They are namespaced `AU-1`, `IN-1`, `US-1`. Without that, the
  latest-wins rule would treat three different people as one member who keeps moving countries.
* **Country comes from the file name**, because none of the files has a country column.
* **Bad values are passed through, not dropped.** The AUS `2021-13-13` row is rejected by rule V03; the `NULL` DOB
  is treated as missing (DOB is optional).
* **Ambiguous dates.** `1052022` could be 1/05/2022 or 10/5/2022 (same for `1152022`). The single-digit-month reading
  is used, which also keeps flight after enrollment. The run prints a note for each; **confirm with the data owner.**
* A header-alias map handles the different column names, so a new layout usually needs only a new alias, and
  unrecognised columns are reported rather than silently ignored. `.csv` versions of the files work too.
* Agent_Name is not expected from these sources, so rule V13 does not fire for them. V15 checks the `I`/`C` domain.

## Validation rules

Members: V01 name, V02 id, V03 enrollment date (mandatory), V04 duplicate key, V05 country mapping,
V06 DOB parse, V07 DOB range, V08 date order/future, V09 active flag domain, V10 tier domain, V11 id format,
V12 field length, V13 missing agent, V14 field count, V15 member type. Redemptions: R01 mandatory, R02 miles > 0,
R03 status domain, R04 txn after feed date, R05 duplicate txn, R06 orphan member.
ERROR rows are rejected and never reach CORE; WARN rows load and are logged. Post-load invariants
(key uniqueness across all country tables, routing table agrees with table contents) are at the end of
`05_validations.sql`.

## Caveats

* The SQL was written for Snowflake but **I could not run it against a Snowflake account here**. The Python
  tests exercise the same rules, not the SQL. Run scripts 01-05 on a trial account (and expect to fix small syntax
  issues in the Snowflake Scripting procedure) before the live demo.
* `V_MEMBERS_ALL` is a static `UNION ALL` of the five seeded countries; regenerate it when a country is added.
* Assumed values to confirm: valid tiers (GLD/SLV/PLT), Is_Active domain (A/I), redemption statuses.

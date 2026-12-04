SET ROLE haf_stats_owner;

-- Feature: daily active users (get_daily_active_users endpoint).
--
-- An "active user" is an account that authored (signed) at least one non-trivial
-- operation in a period; "operations" is the volume of such ops. Both are exact
-- (no HLL/approximation), bucketed at day grain and rolled up to week/month in the
-- endpoint.
--
-- Actor source: hive.get_required_authorities(op.body). It returns the account(s)
-- that had to sign an operation - voter (vote), author (comment), from (transfer),
-- and every required_posting_auths/required_auths signer (custom_json) - for ANY
-- operation, not just a hardcoded handful. This is the whole point of the function
-- (haf#281) and is what makes the ALL rollup a true "any authored op" count rather
-- than the union of a few known op types. Two consequences we rely on:
--   * Virtual ops (producer_reward, fills, ...) return no authority, so block/witness
--     activity is excluded for free. We also pre-filter them by is_virtual so the
--     function is never called on them (~half the op stream).
--   * A few non-virtual ops have no signer (pow/pow2 - mined blocks); the LATERAL
--     INNER-join drops them automatically.
--
-- op_class encodes the operation category. The named classes are a fixed,
-- endpoint-facing set; -1 is a RESERVED synthetic class meaning "ALL authored ops".
--   -1 = ALL  (every authored op, including op types beyond the named five)
--    1 = post           (comment_operation with empty parent_author)
--    2 = comment        (comment_operation with a parent_author)
--    3 = vote
--    4 = transfer
--    5 = custom_json
-- IMPORTANT: op_class = -1 is computed independently over the whole op stream. It is
-- NOT the sum of the per-class rows - account_update, witness ops, etc. are real
-- activity the five named classes do not cover. Never derive ALL by summing classes.
--
-- Two tables, split by how each metric combines across block-range batches (the same
-- counter/membership split as process_content_stats' network_vote_daily /
-- network_voter_daily):
--   active_users_daily      one row per (day, op_class, account_id). active_accounts
--                           is NOT additive across batches (an account active in two
--                           batches on the same day must count once), so we store the
--                           distinct presence set idempotently and COUNT(DISTINCT
--                           account_id) in the period refresh below at day, week and
--                           month grain. Each row also carries ops — the account's
--                           authored-op count for that day/class — which IS additive
--                           (op_id sets are disjoint across batches), used by
--                           get_network_top_accounts' transaction_count leaderboard.
--                           COUNT(DISTINCT op_id) per account, so an op listing the
--                           same signer under several roles still counts once for it.
--                           Kept only for the retention window (db/daily_retention.sql):
--                           the rows before it are final in the rollups and deleted.
--   active_user_ops_daily   additive per-(day, op_class) operation counter. operations
--                           is COUNT(DISTINCT op_id) within a batch (a multisig op is
--                           one operation, not one-per-signer); op_id ranges are
--                           disjoint across batches, so col = col + EXCLUDED is exact.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

-- Keyed (op_class, day, account_id): its one read besides the refreshes is
-- get_network_top_accounts' transaction_count edge days, op_class = -1 AND day BETWEEN, a range
-- scan of the key. Installs from before #124 have it keyed (day, op_class, account_id) with a
-- covering idx_aud_opclass_day beside it; db/daily_retention.sql rebuilds those on this key.
CREATE TABLE IF NOT EXISTS haf_stats_backend.active_users_daily (
    day DATE NOT NULL,
    op_class SMALLINT NOT NULL,
    account_id INT NOT NULL,
    ops INT NOT NULL DEFAULT 0,
    PRIMARY KEY (op_class, day, account_id)
);

-- Idempotent upgrade for installs that created the table before ops existed.
-- Guarded: no ACCESS EXCLUSIVE lock on a node that already has this column (#96).
SELECT haf_stats_app.apply_schema_migration(
    NOT EXISTS (
        SELECT 1
        FROM pg_attribute AS a
        WHERE
            a.attrelid = 'haf_stats_backend.active_users_daily'::REGCLASS
            AND a.attname = 'ops'
            AND NOT a.attisdropped
    ),
    'ALTER TABLE haf_stats_backend.active_users_daily
     ADD COLUMN IF NOT EXISTS ops INT NOT NULL DEFAULT 0',
    'active_users_daily.ops'
);

GRANT SELECT ON haf_stats_backend.active_users_daily TO haf_stats_user;

CREATE TABLE IF NOT EXISTS haf_stats_backend.active_user_ops_daily (
    day DATE NOT NULL,
    op_class SMALLINT NOT NULL,
    operations BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (day, op_class)
);

GRANT SELECT ON haf_stats_backend.active_user_ops_daily TO haf_stats_user;

-- Pre-aggregated endpoint rollup for get_daily_active_users. active_accounts is
-- non-additive (an account active on several days in a week/month counts once), so
-- the endpoint cannot sum daily counts and previously COUNT(DISTINCT)-scanned the
-- whole active_users_daily membership (500M+ rows, 80+ GB) on every request - several
-- seconds per call regardless of how few rows it returned, because all granularities
-- dedup the same member rows. Mirroring account_cohort_retention, we precompute one
-- row per (period_type, period, op_class) and let the endpoint do a cheap indexed
-- read. period is DATE_TRUNC(period_type, day); period_type is 'day' | 'week' |
-- 'month'; op_class matches active_users_daily (-1 = ALL, 1..5 named). The refresh is
-- exact - a full re-aggregation of the affected periods, no HLL/approximation. The PK
-- is ordered (period_type, op_class, period) to make the endpoint's
-- period-range-within-a-class read a single index range scan.
CREATE TABLE IF NOT EXISTS haf_stats_backend.active_users_period_counts (
    period_type TEXT NOT NULL,
    period DATE NOT NULL,
    op_class SMALLINT NOT NULL,
    active_accounts BIGINT NOT NULL DEFAULT 0,
    operations BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (period_type, op_class, period)
);

GRANT SELECT ON haf_stats_backend.active_users_period_counts TO haf_stats_user;

-- ---------------------------------------------------------------------------
-- Rollup refresh (feeds get_daily_active_users)
--
-- Recomputes active_users_period_counts for every day/week/month period touched
-- by [_lo, _hi], exactly (re-aggregates active_users_daily and
-- active_user_ops_daily). Passing NULL _hi keeps the old full-refresh behavior
-- from _lo forward for one-time repairs on already-synced nodes. Daily distinct is
-- just COUNT(*) - the (op_class, day, account_id) PK already guarantees one row
-- per account per day; week/month need COUNT(DISTINCT account_id). active_accounts
-- comes from the membership table, operations from the additive op counter, joined
-- per (period, op_class).
--
-- A period that starts before the first day active_users_daily still holds
-- (daily_retention_floor, db/daily_retention.sql) is never restated: its rows are final
-- and the members it would be recounted from are gone. So a refresh from genesis restates
-- from that day on.
-- ---------------------------------------------------------------------------

-- A previous app version defined this as a 1-argument function. An in-place upgrade runs
-- CREATE OR REPLACE for the 2-arg form below but leaves that legacy 1-arg overload in
-- place, and a 1-arg call would then be ambiguous between them ("function ... is not
-- unique"). Drop the legacy signature so only the single 2-arg form (with a defaulted
-- _hi) remains; 1-arg callers (install_app.sh full refresh) resolve to it unambiguously.
DROP FUNCTION IF EXISTS haf_stats_app.refresh_active_users_periods(DATE);

CREATE OR REPLACE FUNCTION haf_stats_app.refresh_active_users_periods(
    _lo DATE,
    _hi DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _floor CONSTANT DATE := (
        SELECT f.kept_from FROM haf_stats_app.daily_retention_floor AS f
        WHERE f.daily_table = 'active_users_daily'
    );
    _week_lo DATE := DATE_TRUNC('week', _lo)::DATE;
    _week_hi DATE := CASE
        WHEN _hi IS NULL THEN NULL
        ELSE (DATE_TRUNC('week', _hi)::DATE + INTERVAL '1 week')::DATE
    END;
    _month_lo DATE := DATE_TRUNC('month', _lo)::DATE;
    _month_hi DATE := CASE
        WHEN _hi IS NULL THEN NULL
        ELSE (DATE_TRUNC('month', _hi)::DATE + INTERVAL '1 month')::DATE
    END;
BEGIN
    -- The first day, week and month starting at or after the floor (GREATEST skips a NULL one).
    _lo := GREATEST(_lo, _floor);
    _week_lo := GREATEST(_week_lo,
        CASE WHEN DATE_TRUNC('week', _floor)::DATE = _floor THEN _floor
             ELSE (DATE_TRUNC('week', _floor) + INTERVAL '1 week')::DATE END);
    _month_lo := GREATEST(_month_lo,
        CASE WHEN DATE_TRUNC('month', _floor)::DATE = _floor THEN _floor
             ELSE (DATE_TRUNC('month', _floor) + INTERVAL '1 month')::DATE END);

    -- day: distinct-per-day == row count of the membership PK
    INSERT INTO haf_stats_backend.active_users_period_counts (period_type, period, op_class, active_accounts, operations)
    SELECT 'day', COALESCE(a.period, o.period), COALESCE(a.op_class, o.op_class), COALESCE(a.acct, 0), COALESCE(o.ops, 0)
    FROM (
        SELECT day AS period, op_class, COUNT(*) AS acct
        FROM haf_stats_backend.active_users_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
        GROUP BY day, op_class
    ) a
    FULL JOIN (
        SELECT day AS period, op_class, operations AS ops
        FROM haf_stats_backend.active_user_ops_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
    ) o ON o.period = a.period AND o.op_class = a.op_class
    ON CONFLICT (period_type, op_class, period) DO UPDATE SET
        active_accounts = EXCLUDED.active_accounts,
        operations = EXCLUDED.operations;

    -- week
    INSERT INTO haf_stats_backend.active_users_period_counts (period_type, period, op_class, active_accounts, operations)
    SELECT 'week', COALESCE(a.period, o.period), COALESCE(a.op_class, o.op_class), COALESCE(a.acct, 0), COALESCE(o.ops, 0)
    FROM (
        SELECT DATE_TRUNC('week', day)::DATE AS period, op_class, COUNT(DISTINCT account_id) AS acct
        FROM haf_stats_backend.active_users_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1, 2
    ) a
    FULL JOIN (
        SELECT DATE_TRUNC('week', day)::DATE AS period, op_class, SUM(operations) AS ops
        FROM haf_stats_backend.active_user_ops_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1, 2
    ) o ON o.period = a.period AND o.op_class = a.op_class
    ON CONFLICT (period_type, op_class, period) DO UPDATE SET
        active_accounts = EXCLUDED.active_accounts,
        operations = EXCLUDED.operations;

    -- month
    INSERT INTO haf_stats_backend.active_users_period_counts (period_type, period, op_class, active_accounts, operations)
    SELECT 'month', COALESCE(a.period, o.period), COALESCE(a.op_class, o.op_class), COALESCE(a.acct, 0), COALESCE(o.ops, 0)
    FROM (
        SELECT DATE_TRUNC('month', day)::DATE AS period, op_class, COUNT(DISTINCT account_id) AS acct
        FROM haf_stats_backend.active_users_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1, 2
    ) a
    FULL JOIN (
        SELECT DATE_TRUNC('month', day)::DATE AS period, op_class, SUM(operations) AS ops
        FROM haf_stats_backend.active_user_ops_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1, 2
    ) o ON o.period = a.period AND o.op_class = a.op_class
    ON CONFLICT (period_type, op_class, period) DO UPDATE SET
        active_accounts = EXCLUDED.active_accounts,
        operations = EXCLUDED.operations;
END;
$$;

-- ---------------------------------------------------------------------------
-- Per-account monthly rollup (get_network_top_accounts performance, issue #37)
--
-- active_users_period_counts above is NETWORK-WIDE (one row per period/op_class with
-- an account COUNT + op total), so it cannot serve a per-account leaderboard. This
-- table pre-aggregates per-account op totals at month grain for the ALL rollup
-- (op_class -1) — the only class get_network_top_accounts' transaction_count metric
-- reads. Its purpose mirrors account_financial_monthly: a 365-day transaction_count
-- leaderboard scans ~6.9M daily rows (~4s warm, worse cold); reading full interior
-- months here and the partial edges from active_users_daily keeps it byte-exact and
-- fast. ops is additive, so a month total is just SUM of the daily ops.
CREATE TABLE IF NOT EXISTS haf_stats_backend.active_users_account_monthly (
    month DATE NOT NULL,
    op_class SMALLINT NOT NULL,
    account_id INT NOT NULL,
    ops BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (month, op_class, account_id)
);

-- Leaderboard access path: an (op_class, month)-range scan across all accounts.
CREATE INDEX IF NOT EXISTS idx_auam_class_month
ON haf_stats_backend.active_users_account_monthly (op_class, month);

GRANT SELECT ON haf_stats_backend.active_users_account_monthly TO haf_stats_user;

-- Recompute every month touched by [_lo, _hi] exactly from active_users_daily, whole
-- months from their first day (see refresh_financial_monthly for the identical
-- rationale). Only op_class -1 is materialised (the sole consumer). REPLACE semantics;
-- NULL _hi restates from _lo forward for a one-time genesis backfill. Never a month before
-- the first day active_users_daily still holds, as in refresh_active_users_periods.
DROP FUNCTION IF EXISTS haf_stats_app.refresh_active_users_account_monthly;
CREATE OR REPLACE FUNCTION haf_stats_app.refresh_active_users_account_monthly(
    _lo DATE,
    _hi DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _floor CONSTANT DATE := (
        SELECT f.kept_from FROM haf_stats_app.daily_retention_floor AS f
        WHERE f.daily_table = 'active_users_daily'
    );
    _month_lo DATE := GREATEST(DATE_TRUNC('month', _lo)::DATE,
        CASE WHEN DATE_TRUNC('month', _floor)::DATE = _floor THEN _floor
             ELSE (DATE_TRUNC('month', _floor) + INTERVAL '1 month')::DATE END);
BEGIN
    INSERT INTO haf_stats_backend.active_users_account_monthly (month, op_class, account_id, ops)
    SELECT DATE_TRUNC('month', au.day)::DATE, au.op_class, au.account_id, SUM(au.ops)::BIGINT
    FROM haf_stats_backend.active_users_daily au
    WHERE au.op_class = -1
      AND au.day >= _month_lo
      AND (_hi IS NULL OR au.day <= _hi)
    GROUP BY DATE_TRUNC('month', au.day)::DATE, au.op_class, au.account_id
    ON CONFLICT (month, op_class, account_id) DO UPDATE SET
        ops = EXCLUDED.ops;
END;
$$;

-- ---------------------------------------------------------------------------
-- Processor
--
-- The shared batch-authored temp table feeds both active users and account cohorts.
-- Optimisation notes follow the in-repo siblings (process_content_stats,
-- process_account_cohorts) and the balance_tracker / hafbe HAF processors that run
-- over the same high-volume stream:
--
--  * Bound the shared scan by operation id as well as block_num. hafd.operation_id(b, 0)
--    is the first op id in block b, so the half-open id range [op_id(first,0),
--    op_id(last+1,0)) is exactly this block range and lets the planner range-scan the
--    operations primary key (the canonical haf_block_explorer idiom).
--
--  * Pre-exclude virtual ops (is_virtual) before the LATERAL so
--    get_required_authorities is never evaluated on the ~half of the stream that can
--    never yield an author.
--
--  * Resolve hafd accounts AFTER fan-out, once per DISTINCT actor name in the shared
--    helper (a busy voting bot recurs thousands of times per batch). name_ids is
--    MATERIALIZED so the lookup runs once over the small distinct-name set and hash-joins
--    back, instead of one index probe per actor row - the !370 /
--    process_account_vesting_stats idiom.
--
--  * The shared temp table is read directly below. It is already materialized, so avoid
--    copying it into a second CTE worktable before the membership and op-count rollups.
--
--  * Planner pins mirror process_account_vesting_stats: raised collapse limits for the
--    long CTE chain, jit off (short index-driven statements), bitmapscan off so the
--    operations PK range-scan is preferred over a bitmap heap scan.
--
--  * _shard, when given, is a shard of the users processor group (users_shards(),
--    db/process_block_range.sql): only the accounts whose id is _shard modulo the number of
--    shards get active_users_daily rows, and the batch's active_user_ops_daily counts are left
--    to process_active_user_ops, the users_ops group, which runs before every shard in call
--    order. The last shard alone refreshes the rollups that read every shard's rows and the
--    operation counts (or records the deferred refresh): no two groups upsert the same
--    (day, op_class) or refresh row. NULL is the whole batch, every step.
-- ---------------------------------------------------------------------------

-- The batch's active_user_ops_daily counts: one per operation, however many accounts signed it.
-- The users_ops processor group on its own, so that no users shard carries work over the whole
-- batch; process_active_users with no shard calls it too.
DROP FUNCTION IF EXISTS haf_stats_app.process_active_user_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.process_active_user_ops(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
SET from_collapse_limit = '16'
SET join_collapse_limit = '16'
SET enable_bitmapscan = 'off'
AS $$
BEGIN
    PERFORM haf_stats_app.prepare_batch_authored_ops(_first_block, _last_block);
    WITH
    -- One row per authored op, so a multi-signer op counts as one operation. An op's day and
    -- op_class are its own, so one row per op_id is one DISTINCT for both counts below
    -- instead of two COUNT(DISTINCT op_id). DISTINCT ON, never a hashed DISTINCT or GROUP BY:
    -- a HAF op id packs the block number and the op's position into one bigint, and
    -- hashint8 XOR-folds the two halves, so a 10k-block batch's ids collapse onto ~50 per
    -- hash value and a HashAggregate over them runs for minutes. DISTINCT ON is
    -- always a Unique over sorted input, here the temp table's primary key, which leads
    -- with op_id.
    batch_op AS MATERIALIZED (
        SELECT DISTINCT ON (op_id) day, op_class, op_id
        FROM haf_stats_batch_authored_ops
        ORDER BY op_id
    ),
    -- Operation volume per class plus the -1 ALL rollup.
    op_counts AS (
        SELECT day, op_class, COUNT(*) AS operations
        FROM batch_op
        WHERE op_class IS NOT NULL
        GROUP BY day, op_class
        UNION ALL
        SELECT day, -1::SMALLINT, COUNT(*)
        FROM batch_op
        GROUP BY day
    )
    INSERT INTO haf_stats_backend.active_user_ops_daily (day, op_class, operations)
    SELECT day, op_class, operations FROM op_counts
    ON CONFLICT (day, op_class) DO UPDATE SET
        operations = active_user_ops_daily.operations + EXCLUDED.operations;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.process_active_users;
CREATE OR REPLACE FUNCTION haf_stats_app.process_active_users(
    _first_block INT,
    _last_block INT,
    _shard INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
SET from_collapse_limit = '16'
SET join_collapse_limit = '16'
SET enable_bitmapscan = 'off'
AS $$
DECLARE
    _first_day DATE;
    _last_day DATE;
    _refresh_lo_block INT;
    _timed BOOLEAN;
    _t TIMESTAMPTZ;
    _shards CONSTANT INT := cardinality(haf_stats_app.users_shards());
BEGIN

    PERFORM haf_stats_app.prepare_batch_authored_ops(_first_block, _last_block);
    WITH
    -- Presence set + per-account op counts: per-class rows plus the -1 ALL rollup
    -- (every authored op). COUNT(*) counts operations: the shared table holds each
    -- (op_id, account_id) once (its primary key), so an account that
    -- get_required_authorities names under several roles of one op is still one row, and
    -- within a group every row is a different op. A plain count lets the planner
    -- hash-aggregate instead of sorting for a DISTINCT.
    membership AS (
        SELECT day, op_class, account_id, COUNT(*) AS ops
        FROM haf_stats_batch_authored_ops
        WHERE op_class IS NOT NULL
          AND (_shard IS NULL OR account_id % _shards = _shard)
        GROUP BY day, op_class, account_id
        UNION ALL
        SELECT day, -1::SMALLINT, account_id, COUNT(*)
        FROM haf_stats_batch_authored_ops
        WHERE _shard IS NULL OR account_id % _shards = _shard
        GROUP BY day, account_id
    )
    -- ops is additive (DO UPDATE adds), so this table is now reprocess-sensitive:
    -- re-running the same block range double-counts ops. Safe because each block range
    -- is processed exactly once (op_id ranges are disjoint across batches) — the same
    -- exactly-once assumption the additive active_user_ops_daily counter already relies
    -- on. The presence aspect (one row per day/class/account) stays idempotent.
    INSERT INTO haf_stats_backend.active_users_daily AS aud (day, op_class, account_id, ops)
    SELECT day, op_class, account_id, ops FROM membership
    ON CONFLICT (op_class, day, account_id) DO UPDATE SET
        ops = aud.ops + EXCLUDED.ops;

    IF _shard IS NULL THEN
        PERFORM haf_stats_app.process_active_user_ops(_first_block, _last_block);
    END IF;

-- Refresh the get_daily_active_users rollup. Like account_cohort_retention this is the
-- dominant per-batch cost yet feeds a coarse metric, so refresh only when the range
-- crosses a ~1200-block (~1 hour) boundary. Recompute every day/week/month period that
-- received data since the previous refresh. A batch fires whenever it crosses a 1200-block
-- bucket boundary, so every block processed since the previous fire lies either in the
-- bucket containing this batch's first block (LIVE batches that did not cross a boundary
-- accumulate there - up to ~1 hour, which can spill into the previous calendar day) or in
-- this batch itself (a MASSIVE catch-up batch may span many buckets). The lower bound
-- reaches back to that bucket's start, ((_first_block - 1) / 1200) * 1200 (the same bucket
-- the gate compares), which covers them all; anchoring on _first_block (not _last_block)
-- keeps coverage correct even when a firing batch spans several buckets after a skipped
-- one. Bounding _lo this tightly (vs the old genesis-ward scan) is the optimisation; _hi
-- just caps the upper end at this batch's last day. Each period is still recomputed exactly
-- from the membership/counter tables. A one-time full refresh remains available via
-- SELECT haf_stats_app.refresh_active_users_periods(<genesis day>, NULL), restating from the
-- first day active_users_daily still holds (db/daily_retention.sql).
IF (_last_block / 1200) <> ((_first_block - 1) / 1200) AND (_shard IS NULL OR _shard = _shards - 1) THEN
    _refresh_lo_block := GREATEST(((_first_block - 1) / 1200) * 1200, 1);
    SELECT created_at::DATE INTO _first_day FROM hafd.blocks WHERE num = _refresh_lo_block;
    SELECT created_at::DATE INTO _last_day  FROM hafd.blocks WHERE num = _last_block;
    -- _refresh_lo_block and _last_block are already-processed blocks, so their rows
    -- normally exist. Guard the pathological case (a missing hafd.blocks row from a gap or
    -- partial replay): a NULL _lo would make the refresh silently roll up nothing, so fall
    -- back to this batch's own first block (always present) to keep the touched days covered.
    IF _first_day IS NULL THEN
        SELECT created_at::DATE INTO _first_day FROM hafd.blocks WHERE num = _first_block;
    END IF;

    -- During massive sync, recorded instead (see defer_rollup_refresh, db/deferred_rollup_refreshes.sql).
    IF NOT haf_stats_app.defer_rollup_refresh('process_active_users', _first_day) THEN
        -- Per-refresh timings: see report_processor_timing (db/process_block_range.sql).
        _timed := current_setting('haf_stats.processor_timings', TRUE) = 'on';
        IF _timed THEN _t := clock_timestamp(); END IF;
        PERFORM haf_stats_app.refresh_active_users_periods(_first_day, _last_day);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('refresh_active_users_periods', _first_block, _last_block, _t, '{}', 'process_active_users'); END IF;
        -- Same touched-day range feeds the per-account monthly leaderboard rollup (#37).
        PERFORM haf_stats_app.refresh_active_users_account_monthly(_first_day, _last_day);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('refresh_active_users_account_monthly', _first_block, _last_block, _t, '{}', 'process_active_users'); END IF;
    END IF;
END IF;

END;
$$;

RESET ROLE;

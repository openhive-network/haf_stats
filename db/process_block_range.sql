SET ROLE haf_stats_owner;

-- Block range dispatcher.
-- Calls domain-specific processors in groups (see "Processor groups" below). Add calls to a
-- group as features are implemented.

-- ---------------------------------------------------------------------------
-- Per-processor timings, off unless the session sets haf_stats.processor_timings = on
-- (e.g. options=-c haf_stats.processor_timings=on on the block processor's connection).
--
-- process_block_range reads the setting once per batch; when it is off that comparison is
-- all it adds. The processors that call a rollup/period/retention refresh read it again
-- at the refresh call site, only on a batch that crosses the refresh's block boundary.
-- When it is on, each step's wall time and the batch's operation counts are sent to the
-- client as INFO lines, one line each, which haf_app_driver.py writes to its log when
-- run with --server-messages=INFO:
--
--   haf_stats_processor_timing {"first_block":..,"last_block":..,"step":"process_financial",
--                               "within":null,"seconds":..,"reads":["transfer_operation",...],
--                               "shard":null}
--   haf_stats_operation_counts {"first_block":..,"last_block":..,"seconds":..,"counts":[
--                               {"op_type":..,"virtual":..,"rows":..}]}
--
-- "within" is NULL for a step process_block_range calls, and names the processor for a
-- refresh timed inside one, whose seconds are therefore also in that processor's. "shard" is
-- NULL but for process_custom_json, timed once per shard of the custom_json group
-- (custom_json_shards()), process_account_cohorts and process_active_users, timed once per
-- shard of the users group (users_shards()), process_content_votes, once per shard of the votes
-- group (votes_shards()), and process_content_stats and process_content_cohorts, once per shard
-- of the content group (content_shards()), each shard's seconds a part of the step's.
-- "reads" names the op types a step selects ("non_virtual" for every non-virtual type):
-- prepare_batch_ops from hafd.operations, every other step from what it staged. Its rows read
-- are the batch's counts of those types. The
-- counts query is instrumentation: its own time is its "seconds", not any step's. INFO,
-- not NOTICE, because INFO reaches the client whatever client_min_messages says.
-- scripts/processor_timings_report.py parses both lines. Nothing is stored.
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS haf_stats_app.report_processor_timing;
CREATE OR REPLACE FUNCTION haf_stats_app.report_processor_timing(
    _step TEXT,
    _first_block INT,
    _last_block INT,
    _started TIMESTAMPTZ,
    _reads TEXT [],
    _within TEXT,
    _shard INT DEFAULT NULL
)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
VOLATILE
AS $$
BEGIN
    RAISE INFO 'haf_stats_processor_timing %', json_build_object(
        'first_block', _first_block,
        'last_block', _last_block,
        'step', _step,
        'within', _within,
        'seconds', EXTRACT(EPOCH FROM clock_timestamp() - _started),
        'reads', _reads,
        'shard', _shard
    );
    RETURN clock_timestamp();
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.report_operation_counts;
CREATE OR REPLACE FUNCTION haf_stats_app.report_operation_counts(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _started TIMESTAMPTZ := clock_timestamp();
    _counts JSONB;
BEGIN
    SELECT jsonb_agg(to_jsonb(c) ORDER BY c.op_type) INTO _counts
    FROM (
        SELECT
            replace(ot.name, 'hive::protocol::', '') AS op_type,
            ot.is_virtual AS virtual,
            COUNT(*) AS rows
        FROM hafd.operations AS o
        JOIN hafd.operation_types AS ot ON ot.id = o.op_type_id
        WHERE o.id >= hafd.operation_id(_first_block, 0)
          AND o.id < hafd.operation_id(_last_block + 1, 0)
        GROUP BY ot.name, ot.is_virtual
    ) AS c;

    -- jsonb, not json: json_agg puts a newline between elements, and the driver logs
    -- each line of a message as a line of its own.
    RAISE INFO 'haf_stats_operation_counts %', jsonb_build_object(
        'first_block', _first_block,
        'last_block', _last_block,
        'seconds', EXTRACT(EPOCH FROM clock_timestamp() - _started),
        'counts', COALESCE(_counts, '[]'::JSONB)
    );
END;
$$;

-- ---------------------------------------------------------------------------
-- The batch's operations, read from hafd.operations once per range.
--
-- Every processor reads its operations from this ON COMMIT DROP temp table rather than from
-- hafd.operations or hive.operations_view, so each op type is read and decoded once per batch
-- however many processors use it. process_block_range stages the full set first (_op_types
-- NULL); each processor also calls this lazily with the op types it reads, so direct calls
-- (the rebuild scripts, the install self-heals, the fixtures) still work and stage only what
-- they need. The range-key GUC, the staged-type GUC and the temp table's existence make a
-- call no-op when the range is already staged with every type it asks for; both GUCs are
-- transaction-local, so they end, and roll back, with the table. During parallel massive sync
-- the name is a view of the batch's shared staging instead ("Shared batch staging" below),
-- with the same GUCs set, so every call is a no-op there.
--
-- fill_batch_ops loads the rows into whatever haf_stats_batch_ops names and returns how many;
-- prepare_batch_ops makes the name a temp table to fill, and indexes and analyzes it, and
-- stage_shared_batch makes it a view of the shared table.
--
-- The full set is every non-virtual op (prepare_batch_authored_ops, process_network_ops and
-- exact_rc_for_range read them all), the hardcoded ids the processors filter on, and the
-- virtual types they resolve by name. hafd.operations, not operations_view: the haf_stats
-- context is non-forking, so every block it processes is irreversible.
--
-- op_bytes is the payload-size proxy the RC estimate is calibrated against (process_rc.sql),
-- serialized once here for the three rollups that sum it, and only for non-virtual ops.
-- custom_json_type_id is HAF's key for a custom_json op's id (hafd.custom_json_types), the key
-- both custom_json rollups store; NULL for every other op type.
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS haf_stats_app.batch_op_types;
CREATE OR REPLACE FUNCTION haf_stats_app.batch_op_types(
    _op_types INT []
)
RETURNS INT []
LANGUAGE sql
STABLE
AS $$
    SELECT CASE WHEN _op_types IS NOT NULL THEN _op_types ELSE (
        SELECT ARRAY[0, 1, 2, 17, 18, 73] || ARRAY_AGG(ot.id ORDER BY ot.id)
        FROM hafd.operation_types AS ot
        WHERE NOT ot.is_virtual
           OR ot.name IN (
               'hive::protocol::author_reward_operation',
               'hive::protocol::comment_benefactor_reward_operation',
               'hive::protocol::curation_reward_operation',
               'hive::protocol::interest_operation',
               'hive::protocol::fill_transfer_from_savings_operation',
               'hive::protocol::fill_vesting_withdraw_operation',
               'hive::protocol::producer_reward_operation',
               'hive::protocol::liquidity_reward_operation',
               'hive::protocol::proposal_pay_operation',
               'hive::protocol::fill_order_operation',
               'hive::protocol::account_created_operation',
               'hive::protocol::producer_missed_operation'
           )
    ) END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.fill_batch_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.fill_batch_ops(
    _first_block INT,
    _last_block INT,
    _types INT [],
    _full_set BOOLEAN
)
RETURNS BIGINT
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _rows BIGINT;
BEGIN
    IF _full_set THEN
        -- The full set is most of the range's operations, and the planner estimates the range
        -- at a few hundred of them whatever its size, so a join to hafd.blocks would be one
        -- index probe per operation. Driven from the range's blocks instead: one primary-key
        -- range scan of hafd.operations per block, a plan the estimate cannot change. OFFSET 0
        -- keeps the LATERAL subquery from being flattened back into an ordinary join.
        INSERT INTO haf_stats_batch_ops
            (op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value, op_bytes, custom_json_type_id)
        SELECT
            o.id,
            b.num,
            o.trx_in_block,
            o.op_type_id,
            b.created_at,
            b.created_at::DATE,
            o.body_value,
            CASE WHEN ot.is_virtual IS NOT TRUE THEN octet_length(o.body_value::TEXT) END,
            o.custom_json_type_id
        FROM hafd.blocks AS b
        CROSS JOIN LATERAL (
            SELECT op.id, op.trx_in_block, op.op_type_id, op.body_value, op.custom_json_type_id
            FROM hafd.operations AS op
            WHERE op.id >= hafd.operation_id(b.num, 0)
              AND op.id < hafd.operation_id(b.num + 1, 0)
              AND op.op_type_id = ANY(_types)
            OFFSET 0
        ) AS o
        LEFT JOIN hafd.operation_types AS ot ON ot.id = o.op_type_id
        WHERE b.num BETWEEN _first_block AND _last_block;
    ELSE
        -- A few op types: few operations, however long the range (the install self-heals and
        -- the rebuild scripts stage one or two types over up to the whole chain), so each is
        -- joined to its block by an index probe.
        INSERT INTO haf_stats_batch_ops
            (op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value, op_bytes, custom_json_type_id)
        SELECT
            o.id,
            b.num,
            o.trx_in_block,
            o.op_type_id,
            b.created_at,
            b.created_at::DATE,
            o.body_value,
            CASE WHEN ot.is_virtual IS NOT TRUE THEN octet_length(o.body_value::TEXT) END,
            o.custom_json_type_id
        FROM hafd.operations AS o
        JOIN hafd.blocks AS b ON b.num = hafd.operation_id_to_block_num(o.id)
        LEFT JOIN hafd.operation_types AS ot ON ot.id = o.op_type_id
        -- Both forms of the range: the id range is the operations primary key's; the derived
        -- block number is the Index Cond of hive_operations_op_type_id_block_num, which suits
        -- one or two types over a long range.
        WHERE o.id >= hafd.operation_id(_first_block, 0)
          AND o.id < hafd.operation_id(_last_block + 1, 0)
          AND hafd.operation_id_to_block_num(o.id) BETWEEN _first_block AND _last_block
          AND o.op_type_id = ANY(_types);
    END IF;
    GET DIAGNOSTICS _rows = ROW_COUNT;
    RETURN _rows;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.prepare_batch_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.prepare_batch_ops(
    _first_block INT,
    _last_block INT,
    _op_types INT [] DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _range_key TEXT := _first_block::TEXT || ':' || _last_block::TEXT;
    _types INT [] := haf_stats_app.batch_op_types(_op_types);
BEGIN
    IF current_setting('haf_stats.batch_ops_range', TRUE) = _range_key
       AND TO_REGCLASS('pg_temp.haf_stats_batch_ops') IS NOT NULL
       AND _types <@ NULLIF(current_setting('haf_stats.batch_ops_types', TRUE), '')::INT [] THEN
        RETURN;
    END IF;

    CREATE TEMP TABLE IF NOT EXISTS haf_stats_batch_ops (
        op_id BIGINT NOT NULL,
        block_num INT NOT NULL,
        trx_in_block SMALLINT,
        op_type_id SMALLINT NOT NULL,
        op_time TIMESTAMP NOT NULL,
        day DATE NOT NULL,
        body_value JSONB,
        op_bytes INT,
        custom_json_type_id SMALLINT,
        -- Filled only in the shared staging (fill_shared_batch_ops).
        signers TEXT []
    ) ON COMMIT DROP;

    TRUNCATE haf_stats_batch_ops;
    -- The processors' op_type_id filters are what the index is for; it is built after the
    -- load, which is cheaper than maintaining it through the INSERT. Dropped first so a
    -- second staging in the same transaction loads without it too.
    DROP INDEX IF EXISTS pg_temp.haf_stats_batch_ops_type_idx;

    PERFORM haf_stats_app.fill_batch_ops(_first_block, _last_block, _types, _op_types IS NULL);

    CREATE INDEX haf_stats_batch_ops_type_idx ON haf_stats_batch_ops (op_type_id, op_id);
    -- Not body_value: no plan filters or joins on the JSONB, and sampling it is most of the cost.
    ANALYZE haf_stats_batch_ops (op_id, block_num, trx_in_block, op_type_id, op_time, day, op_bytes);
    PERFORM set_config('haf_stats.batch_ops_range', _range_key, TRUE);
    PERFORM set_config('haf_stats.batch_ops_types', _types::TEXT, TRUE);
END;
$$;

-- The names of the accounts that sign an operation of type _op_type_id (named _type_name) with body
-- _body; an op whose signers cannot be read gives none, or a NULL. A single query of a
-- non-strict STABLE SQL function, so the planner inlines it into the query that calls it:
-- fill_batch_authored_ops reads an op's signers so, and fill_shared_batch_ops while it loads
-- the op.
--
-- Every arm's filter reads only the op's type and _safe, so it is a one-time filter of the arm and
-- only the arm for the op's type runs.
--
-- The four types that are most of the non-virtual stream sign with fields of their body, read here
-- directly: the same accounts hive.get_required_authorities returns for them, without building the
-- operation for it. Each op's signer fields are read as one array, so they cost one function call
-- per op: a body that lacks the field gives a null element, or no element, so no row; HAF gives ''
-- or raises, which also leaves the op no account. A non-array auths field is skipped rather than
-- raising.
--
-- Every other type through HAF, in the {type, value} form it takes, as operations_view builds it.
-- _safe is a constant of the calling statement, so only one of the two functions is ever called:
-- the plain one raises for an op whose authorities cannot be computed, the safe one gives it none.
DROP FUNCTION IF EXISTS haf_stats_app.op_signers;
CREATE OR REPLACE FUNCTION haf_stats_app.op_signers(
    _op_type_id INT,
    _type_name TEXT,
    _body JSONB,
    _safe BOOLEAN
)
RETURNS SETOF TEXT
LANGUAGE sql
STABLE
AS $$
    SELECT auth.name
    FROM jsonb_array_elements_text(CASE _op_type_id
        WHEN 0 THEN jsonb_build_array(_body -> 'voter')                -- vote_operation
        WHEN 1 THEN jsonb_build_array(_body -> 'author')               -- comment_operation
        WHEN 2 THEN jsonb_build_array(_body -> 'from')                 -- transfer_operation
        WHEN 18 THEN                                                   -- custom_json_operation
            (CASE WHEN jsonb_typeof(_body -> 'required_auths') = 'array'
                  THEN _body -> 'required_auths' ELSE '[]'::JSONB END)
            || (CASE WHEN jsonb_typeof(_body -> 'required_posting_auths') = 'array'
                     THEN _body -> 'required_posting_auths' ELSE '[]'::JSONB END)
    END) AS auth (name)
    WHERE _op_type_id IN (0, 1, 2, 18)
    UNION ALL
    SELECT r.account_name
    FROM hive.get_required_authorities(jsonb_build_object(
        'type', replace(_type_name, 'hive::protocol::', ''),
        'value', _body
    )) AS r
    WHERE _op_type_id NOT IN (0, 1, 2, 18) AND NOT _safe
    UNION ALL
    SELECT r.account_name
    FROM haf_stats_app.get_required_authorities_safe(jsonb_build_object(
        'type', replace(_type_name, 'hive::protocol::', ''),
        'value', _body
    )) AS r
    WHERE _op_type_id NOT IN (0, 1, 2, 18) AND _safe;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.fill_batch_authored_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.fill_batch_authored_ops()
RETURNS BIGINT
LANGUAGE plpgsql
SET jit = OFF
SET from_collapse_limit = '16'
SET join_collapse_limit = '16'
SET enable_bitmapscan = 'off'
SET enable_mergejoin = 'off'
SET enable_hashjoin = 'on'
AS $$
DECLARE
    _safe BOOLEAN := FALSE;
    _rows BIGINT;
BEGIN
    -- Returns the number of rows loaded.
    --
    -- Plain hive.get_required_authorities first (op_signers), for the types whose signers are not
    -- read from the body, in one subtransaction for the whole statement. Only if it fails is the
    -- statement run again through the per-row get_required_authorities_safe, whose
    -- subtransaction per op is what makes an op whose authorities cannot be computed
    -- contribute no rows. A batch with no such op therefore gets exactly the rows the safe
    -- wrapper would have given it, without its cost: the first run's rows roll back with its
    -- subtransaction. WHEN OTHERS because the safe wrapper treats any failure as authorless; a
    -- failure that is not the authority lookup's raises again from the second run.
    --
    -- The rows are inserted in primary-key order. The shared staging's table keeps its key
    -- through the load (stage_shared_batch), and in name order each row would go to a random
    -- page of the key: on a dense batch that cost more than the sort. Duplicate pairs are
    -- removed by that final step, on account ids rather than names. The join hashes the names
    -- (enable_mergejoin): a merge join would sort every authored row by name first. Hash joins
    -- are enabled here too because account_custom_json_rows disables them for its own join and
    -- calls this through prepare_batch_authored_ops (backfill_rc_exact's first staging of a
    -- day): with neither, the name join is a nested loop, quadratic in the range's rows.
    <<attempt>>
    LOOP
        BEGIN
            WITH authored AS MATERIALIZED (
                SELECT
                    s.op_id,
                    ra.account_name AS actor_name,
                    s.op_time,
                    s.day,
                    (CASE
                        WHEN s.op_type_id = 0 THEN 3::SMALLINT                 -- vote_operation
                        WHEN s.op_type_id = 1
                         AND COALESCE(s.body_value ->> 'parent_author', '') = ''
                                              THEN 1::SMALLINT                 -- comment_operation: post
                        WHEN s.op_type_id = 1 THEN 2::SMALLINT                 -- comment_operation: comment
                        WHEN s.op_type_id = 2 THEN 4::SMALLINT                 -- transfer_operation
                        WHEN s.op_type_id = 18 THEN 5::SMALLINT                -- custom_json_operation
                        ELSE NULL::SMALLINT                                    -- other authored op: ALL rollup only
                     END) AS op_class
                FROM haf_stats_batch_ops s
                JOIN hafd.operation_types ot ON ot.id = s.op_type_id AND NOT ot.is_virtual
                -- The shared staging's ops that keep no body carry their signers, read from it as
                -- they were loaded (fill_shared_batch_ops); every other op's are read from its body
                -- here. Both arms' filters read only the op, so each is a one-time filter of its
                -- arm and only one arm runs per op.
                CROSS JOIN LATERAL (
                    SELECT unnest(s.signers)
                    WHERE s.signers IS NOT NULL
                    UNION ALL
                    SELECT n.name
                    FROM haf_stats_app.op_signers(s.op_type_id, ot.name, s.body_value, _safe) AS n (name)
                    WHERE s.signers IS NULL
                ) ra (account_name)
                WHERE ra.account_name IS NOT NULL
            ),
            name_ids AS MATERIALIZED (
                SELECT av.name, av.id
                FROM hive.accounts_view av
                WHERE av.name IN (
                    SELECT DISTINCT actor_name
                    FROM authored
                )
            )
            INSERT INTO haf_stats_batch_authored_ops (op_id, account_id, op_time, day, op_class)
            SELECT DISTINCT a.op_id, ni.id, a.op_time, a.day, a.op_class
            FROM authored a
            JOIN name_ids ni ON ni.name = a.actor_name
            ORDER BY a.op_id, ni.id;
            GET DIAGNOSTICS _rows = ROW_COUNT;

            EXIT attempt;
        EXCEPTION WHEN OTHERS THEN
            IF _safe THEN
                RAISE;
            END IF;
            _safe := TRUE;
        END;
    END LOOP;
    RETURN _rows;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.prepare_batch_authored_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.prepare_batch_authored_ops(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _range_key TEXT := _first_block::TEXT || ':' || _last_block::TEXT;
BEGIN
    -- Shared by process_account_cohorts and process_active_users so the authority
    -- lookup and name resolution over the batch's non-virtual ops (prepare_batch_ops)
    -- run once per batch instead of twice. process_block_range builds it before the
    -- two consumers; each consumer also calls this lazily so direct rebuild invocations
    -- still work. The range-key GUC plus the temp-table existence check make the repeat
    -- calls within a batch no-ops; the table is ON COMMIT DROP so each batch rebuilds.
    -- fill_batch_authored_ops loads the rows, into the shared staging too (stage_shared_batch).
    IF current_setting('haf_stats.batch_authored_ops_range', TRUE) = _range_key
       AND TO_REGCLASS('pg_temp.haf_stats_batch_authored_ops') IS NOT NULL THEN
        RETURN;
    END IF;

    PERFORM haf_stats_app.prepare_batch_ops(_first_block, _last_block);

    CREATE TEMP TABLE IF NOT EXISTS haf_stats_batch_authored_ops (
        op_id BIGINT NOT NULL,
        account_id INT NOT NULL,
        op_time TIMESTAMP NOT NULL,
        day DATE NOT NULL,
        op_class SMALLINT
    ) ON COMMIT DROP;
    -- The primary key is added after the load: building it once is cheaper than inserting each
    -- row into it. Dropped first so a second staging in the same transaction loads without it
    -- too.
    ALTER TABLE haf_stats_batch_authored_ops DROP CONSTRAINT IF EXISTS haf_stats_batch_authored_ops_pkey;
    TRUNCATE haf_stats_batch_authored_ops;

    PERFORM haf_stats_app.fill_batch_authored_ops();

    -- The consumers count rows as operations (process_active_users) and join on op_id
    -- (account_custom_json_rows), so an (op, account) pair staged twice stops the batch.
    ALTER TABLE haf_stats_batch_authored_ops
        ADD CONSTRAINT haf_stats_batch_authored_ops_pkey PRIMARY KEY (op_id, account_id);
    ANALYZE haf_stats_batch_authored_ops;
    PERFORM set_config('haf_stats.batch_authored_ops_range', _range_key, FALSE);
END;
$$;

-- ---------------------------------------------------------------------------
-- Processor groups
--
-- The processors are called in groups: contiguous runs of the call order, each reading only
-- the batch's staged operations and what the processors before it in the same group wrote,
-- and writing tables no other group reads or writes within a batch. So the groups of one batch
-- can run in any order, or at once on separate connections, and write what the call order
-- writes:
--
--   financial    account_financial_*
--   users_ops    active_user_ops_daily: reads prepare_batch_authored_ops. One count per
--                operation over the whole batch, so a group of its own rather than any users
--                shard's work: it runs before the users shards, whose last refreshes from it
--   users        account_cohort_*, active_users*: both read prepare_batch_authored_ops. A group
--                per account shard (users_shards()), each writing only its accounts' rows; the
--                last refreshes the rollups
--   votes        content_votes: account_vote_daily, network_voter_daily, post_engagement_votes.
--                Reads only the staged ops and the post_engagement rows from before the batch,
--                or that content inserts in it, which it tells apart from the staged root
--                comment ops however content's commit falls (process_content_votes). A group
--                per account shard (votes_shards()), each writing only its accounts' rows; the
--                rows keyed by day (network_vote_daily, engagement_vote_touched_days) and the
--                vote rollup's refresh are the shards' rollup (process_content_votes_rollup).
--                Before content, so that content's engagement refresh in one session reads the
--                batch's vote counts; in the parallel sync the refreshes are deferred
--   community_registry
--                community_registry, community_role: reads the staged account_created and
--                community custom_json ops. Read by the content rollup alone, which waits for
--                it as for the content shards (sharded_groups()): a group of its own rather than
--                the first content shard's work over the whole batch beside its accounts' (#196)
--   content      content_stats' comment side and content_cohorts. A group per account shard
--                (content_shards()), each classifying and writing only its accounts' comments
--                (comment_registry, network_author_daily, the authors' account_content_daily
--                counts, the posts they create in post_engagement, author_cohort_members),
--                content_stats before content_cohorts (which reads the shard's
--                network_author_daily rows). What other accounts' rows, a community or a day
--                key -- the replies a post's author receives, the communities, the per-day
--                counts and touched days, the refreshes -- is the shards' rollup
--                (process_content_rollup), which reads community_registry. The votes and content
--                shards read the batch's comment and vote ops decoded once per batch
--                (prepare_batch_content_ops, db/process_content_stats.sql), each its own
--                accounts' rows by a staged key, not by decoding every op (#196)
--   custom_json  account_custom_json_*: reads prepare_batch_authored_ops, prepare_batch_exact_rc
--                and prepare_batch_custom_json_ops. A group per account shard
--                (custom_json_shards()), each writing only its accounts' rows
--   network      network_op_daily, network_custom_json_daily, witness_blocks_daily
--
-- A sharded group's rollup (sharded_groups()) applies what its shards leave for it: rows another
-- shard's accounts, or the whole batch, key, which the shards could not upsert at once without
-- waiting on each other's row locks until commit, or deadlocking. It runs once every shard of the
-- group, and every group it waits for, has applied the batch: in process_block_range after the
-- groups; in the parallel sync in the transaction of whichever of them commits last
-- (process_processor_group), so beside the other groups rather than after them
-- (run_shard_rollup).
--
-- Each group writes its own deferred_rollup_refreshes rows (keyed by processor). Every group
-- starts by staging the batch's operations: in one session the first group stages them and the
-- rest find them staged; a group on a worker connection reads the batch's shared staging
-- ("Shared batch staging" below), which was staged once before the groups started, and stages
-- for itself, lazily as a direct processor call does, only what is not shared for its range.
-- process_daily_retention is not in a group: it reads and rewrites what
-- users and custom_json write, and can restage this session's temp tables for an older day
-- (db/daily_retention.sql), so it runs after every group (run_daily_retention).
--
-- process_block_range runs the groups one after another in its own session. During massive sync
-- scripts/haf_stats_parallel.py deals them out to worker connections that run at once instead
-- (a connection runs its groups one after another), each group in its own transaction
-- (process_processor_group), and commits each with a row in processor_group_progress recording
-- that the group has applied the batch. The batch's own
-- transaction -- the one that moves the HAF context -- runs only once every group has
-- committed (finish_parallel_range): it deletes the batch's progress rows and records the batch
-- in app_status. So the context never moves past a batch a
-- group has not applied, and when the batch's transaction does not commit (a group failed, the
-- process crashed) the batch is delivered again and every group that already applied it skips
-- it: the progress row commits with the group's writes, or not at all. The row also holds the
-- group's wall time on its connection, which finish_parallel_range returns for the
-- coordinator's per-batch line. The batch's process_daily_retention runs once every group has
-- committed too, but in a transaction of its own on a connection of its own, beside the batch's
-- own transaction and the next batches (process_parallel_retention, db/haf_stats_app.sql).
-- ---------------------------------------------------------------------------

-- At most one row per group, and only while a batch is in flight: a group's row is written in
-- the transaction that applies the batch to the group's tables, and deleted in the transaction
-- that moves the HAF context past the batch. A regular logged table, so it survives a crash
-- exactly as the group's writes do.
CREATE TABLE IF NOT EXISTS haf_stats_app.processor_group_progress (
    group_name TEXT PRIMARY KEY,
    first_block INT NOT NULL,
    last_block INT NOT NULL,
    -- Seconds process_processor_group took to apply the rows' blocks; NULL on a row written
    -- before the column existed.
    seconds DOUBLE PRECISION,
    -- For a shard of a sharded group (sharded_groups()), how many shards its group had when it
    -- applied the rows (require_unchanged_shards); NULL for any other group, and on a row written
    -- before the column existed.
    shards SMALLINT
);

SELECT haf_stats_app.apply_schema_migration(
    NOT EXISTS (
        SELECT 1
        FROM pg_attribute AS a
        WHERE
            a.attrelid = 'haf_stats_app.processor_group_progress'::REGCLASS
            AND a.attname = 'seconds'
            AND NOT a.attisdropped
    ),
    'ALTER TABLE haf_stats_app.processor_group_progress
     ADD COLUMN IF NOT EXISTS seconds DOUBLE PRECISION',
    'processor_group_progress.seconds'
);

SELECT haf_stats_app.apply_schema_migration(
    NOT EXISTS (
        SELECT 1
        FROM pg_attribute AS a
        WHERE
            a.attrelid = 'haf_stats_app.processor_group_progress'::REGCLASS
            AND a.attname = 'shards'
            AND NOT a.attisdropped
    ),
    'ALTER TABLE haf_stats_app.processor_group_progress
     ADD COLUMN IF NOT EXISTS shards SMALLINT',
    'processor_group_progress.shards'
);

-- The custom_json group's shards, each a processor group of its own. The custom_json rollup's
-- rows are keyed by account, and shard i applies the batch to the accounts whose id is i modulo
-- the number of shards (process_custom_json): the shards write disjoint keys of
-- account_custom_json_daily, so they run at once without conflicting upserts, and together
-- they write what the whole group writes. The number is fixed here rather than by the sync's
-- parallelism because a progress row names its shard: change it only with no batch in flight
-- (no processor_group_progress row), which require_unchanged_shards enforces.
DROP FUNCTION IF EXISTS haf_stats_app.custom_json_shards;
CREATE OR REPLACE FUNCTION haf_stats_app.custom_json_shards()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['custom_json_0', 'custom_json_1', 'custom_json_2', 'custom_json_3']::TEXT [];
$$;

-- The users group's shards, as custom_json's. Shard i applies the batch to the accounts whose id is
-- i modulo the number of shards: their active_users_daily and account_cohort_members rows (an
-- account created in the batch by its new id). The rows keyed by day, not by account, are not a
-- shard's to split: active_user_ops_daily counts each operation once however many shards its
-- signers are in, so the users_ops group counts the whole batch's, and no shard carries work over
-- the whole batch beside its accounts'; the rollup refreshes (or the deferred refresh rows that
-- stand for them), which read every shard's rows and users_ops', are the last shard's, which
-- process_block_range runs after users_ops and the other shards. So no two groups upsert the
-- same row. One shard, named 'users', is the group unsharded. Change the number only with no
-- batch in flight (require_unchanged_shards).
DROP FUNCTION IF EXISTS haf_stats_app.users_shards;
CREATE OR REPLACE FUNCTION haf_stats_app.users_shards()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['users_0', 'users_1', 'users_2', 'users_3']::TEXT [];
$$;

-- The votes group's shards. Shard i applies the batch's votes to the accounts whose name hashes
-- to i modulo the number of shards (process_content_votes): votes cast for its voters'
-- account_vote_daily rows and network_voter_daily, votes received for its authors'
-- account_vote_daily rows and their posts' post_engagement_votes. By the name, not the id as the
-- other groups' shards: a vote names its voter and author, and filtering by id would resolve
-- every name of the batch in every shard. What a day keys is the rollup's
-- (process_content_votes_rollup). One shard, named 'votes', is the group unsharded. Change the
-- number only with no batch in flight (require_unchanged_shards).
DROP FUNCTION IF EXISTS haf_stats_app.votes_shards;
CREATE OR REPLACE FUNCTION haf_stats_app.votes_shards()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['votes_0', 'votes_1', 'votes_2', 'votes_3']::TEXT [];
$$;

-- The content group's shards. Shard i applies the batch's comment ops of the authors whose id is
-- i modulo the number of shards (process_content_stats, process_content_cohorts): a comment's
-- create-or-edit decision reads and writes only its own comment_registry row, so it is its
-- author's shard's alone. What another account, a community or a day keys is the rollup's
-- (process_content_rollup). One shard, named 'content', is the group unsharded. Change the number
-- only with no batch in flight (require_unchanged_shards).
DROP FUNCTION IF EXISTS haf_stats_app.content_shards;
CREATE OR REPLACE FUNCTION haf_stats_app.content_shards()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['content_0', 'content_1', 'content_2', 'content_3']::TEXT [];
$$;

-- The sharded groups in call order: each group's name (its shards' prefix), its shards, whether
-- it has a rollup that runs once every shard has applied the batch (run_shard_rollup), and the
-- groups other than its shards whose writes of the batch the rollup reads, so that it runs only
-- once they have applied the batch too: community_registry, which the content rollup reads with
-- the batch's communities in it.
DROP FUNCTION IF EXISTS haf_stats_app.sharded_groups;
CREATE OR REPLACE FUNCTION haf_stats_app.sharded_groups()
RETURNS TABLE (family TEXT, shards TEXT [], rollup BOOLEAN, rollup_after TEXT [])
LANGUAGE sql
IMMUTABLE
AS $$
    VALUES
        ('users', haf_stats_app.users_shards(), FALSE, '{}'::TEXT []),
        ('votes', haf_stats_app.votes_shards(), TRUE, '{}'::TEXT []),
        ('content', haf_stats_app.content_shards(), TRUE, ARRAY['community_registry']::TEXT []),
        ('custom_json', haf_stats_app.custom_json_shards(), FALSE, '{}'::TEXT []);
$$;

-- A batch in flight under an install whose groups had no users_ops: its first users shard, or the
-- users group unsharded, counted the batch's operations, so users_ops has applied what that group
-- has. Before processor_groups() below names users_ops, which is how this tells such an install
-- from one where users_ops failed beside a committed users_0.
DO $$
BEGIN
    -- Nested: one expression is planned whole, the call too on an install without the function.
    IF to_regprocedure('haf_stats_app.processor_groups()') IS NOT NULL THEN
        IF NOT 'users_ops' = ANY(haf_stats_app.processor_groups()) THEN
            INSERT INTO haf_stats_app.processor_group_progress (group_name, first_block, last_block, seconds)
            SELECT 'users_ops', p.first_block, p.last_block, NULL
            FROM haf_stats_app.processor_group_progress AS p
            WHERE p.group_name IN ('users_0', 'users')
            ON CONFLICT (group_name) DO NOTHING;
        END IF;
    END IF;
END
$$;

-- A batch in flight under an install whose groups had no votes: its content group applied the
-- batch's votes, so votes has applied what content has; and content's deferred refresh record
-- stood for the vote rollup too, which process_content_votes now records under its own name.
-- Before processor_groups() below names votes or its shards, which is how this tells such an
-- install apart.
DO $$
BEGIN
    IF to_regprocedure('haf_stats_app.processor_groups()') IS NOT NULL THEN
        IF NOT EXISTS (SELECT FROM unnest(haf_stats_app.processor_groups()) AS g WHERE g ~ '^votes(_[0-9]+)?$') THEN
            INSERT INTO haf_stats_app.processor_group_progress (group_name, first_block, last_block, seconds)
            SELECT 'votes', p.first_block, p.last_block, NULL
            FROM haf_stats_app.processor_group_progress AS p
            WHERE p.group_name = 'content'
            ON CONFLICT (group_name) DO NOTHING;
            INSERT INTO haf_stats_app.deferred_rollup_refreshes (processor, dirty_from)
            SELECT 'process_content_votes', d.dirty_from
            FROM haf_stats_app.deferred_rollup_refreshes AS d
            WHERE d.processor = 'process_content_stats'
            ON CONFLICT (processor) DO NOTHING;
        END IF;
    END IF;
END
$$;

-- A batch in flight under an install whose groups had no community_registry: its first content
-- shard, or the content group unsharded, applied the batch's community_registry, so
-- community_registry has applied what that group has. Before processor_groups() below names
-- community_registry, which is how this tells such an install apart; and before the migration
-- below carries a 'content' row over to the content shards.
DO $$
BEGIN
    IF to_regprocedure('haf_stats_app.processor_groups()') IS NOT NULL THEN
        IF NOT 'community_registry' = ANY(haf_stats_app.processor_groups()) THEN
            INSERT INTO haf_stats_app.processor_group_progress (group_name, first_block, last_block, seconds)
            SELECT 'community_registry', p.first_block, p.last_block, NULL
            FROM haf_stats_app.processor_group_progress AS p
            WHERE p.group_name IN ('content_0', 'content')
            ON CONFLICT (group_name) DO NOTHING;
        END IF;
    END IF;
END
$$;

-- The groups in call order: the order process_block_range runs them in.
DROP FUNCTION IF EXISTS haf_stats_app.processor_groups;
CREATE OR REPLACE FUNCTION haf_stats_app.processor_groups()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['financial', 'users_ops']::TEXT []
           || haf_stats_app.users_shards()
           || haf_stats_app.votes_shards()
           || ARRAY['community_registry']::TEXT []
           || haf_stats_app.content_shards()
           || haf_stats_app.custom_json_shards()
           || ARRAY['network']::TEXT [];
$$;

-- Raises, naming the batch's progress rows, when a batch in flight was applied in part under
-- other shards of a sharded group than its list (sharded_groups()) now names: a row of a shard the
-- list no longer holds, or one written while its group had another number of shards. A shard's
-- accounts are those whose id (or name's hash) is its index modulo the number of shards, so either
-- way some accounts' rows of the batch would be applied twice by a shard of the new list (the
-- counts are additive) or by none, and finish_block_range would delete the rows that tell. A row
-- written before the shards column existed is judged by its name alone. Unchanged shards, a batch
-- in flight or not, pass.
DROP FUNCTION IF EXISTS haf_stats_app.require_unchanged_shards;
CREATE OR REPLACE FUNCTION haf_stats_app.require_unchanged_shards()
RETURNS VOID
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    _changed TEXT;
BEGIN
    SELECT string_agg(format('%s shards now {%s}, in flight %s', f.name, array_to_string(f.shards, ', '), f.in_flight), '; ')
    INTO _changed
    FROM (
        SELECT
            g.name,
            g.shards,
            string_agg(
                format('%s%s at %s..%s', p.group_name, ' (of ' || p.shards || ')', p.first_block, p.last_block),
                ', ' ORDER BY p.group_name
            ) AS in_flight,
            bool_or(NOT p.group_name = ANY(g.shards) OR COALESCE(p.shards <> cardinality(g.shards), FALSE)) AS changed
        FROM haf_stats_app.sharded_groups() AS g (name, shards, rollup)
        -- The group unsharded too: a row of 'users', 'votes', 'content' or 'custom_json'.
        JOIN haf_stats_app.processor_group_progress AS p ON p.group_name ~ ('^' || g.name || '(_[0-9]+)?$')
        GROUP BY g.name, g.shards
    ) AS f
    WHERE f.changed;
    IF _changed IS NOT NULL THEN
        RAISE EXCEPTION 'haf_stats: the shards of a processor group changed with a batch in flight (%)', _changed
            USING HINT = 'Change the number of shards only with no haf_stats_app.processor_group_progress row: install the shards the batch was applied under again and let the sync commit the batch first.';
    END IF;
END;
$$;

-- A batch in flight when a sharded group was one group (custom_json, users before #186, votes and
-- content before they had shards): what it applied, every shard has applied, the rollup's rows
-- included, which the one group wrote itself. Not while the group is defined unsharded, as its
-- one shard named for it.
INSERT INTO haf_stats_app.processor_group_progress (group_name, first_block, last_block, seconds, shards)
SELECT
    s.name,
    p.first_block,
    p.last_block,
    p.seconds,
    cardinality(g.shards) AS shards
FROM haf_stats_app.sharded_groups() AS g
INNER JOIN haf_stats_app.processor_group_progress AS p ON g.family = p.group_name
CROSS JOIN unnest(g.shards) AS s (name)
WHERE array_position(g.shards, g.family) IS NULL
ON CONFLICT (group_name) DO NOTHING;
DELETE FROM haf_stats_app.processor_group_progress AS p
USING haf_stats_app.sharded_groups() AS g
WHERE p.group_name = g.family AND array_position(g.shards, g.family) IS NULL;

-- After the migrations above, which carry a batch in flight over to the current groups: an
-- install that changes the shards under one fails here, before the sync can apply it.
SELECT haf_stats_app.require_unchanged_shards();

-- The first block of _first_block.._last_block that _group has still to apply, or NULL when it
-- has applied all of them. A batch is delivered again from the block it started at, so a
-- progress row for any other start, or reaching past the range, means the HAF context was moved
-- under an in-flight batch: that raises rather than apply a block twice or skip one.
DROP FUNCTION IF EXISTS haf_stats_app.processor_group_from;
CREATE OR REPLACE FUNCTION haf_stats_app.processor_group_from(
    _group TEXT,
    _first_block INT,
    _last_block INT
)
RETURNS INT
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    _done haf_stats_app.processor_group_progress;
BEGIN
    SELECT * INTO _done FROM haf_stats_app.processor_group_progress WHERE group_name = _group;
    IF NOT FOUND THEN
        RETURN _first_block;
    END IF;
    IF _done.first_block <> _first_block OR _done.last_block > _last_block THEN
        RAISE EXCEPTION 'haf_stats: processor group % has applied blocks %..% of a batch that was not committed, which blocks %..% do not continue', _group, _done.first_block, _done.last_block, _first_block, _last_block
            USING HINT = 'The HAF context was moved while a batch was in flight. Rebuild the group''s tables, or delete its haf_stats_app.processor_group_progress row once they hold exactly the blocks up to the context''s.';
    END IF;
    IF _done.last_block = _last_block THEN
        RETURN NULL;
    END IF;
    RETURN _done.last_block + 1;
END;
$$;

-- ---------------------------------------------------------------------------
-- Shared batch staging
--
-- During parallel massive sync a batch is staged once into UNLOGGED tables every connection
-- reads: the per-batch stages a group's processors read (shared_batch_group_stages():
-- prepare_batch_ops, prepare_batch_authored_ops, prepare_batch_exact_rc,
-- prepare_batch_custom_json_ops, and prepare_batch_content_ops' comment_ops and vote_ops), filled
-- by the same fill_batch_* functions as the temp tables. scripts/haf_stats_parallel.py runs the
-- steps of shared_batch_stage_levels() in level order, each in a transaction of its own
-- (stage_shared_batch): on one worker connection in one round trip, or, once staging a batch
-- takes long enough, the slot level and then the chains of shared_batch_stage_chains() at once,
-- each step of a chain's level on a connection of its own. It stages the next batch's likely
-- range while the groups of the current one run, and stages the current batch itself before its
-- groups only when that range was not staged ahead. A group then attaches the stages
-- (attach_shared_batch_stage): in its transaction, each stage's haf_stats_batch_* name is a temp
-- view of the shared table and the stage's range GUCs are set, so every prepare_batch_* call of
-- its processors is a no-op.
--
-- So two batches' stages can be in the tables at once: the tables come in two slots,
-- shared_batch_<stage>_0 and _1, and a batch is staged into the slot that does not hold the
-- batch before it (shared_batch_slot). shared_batch_marker holds a row per slot and stage that is
-- complete, committed in the transaction that loaded the stage's rows, and a stage is read only
-- for the range in its row. It is UNLOGGED like the rows, so the crash recovery that empties the
-- rows empties it too: a batch delivered again after a crash finds no stage and stages it again;
-- one delivered again after a failed group finds its stages complete and reads them as they
-- were. A group whose share of the batch starts past the batch's first block
-- (processor_group_from) finds no stage of its range and stages its own copy, as the
-- single-session path does. finish_block_range deletes the marker rows of every range the batch
-- moves the HAF context past. The stages are derived from irreversible blocks only -- a range
-- that reaches past HAF's irreversible block is not staged -- so stage rows a crash leaves behind
-- are never wrong for their range, and the rebuild scripts, which stage in their own session,
-- never read them.
--
-- The slot step claims a slot for the range: it deletes the slot's marker rows, empties its
-- tables with TRUNCATE and marks the slot as the range's (stage 'slot'), so nothing is left for
-- autovacuum to reclaim; the tables leave autovacuum off. A slot is the range's only under the
-- part count its slot step recorded (ops_parts): each part's sub-range follows from that count, so
-- the parts of a slot staged under another count -- by an image before a change of
-- shared_batch_ops_parts() -- cover other blocks than this image's parts of the same names. Such a
-- slot is unclaimed: the slot step claims it again, and no later step reads or completes its parts
-- (#195). TRUNCATE gives the tables new files,
-- which costs the step a pass over shared_buffers at commit (#146), but the step runs beside the
-- previous batch's groups, not before its own. The ops stage is then loaded in parts
-- (shared_batch_ops_parts()): part k fills the k-th of as many consecutive block sub-ranges into
-- the slot's one ops table, each part a step of its own, so in the dense blocks the parts run at
-- once on connections of their own rather than one after another on one (#171). Each part marks
-- itself (stage 'ops_<k>') with its rows. The ops stage's index step then indexes and analyzes the
-- table and marks the ops stage complete (stage 'ops'), so no group sees the table before every
-- part's rows are in it: there is one, ops_index_<k>, in the level after the ops parts, so in
-- chain k beside the reader parts k, and the one that finds every ops part's row once it holds the
-- ops-finish lock does the work; the others find a part missing, or the stage complete, and do
-- nothing. In chain k it runs once ops part k is in, so the chain of the ops part that commits
-- last finds every part's row (#189). authored_ops and exact_rc are loaded in parts
-- too, along the same block sub-ranges (shared_batch_parted_stages()): even after #171 the level
-- after the ops parts took 4.2-6.0 s in the dense blocks, against 2.9-5.5 s for the slowest group
-- (#172). Part k of each reads only part k's sub-range of the ops table, and the exact_rc part
-- then loads that sub-range's custom_json ops too, so the last of the exact_rc parts marks both
-- stages complete; likewise the authored_ops part loads its sub-range's content ops
-- (fill_batch_content_ops), and the last of them marks authored_ops, comment_ops and vote_ops
-- complete. In a part of their own the content ops would hold a connection more per chain (#196).
-- Part k of each needs only ops part k, not the whole ops stage: it starts once
-- ops part k's marker is in (shared_batch_stage_chains()), so the parts of a split staging run
-- as chains rather than level by level, and a staging takes about its slowest chain, not its
-- slowest ops part plus its slowest part after it (#177). Each load is analyzed, as the temp
-- tables are: TRUNCATE resets the planner's row count. A reader part that starts before the ops
-- stage's index step has analyzed the table plans with the ops table's column statistics of the
-- slot's previous range, which TRUNCATE leaves in place.
--
-- The ops table is loaded without its (op_type_id, op_id) index, as the temp table is
-- (prepare_batch_ops): the slot step drops it, and the ops stage's index step builds it once every
-- part's rows are in, before its ANALYZE (#180). CREATE INDEX takes a SHARE lock, which waits for
-- no reader part: they only read the table. The parts after the ops parts read their sub-range
-- without it: each scans the table with its op id range as a filter, so it reads the pages of
-- every ops part loaded so far, not only its own. So the index and the ANALYZE, which only the
-- groups need, run beside the last chain's reader parts rather than before them: at 3.6M they
-- took as long as one ops part's load, and in its own ops part they held back that chain, the
-- one the staging waits for (#189). fill_batch_authored_ops and fill_batch_exact_rc
-- scan every non-virtual op of the sub-range either way; only the custom_json ops' part could
-- probe the index for its one type, and it sorts what it scans for its merge join with the shares
-- instead. The processor groups read the table only once the ops stage is complete, so always
-- with the index.
--
-- The slot keeps an op's body only where something reads it from the staged ops: the types of
-- shared_batch_body_types(), each read by a processor, and the custom_json ops whose id is
-- 'community', the only ones process_community_registry parses; the others' body_value is NULL
-- (fill_shared_batch_ops). Of a comment op's body only the fields its readers parse are kept, not
-- its text (#196). What the readers derive from the other bodies is computed as each op is
-- loaded: op_bytes, as on the temp table, and signers, the signing accounts (op_signers) of each
-- non-virtual op whose body is not kept, which fill_batch_authored_ops reads instead of its body
-- (#180).
--
-- The ops parts load with a plain INSERT, not COPY FREEZE: FREEZE needs the table created or
-- truncated in the loading transaction, and the parts load the one table at once, each in a
-- transaction of its own, while only the slot step truncates it.
--
-- On a HAF with its shared operation stage (haf#561), a batch's ops are copied from that stage,
-- not from hafd.operations (#182, #183). The slot step decides, once per batch, where its ops parts
-- copy from, and records it as the ops_source of its marker, of every ops part's and of the ops
-- stage's: 'haf_stage' when attach_haf_operation_stage covers the whole batch then, 'own'
-- otherwise. For a 'haf_stage' batch each ops part attaches HAF's stage for its own sub-range, in
-- its own transaction -- HAF's view lives only in the transaction that attached it, and its chunks
-- stay locked against their drop only until then -- and fills its share of the slot's ops table
-- from it (fill_shared_batch_ops), the same rows a copy from hafd.operations gives. A part whose
-- attach no longer covers its sub-range -- HAF dropped a chunk since the slot step, its byte cap no
-- longer retaining haf_stats -- copies that whole sub-range from hafd.operations; no sub-range is
-- read partly from each. Every reader of the ops stage reads the slot's table either way, with its
-- index and statistics: HAF's chunks have neither, so a group reading them scanned whole chunks
-- for its few types, and ran slower than on the slot's copy (#183).
-- ---------------------------------------------------------------------------

-- Before #148 there was one set of shared tables, emptied by DELETE.
DROP TABLE IF EXISTS haf_stats_app.shared_batch_stage;
DROP TABLE IF EXISTS haf_stats_app.shared_batch_ops;
DROP TABLE IF EXISTS haf_stats_app.shared_batch_authored_ops;
DROP TABLE IF EXISTS haf_stats_app.shared_batch_exact_rc;
DROP TABLE IF EXISTS haf_stats_app.shared_batch_custom_json_ops;
DROP FUNCTION IF EXISTS haf_stats_app.analyze_shared_batch_stage;

-- Before #171 the ops stage was one step, and the stage CHECK admitted no slot or part rows; before
-- #172 it admitted the ops stage's parts only; before #182 it had no ops_source; before #195 no
-- ops_parts, so its slots' part count is unknown and none is reused; before #196 it admitted no
-- content ops stages. The table holds only what a crash may empty anyway, so it is recreated
-- rather than altered.
DO $$
BEGIN
    IF TO_REGCLASS('haf_stats_app.shared_batch_marker') IS NOT NULL AND (NOT EXISTS (
        SELECT FROM pg_constraint AS c
        WHERE c.conrelid = TO_REGCLASS('haf_stats_app.shared_batch_marker')
          AND c.contype = 'c'
          AND position('^(ops|authored_ops|exact_rc)_[0-9]+$' IN pg_get_constraintdef(c.oid)) > 0
          AND position('vote_ops' IN pg_get_constraintdef(c.oid)) > 0
    ) OR NOT EXISTS (
        SELECT FROM pg_attribute AS a
        WHERE a.attrelid = TO_REGCLASS('haf_stats_app.shared_batch_marker')
          AND a.attname = 'ops_source'
          AND NOT a.attisdropped
    ) OR NOT EXISTS (
        SELECT FROM pg_attribute AS a
        WHERE a.attrelid = TO_REGCLASS('haf_stats_app.shared_batch_marker')
          AND a.attname = 'ops_parts'
          AND NOT a.attisdropped
    )) THEN
        DROP TABLE haf_stats_app.shared_batch_marker;
    END IF;
END;
$$;

-- The number of parts each parted stage is loaded in, each a staging step ('ops_0', 'ops_1', ...).
-- Eight: with four, at 62.7M on steem-20 the ops parts' round trip took 5.2-6.7 s and the reader
-- parts' 3.4-4.1 s, so a split staging took 8.5-10.8 s against 5.6-7.1 s for the slowest group,
-- while the slot's took 0.07-0.14 s (#191). Each part's load is its share of the batch's blocks,
-- so the chain scales about with 1/parts; what does not is each reader part's scan of the whole
-- ops table on its op id range. A split staging holds three connections per chain beside the
-- groups', 24 at its last level, of which the index steps but one return at once.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_ops_parts;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_ops_parts()
RETURNS INT
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT 8;
$$;

-- The stages loaded in shared_batch_ops_parts() parts, each part a staging step ('<stage>_<k>'),
-- in level order. The exact_rc parts load custom_json_ops' parts as well.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_parted_stages;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_parted_stages()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['ops', 'authored_ops', 'exact_rc']::TEXT [];
$$;

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_marker (
    slot SMALLINT NOT NULL CHECK (slot IN (0, 1)),
    stage TEXT NOT NULL CHECK (
        stage IN ('slot', 'ops', 'authored_ops', 'exact_rc', 'custom_json_ops', 'comment_ops', 'vote_ops')
        OR stage ~ '^(ops|authored_ops|exact_rc)_[0-9]+$'
    ),
    first_block INT NOT NULL,
    last_block INT NOT NULL,
    -- The ops stage's and its parts' op types (batch_op_types); NULL for the others.
    op_types INT [],
    -- Where the ops parts copy the ops stage's rows from, on the slot's, the ops parts' and the ops
    -- stage's rows: hafd.operations ('own'), or HAF's operation stage. NULL for the others.
    ops_source TEXT CHECK (ops_source IN ('own', 'haf_stage')),
    -- The slot's row's: shared_batch_ops_parts() when the slot step claimed the slot. NULL for the
    -- others.
    ops_parts INT,
    PRIMARY KEY (slot, stage)
);

-- Before #180 the ops tables had no signers column. They hold only what a crash may empty anyway,
-- so they are recreated rather than altered, and every stage marker goes with them: a batch
-- delivered again stages again.
DO $$
BEGIN
    IF TO_REGCLASS('haf_stats_app.shared_batch_ops_0') IS NOT NULL AND NOT EXISTS (
        SELECT FROM pg_attribute AS a
        WHERE a.attrelid = TO_REGCLASS('haf_stats_app.shared_batch_ops_0')
          AND a.attname = 'signers'
          AND NOT a.attisdropped
    ) THEN
        DROP TABLE IF EXISTS haf_stats_app.shared_batch_ops_0, haf_stats_app.shared_batch_ops_1;
        DELETE FROM haf_stats_app.shared_batch_marker;
    END IF;
END;
$$;

-- Each with the columns of the temp table it stands in for, in the same order, and its key; the
-- ops tables' index is built with each load (stage_shared_batch).
CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_ops_0 (
    op_id BIGINT NOT NULL,
    block_num INT NOT NULL,
    trx_in_block SMALLINT,
    op_type_id SMALLINT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    body_value JSONB,
    op_bytes INT,
    custom_json_type_id SMALLINT,
    signers TEXT []
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_ops_1 (
    op_id BIGINT NOT NULL,
    block_num INT NOT NULL,
    trx_in_block SMALLINT,
    op_type_id SMALLINT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    body_value JSONB,
    op_bytes INT,
    custom_json_type_id SMALLINT,
    signers TEXT []
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_authored_ops_0 (
    op_id BIGINT NOT NULL,
    account_id INT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    op_class SMALLINT,
    PRIMARY KEY (op_id, account_id)
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_authored_ops_1 (
    op_id BIGINT NOT NULL,
    account_id INT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    op_class SMALLINT,
    PRIMARY KEY (op_id, account_id)
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_exact_rc_0 (
    op_id BIGINT PRIMARY KEY,
    rc_exact BIGINT NOT NULL
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_exact_rc_1 (
    op_id BIGINT PRIMARY KEY,
    rc_exact BIGINT NOT NULL
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_custom_json_ops_0 (
    op_id BIGINT NOT NULL,
    day DATE NOT NULL,
    custom_json_type_id SMALLINT NOT NULL,
    op_bytes INT,
    rc_exact BIGINT
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_custom_json_ops_1 (
    op_id BIGINT NOT NULL,
    day DATE NOT NULL,
    custom_json_type_id SMALLINT NOT NULL,
    op_bytes INT,
    rc_exact BIGINT
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_comment_ops_0 (
    op_id BIGINT NOT NULL,
    op_type_id SMALLINT NOT NULL,
    block_num INT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    author TEXT,
    permlink TEXT,
    parent_author TEXT,
    parent_permlink TEXT,
    author_id INT,
    author_key INT
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_comment_ops_1 (
    op_id BIGINT NOT NULL,
    op_type_id SMALLINT NOT NULL,
    block_num INT NOT NULL,
    op_time TIMESTAMP NOT NULL,
    day DATE NOT NULL,
    author TEXT,
    permlink TEXT,
    parent_author TEXT,
    parent_permlink TEXT,
    author_id INT,
    author_key INT
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_vote_ops_0 (
    op_id BIGINT NOT NULL,
    block_num INT NOT NULL,
    day DATE NOT NULL,
    voter TEXT,
    author TEXT,
    permlink TEXT,
    weight INT,
    voter_key INT,
    author_key INT
) WITH (autovacuum_enabled = FALSE);

CREATE UNLOGGED TABLE IF NOT EXISTS haf_stats_app.shared_batch_vote_ops_1 (
    op_id BIGINT NOT NULL,
    block_num INT NOT NULL,
    day DATE NOT NULL,
    voter TEXT,
    author TEXT,
    permlink TEXT,
    weight INT,
    voter_key INT,
    author_key INT
) WITH (autovacuum_enabled = FALSE);

-- The op types whose body the shared ops table keeps for every op (fill_shared_batch_ops): those a
-- processor reads body_value of from the staged ops. vote, comment, delete_comment and
-- ineffective_delete_comment for process_content_stats (comment for process_content_cohorts too),
-- the reward, transfer, savings, vesting, market and proposal types process_financial reads,
-- account_created for process_account_cohorts and process_community_registry, and
-- producer_missed for process_witness_blocks. A processor that comes to read another type's body
-- from the staged ops needs it added here; the custom_json ops' bodies are kept by their id, as
-- fill_shared_batch_ops says.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_body_types;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_body_types()
RETURNS INT []
LANGUAGE sql
STABLE
AS $$
    SELECT ARRAY[0, 1, 17, 73] || ARRAY_AGG(ot.id ORDER BY ot.id)
    FROM hafd.operation_types AS ot
    WHERE ot.name IN (
        'hive::protocol::author_reward_operation',
        'hive::protocol::comment_benefactor_reward_operation',
        'hive::protocol::curation_reward_operation',
        'hive::protocol::claim_reward_balance_operation',
        'hive::protocol::interest_operation',
        'hive::protocol::transfer_operation',
        'hive::protocol::transfer_to_savings_operation',
        'hive::protocol::transfer_from_savings_operation',
        'hive::protocol::fill_transfer_from_savings_operation',
        'hive::protocol::transfer_to_vesting_operation',
        'hive::protocol::fill_vesting_withdraw_operation',
        'hive::protocol::producer_reward_operation',
        'hive::protocol::liquidity_reward_operation',
        'hive::protocol::proposal_pay_operation',
        'hive::protocol::fill_order_operation',
        'hive::protocol::account_created_operation',
        'hive::protocol::producer_missed_operation'
    );
$$;

-- Loads _first_block.._last_block's ops of _types into whatever haf_stats_batch_ops names -- an
-- ops part's view of its slot's ops table (stage_shared_batch) -- as fill_batch_ops loads the full
-- set, but with each op's body only where a reader parses it: for the types of
-- shared_batch_body_types(), and for the custom_json ops whose id is 'community', the only ones
-- whose body a processor reads (process_community_registry). Of a comment op's body only the
-- fields its readers parse -- author, permlink, parent_author and parent_permlink, which
-- fill_batch_authored_ops and fill_batch_content_ops read -- not its text, which made every
-- reader of it read and decompress the whole body (#196). Each other non-virtual op gets its
-- signers (op_signers) instead, which is all fill_batch_authored_ops reads its body for; an op that
-- keeps its body keeps no signers, which fill_batch_authored_ops reads from the body as on the temp
-- table. op_bytes is computed from the body either way. Returns the number of rows loaded.
--
-- Read from hafd.operations, or, given _stage, from HAF's staged operations of the range
-- (attach_haf_operation_stage) and nothing else: their id is the op's hafd.operations id and their
-- created_at its block's time, so the rows are the same.
--
-- Plain hive.get_required_authorities first, in one subtransaction for the whole statement, and
-- only if it fails the per-op get_required_authorities_safe, as fill_batch_authored_ops does: an
-- op whose authorities cannot be computed gets no signer, and the first run's rows roll back with
-- its subtransaction.
DROP FUNCTION IF EXISTS haf_stats_app.fill_shared_batch_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.fill_shared_batch_ops(
    _first_block INT,
    _last_block INT,
    _types INT [],
    _stage REGCLASS DEFAULT NULL
)
RETURNS BIGINT
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _body_types INT [] := haf_stats_app.shared_batch_body_types();
    _safe BOOLEAN := FALSE;
    _rows BIGINT;
    -- The range's ops of _types, with their block's number and time.
    _ops TEXT := CASE WHEN _stage IS NULL THEN
        -- Driven from the range's blocks, as fill_batch_ops' full set is.
        $ops$(SELECT o.id, b.num AS block_num, o.trx_in_block, o.op_type_id, b.created_at, o.body_value, o.custom_json_type_id
              FROM hafd.blocks AS b
              CROSS JOIN LATERAL (
                  SELECT op.id, op.trx_in_block, op.op_type_id, op.body_value, op.custom_json_type_id
                  FROM hafd.operations AS op
                  WHERE op.id >= hafd.operation_id(b.num, 0)
                    AND op.id < hafd.operation_id(b.num + 1, 0)
                    AND op.op_type_id = ANY($3)
                  OFFSET 0
              ) AS o
              WHERE b.num BETWEEN $1 AND $2)$ops$
    ELSE format(
        $ops$(SELECT s.id::BIGINT AS id, s.block_num::INT AS block_num, s.trx_in_block::SMALLINT AS trx_in_block,
                     s.op_type_id::SMALLINT AS op_type_id, s.created_at::TIMESTAMP AS created_at,
                     s.body_value::JSONB AS body_value, s.custom_json_type_id::SMALLINT AS custom_json_type_id
              FROM %s AS s
              WHERE s.block_num BETWEEN $1 AND $2
                AND s.op_type_id = ANY($3))$ops$,
        _stage)
    END;
BEGIN
    <<attempt>>
    LOOP
        BEGIN
            EXECUTE format(
                $ins$INSERT INTO haf_stats_batch_ops
                    (op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value, op_bytes, custom_json_type_id, signers)
                SELECT
                    o.id,
                    o.block_num,
                    o.trx_in_block,
                    o.op_type_id,
                    o.created_at,
                    o.created_at::DATE,
                    CASE WHEN o.op_type_id = 1 THEN jsonb_build_object(
                             'author', o.body_value -> 'author', 'permlink', o.body_value -> 'permlink',
                             'parent_author', o.body_value -> 'parent_author',
                             'parent_permlink', o.body_value -> 'parent_permlink')
                         WHEN k.kept THEN o.body_value END,
                    CASE WHEN ot.is_virtual IS NOT TRUE THEN octet_length(o.body_value::TEXT) END,
                    o.custom_json_type_id,
                    CASE WHEN NOT k.kept AND NOT ot.is_virtual THEN ARRAY(
                        SELECT n.name FROM haf_stats_app.op_signers(o.op_type_id, ot.name, o.body_value, $5) AS n (name)
                    ) END
                FROM %s AS o
                LEFT JOIN hafd.operation_types AS ot ON ot.id = o.op_type_id
                CROSS JOIN LATERAL (
                    SELECT o.op_type_id = ANY($4)
                           OR (o.op_type_id = 18 AND o.body_value ->> 'id' = 'community') AS kept
                ) AS k$ins$,
                _ops)
            USING _first_block, _last_block, _types, _body_types, _safe;
            GET DIAGNOSTICS _rows = ROW_COUNT;

            EXIT attempt;
        EXCEPTION WHEN OTHERS THEN
            IF _safe THEN
                RAISE;
            END IF;
            _safe := TRUE;
        END;
    END LOOP;
    RETURN _rows;
END;
$$;

-- Whether haf_stats can read its ops from HAF's shared operation stage (haf#561): NULL when this
-- HAF has no such stage, or its stage leaves out an op type the ops stage stages (batch_op_types);
-- otherwise whether haf_stats is a consumer of it yet (hafd.contexts.operation_stage_consumer). Read
-- through the catalog and EXECUTE, so it runs on a HAF without them.
DROP FUNCTION IF EXISTS haf_stats_app.haf_operation_stage_consumer;
CREATE OR REPLACE FUNCTION haf_stats_app.haf_operation_stage_consumer()
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    _holds_types BOOLEAN;
    _consumer BOOLEAN;
BEGIN
    IF (
        SELECT COUNT(DISTINCT p.proname)
        FROM pg_proc AS p
        JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname = 'hive' AND p.proname IN ('app_attach_staged_operations', 'operation_stage_op_types')
    ) < 2 THEN
        RETURN NULL;
    END IF;
    EXECUTE 'SELECT $1 <@ hive.operation_stage_op_types()::INT []'
    INTO _holds_types
    USING haf_stats_app.batch_op_types(NULL);
    IF NOT _holds_types THEN
        RETURN NULL;
    END IF;
    EXECUTE 'SELECT c.operation_stage_consumer FROM hafd.contexts AS c WHERE c.name = $1'
    INTO _consumer
    USING 'haf_stats';
    RETURN COALESCE(_consumer, FALSE);
END;
$$;

-- Makes haf_stats a consumer of HAF's operation stage, in the calling transaction, if it is not one
-- yet: HAF keeps the chunks a consumer still needs, and stages ahead of the fastest. A no-op on a
-- HAF without the stage. The parallel sync calls it in the driver's transaction
-- (begin_parallel_range), which holds the context's row while the workers stage and apply the
-- batch: hive.app_attach_staged_operations updates that row for a context that is no consumer yet,
-- so a worker's first attach would wait for the driver's transaction, which waits for the worker.
-- That is also why attach_haf_operation_stage attaches only once the context is a consumer.
DROP FUNCTION IF EXISTS haf_stats_app.join_haf_operation_stage;
CREATE OR REPLACE FUNCTION haf_stats_app.join_haf_operation_stage(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    IF haf_stats_app.haf_operation_stage_consumer() IS NOT FALSE THEN
        RETURN;
    END IF;
    EXECUTE format('SELECT hive.app_attach_staged_operations(%L, %s, %s)', 'haf_stats', _first_block, _last_block);
END;
$$;

-- HAF's staged operations of _first_block.._last_block, a temp view usable in the calling
-- transaction only (hive.app_attach_staged_operations), or NULL when they cannot be read from it:
-- HAF has no stage, haf_stats is no consumer of it yet (join_haf_operation_stage), or a chunk of the
-- range is not staged, or no longer. Never waits.
DROP FUNCTION IF EXISTS haf_stats_app.attach_haf_operation_stage;
CREATE OR REPLACE FUNCTION haf_stats_app.attach_haf_operation_stage(
    _first_block INT,
    _last_block INT
)
RETURNS REGCLASS
LANGUAGE plpgsql
AS $$
DECLARE
    _stage REGCLASS;
BEGIN
    IF haf_stats_app.haf_operation_stage_consumer() IS NOT TRUE THEN
        RETURN NULL;
    END IF;
    EXECUTE format('SELECT hive.app_attach_staged_operations(%L, %s, %s)', 'haf_stats', _first_block, _last_block)
    INTO _stage;
    RETURN _stage;
END;
$$;

-- Before #183 the readers of a batch HAF's stage covered read it through this view.
DROP FUNCTION IF EXISTS haf_stats_app.view_haf_staged_ops;

-- The staging steps in levels: every step reads only the stages of the levels before it, so the
-- steps of a level can run at once. scripts/haf_stats_parallel.py runs them one after another
-- in a single round trip while staging a batch is quick: on a server where a round trip is
-- slow, a level's own round trip cost more than running its steps at once saved. Once a batch's
-- staging takes seconds (the dense blocks from about 57M on), it runs the slot level, then the
-- steps of the later levels as the chains of shared_batch_stage_chains(). The slot step claims
-- and empties a slot, the ops_<k> steps load the ops stage's parts into it, one of the
-- ops_index_<k> steps indexes and analyzes it and marks the ops stage complete, the
-- authored_ops_<k> steps load authored_ops', and the exact_rc_<k> steps exact_rc's, then
-- custom_json_ops', which join the shares to the custom_json ops.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_stage_levels;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_stage_levels()
RETURNS JSONB
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT jsonb_build_array(
        '["slot"]'::JSONB,
        (SELECT jsonb_agg('ops_' || k ORDER BY k) FROM generate_series(0, haf_stats_app.shared_batch_ops_parts() - 1) AS k),
        (SELECT jsonb_agg('ops_index_' || k ORDER BY k) FROM generate_series(0, haf_stats_app.shared_batch_ops_parts() - 1) AS k)
        || (SELECT jsonb_agg(s.stage || '_' || k ORDER BY s.n, k)
            FROM unnest(haf_stats_app.shared_batch_parted_stages()) WITH ORDINALITY AS s (stage, n)
            CROSS JOIN generate_series(0, haf_stats_app.shared_batch_ops_parts() - 1) AS k
            WHERE s.stage <> 'ops')
    );
$$;

-- The steps after the slot level in chains, one per part: chain k is ops part k, then the ops
-- stage's index step k and part k of each stage that reads the ops stage, at once. Each of those
-- parts reads only ops part k's sub-range (stage_shared_batch), so a chain needs only the slot
-- level and its own ops part before it, and the chains of a split staging run at once, each a
-- round trip per level on connections of their own. The index step k does its work only once
-- every ops part is in, so in the chain whose ops part commits last. Together they hold the steps
-- of every level of shared_batch_stage_levels() after the first.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_stage_chains;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_stage_chains()
RETURNS JSONB
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT jsonb_agg(
        jsonb_build_array(
            jsonb_build_array('ops_' || k),
            jsonb_build_array('ops_index_' || k)
            || (SELECT jsonb_agg(s.stage || '_' || k ORDER BY s.n)
                FROM unnest(haf_stats_app.shared_batch_parted_stages()) WITH ORDINALITY AS s (stage, n)
                WHERE s.stage <> 'ops')
        ) ORDER BY k)
    FROM generate_series(0, haf_stats_app.shared_batch_ops_parts() - 1) AS k;
$$;

-- The slot to stage _first_block.._last_block in: the one already holding a stage of the range;
-- otherwise one that does not hold the range ending just before it -- the batch whose groups may
-- be reading it -- preferring an empty slot. Taking the slot of a batch whose groups are still
-- running would only make them wait for the step, then stage their own copies.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_slot;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_slot(
    _first_block INT,
    _last_block INT
)
RETURNS SMALLINT
LANGUAGE sql
STABLE
AS $$
    SELECT s.slot
    FROM (VALUES (0::SMALLINT), (1::SMALLINT)) AS s (slot)
    ORDER BY
        EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                WHERE m.slot = s.slot AND m.first_block = _first_block AND m.last_block = _last_block) DESC,
        EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                WHERE m.slot = s.slot AND m.last_block = _first_block - 1),
        EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.slot = s.slot),
        s.slot
    LIMIT 1;
$$;

-- The stages a group reads, each its prepare_batch_* function's temp table's stand-in. The
-- authored_ops parts load comment_ops' and vote_ops' too (fill_batch_content_ops), as the exact_rc
-- parts load custom_json_ops'.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_group_stages;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_group_stages()
RETURNS TEXT []
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT ARRAY['ops', 'authored_ops', 'exact_rc', 'custom_json_ops', 'comment_ops', 'vote_ops']::TEXT [];
$$;

-- Whether every stage a group reads is complete for exactly _first_block.._last_block.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_complete;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_complete(
    _first_block INT,
    _last_block INT
)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $$
    SELECT COUNT(DISTINCT m.stage) = cardinality(haf_stats_app.shared_batch_group_stages())
    FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.first_block = _first_block AND m.last_block = _last_block
      AND m.stage = ANY(haf_stats_app.shared_batch_group_stages());
$$;

-- Where the ops parts of _first_block.._last_block copied its ops from once every stage a group
-- reads is complete for exactly the range (shared_batch_complete): the ops stage's ops_source,
-- 'own' or 'haf_stage'. NULL while it is not complete.
DROP FUNCTION IF EXISTS haf_stats_app.shared_batch_ops_source;
CREATE OR REPLACE FUNCTION haf_stats_app.shared_batch_ops_source(
    _first_block INT,
    _last_block INT
)
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
    SELECT m.ops_source
    FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'ops' AND m.first_block = _first_block AND m.last_block = _last_block
      AND haf_stats_app.shared_batch_complete(_first_block, _last_block)
    ORDER BY m.slot
    LIMIT 1;
$$;

-- In the calling transaction, makes each of _stages that is complete for exactly
-- _first_block.._last_block the batch's staging: haf_stats_batch_<stage> becomes a temp view of
-- the stage's table in the slot that holds it, with the range GUCs its prepare_batch_* function
-- checks. Returns the stages it attached, for detach_shared_batch_stage. FOR SHARE: a step
-- restaging a slot deletes its rows first, so a stage is never attached while it is being replaced.
DROP FUNCTION IF EXISTS haf_stats_app.attach_shared_batch_stage;
CREATE OR REPLACE FUNCTION haf_stats_app.attach_shared_batch_stage(
    _first_block INT,
    _last_block INT,
    _stages TEXT []
)
RETURNS TEXT []
LANGUAGE plpgsql
AS $$
DECLARE
    _range_key TEXT := _first_block::TEXT || ':' || _last_block::TEXT;
    _stage haf_stats_app.shared_batch_marker;
    _attached TEXT [] := '{}';
BEGIN
    FOR _stage IN
        SELECT m.*
        FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.stage = ANY(_stages)
          AND m.first_block = _first_block
          AND m.last_block = _last_block
        ORDER BY m.stage, m.slot
        FOR SHARE
    LOOP
        -- Each slot's copy of a stage is complete for the range; the first is read.
        CONTINUE WHEN _stage.stage = ANY(_attached);
        EXECUTE format('CREATE TEMP VIEW %I AS SELECT * FROM haf_stats_app.%I',
                       'haf_stats_batch_' || _stage.stage, format('shared_batch_%s_%s', _stage.stage, _stage.slot));
        PERFORM set_config('haf_stats.batch_' || _stage.stage || '_range', _range_key, TRUE);
        IF _stage.stage = 'ops' THEN
            PERFORM set_config('haf_stats.batch_ops_types', _stage.op_types::TEXT, TRUE);
        END IF;
        _attached := _attached || _stage.stage;
    END LOOP;
    RETURN _attached;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.detach_shared_batch_stage;
CREATE OR REPLACE FUNCTION haf_stats_app.detach_shared_batch_stage(
    _stages TEXT []
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _stage TEXT;
BEGIN
    FOREACH _stage IN ARRAY _stages LOOP
        EXECUTE format('DROP VIEW pg_temp.%I', 'haf_stats_batch_' || _stage);
        PERFORM set_config('haf_stats.batch_' || _stage || '_range', '', TRUE);
    END LOOP;
END;
$$;

-- One step of shared_batch_stage_levels() for _first_block.._last_block, in a transaction of its
-- own that the caller commits. A no-op when the range reaches past HAF's irreversible block (its
-- blocks are not all in hafd.blocks yet), when every group has applied part of the batch, or when
-- the step's stage is already complete for the range (a batch delivered again after a failed
-- group, or staged ahead). The slot step empties the slot's tables first: the others are
-- built in it. So the later steps find their tables holding no rows of another range: a stage's
-- rows commit only with its marker row, and the step runs only while that marker is missing. The
-- steps after slot may run at once, each in its own session: the parts of a stage fill disjoint
-- block sub-ranges of the slot's table for it, and the parts of the level after the ops parts
-- read only their own sub-range of the ops table, so each needs only its own ops part. An
-- ops_index_<k> step completes the ops stage once every ops part is in, and does nothing before.
DROP FUNCTION IF EXISTS haf_stats_app.stage_shared_batch;
CREATE OR REPLACE FUNCTION haf_stats_app.stage_shared_batch(
    _step TEXT,
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = pg_catalog, haf_stats_app, public
AS $$
DECLARE
    _timed BOOLEAN := current_setting('haf_stats.processor_timings', TRUE) = 'on';
    _t TIMESTAMPTZ;
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _blocks INT := _last_block - _first_block + 1;
    -- The stage the step loads a part of, and which part -- or 'ops_index' and its k for the ops
    -- stage's index step k; NULL for the slot step. Only the exact part names are parts: another
    -- spelling of a part's number would mark a part twice and the stage complete before every part
    -- is in.
    _stage TEXT;
    _part INT;
    _part_from INT;
    _part_to INT;
    _part_steps TEXT [];
    _slot SMALLINT;
    _types INT [];
    -- The batch's ops_source (shared_batch_marker), and, for an ops part of a 'haf_stage' batch,
    -- HAF's staged operations of its sub-range, or NULL when it copies them from hafd.operations.
    _source TEXT;
    _haf_stage REGCLASS;
    -- Whether the slot is the range's under _parts ("Shared batch staging"): a step finding it not
    -- acts as on a slot with no stage of the range.
    _claimed BOOLEAN;
BEGIN
    SELECT s.stage, k INTO _stage, _part
    FROM unnest('ops_index'::TEXT || haf_stats_app.shared_batch_parted_stages()) AS s (stage)
    CROSS JOIN generate_series(0, _parts - 1) AS k
    WHERE s.stage || '_' || k = _step;
    IF _stage IS NULL AND _step <> 'slot' THEN
        RAISE EXCEPTION 'haf_stats: unknown batch staging step %', _step;
    END IF;
    IF _last_block > hive.app_get_irreversible_block() THEN
        RETURN;
    END IF;
    -- A progress row for another start is the batch in flight while this one is staged ahead.
    IF NOT EXISTS (
        SELECT FROM unnest(haf_stats_app.processor_groups()) AS g (name)
        WHERE NOT EXISTS (
            SELECT FROM haf_stats_app.processor_group_progress AS p
            WHERE p.group_name = g.name AND p.first_block = _first_block
        )
    ) THEN
        RETURN;
    END IF;
    -- A slot step chooses and empties a slot alone; the other steps fill the slot their range's
    -- slot step claimed, at once with each other but each step one at a time: a coordinator that
    -- died can leave one running.
    IF _step = 'slot' THEN
        PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.shared_batch_marker'));
    ELSE
        PERFORM pg_advisory_xact_lock_shared(hashtext('haf_stats_app.shared_batch_marker'));
        PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.shared_batch_marker'), hashtext(_step));
    END IF;
    _slot := haf_stats_app.shared_batch_slot(_first_block, _last_block);
    _claimed := EXISTS (
        SELECT FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'slot'
          AND m.first_block = _first_block AND m.last_block = _last_block
          AND m.ops_parts = _parts
    );
    IF _claimed AND EXISTS (
        SELECT FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = _step
          AND m.first_block = _first_block AND m.last_block = _last_block
    ) THEN
        RETURN;
    END IF;

    PERFORM set_config('synchronous_commit', 'off', TRUE);
    IF _step = 'slot' THEN
        -- The marker rows first: deleting one waits for a group still reading its stage.
        DELETE FROM haf_stats_app.shared_batch_marker WHERE slot = _slot;
        EXECUTE format('TRUNCATE haf_stats_app.%I, haf_stats_app.%I, haf_stats_app.%I, haf_stats_app.%I, haf_stats_app.%I, haf_stats_app.%I',
                       'shared_batch_ops_' || _slot, 'shared_batch_authored_ops_' || _slot,
                       'shared_batch_exact_rc_' || _slot, 'shared_batch_custom_json_ops_' || _slot,
                       'shared_batch_comment_ops_' || _slot, 'shared_batch_vote_ops_' || _slot);
        -- The ops parts load without it; the ops stage's index step builds it.
        EXECUTE format('DROP INDEX IF EXISTS haf_stats_app.%I', 'shared_batch_ops_' || _slot || '_type_idx');
        -- Once for the batch, for its every step ("Shared batch staging").
        _source := CASE WHEN haf_stats_app.attach_haf_operation_stage(_first_block, _last_block) IS NULL
                        THEN 'own' ELSE 'haf_stage' END;
        INSERT INTO haf_stats_app.shared_batch_marker (slot, stage, first_block, last_block, ops_source, ops_parts)
        VALUES (_slot, 'slot', _first_block, _last_block, _source, _parts);
        RETURN;
    END IF;

    IF _stage = 'ops_index' THEN
        -- The ops-finish lock, held to the commit: of the index steps that find every ops part in,
        -- the second finds the stage complete.
        PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.shared_batch_marker'), hashtext('ops'));
        _part_steps := ARRAY(SELECT 'ops_' || k FROM generate_series(0, _parts - 1) AS k);
        IF NOT _claimed OR EXISTS (
            SELECT FROM haf_stats_app.shared_batch_marker AS m
            WHERE m.slot = _slot AND m.stage = 'ops'
              AND m.first_block = _first_block AND m.last_block = _last_block
        ) OR (SELECT COUNT(*) FROM haf_stats_app.shared_batch_marker AS m
              WHERE m.slot = _slot AND m.stage = ANY(_part_steps)
                AND m.first_block = _first_block AND m.last_block = _last_block
             ) < _parts THEN
            RETURN;
        END IF;
        -- Every part's are the same: the slot step's ops_source and batch_op_types.
        SELECT m.op_types, m.ops_source INTO _types, _source
        FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'ops_0'
          AND m.first_block = _first_block AND m.last_block = _last_block;
        -- Built once every part's rows are in, as on the temp table; every part has committed, so
        -- its SHARE lock waits for none of them, and the reader parts only read the table.
        EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON haf_stats_app.%I (op_type_id, op_id)',
                       'shared_batch_ops_' || _slot || '_type_idx', 'shared_batch_ops_' || _slot);
        -- Not body_value, as on the temp table, nor signers, which no plan filters on.
        EXECUTE format('ANALYZE haf_stats_app.%I (op_id, block_num, trx_in_block, op_type_id, op_time, day, op_bytes)', 'shared_batch_ops_' || _slot);
        INSERT INTO haf_stats_app.shared_batch_marker (slot, stage, first_block, last_block, op_types, ops_source)
        VALUES (_slot, 'ops', _first_block, _last_block, _types, _source);
        RETURN;
    END IF;

    -- The part's consecutive share of the range's blocks: the same sub-ranges for every stage.
    _part_from := _first_block + _blocks * _part / _parts;
    _part_to := _first_block + _blocks * (_part + 1) / _parts - 1;
    IF _timed THEN _t := clock_timestamp(); END IF;
    IF _stage = 'ops' THEN
        SELECT m.ops_source INTO _source
        FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'slot'
          AND m.first_block = _first_block AND m.last_block = _last_block
          AND _claimed;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'haf_stats: blocks %..% have no shared slot for the % staging step', _first_block, _last_block, _step;
        END IF;
        _types := haf_stats_app.batch_op_types(NULL);
        -- A sub-range of no block has no ops to copy from anywhere.
        IF _source = 'haf_stage' AND _part_from <= _part_to THEN
            _haf_stage := haf_stats_app.attach_haf_operation_stage(_part_from, _part_to);
            IF _haf_stage IS NULL THEN
                RAISE INFO 'haf_stats: HAF''s operation stage no longer covers blocks %..%; the % staging step of blocks %..% copies their ops from hafd.operations', _part_from, _part_to, _step, _first_block, _last_block;
            END IF;
        END IF;
        EXECUTE format('CREATE TEMP VIEW haf_stats_batch_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot);
        PERFORM haf_stats_app.fill_shared_batch_ops(_part_from, _part_to, _types, _haf_stage);
        DROP VIEW pg_temp.haf_stats_batch_ops;
    ELSE
        -- Ops part k's marker, not the ops stage's: part k reads only its rows, committed with that
        -- marker, so it need not wait for the other ops parts. FOR SHARE, as
        -- attach_shared_batch_stage reads a marker: the slot is not replaced under the part.
        SELECT m.op_types INTO _types
        FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'ops_' || _part
          AND m.first_block = _first_block AND m.last_block = _last_block
          AND _claimed
        FOR SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'haf_stats: blocks %..% have no shared ops part % for the % staging step', _first_block, _last_block, _part, _step;
        END IF;
        -- Only the part's own ops, as prepare_batch_ops would have staged them for its sub-range:
        -- a transaction lies in one block, so its shares and its signers' rows are the same
        -- whichever block range it is staged in. From the slot's table on their op ids, a filter of
        -- its scan, as it has no index until every ops part is in.
        EXECUTE format('CREATE TEMP VIEW haf_stats_batch_ops AS SELECT * FROM haf_stats_app.%I WHERE op_id >= %s AND op_id < %s',
                       'shared_batch_ops_' || _slot, hafd.operation_id(_part_from, 0), hafd.operation_id(_part_to + 1, 0));
        PERFORM set_config('haf_stats.batch_ops_range', _part_from::TEXT || ':' || _part_to::TEXT, TRUE);
        PERFORM set_config('haf_stats.batch_ops_types', _types::TEXT, TRUE);
        IF _stage = 'authored_ops' THEN
            EXECUTE format('CREATE TEMP VIEW haf_stats_batch_authored_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_authored_ops_' || _slot);
            PERFORM haf_stats_app.fill_batch_authored_ops();
            DROP VIEW pg_temp.haf_stats_batch_authored_ops;
            -- The content ops' part k: decoded once here rather than by every content and votes
            -- shard ("Content ops", db/process_content_stats.sql). Timed with the part.
            EXECUTE format('CREATE TEMP VIEW haf_stats_batch_comment_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_comment_ops_' || _slot);
            EXECUTE format('CREATE TEMP VIEW haf_stats_batch_vote_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_vote_ops_' || _slot);
            PERFORM haf_stats_app.fill_batch_content_ops();
            DROP VIEW pg_temp.haf_stats_batch_comment_ops;
            DROP VIEW pg_temp.haf_stats_batch_vote_ops;
        ELSE
            -- The custom_json ops' part k joins part k's ops to the shares this part just loaded.
            EXECUTE format('CREATE TEMP VIEW haf_stats_batch_exact_rc AS SELECT * FROM haf_stats_app.%I', 'shared_batch_exact_rc_' || _slot);
            EXECUTE format('CREATE TEMP VIEW haf_stats_batch_custom_json_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_custom_json_ops_' || _slot);
            PERFORM haf_stats_app.fill_batch_exact_rc(_part_from, _part_to);
            IF _timed THEN _t := haf_stats_app.report_processor_timing('prepare_batch_exact_rc', _first_block, _last_block, _t, '{non_virtual}', NULL, _part); END IF;
            PERFORM haf_stats_app.fill_batch_custom_json_ops();
            DROP VIEW pg_temp.haf_stats_batch_exact_rc;
            DROP VIEW pg_temp.haf_stats_batch_custom_json_ops;
        END IF;
        DROP VIEW pg_temp.haf_stats_batch_ops;
        PERFORM set_config('haf_stats.batch_ops_range', '', TRUE);
    END IF;

    INSERT INTO haf_stats_app.shared_batch_marker (slot, stage, first_block, last_block, op_types, ops_source)
    VALUES (_slot, _step, _first_block, _last_block, CASE WHEN _stage = 'ops' THEN _types END,
            CASE WHEN _stage = 'ops' THEN _source END);
    -- The ops stage is completed by its index step, each other stage by its last part.
    IF _stage <> 'ops' THEN
        -- Held to the commit, so the last part to take it sees every other part's row.
        PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.shared_batch_marker'), hashtext(_stage));
        _part_steps := ARRAY(SELECT _stage || '_' || k FROM generate_series(0, _parts - 1) AS k);
        IF (SELECT COUNT(*) FROM haf_stats_app.shared_batch_marker AS m
            WHERE m.slot = _slot AND m.stage = ANY(_part_steps)
              AND m.first_block = _first_block AND m.last_block = _last_block
           ) = _parts THEN
            CASE _stage
            WHEN 'authored_ops' THEN
                EXECUTE format('ANALYZE haf_stats_app.%I', 'shared_batch_authored_ops_' || _slot);
                EXECUTE format('ANALYZE haf_stats_app.%I', 'shared_batch_comment_ops_' || _slot);
                EXECUTE format('ANALYZE haf_stats_app.%I', 'shared_batch_vote_ops_' || _slot);
                INSERT INTO haf_stats_app.shared_batch_marker (slot, stage, first_block, last_block)
                VALUES (_slot, 'authored_ops', _first_block, _last_block), (_slot, 'comment_ops', _first_block, _last_block),
                       (_slot, 'vote_ops', _first_block, _last_block);
            WHEN 'exact_rc' THEN
                EXECUTE format('ANALYZE haf_stats_app.%I', 'shared_batch_exact_rc_' || _slot);
                EXECUTE format('ANALYZE haf_stats_app.%I', 'shared_batch_custom_json_ops_' || _slot);
                INSERT INTO haf_stats_app.shared_batch_marker (slot, stage, first_block, last_block)
                VALUES (_slot, 'exact_rc', _first_block, _last_block), (_slot, 'custom_json_ops', _first_block, _last_block);
            END CASE;
        END IF;
    END IF;
    IF _timed THEN
        CASE _stage
        WHEN 'ops' THEN PERFORM haf_stats_app.report_processor_timing('prepare_batch_ops', _first_block, _last_block, _t, '{non_virtual,author_reward_operation,comment_benefactor_reward_operation,curation_reward_operation,interest_operation,fill_transfer_from_savings_operation,fill_vesting_withdraw_operation,producer_reward_operation,liquidity_reward_operation,proposal_pay_operation,fill_order_operation,account_created_operation,producer_missed_operation,ineffective_delete_comment_operation}', NULL, _part);
        WHEN 'authored_ops' THEN PERFORM haf_stats_app.report_processor_timing('prepare_batch_authored_ops', _first_block, _last_block, _t, '{non_virtual}', NULL, _part);
        WHEN 'exact_rc' THEN PERFORM haf_stats_app.report_processor_timing('prepare_batch_custom_json_ops', _first_block, _last_block, _t, '{custom_json_operation}', NULL, _part);
        END CASE;
    END IF;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.run_processor_group;
CREATE OR REPLACE FUNCTION haf_stats_app.run_processor_group(
    _group TEXT,
    _first_block INT,
    _last_block INT,
    _shared TEXT [] DEFAULT '{}',
    _batch_first INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _timed BOOLEAN := current_setting('haf_stats.processor_timings', TRUE) = 'on';
    _t TIMESTAMPTZ;
    _branch TEXT := _group;
    _shard INT;
BEGIN
    -- Every shard of a sharded group runs its group's one branch below, with its _shard.
    SELECT g.family || '_shard', array_position(g.shards, _group) - 1 INTO _branch, _shard
    FROM haf_stats_app.sharded_groups() AS g
    WHERE _group = ANY(g.shards);
    IF NOT FOUND THEN
        _branch := _group;
    END IF;
    -- _batch_first is the first block of the batch _first_block.._last_block is the group's share
    -- of, when an earlier delivery of the batch applied the rest (processor_group_from).
    -- Each IF _timed line reports the step above it and restarts the clock. The reads
    -- lists name the op types each step selects (see report_processor_timing). _shared names
    -- the stages attached from the shared batch staging (attach_shared_batch_stage): their
    -- prepare_batch_* calls are no-ops, and stage_shared_batch reported their time.
    IF _timed THEN _t := clock_timestamp(); END IF;
    -- Every processor below reads its operations from what this stages. It is reported once
    -- per batch, as the financial group's: in any other group it is either already done (one
    -- session), shared, or the group's own copy (a connection of its own), whose time is then
    -- in the group's first step.
    PERFORM haf_stats_app.prepare_batch_ops(_first_block, _last_block);
    CASE _branch
    WHEN 'financial' THEN
        IF _timed AND NOT 'ops' = ANY(_shared) THEN _t := haf_stats_app.report_processor_timing('prepare_batch_ops', _first_block, _last_block, _t, '{non_virtual,author_reward_operation,comment_benefactor_reward_operation,curation_reward_operation,interest_operation,fill_transfer_from_savings_operation,fill_vesting_withdraw_operation,producer_reward_operation,liquidity_reward_operation,proposal_pay_operation,fill_order_operation,account_created_operation,producer_missed_operation,ineffective_delete_comment_operation}', NULL); END IF;
        PERFORM haf_stats_app.process_financial(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_financial', _first_block, _last_block, _t, '{author_reward_operation,comment_benefactor_reward_operation,curation_reward_operation,claim_reward_balance_operation,interest_operation,transfer_operation,transfer_to_savings_operation,transfer_from_savings_operation,fill_transfer_from_savings_operation,transfer_to_vesting_operation,fill_vesting_withdraw_operation,producer_reward_operation,liquidity_reward_operation,proposal_pay_operation,fill_order_operation}', NULL); END IF;
    WHEN 'users_ops' THEN
        -- Reported once per batch, as users_ops': in one session the users shards find it staged,
        -- and on a connection of its own a shard's own copy is timed in its process_account_cohorts.
        PERFORM haf_stats_app.prepare_batch_authored_ops(_first_block, _last_block);
        IF _timed AND NOT 'authored_ops' = ANY(_shared) THEN _t := haf_stats_app.report_processor_timing('prepare_batch_authored_ops', _first_block, _last_block, _t, '{non_virtual}', NULL); END IF;
        PERFORM haf_stats_app.process_active_user_ops(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_active_user_ops', _first_block, _last_block, _t, '{}', NULL); END IF;
    WHEN 'users_shard' THEN
        PERFORM haf_stats_app.process_account_cohorts(_first_block, _last_block, _shard);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('process_account_cohorts', _first_block, _last_block, _t, '{account_created_operation}', NULL, _shard); END IF;
        PERFORM haf_stats_app.process_active_users(_first_block, _last_block, _shard);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_active_users', _first_block, _last_block, _t, '{}', NULL, _shard); END IF;
    WHEN 'votes_shard' THEN
        PERFORM haf_stats_app.process_content_votes(_first_block, _last_block, _batch_first, _shard);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_content_votes', _first_block, _last_block, _t, '{vote_operation,comment_operation}', NULL, _shard); END IF;
    WHEN 'community_registry' THEN
        -- Read by the content rollup alone, which runs only once this group has committed it
        -- (sharded_groups()).
        PERFORM haf_stats_app.process_community_registry(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_community_registry', _first_block, _last_block, _t, '{account_created_operation,custom_json_operation}', NULL); END IF;
    WHEN 'content_shard' THEN
        -- The votes group applies the batch's vote ops.
        PERFORM haf_stats_app.process_content_stats(_first_block, _last_block, FALSE, _shard);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('process_content_stats', _first_block, _last_block, _t, '{comment_operation,delete_comment_operation,ineffective_delete_comment_operation}', NULL, _shard); END IF;
        PERFORM haf_stats_app.process_content_cohorts(_first_block, _last_block, _shard);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_content_cohorts', _first_block, _last_block, _t, '{comment_operation}', NULL, _shard); END IF;
    WHEN 'custom_json_shard' THEN
        -- The three rollups that read exact RC each call the first of these, the two custom_json
        -- ones the second, and find them done; called here so their work is a step of its own
        -- rather than part of whichever rollup runs first. On a connection of its own the
        -- network group reads them from the shared batch staging, or, without it, stages them
        -- again inside process_network_ops and process_network_custom_json. Reported once per
        -- batch, as the first shard's: in one session the other shards find them staged, and
        -- on a connection of its own a shard's own copy is timed in its process_custom_json.
        PERFORM haf_stats_app.prepare_batch_exact_rc(_first_block, _last_block);
        IF _timed AND _shard = 0 AND NOT 'exact_rc' = ANY(_shared) THEN _t := haf_stats_app.report_processor_timing('prepare_batch_exact_rc', _first_block, _last_block, _t, '{non_virtual}', NULL); END IF;
        PERFORM haf_stats_app.prepare_batch_custom_json_ops(_first_block, _last_block);
        IF _timed AND _shard = 0 AND NOT 'custom_json_ops' = ANY(_shared) THEN _t := haf_stats_app.report_processor_timing('prepare_batch_custom_json_ops', _first_block, _last_block, _t, '{custom_json_operation}', NULL); END IF;
        PERFORM haf_stats_app.process_custom_json(_first_block, _last_block, _shard);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_custom_json', _first_block, _last_block, _t, '{custom_json_operation}', NULL, _shard); END IF;
    WHEN 'network' THEN
        PERFORM haf_stats_app.process_network_ops(_first_block, _last_block);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('process_network_ops', _first_block, _last_block, _t, '{non_virtual}', NULL); END IF;
        PERFORM haf_stats_app.process_network_custom_json(_first_block, _last_block);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('process_network_custom_json', _first_block, _last_block, _t, '{custom_json_operation}', NULL); END IF;
        -- Reads hafd.blocks and the staged producer_missed ops, so it has no ordering dependency
        -- on any processor above it.
        PERFORM haf_stats_app.process_witness_blocks(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_witness_blocks', _first_block, _last_block, _t, '{producer_missed_operation}', NULL); END IF;
    ELSE
        RAISE EXCEPTION 'haf_stats: unknown processor group %', _group;
    END CASE;
END;
$$;

-- A sharded group's rollup (sharded_groups()) over the batch _first_block.._last_block, once every
-- shard of the group has applied it: what the shards left in their contribution tables, whichever
-- deliveries of the batch applied them, and the refreshes the group's rows feed. It covers the whole
-- batch, not a share of it, so that its refresh window holds every day a shard contributed. A
-- group with no rollup has nothing to do here.
DROP FUNCTION IF EXISTS haf_stats_app.run_shard_rollup;
CREATE OR REPLACE FUNCTION haf_stats_app.run_shard_rollup(
    _family TEXT,
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _timed BOOLEAN := current_setting('haf_stats.processor_timings', TRUE) = 'on';
    _t TIMESTAMPTZ;
BEGIN
    IF _timed THEN _t := clock_timestamp(); END IF;
    CASE _family
    WHEN 'votes' THEN
        PERFORM haf_stats_app.process_content_votes_rollup(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_content_votes_rollup', _first_block, _last_block, _t, '{}', NULL); END IF;
    WHEN 'content' THEN
        PERFORM haf_stats_app.process_content_rollup(_first_block, _last_block);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('process_content_rollup', _first_block, _last_block, _t, '{}', NULL); END IF;
        PERFORM haf_stats_app.process_content_cohorts_rollup(_first_block, _last_block);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_content_cohorts_rollup', _first_block, _last_block, _t, '{}', NULL); END IF;
    ELSE
        NULL;
    END CASE;
END;
$$;

-- In the transaction of _group, one of _shards -- a sharded group's shards, then the groups its
-- rollup waits for (sharded_groups()) -- that has just applied its share of the batch
-- _first_block.._last_block: TRUE when every other group of _shards has committed the whole batch
-- (its progress row reaches _last_block), so this one is the last and runs the group's rollup.
-- Every one asks under one lock per sharded group, held until its commit, so of two finishing at
-- once the second asks once the first has committed, and exactly one of them finds every other
-- row. The lock's commit makes the row it guards visible before the next waiter's query.
DROP FUNCTION IF EXISTS haf_stats_app.last_shard_to_commit;
CREATE OR REPLACE FUNCTION haf_stats_app.last_shard_to_commit(
    _group TEXT,
    _shards TEXT [],
    _first_block INT,
    _last_block INT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.shard_rollup'), hashtext(_shards[1]));
    RETURN NOT EXISTS (
        SELECT FROM unnest(_shards) AS s (name)
        WHERE s.name <> _group
          AND NOT EXISTS (
              SELECT FROM haf_stats_app.processor_group_progress AS p
              WHERE p.group_name = s.name AND p.first_block = _first_block AND p.last_block = _last_block
          )
    );
END;
$$;

-- One group's share of a massive-sync batch, on a worker connection, in a transaction of its own
-- that the caller commits: the group's processors and its progress row, with the seconds they
-- took, commit together. A no-op when the group has already applied the batch. The batch's rollup refreshes are
-- deferred, as main() and process_blocks() defer them during massive sync.
DROP FUNCTION IF EXISTS haf_stats_app.process_processor_group;
CREATE OR REPLACE FUNCTION haf_stats_app.process_processor_group(
    _group TEXT,
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = pg_catalog, haf_stats_app, public
AS $$
DECLARE
    _started TIMESTAMPTZ := clock_timestamp();
    _from INT;
    _shared TEXT [];
    _family TEXT;
    _shards TEXT [];
    -- The groups that apply the batch before _group's sharded group's rollup can: its shards, then
    -- the groups it waits for (sharded_groups()).
    _members TEXT [];
    _rollup BOOLEAN;
BEGIN
    IF NOT _group = ANY(haf_stats_app.processor_groups()) THEN
        RAISE EXCEPTION 'haf_stats: unknown processor group %', _group;
    END IF;
    SELECT g.family, CASE WHEN _group = ANY(g.shards) THEN g.shards END, g.shards || g.rollup_after, g.rollup
    INTO _family, _shards, _members, _rollup
    FROM haf_stats_app.sharded_groups() AS g
    WHERE _group = ANY(g.shards || g.rollup_after);
    -- Serialises two calls for the same group (a worker of a coordinator that died, still
    -- running when the batch is delivered again), so the second reads the first's progress row.
    PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.processor_group_progress'), hashtext(_group));
    PERFORM haf_stats_app.require_unchanged_shards();
    _from := haf_stats_app.processor_group_from(_group, _first_block, _last_block);
    IF _from IS NULL THEN
        RETURN;
    END IF;

    -- The massive-sync durability trade main() makes. The batch's own transaction commits after
    -- this one, so its commit record follows this one's in the WAL: a crash cannot keep the
    -- context's move and lose this group's writes.
    PERFORM set_config('synchronous_commit', 'off', TRUE);
    PERFORM haf_stats_app.prepare_rollup_refreshes(TRUE);
    -- The stages are attached only for exactly the share this group applies: a share that
    -- starts past the batch's first block stages its own copy.
    _shared := haf_stats_app.attach_shared_batch_stage(_from, _last_block, haf_stats_app.shared_batch_group_stages());
    PERFORM haf_stats_app.run_processor_group(_group, _from, _last_block, _shared, _first_block);
    -- Before the stages are detached: the rollup reads them for the whole batch, which they hold
    -- unless this share starts past its first block.
    IF _rollup THEN
        IF haf_stats_app.last_shard_to_commit(_group, _members, _first_block, _last_block) THEN
            PERFORM haf_stats_app.run_shard_rollup(_family, _first_block, _last_block);
        END IF;
    END IF;
    PERFORM haf_stats_app.detach_shared_batch_stage(_shared);

    INSERT INTO haf_stats_app.processor_group_progress AS p (group_name, first_block, last_block, seconds, shards)
    VALUES (_group, _first_block, _last_block, EXTRACT(EPOCH FROM clock_timestamp() - _started), cardinality(_shards))
    ON CONFLICT (group_name) DO UPDATE SET
        last_block = EXCLUDED.last_block,
        seconds = p.seconds + EXCLUDED.seconds,
        shards = EXCLUDED.shards;
END;
$$;

-- The batch's process_daily_retention, timed as a processor is. In process_block_range it runs in
-- the batch's own transaction; in the parallel massive sync in one of its own
-- (process_parallel_retention, db/haf_stats_app.sql). The lock serialises two calls: one a worker
-- of a coordinator that died may still be running, and the next, which then finds its work done
-- (daily_retention_floor).
DROP FUNCTION IF EXISTS haf_stats_app.run_daily_retention;
CREATE OR REPLACE FUNCTION haf_stats_app.run_daily_retention(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _timed BOOLEAN := current_setting('haf_stats.processor_timings', TRUE) = 'on';
    _t TIMESTAMPTZ;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('haf_stats_app.process_daily_retention'));
    IF _timed THEN _t := clock_timestamp(); END IF;
    PERFORM haf_stats_app.process_daily_retention(_first_block, _last_block);
    IF _timed THEN PERFORM haf_stats_app.report_processor_timing('process_daily_retention', _first_block, _last_block, _t, '{}', NULL); END IF;
END;
$$;

-- What ends every batch, in the batch's own transaction: the in-flight batch's progress rows,
-- which the groups' writes now stand for, and the marker rows of every shared stage of a range
-- starting at or before its last block: the HAF context's move past the batch means none of those
-- ranges can be delivered. The marker rows of the next batch's range, staged ahead, stay. The
-- staged rows stay until a later batch's slot step replaces them ("Shared batch staging").
DROP FUNCTION IF EXISTS haf_stats_app.finish_block_range;
CREATE OR REPLACE FUNCTION haf_stats_app.finish_block_range(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_setting('haf_stats.processor_timings', TRUE) = 'on' THEN
        PERFORM haf_stats_app.report_operation_counts(_first_block, _last_block);
    END IF;
    DELETE FROM haf_stats_app.processor_group_progress;
    DELETE FROM haf_stats_app.shared_batch_marker WHERE first_block <= _last_block;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.process_block_range;
CREATE OR REPLACE FUNCTION haf_stats_app.process_block_range(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _group TEXT;
    _from INT;
    _ran TEXT [] := '{}';
    _family TEXT;
BEGIN
    -- Every group in this session, skipping what a group already applied in a massive-sync
    -- batch that did not commit (processor_group_progress), e.g. when the parallel path is
    -- switched off after a crash.
    PERFORM haf_stats_app.require_unchanged_shards();
    FOREACH _group IN ARRAY haf_stats_app.processor_groups() LOOP
        _from := haf_stats_app.processor_group_from(_group, _first_block, _last_block);
        IF _from IS NOT NULL THEN
            PERFORM haf_stats_app.run_processor_group(_group, _from, _last_block, '{}', _first_block);
            _ran := _ran || _group;
        END IF;
    END LOOP;
    -- The rollup of every group a shard of which, or a group its rollup waits for, has applied the
    -- batch here; when none has, the group that committed last in the parallel sync ran it. In
    -- call order: content's engagement refresh reads the votes rollup's touched days.
    FOR _family IN
        SELECT g.family FROM haf_stats_app.sharded_groups() WITH ORDINALITY AS g
        WHERE g.rollup AND (g.shards || g.rollup_after) && _ran
        ORDER BY g.ordinality
    LOOP
        PERFORM haf_stats_app.run_shard_rollup(_family, _first_block, _last_block);
    END LOOP;
    PERFORM haf_stats_app.run_daily_retention(_first_block, _last_block);
    PERFORM haf_stats_app.finish_block_range(_first_block, _last_block);
END;
$$;

RESET ROLE;

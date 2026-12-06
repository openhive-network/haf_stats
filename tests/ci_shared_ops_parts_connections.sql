-- The shared batch staging's parts (stage_shared_batch's ops_<k> steps, #171, and the
-- authored_ops_<k> and exact_rc_<k> steps of the level after them, #172) on connections of their
-- own, as the parallel sync runs them once its staging is split, level by level or in chains
-- (#177). Each part commits its rows with
-- its marker. The part of authored_ops or exact_rc that commits last -- whichever it is -- must
-- mark its stage complete, once (the last exact_rc part custom_json_ops too): the stage's finish
-- lock each part takes before its commit is what makes the last one see every other part's
-- marker. The ops parts mark no stage and take no finish lock: the ops stage's index steps
-- (ops_index_<k>, #189) complete it, the one that finds every ops part in once it holds the
-- ops-finish lock, once. tests/ci_shared_ops_parts_equality.sql runs the parts in one transaction,
-- where those locks are never waited for.
--
-- Written for shared_batch_ops_parts()'s eight parts.
--
--   OUT OF ORDER  blocks 6680-6699 (parts of 2, 3, 2, 3, 2, 3, 2 and 3 blocks), the parts
--                 committing in the order 2, 0, 5, 3, 7, 1, 6, 4: each part after the first loads its rows while the part before
--                 it is still open, waiting for nothing, and an index step run then does nothing;
--                 the ops stage is not marked complete once every part is in, but only by an index
--                 step after that: of two at once, one builds the index while the other waits for
--                 the ops-finish lock, then finds the stage complete.
--   LEVEL 2 OUT OF ORDER
--                 the same blocks' authored_ops parts in the order 2, 0, 5, 3, 7, 1, 6, 4, then
--                 their exact_rc parts in the order 7, 3, 1, 4, 0, 6, 2, 5, each the same way: neither stage, nor
--                 custom_json_ops, is marked complete until its last part commits.
--   SHORT BATCH   blocks 6705-6706, fewer blocks than parts, so only parts 3 and 7 load anything;
--                 every part sent at once, each in a transaction of its own, then every index step.
--   CHAINED       blocks 6681-6699 (parts of 2, 2, 3, 2, 2, 3, 2 and 3 blocks) staged as the
--                 chains of shared_batch_stage_chains() (#177), each on its part's connection: the
--                 odd chains whole, ops part k then the index step k and authored_ops' and
--                 exact_rc's part k, while the even ops parts are not staged, so no stage is
--                 complete; then the even chains level by level: ops parts 2, 4 and 6 loading while
--                 part 0 is open, waiting for nothing; then each step of the next level, steps 2,
--                 4 and 6 seen waiting for step 0's finish lock: each stage is marked complete
--                 once, the ops stage by index step 0.
--   INTERLEAVED   blocks 6680-6698 (parts of 2, 2, 3, 2, 2, 3, 2 and 3 blocks) staged as the
--                 chains run at once: the odd ops parts commit, ops part 0 loads and stays open
--                 while chain 1's index step, which does nothing, and its authored_ops and
--                 exact_rc parts run at once and commit; the even ops parts commit, and chain 2's
--                 index step is held in its build of the ops table's index (by a SHARE UPDATE
--                 EXCLUSIVE lock on it from a connection of its own) while the reader parts of
--                 every chain but 1 and 2 run and commit, on the table with no index, and chain
--                 0's index step waits for its ops-finish lock.
--                 No reader part waits, and no stage marker is visible until the step that
--                 completes its stage commits.
--
-- Each time exactly one marker of each stage must be written, the ops marker with the full set's
-- op types, every part marked, and the staged rows must be prepare_batch_ops', or
-- prepare_batch_authored_ops', prepare_batch_exact_rc's and prepare_batch_custom_json_ops', for the
-- range, as multisets; the shared ops rows with no body for the custom_json ops (none of them a
-- community op), and with signers for the non-virtual ops whose body is not kept only. The ops
-- table is indexed once its stage is marked complete.
--
-- The other connections must see the fixture, so the setup is committed and undone at the end;
-- the setup, the scenarios and the connections record a failure rather than stop the file, and
-- it is raised only after the cleanup. The setup is one block, so a failure in it leaves none of
-- it behind, and the cleanup undoes only a setup that committed. dblink connects over the server's
-- local socket (see tests/ci_alltime_refresh.sql), and is dropped again only if this file created
-- it.
\set ON_ERROR_STOP on

CREATE TEMP TABLE ci173_saved AS
SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'dblink') AS had_dblink, FALSE AS set_up;
CREATE TEMP TABLE ci173_result (failure TEXT);

CREATE EXTENSION IF NOT EXISTS dblink;

DO $setup$
BEGIN
    -- Every fixture block is irreversible; the stub lane has no HAF context. The stub has no such
    -- function, so creating it fails loudly if one exists.
    CREATE FUNCTION hive.app_get_irreversible_block()
    RETURNS INT
    LANGUAGE sql
    STABLE
    AS $$
        SELECT 2147483647;
    $$;

    INSERT INTO hafd.blocks (num, created_at)
    SELECT n, TIMESTAMP '2021-10-08 00:00:00' + (n - 6680) * INTERVAL '3 seconds'
    FROM generate_series(6680, 6699) AS n
    UNION ALL
    VALUES (6705, TIMESTAMP '2021-10-08 00:01:15'), (6706, TIMESTAMP '2021-10-08 00:01:18');

    INSERT INTO hafd.accounts (id, name) VALUES
    (972001, 'spc-alice'), (972002, 'spc-bob'), (972003, 'spc-carol'), (972004, 'spc-dave');

    -- An op at each outer edge of each part of 6680-6699, non-virtual and staged virtual, and three
    -- custom_json ops, each in a transaction with another op; blocks 6683, 6688, 6693 and 6698 hold
    -- none.
    INSERT INTO hafd.operations (id, op_type_id, body_value, trx_in_block) VALUES
    (hafd.operation_id(6680, 0), 1, '{"voter": "spc-alice", "author": "spc-bob", "permlink": "p", "weight": 10000}', 0),
    (hafd.operation_id(6681, 1), 2, '{"from": "spc-bob", "to": "spc-alice", "amount": "1.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6682, 0), 64, '{"producer": "spc-carol", "vesting_shares": "1.000000 VESTS"}', -1),
    (hafd.operation_id(6682, 1), 2, '{"from": "spc-carol", "to": "spc-dave", "amount": "5.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6684, 3), 1, '{"voter": "spc-carol", "author": "spc-alice", "permlink": "q", "weight": 5000}', 1),
    (hafd.operation_id(6684, 4), 18, '{"id": "follow", "json": "[]", "required_auths": [], "required_posting_auths": ["spc-carol"]}', 1),
    (hafd.operation_id(6685, 0), 2, '{"from": "spc-alice", "to": "spc-dave", "amount": "2.000 HIVE", "memo": "m"}', 0),
    (hafd.operation_id(6686, 2), 64, '{"producer": "spc-dave", "vesting_shares": "2.000000 VESTS"}', -1),
    (hafd.operation_id(6687, 0), 1, '{"voter": "spc-dave", "author": "spc-carol", "permlink": "r", "weight": 100}', 0),
    (hafd.operation_id(6689, 1), 2, '{"from": "spc-bob", "to": "spc-carol", "amount": "6.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6690, 5), 2, '{"from": "spc-dave", "to": "spc-bob", "amount": "3.000 HIVE", "memo": ""}', 2),
    (hafd.operation_id(6690, 6), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": ["spc-dave"], "required_posting_auths": []}', 2),
    (hafd.operation_id(6691, 0), 64, '{"producer": "spc-alice", "vesting_shares": "4.000000 VESTS"}', -1),
    (hafd.operation_id(6692, 0), 1, '{"voter": "spc-alice", "author": "spc-dave", "permlink": "t", "weight": 300}', 0),
    (hafd.operation_id(6694, 1), 2, '{"from": "spc-dave", "to": "spc-alice", "amount": "7.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6695, 0), 1, '{"voter": "spc-bob", "author": "spc-alice", "permlink": "u", "weight": 400}', 0),
    (hafd.operation_id(6696, 2), 64, '{"producer": "spc-carol", "vesting_shares": "5.000000 VESTS"}', -1),
    (hafd.operation_id(6697, 0), 2, '{"from": "spc-alice", "to": "spc-carol", "amount": "8.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6699, 3), 1, '{"voter": "spc-carol", "author": "spc-bob", "permlink": "v", "weight": 600}', 1),
    (hafd.operation_id(6699, 4), 18, '{"id": "follow", "json": "[1]", "required_auths": [], "required_posting_auths": ["spc-carol"]}', 1),
    (hafd.operation_id(6705, 0), 1, '{"voter": "spc-bob", "author": "spc-dave", "permlink": "s", "weight": 200}', 0),
    (hafd.operation_id(6706, 1), 2, '{"from": "spc-carol", "to": "spc-bob", "amount": "4.000 HIVE", "memo": ""}', 0),
    (hafd.operation_id(6706, 2), 64, '{"producer": "spc-bob", "vesting_shares": "3.000000 VESTS"}', -1);
    INSERT INTO hafd.transactions (block_num, trx_in_block, rc_cost) VALUES
    (6680, 0, 100000000), (6681, 0, 200000000), (6682, 0, 150000000), (6684, 1, 300000001),
    (6685, 0, 50000000), (6687, 0, 70000000), (6689, 0, 80000000), (6690, 2, 400000003),
    (6692, 0, 90000000), (6694, 0, 60000000), (6695, 0, 110000000), (6697, 0, 120000000),
    (6699, 1, 500000001);

    UPDATE ci173_saved SET set_up = TRUE;
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES ('setup: ' || SQLERRM);
END;
$setup$;

-- Waits, up to 30 s, until the statement sent on _conn (backend _pid) has returned (_blocked
-- FALSE) or is waiting for _stage's finish lock (_blocked TRUE); fails if it returns while it
-- should be waiting.
CREATE FUNCTION pg_temp.ci173_wait(_conn TEXT, _pid INT, _blocked BOOLEAN, _stage TEXT DEFAULT 'ops')
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _deadline TIMESTAMPTZ := clock_timestamp() + INTERVAL '30 seconds';
BEGIN
    LOOP
        IF dblink_is_busy(_conn) = 0 THEN
            IF _blocked THEN
                RAISE EXCEPTION 'FAIL: % returned without waiting for the %-finish lock', _conn, _stage;
            END IF;
            RETURN;
        END IF;
        IF _blocked AND EXISTS (
            SELECT FROM pg_locks AS l
            WHERE l.pid = _pid AND l.locktype = 'advisory' AND NOT l.granted
              AND l.objid::BIGINT = (hashtext(_stage)::BIGINT & 4294967295)
        ) THEN
            RETURN;
        END IF;
        IF clock_timestamp() > _deadline THEN
            RAISE EXCEPTION 'FAIL: % neither returned nor waited for the %-finish lock in 30 s', _conn, _stage;
        END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
END;
$fn$;

-- Waits, up to 30 s, until the statement sent on _conn (backend _pid) waits for a lock on _table;
-- fails if it returns first.
CREATE FUNCTION pg_temp.ci173_wait_table(_conn TEXT, _pid INT, _table REGCLASS)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _deadline TIMESTAMPTZ := clock_timestamp() + INTERVAL '30 seconds';
BEGIN
    LOOP
        IF dblink_is_busy(_conn) = 0 THEN
            RAISE EXCEPTION 'FAIL: % returned without waiting for a lock on %', _conn, _table;
        END IF;
        IF EXISTS (
            SELECT FROM pg_locks AS l
            WHERE l.pid = _pid AND l.locktype = 'relation' AND l.relation = _table AND NOT l.granted
        ) THEN
            RETURN;
        END IF;
        IF clock_timestamp() > _deadline THEN
            RAISE EXCEPTION 'FAIL: % neither returned nor waited for a lock on % in 30 s', _conn, _table;
        END IF;
        PERFORM pg_sleep(0.05);
    END LOOP;
END;
$fn$;

-- The result of the statement sent on _conn, which raises its error if it failed.
CREATE FUNCTION pg_temp.ci173_returned(_conn TEXT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
BEGIN
    PERFORM r.v FROM dblink_get_result(_conn) AS r(v TEXT);
    -- The empty result that ends it.
    PERFORM r.v FROM dblink_get_result(_conn) AS r(v TEXT);
END;
$fn$;

CREATE FUNCTION pg_temp.ci173_marked(_stage TEXT, _first INT, _last INT)
RETURNS BIGINT
LANGUAGE sql
AS $fn$
    SELECT COUNT(*) FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = _stage AND m.first_block = _first AND m.last_block = _last;
$fn$;

-- Fails unless _first.._last's ops stage is marked complete once, with every part, and holds
-- prepare_batch_ops' _rows rows for the range.
CREATE FUNCTION pg_temp.ci173_check(_scenario TEXT, _first INT, _last INT, _rows BIGINT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _slot SMALLINT;
    _staged BIGINT;
    _n BIGINT;
BEGIN
    _n := pg_temp.ci173_marked('ops', _first, _last);
    IF _n <> 1 THEN
        RAISE EXCEPTION 'FAIL: %: % ops markers for %-%, not 1', _scenario, _n, _first, _last;
    END IF;
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'ops' AND m.first_block = _first AND m.last_block = _last
      AND m.op_types = haf_stats_app.batch_op_types(NULL);
    IF _slot IS NULL THEN
        RAISE EXCEPTION 'FAIL: %: the ops marker of %-% has not the full set''s op types', _scenario, _first, _last;
    END IF;
    SELECT COUNT(*) INTO _n FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.slot = _slot AND m.first_block = _first AND m.last_block = _last
      AND m.stage IN (SELECT 'ops_' || k FROM generate_series(0, _parts - 1) AS k);
    IF _n <> _parts THEN
        RAISE EXCEPTION 'FAIL: %: % of the % parts of %-% are marked', _scenario, _n, _parts, _first, _last;
    END IF;

    IF TO_REGCLASS(format('haf_stats_app.%I', 'shared_batch_ops_' || _slot || '_type_idx')) IS NULL THEN
        RAISE EXCEPTION 'FAIL: %: the ops table of %-% has no index once its stage is complete', _scenario, _first, _last;
    END IF;

    PERFORM haf_stats_app.prepare_batch_ops(_first, _last);
    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _staged;
    -- prepare_batch_ops' rows, with the bodies the shared stage keeps: of a comment op only the
    -- fields its readers parse.
    CREATE TEMP TABLE ci173_expected_ops ON COMMIT DROP AS
    SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day,
           CASE WHEN op_type_id = 1 THEN jsonb_build_object(
                    'author', body_value -> 'author', 'permlink', body_value -> 'permlink',
                    'parent_author', body_value -> 'parent_author', 'parent_permlink', body_value -> 'parent_permlink')
                WHEN op_type_id <> 18 THEN body_value END::TEXT AS body_value, op_bytes, custom_json_type_id
    FROM haf_stats_batch_ops;
    EXECUTE format($q$
        SELECT count(*) FROM (
            (SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
             FROM haf_stats_app.%1$I
             EXCEPT ALL
             SELECT * FROM ci173_expected_ops)
            UNION ALL
            (SELECT * FROM ci173_expected_ops
             EXCEPT ALL
             SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
             FROM haf_stats_app.%1$I)
        ) AS d
    $q$, 'shared_batch_ops_' || _slot) INTO _n;
    DROP TABLE ci173_expected_ops;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %: the shared ops stage of %-% differs from prepare_batch_ops, bodies pruned, in % rows', _scenario, _first, _last, _n;
    END IF;
    EXECUTE format($q$
        SELECT count(*) FROM haf_stats_app.%I AS s
        JOIN hafd.operation_types AS ot ON ot.id = s.op_type_id
        WHERE (s.signers IS NULL) <> (ot.is_virtual OR s.body_value IS NOT NULL)
    $q$, 'shared_batch_ops_' || _slot) INTO _n;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %: % shared ops of %-% have signers though virtual or keeping their body, or none though neither', _scenario, _n, _first, _last;
    END IF;
    IF _staged <> _rows THEN
        RAISE EXCEPTION 'FAIL: %: the shared ops stage of %-% holds % rows, not %', _scenario, _first, _last, _staged, _rows;
    END IF;
    RAISE NOTICE '%: % parts on their own connections staged %-% once, the same % rows as prepare_batch_ops',
        _scenario, _parts, _first, _last, _staged;
END;
$fn$;

-- Fails unless _first.._last's authored_ops, exact_rc and custom_json_ops stages are each marked
-- complete once, with every part of authored_ops and exact_rc, and hold, none of them empty,
-- prepare_batch_authored_ops', prepare_batch_exact_rc's and prepare_batch_custom_json_ops' rows for
-- the range, as multisets.
CREATE FUNCTION pg_temp.ci173_check_level_2(_scenario TEXT, _first INT, _last INT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _slot SMALLINT;
    _stage TEXT;
    _staged BIGINT;
    _n BIGINT;
BEGIN
    FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc', 'custom_json_ops'] LOOP
        _n := pg_temp.ci173_marked(_stage, _first, _last);
        IF _n <> 1 THEN
            RAISE EXCEPTION 'FAIL: %: % % markers for %-%, not 1', _scenario, _n, _stage, _first, _last;
        END IF;
    END LOOP;
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'exact_rc' AND m.first_block = _first AND m.last_block = _last;
    SELECT COUNT(*) INTO _n FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.slot = _slot AND m.first_block = _first AND m.last_block = _last
      AND m.stage IN (SELECT s || '_' || k FROM unnest(ARRAY['authored_ops', 'exact_rc']) AS s
                      CROSS JOIN generate_series(0, _parts - 1) AS k);
    IF _n <> 2 * _parts THEN
        RAISE EXCEPTION 'FAIL: %: % of the % parts of authored_ops and exact_rc of %-% are marked', _scenario, _n, 2 * _parts, _first, _last;
    END IF;

    PERFORM haf_stats_app.prepare_batch_authored_ops(_first, _last);
    PERFORM haf_stats_app.prepare_batch_custom_json_ops(_first, _last);
    FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc', 'custom_json_ops'] LOOP
        EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_' || _stage || '_' || _slot) INTO _staged;
        EXECUTE format($q$
            SELECT count(*) FROM (
                (SELECT * FROM haf_stats_app.%1$I EXCEPT ALL SELECT * FROM %2$I)
                UNION ALL
                (SELECT * FROM %2$I EXCEPT ALL SELECT * FROM haf_stats_app.%1$I)
            ) AS d
        $q$, 'shared_batch_' || _stage || '_' || _slot, 'haf_stats_batch_' || _stage) INTO _n;
        IF _n <> 0 OR _staged = 0 THEN
            RAISE EXCEPTION 'FAIL: %: the shared % stage of %-% (% rows) differs from prepare_batch_%''s in % rows, or is empty',
                _scenario, _stage, _first, _last, _staged, _stage, _n;
        END IF;
    END LOOP;
    RAISE NOTICE '%: the parts of authored_ops and exact_rc on their own connections staged %-% once, with prepare_batch_*''s rows',
        _scenario, _first, _last;
END;
$fn$;

-- A connection per part, and its backend. Each scenario below runs in a transaction of its own,
-- so this session holds no lock on the slot tables the next slot step empties.
CREATE TEMP TABLE ci173_conn (part INT PRIMARY KEY, pid INT NOT NULL);
DO $connect$
DECLARE
    _conn TEXT;
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    FOR _k IN 0..haf_stats_app.shared_batch_ops_parts() - 1 LOOP
        _conn := 'ci173_part_' || _k;
        PERFORM dblink_connect(_conn, format('dbname=%s user=postgres application_name=%s', current_database(), _conn));
        PERFORM dblink_exec(_conn, 'SET ROLE haf_stats_owner');
        INSERT INTO ci173_conn SELECT _k, r.pid FROM dblink(_conn, 'SELECT pg_backend_pid()') AS r(pid INT);
    END LOOP;
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES ('connect: ' || SQLERRM);
END;
$connect$;

-- OUT OF ORDER
DO $out_of_order$
DECLARE
    _order INT [] := ARRAY[2, 0, 5, 3, 7, 1, 6, 4];
    _k INT;
    _prev INT;
    _marked BIGINT;
    _conn TEXT;
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    IF haf_stats_app.shared_batch_ops_parts() <> cardinality(_order) THEN
        RAISE EXCEPTION 'FAIL: out of order: written for % parts, not %', cardinality(_order), haf_stats_app.shared_batch_ops_parts();
    END IF;
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''slot'', 6680, 6699)') AS r(v TEXT);
    FOR _i IN 1..cardinality(_order) LOOP
        _k := _order[_i];
        _conn := 'ci173_part_' || _k;
        PERFORM dblink_exec(_conn, 'BEGIN');
        PERFORM dblink_send_query(_conn, format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6699)', 'ops_' || _k));
        -- Loaded beside the open part before it, it waits for nothing.
        PERFORM pg_temp.ci173_wait(_conn, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE);
        PERFORM pg_temp.ci173_returned(_conn);
        IF _prev IS NOT NULL THEN
            PERFORM dblink_exec('ci173_part_' || _prev, 'COMMIT');
            -- With _k loaded but open, the index step finds a part missing.
            PERFORM r.v FROM dblink('ci173_part_' || _prev, format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6699)', 'ops_index_' || _prev)) AS r(v TEXT);
        END IF;
        -- This session sees only what the parts committed: those before _k, not _k, which has
        -- loaded its rows and is still open. Whichever part _k is, the last one included, no
        -- ops marker may be visible yet, nor an index.
        _marked := pg_temp.ci173_marked('ops', 6680, 6699);
        IF _marked <> 0 OR TO_REGCLASS(format('haf_stats_app.%I', 'shared_batch_ops_' || (
                SELECT m.slot FROM haf_stats_app.shared_batch_marker AS m
                WHERE m.stage = 'slot' AND m.first_block = 6680 AND m.last_block = 6699) || '_type_idx')) IS NOT NULL THEN
            RAISE EXCEPTION 'FAIL: out of order: % ops markers of 6680-6699, or its index, are visible with % of its % parts committed and part % loaded but open',
                _marked, _i - 1, cardinality(_order), _k;
        END IF;
        _prev := _k;
    END LOOP;
    PERFORM dblink_exec('ci173_part_' || _prev, 'COMMIT');
    IF pg_temp.ci173_marked('ops', 6680, 6699) <> 0 THEN
        RAISE EXCEPTION 'FAIL: out of order: the ops stage of 6680-6699 was marked complete by its last part, not an index step';
    END IF;
    -- Two index steps at once: the one that builds holds the ops-finish lock, the other waits for
    -- it, then finds the stage complete.
    PERFORM dblink_exec('ci173_part_0', 'BEGIN');
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''ops_index_0'', 6680, 6699)') AS r(v TEXT);
    PERFORM dblink_send_query('ci173_part_1', 'SELECT haf_stats_app.stage_shared_batch(''ops_index_1'', 6680, 6699)');
    PERFORM pg_temp.ci173_wait('ci173_part_1', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 1), TRUE);
    IF pg_temp.ci173_marked('ops', 6680, 6699) <> 0 THEN
        RAISE EXCEPTION 'FAIL: out of order: the ops stage of 6680-6699 is marked with index step 0 open';
    END IF;
    PERFORM dblink_exec('ci173_part_0', 'COMMIT');
    PERFORM pg_temp.ci173_wait('ci173_part_1', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 1), FALSE);
    PERFORM pg_temp.ci173_returned('ci173_part_1');
    PERFORM pg_temp.ci173_check('out of order', 6680, 6699, 20);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES (SQLERRM);
END;
$out_of_order$;

-- LEVEL 2 OUT OF ORDER
DO $level_2_out_of_order$
DECLARE
    _orders JSONB := '{"authored_ops": [2, 0, 5, 3, 7, 1, 6, 4], "exact_rc": [7, 3, 1, 4, 0, 6, 2, 5]}';
    _stage TEXT;
    _order INT [];
    _k INT;
    _prev INT;
    _marked BIGINT;
    _conn TEXT;
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc'] LOOP
        _order := ARRAY(SELECT jsonb_array_elements_text(_orders -> _stage)::INT);
        _prev := NULL;
        FOR _i IN 1..cardinality(_order) LOOP
            _k := _order[_i];
            _conn := 'ci173_part_' || _k;
            PERFORM dblink_exec(_conn, 'BEGIN');
            PERFORM dblink_send_query(_conn, format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6699)', _stage || '_' || _k));
            IF _prev IS NOT NULL THEN
                PERFORM pg_temp.ci173_wait(_conn, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), TRUE, _stage);
                PERFORM dblink_exec('ci173_part_' || _prev, 'COMMIT');
            END IF;
            PERFORM pg_temp.ci173_wait(_conn, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE, _stage);
            PERFORM pg_temp.ci173_returned(_conn);
            _marked := pg_temp.ci173_marked(_stage, 6680, 6699)
                       + CASE WHEN _stage = 'exact_rc' THEN pg_temp.ci173_marked('custom_json_ops', 6680, 6699) ELSE 0 END;
            IF _marked <> 0 THEN
                RAISE EXCEPTION 'FAIL: level 2 out of order: % markers of the % stage of 6680-6699 are visible with % of its % parts committed and part % loaded but open',
                    _marked, _stage, _i - 1, cardinality(_order), _k;
            END IF;
            _prev := _k;
        END LOOP;
        PERFORM dblink_exec('ci173_part_' || _prev, 'COMMIT');
    END LOOP;
    PERFORM pg_temp.ci173_check_level_2('level 2 out of order', 6680, 6699);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES (SQLERRM);
END;
$level_2_out_of_order$;

-- SHORT BATCH
DO $short_batch$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''slot'', 6705, 6706)') AS r(v TEXT);
    FOR _k IN 0.._parts - 1 LOOP
        PERFORM dblink_send_query('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6705, 6706)', 'ops_' || _k));
    END LOOP;
    FOR _k IN 0.._parts - 1 LOOP
        PERFORM pg_temp.ci173_wait('ci173_part_' || _k, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE);
        PERFORM pg_temp.ci173_returned('ci173_part_' || _k);
    END LOOP;
    FOR _k IN 0.._parts - 1 LOOP
        PERFORM dblink_send_query('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6705, 6706)', 'ops_index_' || _k));
    END LOOP;
    FOR _k IN 0.._parts - 1 LOOP
        PERFORM pg_temp.ci173_wait('ci173_part_' || _k, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE);
        PERFORM pg_temp.ci173_returned('ci173_part_' || _k);
    END LOOP;
    PERFORM pg_temp.ci173_check('short batch', 6705, 6706, 3);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES (SQLERRM);
END;
$short_batch$;

-- CHAINED
DO $chained$
DECLARE
    _k INT;
    _stage TEXT;
    _finish TEXT;
    _marked BIGINT;
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    IF haf_stats_app.shared_batch_ops_parts() <> 8 THEN
        RAISE EXCEPTION 'FAIL: chained: written for 8 parts, not %', haf_stats_app.shared_batch_ops_parts();
    END IF;
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''slot'', 6681, 6699)') AS r(v TEXT);
    FOREACH _k IN ARRAY ARRAY[7, 3, 5, 1] LOOP
        FOREACH _stage IN ARRAY ARRAY['ops', 'ops_index', 'authored_ops', 'exact_rc'] LOOP
            PERFORM r.v FROM dblink('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6681, 6699)', _stage || '_' || _k)) AS r(v TEXT);
        END LOOP;
        _marked := pg_temp.ci173_marked('ops', 6681, 6699) + pg_temp.ci173_marked('authored_ops', 6681, 6699)
                   + pg_temp.ci173_marked('exact_rc', 6681, 6699) + pg_temp.ci173_marked('custom_json_ops', 6681, 6699);
        IF _marked <> 0 THEN
            RAISE EXCEPTION 'FAIL: chained: % stage markers of 6681-6699 are visible after chain %, with the even ops parts not staged', _marked, _k;
        END IF;
        IF pg_temp.ci173_marked('authored_ops_' || _k, 6681, 6699) + pg_temp.ci173_marked('exact_rc_' || _k, 6681, 6699) <> 2 THEN
            RAISE EXCEPTION 'FAIL: chained: chain % did not mark its authored_ops and exact_rc parts of 6681-6699 before the even ops parts', _k;
        END IF;
    END LOOP;
    PERFORM dblink_exec('ci173_part_0', 'BEGIN');
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''ops_0'', 6681, 6699)') AS r(v TEXT);
    FOREACH _k IN ARRAY ARRAY[2, 4, 6] LOOP
        PERFORM dblink_send_query('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6681, 6699)', 'ops_' || _k));
    END LOOP;
    FOREACH _k IN ARRAY ARRAY[2, 4, 6] LOOP
        PERFORM pg_temp.ci173_wait('ci173_part_' || _k, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE);
        PERFORM pg_temp.ci173_returned('ci173_part_' || _k);
    END LOOP;
    PERFORM dblink_exec('ci173_part_0', 'COMMIT');
    IF pg_temp.ci173_marked('ops', 6681, 6699) <> 0 THEN
        RAISE EXCEPTION 'FAIL: chained: the ops stage of 6681-6699 is marked by its ops parts';
    END IF;
    FOREACH _stage IN ARRAY ARRAY['ops_index', 'authored_ops', 'exact_rc'] LOOP
        -- The stage the step completes, whose finish lock it takes.
        _finish := CASE WHEN _stage = 'ops_index' THEN 'ops' ELSE _stage END;
        PERFORM dblink_exec('ci173_part_0', 'BEGIN');
        PERFORM r.v FROM dblink('ci173_part_0', format('SELECT haf_stats_app.stage_shared_batch(%L, 6681, 6699)', _stage || '_0')) AS r(v TEXT);
        FOREACH _k IN ARRAY ARRAY[2, 4, 6] LOOP
            PERFORM dblink_send_query('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6681, 6699)', _stage || '_' || _k));
            PERFORM pg_temp.ci173_wait('ci173_part_' || _k, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), TRUE, _finish);
        END LOOP;
        IF pg_temp.ci173_marked(_finish, 6681, 6699) <> 0 THEN
            RAISE EXCEPTION 'FAIL: chained: the % stage of 6681-6699 is marked with step 0 open and steps 2, 4 and 6 waiting', _finish;
        END IF;
        PERFORM dblink_exec('ci173_part_0', 'COMMIT');
        FOREACH _k IN ARRAY ARRAY[2, 4, 6] LOOP
            PERFORM pg_temp.ci173_wait('ci173_part_' || _k, (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _k), FALSE, _finish);
            PERFORM pg_temp.ci173_returned('ci173_part_' || _k);
        END LOOP;
    END LOOP;
    PERFORM pg_temp.ci173_check('chained', 6681, 6699, 19);
    PERFORM pg_temp.ci173_check_level_2('chained', 6681, 6699);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES (SQLERRM);
END;
$chained$;

-- INTERLEAVED
DO $interleaved$
DECLARE
    -- Each chain's reader parts, in the order they run, on connections no open step holds.
    _readers JSONB := '{"1": [1, 3], "0": [0, 3], "3": [0, 3], "4": [4, 5], "5": [4, 5], "6": [6, 7], "7": [6, 7]}';
    _chain TEXT;
    _k INT;
    _stage TEXT;
    _conns INT [];
    _marked BIGINT;
    _slot SMALLINT;
    _ops REGCLASS;
BEGIN
    IF EXISTS (SELECT FROM ci173_result) THEN
        RETURN;
    END IF;
    IF haf_stats_app.shared_batch_ops_parts() <> 8 THEN
        RAISE EXCEPTION 'FAIL: interleaved: written for 8 parts, not %', haf_stats_app.shared_batch_ops_parts();
    END IF;
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''slot'', 6680, 6698)') AS r(v TEXT);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = 6680 AND m.last_block = 6698;
    _ops := format('haf_stats_app.%I', 'shared_batch_ops_' || _slot)::REGCLASS;
    FOREACH _k IN ARRAY ARRAY[1, 3, 5, 7] LOOP
        PERFORM r.v FROM dblink('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6698)', 'ops_' || _k)) AS r(v TEXT);
    END LOOP;
    PERFORM dblink_exec('ci173_part_0', 'BEGIN');
    PERFORM r.v FROM dblink('ci173_part_0', 'SELECT haf_stats_app.stage_shared_batch(''ops_0'', 6680, 6698)') AS r(v TEXT);
    -- Chain 1's index step, with ops part 0 open and parts 2, 4 and 6 not staged, on the
    -- connection part 2 leaves free.
    PERFORM r.v FROM dblink('ci173_part_2', 'SELECT haf_stats_app.stage_shared_batch(''ops_index_1'', 6680, 6698)') AS r(v TEXT);

    -- Chain 1's parts with ops part 0 open, then the other chains' but 2's with chain 2's index
    -- step in its index build: the reader parts run on the connections the open steps leave free.
    FOREACH _chain IN ARRAY ARRAY['1', '0', '3', '4', '5', '6', '7'] LOOP
        IF _chain = '0' THEN
            PERFORM dblink_exec('ci173_part_0', 'COMMIT');
            FOREACH _k IN ARRAY ARRAY[2, 4, 6] LOOP
                PERFORM r.v FROM dblink('ci173_part_' || _k, format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6698)', 'ops_' || _k)) AS r(v TEXT);
            END LOOP;
            IF pg_temp.ci173_marked('ops', 6680, 6698) <> 0 THEN
                RAISE EXCEPTION 'FAIL: interleaved: the ops stage of 6680-6698 is marked by its ops parts';
            END IF;
            PERFORM dblink_connect('ci173_lock', format('dbname=%s user=postgres application_name=ci173_lock', current_database()));
            PERFORM dblink_exec('ci173_lock', 'BEGIN');
            PERFORM dblink_exec('ci173_lock', format('LOCK TABLE %s IN SHARE UPDATE EXCLUSIVE MODE', _ops));
            PERFORM dblink_send_query('ci173_part_2', 'SELECT haf_stats_app.stage_shared_batch(''ops_index_2'', 6680, 6698)');
            PERFORM pg_temp.ci173_wait_table('ci173_part_2', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 2), _ops);
        END IF;
        IF EXISTS (SELECT FROM pg_index AS i WHERE i.indrelid = _ops) THEN
            RAISE EXCEPTION 'FAIL: interleaved: the ops table of 6680-6698 has an index before its index step committed';
        END IF;
        _conns := ARRAY(SELECT jsonb_array_elements_text(_readers -> _chain)::INT);
        FOR _i IN 1..2 LOOP
            PERFORM dblink_send_query('ci173_part_' || _conns[_i],
                format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6698)', (ARRAY['authored_ops', 'exact_rc'])[_i] || '_' || _chain));
        END LOOP;
        FOR _i IN 1..2 LOOP
            PERFORM pg_temp.ci173_wait('ci173_part_' || _conns[_i], (SELECT c.pid FROM ci173_conn AS c WHERE c.part = _conns[_i]), FALSE);
            PERFORM pg_temp.ci173_returned('ci173_part_' || _conns[_i]);
        END LOOP;
        _marked := pg_temp.ci173_marked('ops', 6680, 6698) + pg_temp.ci173_marked('authored_ops', 6680, 6698)
                   + pg_temp.ci173_marked('exact_rc', 6680, 6698) + pg_temp.ci173_marked('custom_json_ops', 6680, 6698);
        IF _marked <> 0 THEN
            RAISE EXCEPTION 'FAIL: interleaved: % stage markers of 6680-6698 are visible after chain %''s parts, with %',
                _marked, _chain, CASE WHEN _chain = '1' THEN 'ops part 0 open' ELSE 'index step 2 in its index build' END;
        END IF;
        IF pg_temp.ci173_marked('authored_ops_' || _chain, 6680, 6698) + pg_temp.ci173_marked('exact_rc_' || _chain, 6680, 6698) <> 2 THEN
            RAISE EXCEPTION 'FAIL: interleaved: chain %''s authored_ops and exact_rc parts of 6680-6698 are not both marked', _chain;
        END IF;
    END LOOP;

    -- Chain 0's index step, on a connection no step holds, waits for index step 2's ops-finish
    -- lock, and then finds the stage complete; so do the other chains' after it.
    PERFORM dblink_send_query('ci173_part_1', 'SELECT haf_stats_app.stage_shared_batch(''ops_index_0'', 6680, 6698)');
    PERFORM pg_temp.ci173_wait('ci173_part_1', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 1), TRUE);
    PERFORM dblink_exec('ci173_lock', 'COMMIT');
    PERFORM pg_temp.ci173_wait('ci173_part_2', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 2), FALSE);
    PERFORM pg_temp.ci173_returned('ci173_part_2');
    PERFORM pg_temp.ci173_wait('ci173_part_1', (SELECT c.pid FROM ci173_conn AS c WHERE c.part = 1), FALSE);
    PERFORM pg_temp.ci173_returned('ci173_part_1');
    FOREACH _k IN ARRAY ARRAY[3, 4, 5, 6, 7] LOOP
        PERFORM r.v FROM dblink('ci173_part_1', format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6698)', 'ops_index_' || _k)) AS r(v TEXT);
    END LOOP;
    IF pg_temp.ci173_marked('authored_ops', 6680, 6698) + pg_temp.ci173_marked('exact_rc', 6680, 6698) <> 0 THEN
        RAISE EXCEPTION 'FAIL: interleaved: authored_ops or exact_rc of 6680-6698 is marked complete without its part 2';
    END IF;
    FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc'] LOOP
        PERFORM r.v FROM dblink('ci173_part_2', format('SELECT haf_stats_app.stage_shared_batch(%L, 6680, 6698)', _stage || '_2')) AS r(v TEXT);
    END LOOP;
    PERFORM pg_temp.ci173_check('interleaved', 6680, 6698, 18);
    PERFORM pg_temp.ci173_check_level_2('interleaved', 6680, 6698);
EXCEPTION WHEN OTHERS THEN
    INSERT INTO ci173_result VALUES (SQLERRM);
END;
$interleaved$;

-- Cleanup, whatever the result: a part still running is cancelled, and its open transaction rolls
-- back with its connection.
DO $cleanup$
DECLARE
    _conn TEXT;
BEGIN
    FOREACH _conn IN ARRAY COALESCE(dblink_get_connections(), '{}') LOOP
        IF dblink_is_busy(_conn) = 1 THEN
            PERFORM dblink_cancel_query(_conn);
        END IF;
        PERFORM dblink_disconnect(_conn);
    END LOOP;
END;
$cleanup$;
-- The staged rows, in each slot the scenarios staged a range into.
DO $staged$
DECLARE
    _slot SMALLINT;
    _stage TEXT;
BEGIN
    FOR _slot IN
        SELECT DISTINCT m.slot FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.stage = 'slot' AND m.first_block IN (6680, 6681, 6705)
    LOOP
        EXECUTE format('DELETE FROM haf_stats_app.%I WHERE block_num BETWEEN 6680 AND 6706', 'shared_batch_ops_' || _slot);
        FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc', 'custom_json_ops'] LOOP
            EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s AND op_id < %s', 'shared_batch_' || _stage || '_' || _slot,
                           hafd.operation_id(6680, 0), hafd.operation_id(6707, 0));
        END LOOP;
    END LOOP;
END;
$staged$;
DELETE FROM haf_stats_app.shared_batch_marker WHERE first_block IN (6680, 6681, 6705);
DO $fixture$
BEGIN
    IF (SELECT set_up FROM ci173_saved) THEN
        DELETE FROM hafd.operations
        WHERE id >= hafd.operation_id(6680, 0) AND id < hafd.operation_id(6707, 0);
        DELETE FROM hafd.transactions WHERE block_num BETWEEN 6680 AND 6706;
        DELETE FROM hafd.blocks WHERE num BETWEEN 6680 AND 6706;
        DELETE FROM hafd.accounts WHERE id BETWEEN 972001 AND 972004;
        DROP FUNCTION hive.app_get_irreversible_block();
    END IF;
END;
$fixture$;
DO $$
BEGIN
    IF NOT (SELECT had_dblink FROM ci173_saved) THEN
        DROP EXTENSION dblink;
    END IF;
END;
$$;

-- The bookkeeping tables are this session's temp tables, so raising here leaves nothing behind.
DO $$
DECLARE
    _failure TEXT := (SELECT string_agg(failure, '; ') FROM ci173_result);
BEGIN
    IF _failure IS NOT NULL THEN
        RAISE EXCEPTION '%', _failure;
    END IF;
END;
$$;

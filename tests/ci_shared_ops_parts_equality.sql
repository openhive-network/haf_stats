-- The shared batch staging's ops stage, loaded in parts (stage_shared_batch's slot and ops_<k>
-- steps, #171), against the session-local staging the single-session path reads
-- (prepare_batch_ops): over blocks 6630-6636, which the parts split unevenly (1, 2, 2 and 2
-- blocks), every staged row must be the same, as a multiset. The ops stage is complete only once
-- every part is in, whatever order the parts run in; a part run again stages nothing twice; and
-- the parts of the level after it stage from the parted table. A step named like a part but not
-- one of them is refused. (tests/ci_shared_ops_parts_connections.sql runs the parts on connections
-- of their own.)
--
-- The authored_ops, exact_rc and custom_json_ops stages, loaded in parts along the same block
-- sub-ranges (the authored_ops_<k> and exact_rc_<k> steps, #172), against prepare_batch_authored_ops,
-- prepare_batch_exact_rc and prepare_batch_custom_json_ops: over the rcexact fixture's blocks
-- 6500-6503 (tests/ci_setup.sql: single-op and multi-op transactions, custom_json ops with an id,
-- signers with accounts), a part per block, every staged row must be the same, as a multiset, and
-- each stage is complete only once its last part is in.
--
-- One transaction, rolled back.
\set ON_ERROR_STOP on

BEGIN;

-- Every fixture block is irreversible; the stub lane has no HAF context.
CREATE OR REPLACE FUNCTION hive.app_get_irreversible_block()
RETURNS INT
LANGUAGE sql
STABLE
AS $$
    SELECT 2147483647;
$$;

-- A virtual type the full set leaves out.
INSERT INTO hafd.operation_types (id, name, is_virtual) VALUES
(97, 'hive::protocol::ci_unstaged_virtual_operation', TRUE)
ON CONFLICT (id) DO NOTHING;

INSERT INTO hafd.blocks (num, created_at) VALUES
(6630, '2021-10-07 23:59:54'),
(6631, '2021-10-07 23:59:57'),
(6632, '2021-10-08 00:00:00'),
(6633, '2021-10-08 00:00:03'),
(6634, '2021-10-08 00:00:06'),
(6635, '2021-10-08 00:00:09'),
(6636, '2021-10-08 00:00:12');

-- Block 6633 holds no operation. Each other block holds non-virtual ops, a staged virtual op or
-- the unstaged one; the first and last blocks' ops sit at the parts' outer edges.
INSERT INTO hafd.operations (id, op_type_id, body_value, trx_in_block) VALUES
(hafd.operation_id(6630, 0), 1, '{"voter": "sop-alice", "author": "sop-bob", "permlink": "p", "weight": 10000}', 0),
(hafd.operation_id(6630, 1), 18, '{"id": "follow", "json": "[]", "required_auths": [], "required_posting_auths": ["sop-alice"]}', 1),
(hafd.operation_id(6631, 1), 2, '{"from": "sop-bob", "to": "sop-alice", "amount": "1.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6631, 2), 97, '{"ci": "unstaged"}', -1),
(hafd.operation_id(6632, 1), 64, '{"producer": "sop-carol", "vesting_shares": "1.000000 VESTS"}', -1),
(hafd.operation_id(6632, 2), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": ["sop-bob"], "required_posting_auths": []}', 0),
(hafd.operation_id(6634, 1), 1, '{"voter": "sop-carol", "author": "sop-alice", "permlink": "q", "weight": 5000}', 0),
(hafd.operation_id(6634, 2), 86, '{"producer": "sop-dave"}', -1),
(hafd.operation_id(6635, 1), 2, '{"from": "sop-alice", "to": "sop-dave", "amount": "2.000 HIVE", "memo": "m"}', 0),
(hafd.operation_id(6636, 0), 18, '{"id": "follow", "json": "[1]", "required_auths": [], "required_posting_auths": ["sop-dave"]}', 0),
(hafd.operation_id(6636, 9), 1, '{"voter": "sop-dave", "author": "sop-carol", "permlink": "r", "weight": 100}', 1);

SET ROLE haf_stats_owner;

DELETE FROM haf_stats_app.processor_group_progress;
DELETE FROM haf_stats_app.shared_batch_marker;

DO $parts$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _levels JSONB := haf_stats_app.shared_batch_stage_levels();
    _order INT [];
    _part INT;
    _step TEXT;
    _slot SMALLINT;
    _rows BIGINT;
    _n BIGINT;
BEGIN
    IF _levels->0 <> '["slot"]'::JSONB
       OR _levels->1 <> (SELECT jsonb_agg('ops_' || k ORDER BY k) FROM generate_series(0, _parts - 1) AS k)
       OR _levels->2 <> (SELECT jsonb_agg(s || '_' || k ORDER BY s, k)
                         FROM unnest(ARRAY['authored_ops', 'exact_rc']) AS s
                         CROSS JOIN generate_series(0, _parts - 1) AS k)
       OR jsonb_array_length(_levels) <> 3 THEN
        RAISE EXCEPTION 'FAIL: the staging levels % are not the slot step, the % ops parts, then the parts of authored_ops and exact_rc', _levels, _parts;
    END IF;

    -- Only the exact part names are parts: another spelling of a part's number would mark a part
    -- twice and the ops stage complete before every part is in.
    FOREACH _step IN ARRAY ARRAY['ops_01', 'ops_' || _parts, 'ops_-1', 'ops', 'ops_1 ', 'authored_ops', 'exact_rc',
                                 'custom_json_ops', 'custom_json_ops_0', 'authored_ops_' || _parts, 'exact_rc_01'] LOOP
        BEGIN
            PERFORM haf_stats_app.stage_shared_batch(_step, 6630, 6636);
            RAISE EXCEPTION 'FAIL: the staging step % was accepted', _step;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM <> format('haf_stats: unknown batch staging step %s', _step) THEN
                RAISE;
            END IF;
        END;
    END LOOP;

    PERFORM haf_stats_app.stage_shared_batch('slot', 6630, 6636);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = 6630 AND m.last_block = 6636;
    IF _slot IS NULL THEN
        RAISE EXCEPTION 'FAIL: the slot step claimed no slot for 6630-6636';
    END IF;

    -- The last part first, the first part last.
    SELECT array_agg(k ORDER BY k DESC) INTO _order FROM generate_series(0, _parts - 1) AS k;
    FOREACH _part IN ARRAY _order LOOP
        IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops') THEN
            RAISE EXCEPTION 'FAIL: the ops stage was marked complete before part % was staged', _part;
        END IF;
        PERFORM haf_stats_app.stage_shared_batch('ops_' || _part, 6630, 6636);
    END LOOP;
    IF NOT EXISTS (
        SELECT FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'ops' AND m.first_block = 6630 AND m.last_block = 6636
          AND m.op_types = haf_stats_app.batch_op_types(NULL)
    ) THEN
        RAISE EXCEPTION 'FAIL: the ops stage is not marked complete, with the full set''s op types, after its % parts', _parts;
    END IF;

    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _rows;
    PERFORM haf_stats_app.stage_shared_batch('ops_1', 6630, 6636);
    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _n;
    IF _n <> _rows THEN
        RAISE EXCEPTION 'FAIL: part 1 run again changed the staged rows from % to %', _rows, _n;
    END IF;

    -- The level after the parts reads them as one stage.
    FOR _step IN SELECT jsonb_array_elements_text(_levels->2) LOOP
        PERFORM haf_stats_app.stage_shared_batch(_step, 6630, 6636);
    END LOOP;
    IF NOT haf_stats_app.shared_batch_complete(6630, 6636) THEN
        RAISE EXCEPTION 'FAIL: blocks 6630-6636 are not staged complete after every step';
    END IF;

    EXECUTE format('CREATE TEMP TABLE ci_shared_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot);
    PERFORM haf_stats_app.prepare_batch_ops(6630, 6636);

    SELECT count(*) INTO _n FROM (
        (SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM ci_shared_ops
         EXCEPT ALL
         SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM haf_stats_batch_ops)
        UNION ALL
        (SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM haf_stats_batch_ops
         EXCEPT ALL
         SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM ci_shared_ops)
    ) AS d;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage differs from prepare_batch_ops in % rows', _n;
    END IF;
    -- Every fixture op but the unstaged virtual one.
    IF _rows <> 10 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage holds % rows, not 10', _rows;
    END IF;
    RAISE NOTICE 'the ops stage staged in % parts holds the same % rows as prepare_batch_ops', _parts, _rows;
END;
$parts$;

DO $readers$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _order INT [];
    _part INT;
    _stage TEXT;
    _slot SMALLINT;
    _n BIGINT;
    _rows BIGINT;
BEGIN
    -- The ops stage's comparison above left its session-local table; the steps stage through views.
    DROP TABLE IF EXISTS pg_temp.haf_stats_batch_ops;

    PERFORM haf_stats_app.stage_shared_batch('slot', 6500, 6503);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = 6500 AND m.last_block = 6503;
    FOR _part IN 0 .. _parts - 1 LOOP
        PERFORM haf_stats_app.stage_shared_batch('ops_' || _part, 6500, 6503);
    END LOOP;

    -- Each stage's parts, the last part first and the first part last.
    SELECT array_agg(k ORDER BY k DESC) INTO _order FROM generate_series(0, _parts - 1) AS k;
    FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc'] LOOP
        FOREACH _part IN ARRAY _order LOOP
            IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                       WHERE m.first_block = 6500 AND m.stage IN (_stage, CASE WHEN _stage = 'exact_rc' THEN 'custom_json_ops' END)) THEN
                RAISE EXCEPTION 'FAIL: the % stage was marked complete before part % was staged', _stage, _part;
            END IF;
            PERFORM haf_stats_app.stage_shared_batch(_stage || '_' || _part, 6500, 6503);
        END LOOP;
    END LOOP;
    IF NOT haf_stats_app.shared_batch_complete(6500, 6503) THEN
        RAISE EXCEPTION 'FAIL: blocks 6500-6503 are not staged complete after every part';
    END IF;

    EXECUTE format('CREATE TEMP TABLE ci_shared_authored_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_authored_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_exact_rc AS SELECT * FROM haf_stats_app.%I', 'shared_batch_exact_rc_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_custom_json_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_custom_json_ops_' || _slot);
    PERFORM haf_stats_app.prepare_batch_authored_ops(6500, 6503);
    PERFORM haf_stats_app.prepare_batch_custom_json_ops(6500, 6503);

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_authored_ops EXCEPT ALL SELECT * FROM haf_stats_batch_authored_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_authored_ops EXCEPT ALL SELECT * FROM ci_shared_authored_ops)
    ) AS d;
    SELECT count(*) INTO _rows FROM ci_shared_authored_ops;
    IF _n <> 0 OR _rows = 0 THEN
        RAISE EXCEPTION 'FAIL: the parted authored_ops stage (% rows) differs from prepare_batch_authored_ops in % rows', _rows, _n;
    END IF;

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_exact_rc EXCEPT ALL SELECT * FROM haf_stats_batch_exact_rc)
        UNION ALL
        (SELECT * FROM haf_stats_batch_exact_rc EXCEPT ALL SELECT * FROM ci_shared_exact_rc)
    ) AS d;
    -- Some transaction of the fixture is split between several ops.
    SELECT count(*) INTO _rows FROM ci_shared_exact_rc;
    IF _n <> 0 OR _rows <= (SELECT count(*) FROM hafd.transactions WHERE block_num BETWEEN 6500 AND 6503 AND rc_cost IS NOT NULL) THEN
        RAISE EXCEPTION 'FAIL: the parted exact_rc stage (% rows) differs from prepare_batch_exact_rc in % rows, or splits no transaction', _rows, _n;
    END IF;

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_custom_json_ops EXCEPT ALL SELECT * FROM haf_stats_batch_custom_json_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_custom_json_ops EXCEPT ALL SELECT * FROM ci_shared_custom_json_ops)
    ) AS d;
    SELECT count(*) INTO _rows FROM ci_shared_custom_json_ops WHERE rc_exact IS NOT NULL;
    IF _n <> 0 OR _rows = 0 THEN
        RAISE EXCEPTION 'FAIL: the parted custom_json_ops stage (% rows with a share) differs from prepare_batch_custom_json_ops in % rows', _rows, _n;
    END IF;
    RAISE NOTICE 'the authored_ops, exact_rc and custom_json_ops stages staged in % parts hold prepare_batch_*''s rows', _parts;
END;
$readers$;

ROLLBACK;

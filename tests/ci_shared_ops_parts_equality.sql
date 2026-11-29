-- The shared batch staging, loaded in parts (stage_shared_batch's slot and ops_<k> steps, #171,
-- then its authored_ops_<k> and exact_rc_<k> steps, #172), against the session-local staging the
-- single-session path reads (prepare_batch_ops, prepare_batch_authored_ops, prepare_batch_exact_rc
-- and prepare_batch_custom_json_ops): over blocks 6630-6636, which the parts split unevenly (1, 2,
-- 2 and 2 blocks), every staged row of each of the four stages must be the same, as a multiset.
-- Each stage is complete only once every part of it is in, whatever order the parts run in; a part
-- run again stages nothing twice. A step named like a part but not one of them is refused.
-- (tests/ci_shared_ops_parts_connections.sql runs the ops parts on connections of their own.)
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

INSERT INTO hafd.accounts (id, name) VALUES
(66301, 'sop-alice'),
(66302, 'sop-bob'),
(66303, 'sop-carol'),
(66304, 'sop-dave');

INSERT INTO hafd.blocks (num, created_at) VALUES
(6630, '2021-10-07 23:59:54'),
(6631, '2021-10-07 23:59:57'),
(6632, '2021-10-08 00:00:00'),
(6633, '2021-10-08 00:00:03'),
(6634, '2021-10-08 00:00:06'),
(6635, '2021-10-08 00:00:09'),
(6636, '2021-10-08 00:00:12');

-- Block 6633 holds no operation. Each other block holds non-virtual ops, a staged virtual op or
-- the unstaged one; the first and last blocks' ops sit at the parts' outer edges. Every
-- transaction is priced but 6634's; 6636 tx 0 holds two ops, split by their weights.
INSERT INTO hafd.transactions (block_num, trx_in_block, rc_cost) VALUES
(6630, 0, 900000),
(6630, 1, 700001),
(6631, 0, 300000),
(6632, 0, 50000),
(6634, 0, NULL),
(6635, 0, 123457),
(6636, 0, 800003),
(6636, 1, 40000);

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
(hafd.operation_id(6636, 4), 2, '{"from": "sop-carol", "to": "sop-bob", "amount": "3.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6636, 9), 1, '{"voter": "sop-dave", "author": "sop-carol", "permlink": "r", "weight": 100}', 1);

SET ROLE haf_stats_owner;

DELETE FROM haf_stats_app.processor_group_progress;
DELETE FROM haf_stats_app.shared_batch_marker;

DO $parts$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _levels JSONB := haf_stats_app.shared_batch_stage_levels();
    _readers TEXT [] := ARRAY['authored_ops', 'exact_rc'];
    _order INT [];
    _part INT;
    _step TEXT;
    _stage TEXT;
    _slot SMALLINT;
    _rows BIGINT;
    _n BIGINT;
    _staged JSONB;
BEGIN
    IF _levels <> jsonb_build_array(
        '["slot"]'::JSONB,
        (SELECT jsonb_agg('ops_' || k ORDER BY k) FROM generate_series(0, _parts - 1) AS k),
        (SELECT jsonb_agg(s || '_' || k ORDER BY s, k) FROM unnest(_readers) AS s, generate_series(0, _parts - 1) AS k)
    ) THEN
        RAISE EXCEPTION 'FAIL: the staging levels % are not the slot step, the % ops parts, then the % parts of authored_ops and of exact_rc', _levels, _parts, _parts;
    END IF;

    -- Only the exact part names are parts: another spelling of a part's number would mark a part
    -- twice and its stage complete before every part is in. The stages read from the ops stage
    -- are loaded in parts only, and custom_json_ops only by exact_rc's.
    FOREACH _step IN ARRAY ARRAY['ops_01', 'ops_' || _parts, 'ops_-1', 'ops', 'ops_1 ', 'authored_ops', 'exact_rc',
                                 'authored_ops_' || _parts, 'exact_rc_01', 'custom_json_ops_0', 'custom_json_ops'] LOOP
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

    -- The level after the ops parts, in parts of its own, the last parts first: exact_rc's, then
    -- authored_ops'.
    FOREACH _part IN ARRAY _order LOOP
        PERFORM haf_stats_app.stage_shared_batch('exact_rc_' || _part, 6630, 6636);
        IF _part > 0 AND EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                                 WHERE m.stage IN ('exact_rc', 'custom_json_ops')) THEN
            RAISE EXCEPTION 'FAIL: exact_rc or custom_json_ops was marked complete before part 0 was staged';
        END IF;
    END LOOP;
    IF haf_stats_app.shared_batch_complete(6630, 6636) THEN
        RAISE EXCEPTION 'FAIL: blocks 6630-6636 are staged complete without authored_ops';
    END IF;
    FOREACH _part IN ARRAY _order LOOP
        IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'authored_ops') THEN
            RAISE EXCEPTION 'FAIL: authored_ops was marked complete before part % was staged', _part;
        END IF;
        PERFORM haf_stats_app.stage_shared_batch('authored_ops_' || _part, 6630, 6636);
    END LOOP;
    IF NOT haf_stats_app.shared_batch_complete(6630, 6636) THEN
        RAISE EXCEPTION 'FAIL: blocks 6630-6636 are not staged complete after every step';
    END IF;
    SELECT jsonb_object_agg(m.stage, m.n) INTO _staged
    FROM (SELECT stage, COUNT(*) AS n FROM haf_stats_app.shared_batch_marker
          WHERE slot = _slot AND first_block = 6630 AND last_block = 6636 GROUP BY stage) AS m;
    IF _staged <> (SELECT jsonb_object_agg(s, 1) FROM (
            SELECT unnest(ARRAY['slot', 'ops', 'authored_ops', 'exact_rc', 'custom_json_ops']) AS s
            UNION ALL
            SELECT s || '_' || k FROM unnest(ARRAY['ops', 'authored_ops', 'exact_rc', 'custom_json_ops']) AS s,
                                      generate_series(0, _parts - 1) AS k
        ) AS e) THEN
        RAISE EXCEPTION 'FAIL: blocks 6630-6636 have the markers %, not one per stage and per part', _staged;
    END IF;

    FOREACH _stage IN ARRAY ARRAY['authored_ops_1', 'exact_rc_1'] LOOP
        EXECUTE format('SELECT (SELECT count(*) FROM haf_stats_app.%I) + (SELECT count(*) FROM haf_stats_app.%I)'
                       ' + (SELECT count(*) FROM haf_stats_app.%I)', 'shared_batch_authored_ops_' || _slot,
                       'shared_batch_exact_rc_' || _slot, 'shared_batch_custom_json_ops_' || _slot) INTO _rows;
        PERFORM haf_stats_app.stage_shared_batch(_stage, 6630, 6636);
        EXECUTE format('SELECT (SELECT count(*) FROM haf_stats_app.%I) + (SELECT count(*) FROM haf_stats_app.%I)'
                       ' + (SELECT count(*) FROM haf_stats_app.%I)', 'shared_batch_authored_ops_' || _slot,
                       'shared_batch_exact_rc_' || _slot, 'shared_batch_custom_json_ops_' || _slot) INTO _n;
        IF _n <> _rows THEN
            RAISE EXCEPTION 'FAIL: % run again changed the staged rows from % to %', _stage, _rows, _n;
        END IF;
    END LOOP;

    EXECUTE format('CREATE TEMP TABLE ci_shared_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_authored_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_authored_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_exact_rc AS SELECT * FROM haf_stats_app.%I', 'shared_batch_exact_rc_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_custom_json_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_custom_json_ops_' || _slot);
    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _rows;
    PERFORM haf_stats_app.prepare_batch_ops(6630, 6636);
    PERFORM haf_stats_app.prepare_batch_authored_ops(6630, 6636);
    PERFORM haf_stats_app.prepare_batch_custom_json_ops(6630, 6636);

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
    IF _rows <> 11 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage holds % rows, not 11', _rows;
    END IF;
    RAISE NOTICE 'the ops stage staged in % parts holds the same % rows as prepare_batch_ops', _parts, _rows;

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_authored_ops EXCEPT ALL SELECT * FROM haf_stats_batch_authored_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_authored_ops EXCEPT ALL SELECT * FROM ci_shared_authored_ops)
    ) AS d;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: the parted shared authored_ops stage differs from prepare_batch_authored_ops in % rows', _n;
    END IF;
    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_exact_rc EXCEPT ALL SELECT * FROM haf_stats_batch_exact_rc)
        UNION ALL
        (SELECT * FROM haf_stats_batch_exact_rc EXCEPT ALL SELECT * FROM ci_shared_exact_rc)
    ) AS d;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: the parted shared exact_rc stage differs from prepare_batch_exact_rc in % rows', _n;
    END IF;
    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_custom_json_ops EXCEPT ALL SELECT * FROM haf_stats_batch_custom_json_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_custom_json_ops EXCEPT ALL SELECT * FROM ci_shared_custom_json_ops)
    ) AS d;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: the parted shared custom_json_ops stage differs from prepare_batch_custom_json_ops in % rows', _n;
    END IF;
    -- One signer per non-virtual op; a share per op of a priced transaction, all but 6634's
    -- vote; the three custom_json ops with an id, each with its share.
    IF (SELECT count(*) FROM ci_shared_authored_ops) <> 9
       OR (SELECT count(*) FROM ci_shared_exact_rc) <> 8
       OR (SELECT count(*) FROM ci_shared_custom_json_ops WHERE rc_exact IS NOT NULL) <> 3
       OR (SELECT count(*) FROM ci_shared_custom_json_ops) <> 3 THEN
        RAISE EXCEPTION 'FAIL: the parted shared stages hold % authored ops, % shares and % custom_json ops, not 9, 8 and 3 with shares',
            (SELECT count(*) FROM ci_shared_authored_ops), (SELECT count(*) FROM ci_shared_exact_rc),
            (SELECT count(*) FROM ci_shared_custom_json_ops);
    END IF;
    RAISE NOTICE 'authored_ops, exact_rc and custom_json_ops staged in % parts each hold the session-local staging''s rows', _parts;
END;
$parts$;

ROLLBACK;

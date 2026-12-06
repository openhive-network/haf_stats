-- The shared batch staging's ops stage, loaded in parts (stage_shared_batch's slot and ops_<k>
-- steps, #171), against the session-local staging the single-session path reads
-- (prepare_batch_ops): over blocks 6630-6644, which the parts split unevenly (1 block, then 2 for
-- each of the other seven), every staged row must be the same, as a multiset, but for the bodies the shared stage
-- does not keep: the custom_json ops', but for the community one's. Each non-virtual op whose body
-- is not kept, and no other, has its signers. No part completes the ops stage, whatever order the
-- parts run in: an index step (ops_index_<k>, #189) run before every part is in does nothing, and
-- the first one run after indexes and analyzes the table and marks the stage complete, the others
-- then nothing; the table has no index until then. A part run again stages nothing twice. A step
-- named like a part or an index step but not one of them is refused.
-- (tests/ci_shared_ops_parts_connections.sql runs the parts on connections of their own.)
--
-- The authored_ops, exact_rc and custom_json_ops stages, loaded in parts along the same block
-- sub-ranges (the authored_ops_<k> and exact_rc_<k> steps, #172) from the parted ops table, against
-- prepare_batch_authored_ops, prepare_batch_exact_rc and prepare_batch_custom_json_ops: every staged
-- row must be the same, as a multiset, and each stage is complete only once its last part is in.
-- Likewise the comment_ops and vote_ops stages the authored_ops parts load (#196), against
-- prepare_batch_content_ops.
-- Over four ranges, written for shared_batch_ops_parts()'s eight parts:
--
--   UNEVEN       6630-6644, the parts of 1, 2, 2, 2, 2, 2, 2 and 2 blocks above, each with a
--                custom_json op in a transaction with a recorded cost, and a multi-op transaction
--                at its outer edges but the empty block 6633;
--   PART A BLOCK 6637-6644, every block with authored ops and some transaction of several ops;
--   EMPTY PARTS  the rcexact fixture's blocks 6502-6503 (tests/ci_setup.sql: single-op and
--                multi-op transactions, custom_json ops with an id, signers with accounts), fewer
--                blocks than parts: only parts 3 and 7 load anything;
--   CHAINED      6630-6638 staged as the chains of shared_batch_stage_chains() (#177), the last
--                chain first: ops part k, then the ops stage's index step k and authored_ops' and
--                exact_rc's part k, each before the ops parts of the chains after it, so the ops
--                stage is not complete until the first chain's index step.
--
-- Then a range left half-staged by an image loading in four parts (STALE LAYOUT below, #195).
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
(6636, '2021-10-08 00:00:12'),
(6637, '2021-10-08 00:00:15'),
(6638, '2021-10-08 00:00:18'),
(6639, '2021-10-08 00:00:21'),
(6640, '2021-10-08 00:00:24'),
(6641, '2021-10-08 00:00:27'),
(6642, '2021-10-08 00:00:30'),
(6643, '2021-10-08 00:00:33'),
(6644, '2021-10-08 00:00:36');

INSERT INTO hafd.accounts (id, name) VALUES
(971001, 'sop-alice'), (971002, 'sop-bob'), (971003, 'sop-carol'), (971004, 'sop-dave')
ON CONFLICT DO NOTHING;

-- Block 6633 holds no operation. Each other block holds non-virtual ops, a staged virtual op or
-- the unstaged one; the first and last blocks' ops sit at the parts' outer edges, and so does a
-- transaction of more than one op in each block but 6633, 6640 and 6642.
INSERT INTO hafd.operations (id, op_type_id, body_value, trx_in_block) VALUES
(hafd.operation_id(6630, 0), 1, '{"voter": "sop-alice", "author": "sop-bob", "permlink": "p", "weight": 10000}', 0),
(hafd.operation_id(6630, 1), 18, '{"id": "follow", "json": "[]", "required_auths": [], "required_posting_auths": ["sop-alice"]}', 1),
(hafd.operation_id(6630, 2), 1, '{"voter": "sop-alice", "author": "sop-carol", "permlink": "p2", "weight": 5000}', 1),
(hafd.operation_id(6631, 1), 2, '{"from": "sop-bob", "to": "sop-alice", "amount": "1.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6631, 2), 97, '{"ci": "unstaged"}', -1),
(hafd.operation_id(6631, 3), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": [], "required_posting_auths": ["sop-bob"]}', 0),
(hafd.operation_id(6632, 1), 64, '{"producer": "sop-carol", "vesting_shares": "1.000000 VESTS"}', -1),
(hafd.operation_id(6632, 2), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": ["sop-bob"], "required_posting_auths": []}', 0),
(hafd.operation_id(6632, 3), 1, '{"voter": "sop-bob", "author": "sop-dave", "permlink": "s", "weight": 300}', 0),
(hafd.operation_id(6634, 1), 1, '{"voter": "sop-carol", "author": "sop-alice", "permlink": "q", "weight": 5000}', 0),
(hafd.operation_id(6634, 2), 86, '{"producer": "sop-dave"}', -1),
(hafd.operation_id(6634, 3), 18, '{"id": "follow", "json": "[2]", "required_auths": ["sop-carol", "sop-dave"], "required_posting_auths": []}', 0),
(hafd.operation_id(6634, 4), 18, '{"id": "community", "json": "[\"subscribe\", {\"community\": \"hive-197001\"}]", "required_auths": [], "required_posting_auths": ["sop-alice"]}', 0),
(hafd.operation_id(6635, 1), 2, '{"from": "sop-alice", "to": "sop-dave", "amount": "2.000 HIVE", "memo": "m"}', 0),
(hafd.operation_id(6635, 2), 1, '{"voter": "sop-alice", "author": "sop-bob", "permlink": "t", "weight": 700}', 0),
(hafd.operation_id(6636, 0), 18, '{"id": "follow", "json": "[1]", "required_auths": [], "required_posting_auths": ["sop-dave"]}', 0),
(hafd.operation_id(6636, 9), 1, '{"voter": "sop-dave", "author": "sop-carol", "permlink": "r", "weight": 100}', 1),
(hafd.operation_id(6636, 10), 2, '{"from": "sop-carol", "to": "sop-bob", "amount": "3.000 HIVE", "memo": ""}', 1),
(hafd.operation_id(6637, 0), 18, '{"id": "follow", "json": "[3]", "required_auths": [], "required_posting_auths": ["sop-bob"]}', 0),
(hafd.operation_id(6637, 1), 1, '{"voter": "sop-bob", "author": "sop-alice", "permlink": "u", "weight": 2500}', 0),
(hafd.operation_id(6637, 2), 64, '{"producer": "sop-alice", "vesting_shares": "2.000000 VESTS"}', -1),
(hafd.operation_id(6638, 1), 2, '{"from": "sop-dave", "to": "sop-alice", "amount": "4.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6638, 2), 1, '{"voter": "sop-carol", "author": "sop-dave", "permlink": "v", "weight": 1500}', 1),
(hafd.operation_id(6638, 3), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": ["sop-carol"], "required_posting_auths": []}', 1),
(hafd.operation_id(6639, 0), 1, '{"voter": "sop-alice", "author": "sop-dave", "permlink": "w", "weight": 800}', 0),
(hafd.operation_id(6639, 1), 18, '{"id": "follow", "json": "[4]", "required_auths": [], "required_posting_auths": ["sop-alice"]}', 0),
(hafd.operation_id(6640, 1), 97, '{"ci": "unstaged"}', -1),
(hafd.operation_id(6640, 2), 2, '{"from": "sop-bob", "to": "sop-carol", "amount": "5.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6641, 0), 18, '{"id": "follow", "json": "[5]", "required_auths": [], "required_posting_auths": ["sop-carol"]}', 0),
(hafd.operation_id(6641, 1), 2, '{"from": "sop-carol", "to": "sop-dave", "amount": "6.000 HIVE", "memo": ""}', 0),
(hafd.operation_id(6642, 1), 1, '{"voter": "sop-dave", "author": "sop-bob", "permlink": "x", "weight": 900}', 0),
(hafd.operation_id(6642, 2), 86, '{"producer": "sop-bob"}', -1),
(hafd.operation_id(6642, 3), 2, '{"from": "sop-dave", "to": "sop-carol", "amount": "7.000 HIVE", "memo": ""}', 1),
(hafd.operation_id(6643, 0), 1, '{"voter": "sop-bob", "author": "sop-carol", "permlink": "y", "weight": 600}', 0),
(hafd.operation_id(6643, 1), 2, '{"from": "sop-alice", "to": "sop-bob", "amount": "8.000 HIVE", "memo": ""}', 1),
(hafd.operation_id(6643, 2), 18, '{"id": "sm_claim_daily", "json": "{}", "required_auths": [], "required_posting_auths": ["sop-alice"]}', 1),
(hafd.operation_id(6644, 8), 18, '{"id": "follow", "json": "[6]", "required_auths": [], "required_posting_auths": ["sop-dave"]}', 0),
(hafd.operation_id(6644, 9), 1, '{"voter": "sop-dave", "author": "sop-alice", "permlink": "z", "weight": 400}', 0);

-- Every transaction has a recorded cost but one, whose ops keep the estimate.
INSERT INTO hafd.transactions (block_num, trx_in_block, rc_cost) VALUES
(6630, 0, 90000000),
(6630, 1, 300000001),
(6631, 0, 250000000),
(6632, 0, 410000003),
(6634, 0, 120000000),
(6635, 0, NULL),
(6636, 0, 80000000),
(6636, 1, 1000001),
(6637, 0, 210000000),
(6638, 0, 60000000),
(6638, 1, 330000002),
(6639, 0, 140000000),
(6640, 0, 70000000),
(6641, 0, 260000001),
(6642, 0, 45000000),
(6642, 1, NULL),
(6643, 0, 90000000),
(6643, 1, 500000003),
(6644, 0, 110000000);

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
       OR _levels->2 <> ((SELECT jsonb_agg('ops_index_' || k ORDER BY k) FROM generate_series(0, _parts - 1) AS k)
                         || (SELECT jsonb_agg(s || '_' || k ORDER BY s, k)
                             FROM unnest(ARRAY['authored_ops', 'exact_rc']) AS s
                             CROSS JOIN generate_series(0, _parts - 1) AS k))
       OR jsonb_array_length(_levels) <> 3 THEN
        RAISE EXCEPTION 'FAIL: the staging levels % are not the slot step, the % ops parts, then the ops stage''s index steps and the parts of authored_ops and exact_rc', _levels, _parts;
    END IF;
    IF haf_stats_app.shared_batch_stage_chains() <> (
        SELECT jsonb_agg(jsonb_build_array(jsonb_build_array('ops_' || k),
                                           jsonb_build_array('ops_index_' || k, 'authored_ops_' || k, 'exact_rc_' || k)) ORDER BY k)
        FROM generate_series(0, _parts - 1) AS k
    ) THEN
        RAISE EXCEPTION 'FAIL: the staging chains % are not ops part k, then the ops stage''s index step k and authored_ops'' and exact_rc''s part k, for each of the % parts',
            haf_stats_app.shared_batch_stage_chains(), _parts;
    END IF;

    -- Only the exact part names are parts: another spelling of a part's number would mark a part
    -- twice and the ops stage complete before every part is in.
    FOREACH _step IN ARRAY ARRAY['ops_01', 'ops_' || _parts, 'ops_-1', 'ops', 'ops_1 ', 'authored_ops', 'exact_rc',
                                 'custom_json_ops', 'custom_json_ops_0', 'authored_ops_' || _parts, 'exact_rc_01',
                                 'ops_index', 'ops_index_' || _parts, 'ops_index_01', 'index_0'] LOOP
        BEGIN
            PERFORM haf_stats_app.stage_shared_batch(_step, 6630, 6644);
            RAISE EXCEPTION 'FAIL: the staging step % was accepted', _step;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM <> format('haf_stats: unknown batch staging step %s', _step) THEN
                RAISE;
            END IF;
        END;
    END LOOP;

    PERFORM haf_stats_app.stage_shared_batch('slot', 6630, 6644);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = 6630 AND m.last_block = 6644;
    IF _slot IS NULL THEN
        RAISE EXCEPTION 'FAIL: the slot step claimed no slot for 6630-6644';
    END IF;

    -- The last part first, the first part last; before each, its index step, which finds a part
    -- missing.
    SELECT array_agg(k ORDER BY k DESC) INTO _order FROM generate_series(0, _parts - 1) AS k;
    FOREACH _part IN ARRAY _order LOOP
        PERFORM haf_stats_app.stage_shared_batch('ops_index_' || _part, 6630, 6644);
        IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops') THEN
            RAISE EXCEPTION 'FAIL: the ops stage was marked complete before part % was staged', _part;
        END IF;
        IF EXISTS (SELECT FROM pg_index AS i
                   WHERE i.indrelid = format('haf_stats_app.%I', 'shared_batch_ops_' || _slot)::REGCLASS) THEN
            RAISE EXCEPTION 'FAIL: the ops table has an index before part % was staged', _part;
        END IF;
        PERFORM haf_stats_app.stage_shared_batch('ops_' || _part, 6630, 6644);
    END LOOP;
    -- Every part is in, and no part completes the stage: its index steps do, once.
    IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops')
       OR EXISTS (SELECT FROM pg_index AS i
                  WHERE i.indrelid = format('haf_stats_app.%I', 'shared_batch_ops_' || _slot)::REGCLASS) THEN
        RAISE EXCEPTION 'FAIL: the ops stage was marked complete, or its table indexed, by its parts';
    END IF;
    FOREACH _part IN ARRAY _order LOOP
        PERFORM haf_stats_app.stage_shared_batch('ops_index_' || _part, 6630, 6644);
    END LOOP;
    IF (SELECT count(*) FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops') <> 1 THEN
        RAISE EXCEPTION 'FAIL: the ops stage of 6630-6644 has % markers after its index steps, not 1',
            (SELECT count(*) FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops');
    END IF;
    IF NOT EXISTS (
        SELECT FROM haf_stats_app.shared_batch_marker AS m
        WHERE m.slot = _slot AND m.stage = 'ops' AND m.first_block = 6630 AND m.last_block = 6644
          AND m.op_types = haf_stats_app.batch_op_types(NULL)
    ) THEN
        RAISE EXCEPTION 'FAIL: the ops stage is not marked complete, with the full set''s op types, after its % parts', _parts;
    END IF;

    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _rows;
    IF NOT EXISTS (
        SELECT FROM pg_index AS i
        WHERE i.indrelid = format('haf_stats_app.%I', 'shared_batch_ops_' || _slot)::REGCLASS
          AND i.indexrelid = format('haf_stats_app.%I', 'shared_batch_ops_' || _slot || '_type_idx')::REGCLASS
          AND pg_get_indexdef(i.indexrelid) LIKE '%(op_type_id, op_id)'
    ) OR (SELECT c.reltuples FROM pg_class AS c
          WHERE c.oid = format('haf_stats_app.%I', 'shared_batch_ops_' || _slot)::REGCLASS) <> _rows THEN
        RAISE EXCEPTION 'FAIL: the ops table is not indexed on (op_type_id, op_id) and analyzed once its stage is complete';
    END IF;
    PERFORM haf_stats_app.stage_shared_batch('ops_1', 6630, 6644);
    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot) INTO _n;
    IF _n <> _rows THEN
        RAISE EXCEPTION 'FAIL: part 1 run again changed the staged rows from % to %', _rows, _n;
    END IF;

    EXECUTE format('CREATE TEMP TABLE ci_shared_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_ops_' || _slot);
    PERFORM haf_stats_app.prepare_batch_ops(6630, 6644);
    -- prepare_batch_ops' rows, with no body for the custom_json ops but the community one: every
    -- other fixture type is one a processor reads the body of. A comment op keeps only the fields
    -- its readers parse.
    CREATE TEMP TABLE ci_expected_ops AS
    SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day,
           CASE WHEN op_type_id = 1 THEN jsonb_build_object(
                    'author', body_value -> 'author', 'permlink', body_value -> 'permlink',
                    'parent_author', body_value -> 'parent_author', 'parent_permlink', body_value -> 'parent_permlink')
                WHEN op_type_id <> 18 OR body_value ->> 'id' = 'community' THEN body_value END::TEXT AS body_value,
           op_bytes, custom_json_type_id
    FROM haf_stats_batch_ops;

    SELECT count(*) INTO _n FROM (
        (SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM ci_shared_ops
         EXCEPT ALL
         SELECT * FROM ci_expected_ops)
        UNION ALL
        (SELECT * FROM ci_expected_ops
         EXCEPT ALL
         SELECT op_id, block_num, trx_in_block, op_type_id, op_time, day, body_value::TEXT, op_bytes, custom_json_type_id
         FROM ci_shared_ops)
    ) AS d;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage differs from prepare_batch_ops, bodies pruned, in % rows', _n;
    END IF;
    IF (SELECT count(*) FROM ci_shared_ops WHERE body_value IS NULL) <> 11 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage pruned % bodies, not the 11 non-community custom_json ops''',
            (SELECT count(*) FROM ci_shared_ops WHERE body_value IS NULL);
    END IF;
    SELECT count(*) INTO _n FROM ci_shared_ops AS s
    JOIN hafd.operation_types AS ot ON ot.id = s.op_type_id
    WHERE (s.signers IS NULL) <> (ot.is_virtual OR s.body_value IS NOT NULL);
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: % shared ops have signers though virtual or keeping their body, or none though neither', _n;
    END IF;
    -- Every fixture op but the two unstaged virtual ones.
    IF _rows <> 36 THEN
        RAISE EXCEPTION 'FAIL: the parted shared ops stage holds % rows, not 36', _rows;
    END IF;
    RAISE NOTICE 'the ops stage staged in % parts holds the same % rows as prepare_batch_ops', _parts, _rows;
END;
$parts$;


-- Stages _first.._last's authored_ops and exact_rc parts, the last part first and the first part
-- last, after its slot step, ops parts and the ops stage's index steps (which find a range already
-- staged so and stage nothing); or, _chained, after its slot step only, the index step and the
-- parts k right after ops part k, as a chain of shared_batch_stage_chains(). Fails unless each
-- stage is marked complete only once its last part is in, and the three stages then hold prepare_batch_authored_ops', prepare_batch_exact_rc's
-- and prepare_batch_custom_json_ops' rows for the range, as multisets. Returns each part's sub-range
-- and its staged rows of each stage (of custom_json_ops, those with a share).
CREATE FUNCTION pg_temp.ci_readers_staged(_first INT, _last INT, _chained BOOLEAN DEFAULT FALSE)
RETURNS TABLE (part INT, part_from INT, part_to INT, authored_ops BIGINT, exact_rc BIGINT, custom_json_ops BIGINT)
LANGUAGE plpgsql
AS $fn$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _blocks INT := _last - _first + 1;
    _order INT [];
    _part INT;
    _stage TEXT;
    _slot SMALLINT;
    _n BIGINT;
    _rows BIGINT;
BEGIN
    -- The previous range's session-local tables; the steps stage through views of the same names.
    DROP TABLE IF EXISTS pg_temp.haf_stats_batch_ops, pg_temp.haf_stats_batch_authored_ops,
        pg_temp.haf_stats_batch_exact_rc, pg_temp.haf_stats_batch_custom_json_ops,
        pg_temp.haf_stats_batch_comment_ops, pg_temp.haf_stats_batch_vote_ops,
        pg_temp.ci_shared_authored_ops, pg_temp.ci_shared_exact_rc, pg_temp.ci_shared_custom_json_ops,
        pg_temp.ci_shared_comment_ops, pg_temp.ci_shared_vote_ops;

    PERFORM haf_stats_app.stage_shared_batch('slot', _first, _last);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = _first AND m.last_block = _last;
    SELECT array_agg(k ORDER BY k DESC) INTO _order FROM generate_series(0, _parts - 1) AS k;
    IF _chained THEN
        FOREACH _part IN ARRAY _order LOOP
            IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                       WHERE m.first_block = _first AND m.last_block = _last
                         AND m.stage = ANY(haf_stats_app.shared_batch_group_stages())) THEN
                RAISE EXCEPTION 'FAIL: %-%: a stage was marked complete before chain % was staged', _first, _last, _part;
            END IF;
            PERFORM haf_stats_app.stage_shared_batch('ops_' || _part, _first, _last);
            -- Before the ops parts of the chains after this one: each reads only ops part k, and
            -- the index step does nothing until the last chain's.
            PERFORM haf_stats_app.stage_shared_batch('ops_index_' || _part, _first, _last);
            PERFORM haf_stats_app.stage_shared_batch('authored_ops_' || _part, _first, _last);
            PERFORM haf_stats_app.stage_shared_batch('exact_rc_' || _part, _first, _last);
            IF (SELECT COUNT(*) FROM haf_stats_app.shared_batch_marker AS m
                WHERE m.first_block = _first AND m.last_block = _last
                  AND m.stage IN ('authored_ops_' || _part, 'exact_rc_' || _part)) <> 2 THEN
                RAISE EXCEPTION 'FAIL: %-%: chain % did not mark its authored_ops and exact_rc parts', _first, _last, _part;
            END IF;
        END LOOP;
    ELSE
        FOR _part IN 0 .. _parts - 1 LOOP
            PERFORM haf_stats_app.stage_shared_batch('ops_' || _part, _first, _last);
        END LOOP;
        FOR _part IN 0 .. _parts - 1 LOOP
            PERFORM haf_stats_app.stage_shared_batch('ops_index_' || _part, _first, _last);
        END LOOP;

        FOREACH _stage IN ARRAY ARRAY['authored_ops', 'exact_rc'] LOOP
            FOREACH _part IN ARRAY _order LOOP
                IF EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                           WHERE m.first_block = _first AND m.last_block = _last
                             AND m.stage IN (_stage, CASE WHEN _stage = 'exact_rc' THEN 'custom_json_ops' END,
                                             CASE WHEN _stage = 'authored_ops' THEN 'comment_ops' END,
                                             CASE WHEN _stage = 'authored_ops' THEN 'vote_ops' END)) THEN
                    RAISE EXCEPTION 'FAIL: %-%: the % stage was marked complete before part % was staged', _first, _last, _stage, _part;
                END IF;
                PERFORM haf_stats_app.stage_shared_batch(_stage || '_' || _part, _first, _last);
            END LOOP;
        END LOOP;
    END IF;
    IF NOT haf_stats_app.shared_batch_complete(_first, _last) THEN
        RAISE EXCEPTION 'FAIL: blocks %-% are not staged complete after every part', _first, _last;
    END IF;

    EXECUTE format('CREATE TEMP TABLE ci_shared_authored_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_authored_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_exact_rc AS SELECT * FROM haf_stats_app.%I', 'shared_batch_exact_rc_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_custom_json_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_custom_json_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_comment_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_comment_ops_' || _slot);
    EXECUTE format('CREATE TEMP TABLE ci_shared_vote_ops AS SELECT * FROM haf_stats_app.%I', 'shared_batch_vote_ops_' || _slot);
    PERFORM haf_stats_app.prepare_batch_authored_ops(_first, _last);
    PERFORM haf_stats_app.prepare_batch_custom_json_ops(_first, _last);
    PERFORM haf_stats_app.prepare_batch_content_ops(_first, _last);

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_authored_ops EXCEPT ALL SELECT * FROM haf_stats_batch_authored_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_authored_ops EXCEPT ALL SELECT * FROM ci_shared_authored_ops)
    ) AS d;
    SELECT count(*) INTO _rows FROM ci_shared_authored_ops;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %-%: the parted authored_ops stage (% rows) differs from prepare_batch_authored_ops in % rows', _first, _last, _rows, _n;
    END IF;

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_exact_rc EXCEPT ALL SELECT * FROM haf_stats_batch_exact_rc)
        UNION ALL
        (SELECT * FROM haf_stats_batch_exact_rc EXCEPT ALL SELECT * FROM ci_shared_exact_rc)
    ) AS d;
    SELECT count(*) INTO _rows FROM ci_shared_exact_rc;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %-%: the parted exact_rc stage (% rows) differs from prepare_batch_exact_rc in % rows', _first, _last, _rows, _n;
    END IF;

    SELECT count(*) INTO _n FROM (
        (SELECT * FROM ci_shared_custom_json_ops EXCEPT ALL SELECT * FROM haf_stats_batch_custom_json_ops)
        UNION ALL
        (SELECT * FROM haf_stats_batch_custom_json_ops EXCEPT ALL SELECT * FROM ci_shared_custom_json_ops)
    ) AS d;
    SELECT count(*) INTO _rows FROM ci_shared_custom_json_ops;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %-%: the parted custom_json_ops stage (% rows) differs from prepare_batch_custom_json_ops in % rows', _first, _last, _rows, _n;
    END IF;

    SELECT (SELECT count(*) FROM (
                (SELECT * FROM ci_shared_comment_ops EXCEPT ALL SELECT * FROM haf_stats_batch_comment_ops)
                UNION ALL
                (SELECT * FROM haf_stats_batch_comment_ops EXCEPT ALL SELECT * FROM ci_shared_comment_ops)
            ) AS d)
         + (SELECT count(*) FROM (
                (SELECT * FROM ci_shared_vote_ops EXCEPT ALL SELECT * FROM haf_stats_batch_vote_ops)
                UNION ALL
                (SELECT * FROM haf_stats_batch_vote_ops EXCEPT ALL SELECT * FROM ci_shared_vote_ops)
            ) AS d)
    INTO _n;
    SELECT (SELECT count(*) FROM ci_shared_comment_ops) + (SELECT count(*) FROM ci_shared_vote_ops) INTO _rows;
    IF _n <> 0 THEN
        RAISE EXCEPTION 'FAIL: %-%: the parted comment_ops and vote_ops stages (% rows) differ from prepare_batch_content_ops in % rows', _first, _last, _rows, _n;
    END IF;

    -- Each part's sub-range, as stage_shared_batch splits the range.
    RETURN QUERY
    SELECT k, k_from, k_to,
           (SELECT count(*) FROM ci_shared_authored_ops AS a
            WHERE a.op_id >= hafd.operation_id(k_from, 0) AND a.op_id < hafd.operation_id(k_to + 1, 0)),
           (SELECT count(*) FROM ci_shared_exact_rc AS e
            WHERE e.op_id >= hafd.operation_id(k_from, 0) AND e.op_id < hafd.operation_id(k_to + 1, 0)),
           (SELECT count(*) FROM ci_shared_custom_json_ops AS c
            WHERE c.op_id >= hafd.operation_id(k_from, 0) AND c.op_id < hafd.operation_id(k_to + 1, 0)
              AND c.rc_exact IS NOT NULL)
    FROM generate_series(0, _parts - 1) AS k
    CROSS JOIN LATERAL (VALUES (_first + _blocks * k / _parts, _first + _blocks * (k + 1) / _parts - 1)) AS r (k_from, k_to);
END;
$fn$;

DO $readers$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _p RECORD;
    _exact BIGINT;
BEGIN
    -- UNEVEN: every part's sub-range has rows of each stage, from the transactions at its edges,
    -- and the shares split the multi-op transactions with a recorded cost.
    _exact := 0;
    FOR _p IN SELECT * FROM pg_temp.ci_readers_staged(6630, 6644) LOOP
        IF _p.part_from > _p.part_to OR _p.authored_ops = 0 OR _p.exact_rc = 0 OR _p.custom_json_ops = 0 THEN
            RAISE EXCEPTION 'FAIL: uneven: part % (blocks %-%) staged % authored_ops, % exact_rc and % custom_json_ops rows with a share; none may be empty',
                _p.part, _p.part_from, _p.part_to, _p.authored_ops, _p.exact_rc, _p.custom_json_ops;
        END IF;
        _exact := _exact + _p.exact_rc;
    END LOOP;
    IF _exact <= (SELECT count(*) FROM hafd.transactions WHERE block_num BETWEEN 6630 AND 6644 AND rc_cost IS NOT NULL) THEN
        RAISE EXCEPTION 'FAIL: uneven: the % exact_rc rows of 6630-6644 split no transaction', _exact;
    END IF;
    RAISE NOTICE 'uneven: authored_ops, exact_rc and custom_json_ops staged in % parts of 1, 2, 2, 2, 2, 2, 2 and 2 blocks hold prepare_batch_*''s rows', _parts;

    -- PART A BLOCK: every block has authored ops, and some transaction is split between several
    -- ops.
    _exact := 0;
    FOR _p IN SELECT * FROM pg_temp.ci_readers_staged(6637, 6644) LOOP
        IF _p.part_from <> _p.part_to OR _p.authored_ops = 0 OR _p.exact_rc = 0 THEN
            RAISE EXCEPTION 'FAIL: a part a block: part % (blocks %-%) staged % authored_ops and % exact_rc rows',
                _p.part, _p.part_from, _p.part_to, _p.authored_ops, _p.exact_rc;
        END IF;
        _exact := _exact + _p.exact_rc;
    END LOOP;
    IF _exact <= (SELECT count(*) FROM hafd.transactions WHERE block_num BETWEEN 6637 AND 6644 AND rc_cost IS NOT NULL) THEN
        RAISE EXCEPTION 'FAIL: a part a block: the % exact_rc rows of 6637-6644 split no transaction', _exact;
    END IF;
    RAISE NOTICE 'a part a block: authored_ops, exact_rc and custom_json_ops staged in % parts hold prepare_batch_*''s rows', _parts;

    -- EMPTY PARTS: parts 3 and 7 have a block each, with rows of each stage; the others no block,
    -- so no row.
    FOR _p IN SELECT * FROM pg_temp.ci_readers_staged(6502, 6503) LOOP
        IF (_p.part NOT IN (3, 7)) <> (_p.part_from > _p.part_to)
           OR (_p.part NOT IN (3, 7)) <> (_p.authored_ops + _p.exact_rc + _p.custom_json_ops = 0)
           OR (_p.part IN (3, 7) AND (_p.authored_ops = 0 OR _p.exact_rc = 0 OR _p.custom_json_ops = 0)) THEN
            RAISE EXCEPTION 'FAIL: empty parts: part % (blocks %-%) staged % authored_ops, % exact_rc and % custom_json_ops rows with a share',
                _p.part, _p.part_from, _p.part_to, _p.authored_ops, _p.exact_rc, _p.custom_json_ops;
        END IF;
    END LOOP;
    RAISE NOTICE 'empty parts: authored_ops, exact_rc and custom_json_ops staged in % parts, six of them empty, hold prepare_batch_*''s rows', _parts;

    -- CHAINED: parts of a block each but the last, of 2, part 3 the empty block 6633.
    IF (SELECT sum(authored_ops) = 0 OR sum(exact_rc) = 0 OR sum(custom_json_ops) = 0
        FROM pg_temp.ci_readers_staged(6630, 6638, TRUE)) THEN
        RAISE EXCEPTION 'FAIL: chained: a stage of 6630-6638 is empty';
    END IF;
    RAISE NOTICE 'chained: authored_ops, exact_rc and custom_json_ops staged in % chains, each before the next chain''s ops part, hold prepare_batch_*''s rows', _parts;
END;
$readers$;

-- STALE LAYOUT (#195): blocks 6630-6644 left half-staged by an image loading the parted stages in
-- four parts, then staged by this one. The four-part slot's markers and rows are simulated from a
-- clean staging of the range: its slot marker recording four parts; ops parts 0-3, the whole
-- batch's ops, unindexed; authored_ops' parts 0-1 and exact_rc's part 0, each with its rows of its
-- quarter only. Its ops parts 0-3 cover other blocks than this image's, so no step reuses them: an
-- ops part run before the slot step finds no slot of the range, and the slot step claims the slot
-- again. The range's every stage, staged then, must hold the clean staging's rows, as multisets;
-- reusing the stale ops parts would load the batch's upper half twice.

-- Every step of shared_batch_stage_levels() for _first.._last, in level order.
CREATE FUNCTION pg_temp.ci_stage_levels(_first INT, _last INT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _step TEXT;
BEGIN
    DROP TABLE IF EXISTS pg_temp.haf_stats_batch_ops, pg_temp.haf_stats_batch_authored_ops,
        pg_temp.haf_stats_batch_exact_rc, pg_temp.haf_stats_batch_custom_json_ops,
        pg_temp.haf_stats_batch_comment_ops, pg_temp.haf_stats_batch_vote_ops;
    FOR _step IN
        SELECT s.step
        FROM jsonb_array_elements(haf_stats_app.shared_batch_stage_levels()) WITH ORDINALITY AS l (level, n)
        CROSS JOIN LATERAL jsonb_array_elements_text(l.level) WITH ORDINALITY AS s (step, i)
        ORDER BY l.n, s.i
    LOOP
        PERFORM haf_stats_app.stage_shared_batch(_step, _first, _last);
    END LOOP;
END;
$fn$;

-- A line per stage table of _slot: its rows and their digest.
CREATE FUNCTION pg_temp.ci_slot_rows(_slot SMALLINT)
RETURNS TEXT
LANGUAGE plpgsql
AS $fn$
DECLARE
    _stage TEXT;
    _line TEXT;
    _all TEXT := '';
BEGIN
    FOREACH _stage IN ARRAY haf_stats_app.shared_batch_group_stages() LOOP
        EXECUTE format('SELECT %L || ''|'' || COUNT(*) || ''|'' || md5(COALESCE(string_agg(h, '''' ORDER BY h), '''')) FROM (SELECT md5(t::TEXT) AS h FROM haf_stats_app.%I AS t) AS r',
                       _stage, format('shared_batch_%s_%s', _stage, _slot)) INTO _line;
        _all := _all || _line || E'\n';
    END LOOP;
    RETURN _all;
END;
$fn$;

DO $stale$
DECLARE
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _old INT := 4;
    _slot SMALLINT;
    _clean TEXT;
    _staged TEXT;
BEGIN
    IF _parts = _old THEN
        RAISE EXCEPTION 'FAIL: stale layout: the simulated old part count % is shared_batch_ops_parts()''s', _old;
    END IF;
    DELETE FROM haf_stats_app.shared_batch_marker;
    PERFORM pg_temp.ci_stage_levels(6630, 6644);
    SELECT m.slot INTO _slot FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage = 'slot' AND m.first_block = 6630 AND m.last_block = 6644 AND m.ops_parts = _parts;
    IF _slot IS NULL OR NOT haf_stats_app.shared_batch_complete(6630, 6644) THEN
        RAISE EXCEPTION 'FAIL: stale layout: the clean staging of 6630-6644 is not complete in a slot claimed under % parts', _parts;
    END IF;
    _clean := pg_temp.ci_slot_rows(_slot);

    -- The four-part image's slot: old part k covers 6630 + 15 * k / 4 .. 6630 + 15 * (k + 1) / 4 - 1,
    -- so authored_ops' parts 0-1 blocks 6630-6636 and exact_rc's part 0 blocks 6630-6632.
    DELETE FROM haf_stats_app.shared_batch_marker AS m
    WHERE m.stage <> 'slot'
      AND m.stage <> ALL(ARRAY['ops_0', 'ops_1', 'ops_2', 'ops_3', 'authored_ops_0', 'authored_ops_1', 'exact_rc_0']);
    UPDATE haf_stats_app.shared_batch_marker SET ops_parts = _old WHERE stage = 'slot';
    EXECUTE format('DROP INDEX haf_stats_app.%I', 'shared_batch_ops_' || _slot || '_type_idx');
    EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s', 'shared_batch_authored_ops_' || _slot, hafd.operation_id(6637, 0));
    EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s', 'shared_batch_comment_ops_' || _slot, hafd.operation_id(6637, 0));
    EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s', 'shared_batch_vote_ops_' || _slot, hafd.operation_id(6637, 0));
    EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s', 'shared_batch_exact_rc_' || _slot, hafd.operation_id(6633, 0));
    EXECUTE format('DELETE FROM haf_stats_app.%I WHERE op_id >= %s', 'shared_batch_custom_json_ops_' || _slot, hafd.operation_id(6633, 0));

    BEGIN
        PERFORM haf_stats_app.stage_shared_batch('ops_' || (_parts - 1), 6630, 6644);
        RAISE EXCEPTION 'FAIL: stale layout: ops part % staged into a slot claimed under % parts', _parts - 1, _old;
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> format('haf_stats: blocks 6630..6644 have no shared slot for the ops_%s staging step', _parts - 1) THEN
            RAISE;
        END IF;
    END;

    PERFORM pg_temp.ci_stage_levels(6630, 6644);
    IF NOT EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                   WHERE m.slot = _slot AND m.stage = 'slot' AND m.first_block = 6630 AND m.last_block = 6644
                     AND m.ops_parts = _parts)
       OR NOT haf_stats_app.shared_batch_complete(6630, 6644) THEN
        RAISE EXCEPTION 'FAIL: stale layout: 6630-6644 is not staged complete in its slot claimed again under % parts', _parts;
    END IF;
    _staged := pg_temp.ci_slot_rows(_slot);
    IF _staged <> _clean THEN
        RAISE EXCEPTION 'FAIL: stale layout: staged over a %-part staging, 6630-6644''s stages differ from a clean staging''s:%',
            _old, E'\n' || _staged || 'clean:' || E'\n' || _clean;
    END IF;
    RAISE NOTICE 'stale layout: 6630-6644 staged in % parts over a half-staged %-part slot holds a clean staging''s rows', _parts, _old;
END;
$stale$;

-- HAF's shared operation stage (haf#561, #182, #183). The sections above stage on a HAF without
-- it, as CI's is: no hive.app_attach_staged_operations, so the ops parts copy from hafd.operations.
-- Here, first, that every one of their markers says so ('own'), and that nothing attaches or joins
-- a stage there. Then blocks 6500-6644 (both fixtures above) are staged and every processor group
-- applies them: the slot step, the ops parts, then the index steps and the reader parts, and each group through
-- process_processor_group, as the parallel sync runs them; every group but financial, whose
-- processor this lane does not load (it reads only the ops stage, whose rows are compared here):
--
--   OWN          on this HAF, without a stage;
--   HAF STAGE    with a test-local stub of hive.app_attach_staged_operations (and of
--                hive.operation_stage_op_types and hafd.contexts.operation_stage_consumer) whose
--                view reads a copy of hafd.operations taken beforehand, in HAF's stage's columns
--                and with a type the ops stage leaves out (97), and with every privilege on
--                hafd.operations revoked, so any read of it fails: the ops parts fill the slot from
--                the stub alone. Until haf_stats is a consumer nothing attaches the stage, and
--                join_haf_operation_stage makes it one;
--   STAGE GONE   the stub covering the batch when the slot step runs, and no longer for the ops
--                parts: each copies its sub-range from hafd.operations;
--   PART GONE    the stub covering the batch when the slot step runs, and then only up to block
--                6600: the parts whose sub-range ends by then copy it from the stub, the others
--                their whole sub-range from hafd.operations;
--   PART COVER   the stub covering only part of the batch when the slot step runs: the batch is
--                copied from hafd.operations.
--
-- Each time the stub is attached for exactly the batch by the slot step, then, for a batch it
-- covered then, for exactly each ops part's sub-range, and by nothing else: no reader part and no
-- group reads HAF's stage. What the groups read from the shared staging (every stage's rows) and
-- every haf_stats table the groups write must be OWN's. Each run is undone back to a savepoint.
RESET ROLE;

DO $absent$
BEGIN
    IF haf_stats_app.haf_operation_stage_consumer() IS NOT NULL
       OR haf_stats_app.attach_haf_operation_stage(6630, 6644) IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: without hive.app_attach_staged_operations, HAF''s operation stage was found usable';
    END IF;
    PERFORM haf_stats_app.join_haf_operation_stage(6630, 6644);
    IF NOT EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m WHERE m.stage = 'ops')
       OR EXISTS (SELECT FROM haf_stats_app.shared_batch_marker AS m
                  WHERE (m.stage IN ('slot', 'ops') OR m.stage ~ '^ops_[0-9]+$') <> COALESCE(m.ops_source = 'own', FALSE)
                     OR (m.stage NOT IN ('slot', 'ops') AND m.stage !~ '^ops_[0-9]+$' AND m.ops_source IS NOT NULL)) THEN
        RAISE EXCEPTION 'FAIL: without HAF''s stage, a slot or ops marker is not the slot''s own copy, or another marker has an ops source';
    END IF;
    RAISE NOTICE 'own: without HAF''s stage every batch above was staged as the slot''s own copy';
END;
$absent$;

-- What the groups wrote: one line per haf_stats table, as tests/ci_table_checksums.sql sums it, but
-- for the progress rows, which hold the groups' seconds.
CREATE FUNCTION pg_temp.ci_written()
RETURNS TEXT
LANGUAGE plpgsql
AS $fn$
DECLARE
    _t RECORD;
    _line TEXT;
    _all TEXT := '';
BEGIN
    FOR _t IN
        SELECT n.nspname, c.relname
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        WHERE n.nspname IN ('haf_stats_app', 'haf_stats_backend')
          AND c.relkind IN ('r', 'p')
          AND NOT c.relispartition
          AND c.relname NOT IN ('shared_batch_marker', 'processor_group_progress')
          AND c.relname !~ '^shared_batch_(ops|authored_ops|exact_rc|custom_json_ops|comment_ops|vote_ops)_[01]$'
        ORDER BY n.nspname, c.relname
    LOOP
        EXECUTE format('SELECT %L || ''|'' || COUNT(*) || ''|'' || md5(COALESCE(string_agg(h, '''' ORDER BY h), '''')) FROM (SELECT md5(t::TEXT) AS h FROM %I.%I AS t) AS r',
                       _t.nspname || '.' || _t.relname, _t.nspname, _t.relname) INTO _line;
        _all := _all || _line || E'\n';
    END LOOP;
    RETURN _all;
END;
$fn$;

-- Each attach of the stub, in order: its range, and whether it covered it.
CREATE TABLE hafd.ci_stage_attaches (n INT, first_block INT, last_block INT, covered BOOLEAN);
GRANT SELECT, INSERT, DELETE ON hafd.ci_stage_attaches TO haf_stats_owner;

-- Stages _first.._last as the parallel sync does, the slot step, the ops parts, then the ops
-- stage's index steps and the reader parts, each step on its own; with ci.haf_stage_last set to _gone_last once the slot step ran,
-- when given. Then every group applies the range (process_processor_group), but financial when its
-- processor is not loaded. Returns the batch's ops source; the stages the groups attach
-- (attach_shared_batch_stage), then a line per stage with its rows' digest; the rows in the
-- batch's slot's ops table; and the stub's attaches meanwhile, as 'first-last:covered,...'.
CREATE FUNCTION pg_temp.ci_sync(_first INT, _last INT, _gone_last INT DEFAULT NULL)
RETURNS TABLE (ops_source TEXT, staged TEXT, copied BIGINT, attaches TEXT)
LANGUAGE plpgsql
AS $fn$
DECLARE
    _step TEXT;
    _shared TEXT [];
    _group TEXT;
    _stage TEXT;
    _line TEXT;
BEGIN
    DROP TABLE IF EXISTS pg_temp.haf_stats_batch_ops, pg_temp.haf_stats_batch_authored_ops,
        pg_temp.haf_stats_batch_exact_rc, pg_temp.haf_stats_batch_custom_json_ops,
        pg_temp.haf_stats_batch_comment_ops, pg_temp.haf_stats_batch_vote_ops;
    DELETE FROM haf_stats_app.shared_batch_marker;
    DELETE FROM haf_stats_app.processor_group_progress;
    DELETE FROM hafd.ci_stage_attaches;
    -- The fixtures' counts are past the range; process_content_stats refuses to count it again.
    UPDATE haf_stats_app.app_status SET last_processed_block = _first - 1;

    PERFORM haf_stats_app.stage_shared_batch('slot', _first, _last);
    IF _gone_last IS NOT NULL THEN
        PERFORM set_config('ci.haf_stage_last', _gone_last::TEXT, FALSE);
    END IF;
    -- The steps of every level after the slot's, in level order.
    FOR _step IN
        SELECT s.step
        FROM jsonb_array_elements(haf_stats_app.shared_batch_stage_levels()) WITH ORDINALITY AS l (level, n)
        CROSS JOIN LATERAL jsonb_array_elements_text(l.level) WITH ORDINALITY AS s (step, i)
        WHERE l.n > 1
        ORDER BY l.n, s.i
    LOOP
        PERFORM haf_stats_app.stage_shared_batch(_step, _first, _last);
    END LOOP;
    ops_source := haf_stats_app.shared_batch_ops_source(_first, _last);
    EXECUTE format('SELECT count(*) FROM haf_stats_app.%I',
                   'shared_batch_ops_' || haf_stats_app.shared_batch_slot(_first, _last)) INTO copied;

    _shared := haf_stats_app.attach_shared_batch_stage(_first, _last, haf_stats_app.shared_batch_group_stages());
    staged := array_to_string(_shared, ',') || E'\n';
    FOREACH _stage IN ARRAY _shared LOOP
        EXECUTE format('SELECT %L || ''|'' || COUNT(*) || ''|'' || md5(COALESCE(string_agg(h, '''' ORDER BY h), '''')) FROM (SELECT md5(t::TEXT) AS h FROM pg_temp.%I AS t) AS r',
                       _stage, 'haf_stats_batch_' || _stage) INTO _line;
        staged := staged || _line || E'\n';
    END LOOP;
    PERFORM haf_stats_app.detach_shared_batch_stage(_shared);

    FOREACH _group IN ARRAY haf_stats_app.processor_groups() LOOP
        CONTINUE WHEN _group = 'financial' AND to_regproc('haf_stats_app.process_financial') IS NULL;
        PERFORM haf_stats_app.process_processor_group(_group, _first, _last);
    END LOOP;
    attaches := (SELECT COALESCE(string_agg(a.first_block || '-' || a.last_block || ':' || a.covered, ',' ORDER BY a.n), '')
                 FROM hafd.ci_stage_attaches AS a);
    RETURN NEXT;
END;
$fn$;

SAVEPOINT ci_haf_stage;
SET ROLE haf_stats_owner;
SELECT s.ops_source AS own_source, s.staged AS own_staged, s.copied AS own_copied, s.attaches AS own_attaches,
       pg_temp.ci_written() AS own_written
FROM pg_temp.ci_sync(6500, 6644) AS s \gset
RESET ROLE;
ROLLBACK TO SAVEPOINT ci_haf_stage;

-- HAF's stage, stubbed: a copy of hafd.operations in the stage's columns, of every type, so also
-- of the one the ops stage leaves out, and an attach that covers blocks up to ci.haf_stage_last.
CREATE TABLE hafd.ci_operation_stage AS
SELECT o.id, b.num AS block_num, o.trx_in_block, 0 AS op_pos, o.op_type_id, o.custom_json_type_id, o.body_value, b.created_at
FROM hafd.operations AS o
JOIN hafd.blocks AS b ON b.num = hafd.operation_id_to_block_num(o.id);
GRANT SELECT ON hafd.ci_operation_stage TO haf_stats_owner;

ALTER TABLE hafd.contexts ADD COLUMN operation_stage_consumer BOOLEAN NOT NULL DEFAULT FALSE;
GRANT SELECT, UPDATE ON hafd.contexts TO haf_stats_owner;
-- As HAF lets a context's owner update it; this lane's policies let applications only read it.
CREATE POLICY ci_owner_update ON hafd.contexts FOR UPDATE TO haf_stats_owner USING (owner = current_user);

-- Every type: this lane's, and the ids HAF has but this lane's hafd.operation_types lacks.
CREATE FUNCTION hive.operation_stage_op_types()
RETURNS SMALLINT []
LANGUAGE sql
STABLE
AS $$
    SELECT array_agg(t.id ORDER BY t.id)::SMALLINT []
    FROM (SELECT ot.id FROM hafd.operation_types AS ot UNION SELECT generate_series(0, 92)) AS t (id);
$$;

CREATE FUNCTION hive.app_attach_staged_operations(_context TEXT, _first_block INT, _last_block INT)
RETURNS REGCLASS
LANGUAGE plpgsql
VOLATILE
AS $$
BEGIN
    UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name = _context AND NOT operation_stage_consumer;
    INSERT INTO hafd.ci_stage_attaches
    SELECT COUNT(*) + 1, _first_block, _last_block, _last_block <= current_setting('ci.haf_stage_last')::INT
    FROM hafd.ci_stage_attaches;
    IF _last_block > current_setting('ci.haf_stage_last')::INT THEN
        RETURN NULL;
    END IF;
    EXECUTE format('CREATE OR REPLACE TEMPORARY VIEW %I AS SELECT id, block_num, trx_in_block, op_pos, op_type_id, custom_json_type_id, body_value, created_at FROM hafd.ci_operation_stage WHERE block_num BETWEEN %s AND %s',
                   'staged_operations_' || _context, _first_block, _last_block);
    RETURN format('pg_temp.%I', 'staged_operations_' || _context)::REGCLASS;
END;
$$;

SAVEPOINT ci_haf_stage;
SET ROLE haf_stats_owner;
SELECT set_config('ci.haf_stage_last', '2147483647', FALSE);
DO $consumer$
BEGIN
    IF haf_stats_app.haf_operation_stage_consumer() IS DISTINCT FROM FALSE
       OR haf_stats_app.attach_haf_operation_stage(6500, 6644) IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL: HAF''s stage was attached before haf_stats was a consumer of it';
    END IF;
    PERFORM haf_stats_app.join_haf_operation_stage(6500, 6644);
    IF haf_stats_app.haf_operation_stage_consumer() IS DISTINCT FROM TRUE
       OR haf_stats_app.attach_haf_operation_stage(6500, 6644) IS NULL THEN
        RAISE EXCEPTION 'FAIL: join_haf_operation_stage did not make haf_stats a consumer of HAF''s stage';
    END IF;
END;
$consumer$;
RESET ROLE;

-- Every grant on the stub's hafd.operations, so the staging cannot read it.
DO $revoke$
DECLARE
    _grantee TEXT;
BEGIN
    FOR _grantee IN
        SELECT DISTINCT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(a.grantee::REGROLE::TEXT) END
        FROM pg_class AS c
        CROSS JOIN aclexplode(c.relacl) AS a
        WHERE c.oid = 'hafd.operations'::REGCLASS AND a.grantee <> c.relowner
    LOOP
        EXECUTE format('REVOKE ALL ON hafd.operations FROM %s', _grantee);
    END LOOP;
    IF has_table_privilege('haf_stats_owner', 'hafd.operations', 'SELECT') THEN
        RAISE EXCEPTION 'FAIL: haf_stats_owner can still read hafd.operations';
    END IF;
END;
$revoke$;

SET ROLE haf_stats_owner;
SELECT s.ops_source AS stage_source, s.staged AS stage_staged, s.copied AS stage_copied, s.attaches AS stage_attaches,
       pg_temp.ci_written() AS stage_written
FROM pg_temp.ci_sync(6500, 6644) AS s \gset
RESET ROLE;
ROLLBACK TO SAVEPOINT ci_haf_stage;

SET ROLE haf_stats_owner;
SELECT set_config('ci.haf_stage_last', '2147483647', FALSE);
UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name = 'haf_stats';
SELECT s.ops_source AS gone_source, s.staged AS gone_staged, s.copied AS gone_copied, s.attaches AS gone_attaches,
       pg_temp.ci_written() AS gone_written
FROM pg_temp.ci_sync(6500, 6644, 0) AS s \gset
RESET ROLE;
ROLLBACK TO SAVEPOINT ci_haf_stage;

SET ROLE haf_stats_owner;
SELECT set_config('ci.haf_stage_last', '2147483647', FALSE);
UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name = 'haf_stats';
SELECT s.ops_source AS split_source, s.staged AS split_staged, s.copied AS split_copied, s.attaches AS split_attaches,
       pg_temp.ci_written() AS split_written
FROM pg_temp.ci_sync(6500, 6644, 6600) AS s \gset
RESET ROLE;
ROLLBACK TO SAVEPOINT ci_haf_stage;

SET ROLE haf_stats_owner;
SELECT set_config('ci.haf_stage_last', '6600', FALSE);
UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name = 'haf_stats';
SELECT s.ops_source AS part_source, s.staged AS part_staged, s.copied AS part_copied, s.attaches AS part_attaches,
       pg_temp.ci_written() AS part_written
FROM pg_temp.ci_sync(6500, 6644) AS s \gset
RESET ROLE;
ROLLBACK TO SAVEPOINT ci_haf_stage;

-- Each run's stub coverage: NULL without a stub, else the last block it covers at the slot step and
-- at the ops parts.
CREATE TEMP TABLE ci_runs (name TEXT, source TEXT, expected_source TEXT, staged TEXT, written TEXT, copied BIGINT,
                           attaches TEXT, slot_last INT, parts_last INT);
INSERT INTO ci_runs VALUES
('own', :'own_source', 'own', :'own_staged', :'own_written', :own_copied, :'own_attaches', NULL, NULL),
('haf stage', :'stage_source', 'haf_stage', :'stage_staged', :'stage_written', :stage_copied, :'stage_attaches', 2147483647, 2147483647),
('stage gone', :'gone_source', 'haf_stage', :'gone_staged', :'gone_written', :gone_copied, :'gone_attaches', 2147483647, 0),
('part gone', :'split_source', 'haf_stage', :'split_staged', :'split_written', :split_copied, :'split_attaches', 2147483647, 6600),
('part cover', :'part_source', 'own', :'part_staged', :'part_written', :part_copied, :'part_attaches', 6600, 6600);

DO $compare$
DECLARE
    _own ci_runs;
    _run ci_runs;
    _parts INT := haf_stats_app.shared_batch_ops_parts();
    _attaches TEXT;
BEGIN
    SELECT * INTO _own FROM ci_runs WHERE name = 'own';
    IF split_part(_own.staged, E'\n', 1) <> 'authored_ops,comment_ops,custom_json_ops,exact_rc,ops,vote_ops'
       OR _own.staged !~ 'ops\|[1-9]' OR _own.written !~ 'network_op_daily\|[1-9]' THEN
        RAISE EXCEPTION 'FAIL: own: the groups attached no shared stage, or read or wrote nothing:%', E'\n' || _own.staged || _own.written;
    END IF;
    FOR _run IN SELECT * FROM ci_runs ORDER BY name LOOP
        IF _run.source IS DISTINCT FROM _run.expected_source THEN
            RAISE EXCEPTION 'FAIL: %: the batch''s ops source is %, not %', _run.name, _run.source, _run.expected_source;
        END IF;
        IF _run.copied <> _own.copied THEN
            RAISE EXCEPTION 'FAIL: %: % ops rows were copied into the slot, not own''s %', _run.name, _run.copied, _own.copied;
        END IF;
        -- The slot step's attach of the batch, then, once it covered the batch, each ops part's of
        -- its sub-range, as stage_shared_batch splits it: 145 blocks into parts of 18-19.
        _attaches := CASE WHEN _run.slot_last IS NOT NULL THEN '6500-6644:' || (6644 <= _run.slot_last) END;
        IF 6644 <= _run.slot_last THEN
            SELECT _attaches || string_agg(',' || f || '-' || t || ':' || (t <= _run.parts_last), '' ORDER BY k)
            INTO _attaches
            FROM generate_series(0, _parts - 1) AS k
            CROSS JOIN LATERAL (SELECT 6500 + 145 * k / _parts AS f, 6500 + 145 * (k + 1) / _parts - 1 AS t) AS r;
        END IF;
        IF _run.attaches IS DISTINCT FROM COALESCE(_attaches, '') THEN
            RAISE EXCEPTION 'FAIL: %: HAF''s stage was attached as %, not as %', _run.name, _run.attaches, COALESCE(_attaches, '');
        END IF;
        IF _run.name = 'part gone' AND (_run.attaches !~ ':true,[^,]*:false' OR _run.attaches !~ '^6500-6644:true,[^,]*:true') THEN
            RAISE EXCEPTION 'FAIL: part gone: the stub did not cover some ops parts and not others: %', _run.attaches;
        END IF;
        IF _run.staged <> _own.staged THEN
            RAISE EXCEPTION 'FAIL: %: the groups read other staged rows than own''s:%', _run.name, E'\n' || _run.staged || 'own:' || E'\n' || _own.staged;
        END IF;
        IF _run.written <> _own.written THEN
            RAISE EXCEPTION 'FAIL: %: the groups wrote other rows than own''s:%', _run.name, E'\n' || _run.written || 'own:' || E'\n' || _own.written;
        END IF;
        RAISE NOTICE '%: blocks 6500-6644 copied from % (attaches: %), the staged rows and the groups'' tables equal own''s', _run.name, _run.source, _run.attaches;
    END LOOP;
END;
$compare$;

ROLLBACK;

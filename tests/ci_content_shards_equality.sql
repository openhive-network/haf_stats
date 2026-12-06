-- The votes and content processor groups' shards (votes_shards(), content_shards(),
-- db/process_block_range.sql) and their rollups write what the unsharded processors write, over
-- the community fixtures' blocks (tests/community_fixture.sql, tests/mainnet_community_fixture.sql)
-- with votes added: the only blocks with communities, where a reply inherits its community from a
-- parent of another author, often created in the same batch. The CI sync's blocks (1..3M) hold no
-- community at all.
--
-- Every haf_stats_backend table is emptied, the fixtures' batches are applied by the unsharded
-- processors (process_content_stats, process_content_cohorts with no shard, as a direct call
-- makes them), and the tables' checksums kept; then emptied again and the same batches applied by
-- process_community_registry, as the community_registry group applies it, and the four shards of
-- each group, in an order unlike call order (content's before votes', and neither in shard
-- order), and the rollups after, as the single-session path runs them. Every table must come out
-- the same, and no shard contribution may be left. The shards' contributions before the rollups
-- must come from more than one shard, or the comparison proves nothing.
--
-- Twice more, emptied before each (#196): the four shards reading the batch's shared staging, as
-- the parallel sync's groups do -- the slot, ops and authored_ops steps of stage_shared_batch,
-- which load the decoded comment_ops and vote_ops stages, attached around each group
-- (attach_shared_batch_stage) -- rather than their session's own copy (prepare_batch_content_ops),
-- and the votes shards before the content shards, so that a vote on a post the batch creates counts
-- by the post's root comment op, not its post_engagement row;
-- and their own copies again under three content shards and two votes shards, content_shards() and
-- votes_shards() redefined. Each must write what the unsharded processors write.
--
-- One transaction, rolled back.
\set ON_ERROR_STOP on

BEGIN;

UPDATE haf_stats_app.app_status SET last_processed_block = 0;

-- The chain's vote_operation id; the stub gives its name to id 1, the chain's comment_operation.
UPDATE hafd.operation_types SET name = 'hive::protocol::comment_operation' WHERE id = 1;
INSERT INTO hafd.operation_types (id, name, is_virtual) VALUES
(0, 'hive::protocol::vote_operation', FALSE)
ON CONFLICT (id) DO NOTHING;

-- Votes on posts and replies created in the same batch or an earlier one, a post deleted and
-- created again, upvotes, a downvote, unvotes, self-votes, and a vote that names no voter.
INSERT INTO hafd.operations (id, op_type_id, body_value) VALUES
(hafd.operation_id(37500011, 5), 0, '{"voter": "bob", "author": "alice", "permlink": "p1", "weight": 10000}'),
(hafd.operation_id(37500012, 5), 0, '{"voter": "carol", "author": "alice", "permlink": "p1", "weight": 10000}'),
(hafd.operation_id(37500013, 5), 0, '{"voter": "alice", "author": "alice", "permlink": "p1", "weight": 10000}'),
(hafd.operation_id(37500016, 5), 0, '{"voter": "alice", "author": "bob", "permlink": "p2", "weight": 10000}'),
(hafd.operation_id(37500017, 5), 0, '{"voter": "dave", "author": "alice", "permlink": "p4", "weight": -5000}'),
(hafd.operation_id(37500019, 5), 0, '{"voter": "erin", "author": "alice", "permlink": "p4", "weight": 10000}'),
(hafd.operation_id(37500020, 5), 0, '{"voter": "bob", "author": "alice", "permlink": "c3", "weight": 10000}'),
(hafd.operation_id(37500021, 5), 0, '{"voter": "dave", "author": "alice", "permlink": "p1", "weight": 10000}'),
(hafd.operation_id(37500022, 5), 0, '{"voter": "carol", "author": "alice", "permlink": "p1", "weight": 5000}'),
(hafd.operation_id(37500023, 5), 0, '{"voter": "dave", "author": "alice", "permlink": "p1", "weight": 0}'),
(hafd.operation_id(37500026, 5), 0, '{"voter": "frank", "author": "erin", "permlink": "p5", "weight": 10000}'),
(hafd.operation_id(37500036, 5), 0, '{"voter": "erin", "author": "grace", "permlink": "g1", "weight": 10000}'),
(hafd.operation_id(37500037, 5), 0, '{"voter": "heidi", "author": "heidi", "permlink": "h1", "weight": 10000}'),
(hafd.operation_id(37500039, 5), 0, '{"voter": "mallory", "author": "grace", "permlink": "g1", "weight": 0}'),
(hafd.operation_id(37500040, 5), 0, '{"author": "grace", "permlink": "g1", "weight": 10000}'),
(hafd.operation_id(37502402, 900), 0, '{"voter": "gtg", "author": "blocktrades", "permlink": "ticn6q", "weight": 10000}'),
(hafd.operation_id(37502403, 900), 0, '{"voter": "arcange", "author": "blocktrades", "permlink": "ticn6q", "weight": 10000}'),
(hafd.operation_id(37502404, 900), 0, '{"voter": "blocktrades", "author": "igormuba", "permlink": "re-blocktrades-2026611t151016676z", "weight": 10000}'),
(hafd.operation_id(37502405, 900), 0, '{"voter": "hivebuzz", "author": "arcange", "permlink": "re-1783807068156", "weight": 2000}'),
(hafd.operation_id(37502406, 900), 0, '{"voter": "grindle", "author": "the100", "permlink": "re-blocktrades-tgi89u", "weight": -10000}');

-- Every fixture block is irreversible, for the shared staging; the stub lane has no HAF context.
CREATE OR REPLACE FUNCTION hive.app_get_irreversible_block()
RETURNS INT
LANGUAGE sql
STABLE
AS $$
    SELECT 2147483647;
$$;

CREATE TEMP TABLE ci_batches (first_block INT NOT NULL, last_block INT NOT NULL) ON COMMIT DROP;
INSERT INTO ci_batches VALUES (37500001, 37500019), (37500020, 37500045), (37502401, 37502528);

CREATE TEMP TABLE ci_checksums (run TEXT NOT NULL, tbl TEXT NOT NULL, rows BIGINT NOT NULL, checksum TEXT NOT NULL) ON COMMIT DROP;

CREATE FUNCTION pg_temp.ci_backend_tables()
RETURNS SETOF REGCLASS
LANGUAGE sql
AS $fn$
    SELECT c.oid::REGCLASS
    FROM pg_class AS c
    WHERE c.relnamespace = 'haf_stats_backend'::REGNAMESPACE AND c.relkind IN ('r', 'p') AND NOT c.relispartition
    ORDER BY c.oid::REGCLASS::TEXT;
$fn$;

CREATE FUNCTION pg_temp.ci_contributions()
RETURNS SETOF REGCLASS
LANGUAGE sql
AS $fn$
    SELECT t::REGCLASS FROM unnest(ARRAY[
        'haf_stats_app.vote_shard_days', 'haf_stats_app.vote_shard_touched_days',
        'haf_stats_app.content_shard_days', 'haf_stats_app.content_shard_replies',
        'haf_stats_app.content_shard_creations', 'haf_stats_app.content_shard_removed']) AS t;
$fn$;

CREATE FUNCTION pg_temp.ci_empty()
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
BEGIN
    EXECUTE (SELECT 'TRUNCATE ' || string_agg(t::TEXT, ', ') FROM pg_temp.ci_backend_tables() AS t);
END;
$fn$;

CREATE FUNCTION pg_temp.ci_keep(_run TEXT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _t REGCLASS;
BEGIN
    FOR _t IN SELECT * FROM pg_temp.ci_backend_tables() UNION ALL SELECT * FROM pg_temp.ci_contributions() LOOP
        EXECUTE format(
            'INSERT INTO ci_checksums SELECT %L, %L, COUNT(*), md5(COALESCE(string_agg(h, '''' ORDER BY h), ''''))
             FROM (SELECT md5(t::TEXT) AS h FROM %s AS t) AS r', _run, _t::TEXT, _t);
    END LOOP;
END;
$fn$;

-- The batch _first.._last applied by the community_registry group, the content shards _content in
-- that order, and the votes shards _votes, after them or, _votes_first, before them; not yet their
-- rollups: each group as a worker
-- connection runs it, with the batch's shared stages attached when _shared, which stages them first
-- (but exact_rc's parts: no group here reads them), and on its session's own copy otherwise.
-- Returns the stages the groups attached.
CREATE FUNCTION pg_temp.ci_apply_shards(_first INT, _last INT, _content INT [], _votes INT [], _shared BOOLEAN,
                                        _votes_first BOOLEAN DEFAULT FALSE)
RETURNS TEXT []
LANGUAGE plpgsql
AS $fn$
DECLARE
    _step TEXT;
    _stages TEXT [] := '{}';
    _attached TEXT [] := '{}';
    _shard INT;
BEGIN
    IF _shared THEN
        -- The previous runs' session-local stages; the steps and the groups read views of the same names.
        DROP TABLE IF EXISTS pg_temp.haf_stats_batch_ops, pg_temp.haf_stats_batch_authored_ops,
            pg_temp.haf_stats_batch_comment_ops, pg_temp.haf_stats_batch_vote_ops;
        FOR _step IN
            SELECT s.step
            FROM jsonb_array_elements(haf_stats_app.shared_batch_stage_levels()) WITH ORDINALITY AS l (level, n)
            CROSS JOIN LATERAL jsonb_array_elements_text(l.level) WITH ORDINALITY AS s (step, i)
            WHERE s.step !~ '^exact_rc_'
            ORDER BY l.n, s.i
        LOOP
            PERFORM haf_stats_app.stage_shared_batch(_step, _first, _last);
        END LOOP;
        _stages := haf_stats_app.shared_batch_group_stages();
    END IF;

    _attached := haf_stats_app.attach_shared_batch_stage(_first, _last, _stages);
    PERFORM haf_stats_app.process_community_registry(_first, _last);
    PERFORM haf_stats_app.detach_shared_batch_stage(_attached);
    FOREACH _shard IN ARRAY CASE WHEN _votes_first THEN _votes ELSE '{}' END LOOP
        _attached := haf_stats_app.attach_shared_batch_stage(_first, _last, _stages);
        PERFORM haf_stats_app.process_content_votes(_first, _last, NULL, _shard);
        PERFORM haf_stats_app.detach_shared_batch_stage(_attached);
    END LOOP;
    FOREACH _shard IN ARRAY _content LOOP
        _attached := haf_stats_app.attach_shared_batch_stage(_first, _last, _stages);
        PERFORM haf_stats_app.process_content_stats(_first, _last, FALSE, _shard);
        PERFORM haf_stats_app.process_content_cohorts(_first, _last, _shard);
        PERFORM haf_stats_app.detach_shared_batch_stage(_attached);
    END LOOP;
    FOREACH _shard IN ARRAY CASE WHEN _votes_first THEN '{}' ELSE _votes END LOOP
        _attached := haf_stats_app.attach_shared_batch_stage(_first, _last, _stages);
        PERFORM haf_stats_app.process_content_votes(_first, _last, NULL, _shard);
        PERFORM haf_stats_app.detach_shared_batch_stage(_attached);
    END LOOP;
    RETURN _attached;
END;
$fn$;

CREATE FUNCTION pg_temp.ci_rollups(_first INT, _last INT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
BEGIN
    PERFORM haf_stats_app.process_content_votes_rollup(_first, _last);
    PERFORM haf_stats_app.process_content_rollup(_first, _last);
    PERFORM haf_stats_app.process_content_cohorts_rollup(_first, _last);
END;
$fn$;

-- Raises unless every table _run kept is the same as the unsharded run's, and no contribution is left.
CREATE FUNCTION pg_temp.ci_compare(_run TEXT)
RETURNS VOID
LANGUAGE plpgsql
AS $fn$
DECLARE
    _differ TEXT;
    _left TEXT;
BEGIN
    SELECT string_agg(format('%s (%s rows unsharded, %s %s)', u.tbl, u.rows, s.rows, _run), ', ' ORDER BY u.tbl)
    INTO _differ
    FROM ci_checksums AS u
    JOIN ci_checksums AS s ON s.tbl = u.tbl AND s.run = _run
    WHERE u.run = 'unsharded' AND (u.rows, u.checksum) IS DISTINCT FROM (s.rows, s.checksum);
    IF _differ IS NOT NULL THEN
        RAISE EXCEPTION 'content shards: %: the shards and rollups wrote other rows than the unsharded processors: %', _run, _differ;
    END IF;
    SELECT string_agg(format('%s (%s rows)', c.tbl, c.rows), ', ' ORDER BY c.tbl) INTO _left
    FROM ci_checksums AS c
    WHERE c.run = _run AND c.rows > 0 AND c.tbl::REGCLASS IN (SELECT * FROM pg_temp.ci_contributions());
    IF _left IS NOT NULL THEN
        RAISE EXCEPTION 'content shards: %: contributions left after the rollups: %', _run, _left;
    END IF;
END;
$fn$;

DO $$
DECLARE
    _b RECORD;
    _contributors INT;
    _attached TEXT [];
BEGIN
    PERFORM pg_temp.ci_empty();
    FOR _b IN SELECT * FROM ci_batches ORDER BY first_block LOOP
        PERFORM haf_stats_app.process_community_registry(_b.first_block, _b.last_block);
        PERFORM haf_stats_app.process_content_stats(_b.first_block, _b.last_block);
        PERFORM haf_stats_app.process_content_cohorts(_b.first_block, _b.last_block);
    END LOOP;
    PERFORM pg_temp.ci_keep('unsharded');

    PERFORM pg_temp.ci_empty();
    FOR _b IN SELECT * FROM ci_batches ORDER BY first_block LOOP
        PERFORM pg_temp.ci_apply_shards(_b.first_block, _b.last_block, ARRAY[3, 1, 0, 2], ARRAY[2, 0, 3, 1], FALSE);
        IF _b.first_block = 37500001 THEN
            SELECT COUNT(DISTINCT s) INTO _contributors FROM (
                SELECT shard FROM haf_stats_app.content_shard_days
                UNION ALL SELECT shard FROM haf_stats_app.content_shard_replies
            ) AS c (s);
            IF _contributors < 2 THEN
                RAISE EXCEPTION 'content shards: % content shard(s) contributed to the first batch, which tells the shards apart from one group no better than one does', _contributors;
            END IF;
            SELECT COUNT(DISTINCT shard) INTO _contributors FROM haf_stats_app.vote_shard_days;
            IF _contributors < 2 THEN
                RAISE EXCEPTION 'content shards: % votes shard(s) contributed to the first batch', _contributors;
            END IF;
        END IF;
        PERFORM pg_temp.ci_rollups(_b.first_block, _b.last_block);
    END LOOP;
    PERFORM pg_temp.ci_keep('sharded');
    PERFORM pg_temp.ci_compare('sharded');

    PERFORM pg_temp.ci_empty();
    FOR _b IN SELECT * FROM ci_batches ORDER BY first_block LOOP
        _attached := pg_temp.ci_apply_shards(_b.first_block, _b.last_block, ARRAY[1, 3, 2, 0], ARRAY[0, 3, 1, 2], TRUE, TRUE);
        IF NOT _attached @> ARRAY['ops', 'comment_ops', 'vote_ops'] THEN
            RAISE EXCEPTION 'content shards: shared: the groups of blocks %-% attached the shared stages %, not the ops, comment_ops and vote_ops',
                _b.first_block, _b.last_block, _attached;
        END IF;
        PERFORM pg_temp.ci_rollups(_b.first_block, _b.last_block);
    END LOOP;
    PERFORM pg_temp.ci_keep('shared');
    PERFORM pg_temp.ci_compare('shared');

    CREATE OR REPLACE FUNCTION haf_stats_app.content_shards() RETURNS TEXT [] LANGUAGE sql IMMUTABLE
    AS $f$ SELECT ARRAY['content_0', 'content_1', 'content_2']::TEXT [] $f$;
    CREATE OR REPLACE FUNCTION haf_stats_app.votes_shards() RETURNS TEXT [] LANGUAGE sql IMMUTABLE
    AS $f$ SELECT ARRAY['votes_0', 'votes_1']::TEXT [] $f$;
    PERFORM pg_temp.ci_empty();
    FOR _b IN SELECT * FROM ci_batches ORDER BY first_block LOOP
        PERFORM pg_temp.ci_apply_shards(_b.first_block, _b.last_block, ARRAY[2, 0, 1], ARRAY[1, 0], FALSE);
        PERFORM pg_temp.ci_rollups(_b.first_block, _b.last_block);
    END LOOP;
    PERFORM pg_temp.ci_keep('three and two');
    PERFORM pg_temp.ci_compare('three and two');

    RAISE NOTICE 'content shards: % tables identical after the fixtures'' batches by four votes and four content shards and their rollups, on their own stages and on the shared ones, and by three content and two votes shards, as by the unsharded processors (% rows in comment_registry, % in account_community_daily, % in post_engagement_votes)',
        (SELECT COUNT(*) FROM ci_checksums WHERE run = 'sharded'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.comment_registry'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.account_community_daily'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.post_engagement_votes');
END
$$;

ROLLBACK;

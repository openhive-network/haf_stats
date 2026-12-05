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
-- the four shards of each group, in an order unlike call order (content's before votes', and
-- neither in shard order), and the rollups after, as the single-session path runs them. Every
-- table must come out the same, and no shard contribution may be left. The shards' contributions
-- before the rollups must come from more than one shard, or the comparison proves nothing.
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

DO $$
DECLARE
    _b RECORD;
    _shard INT;
    _contributors INT;
    _differ TEXT;
    _left TEXT;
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
        -- The content group's first shard applies it.
        PERFORM haf_stats_app.process_community_registry(_b.first_block, _b.last_block);
        FOREACH _shard IN ARRAY ARRAY[3, 1, 0, 2] LOOP
            PERFORM haf_stats_app.process_content_stats(_b.first_block, _b.last_block, FALSE, _shard);
            PERFORM haf_stats_app.process_content_cohorts(_b.first_block, _b.last_block, _shard);
        END LOOP;
        FOREACH _shard IN ARRAY ARRAY[2, 0, 3, 1] LOOP
            PERFORM haf_stats_app.process_content_votes(_b.first_block, _b.last_block, NULL, _shard);
        END LOOP;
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
        PERFORM haf_stats_app.process_content_votes_rollup(_b.first_block, _b.last_block);
        PERFORM haf_stats_app.process_content_rollup(_b.first_block, _b.last_block);
        PERFORM haf_stats_app.process_content_cohorts_rollup(_b.first_block, _b.last_block);
    END LOOP;
    PERFORM pg_temp.ci_keep('sharded');

    SELECT string_agg(format('%s (%s rows unsharded, %s sharded)', u.tbl, u.rows, s.rows), ', ' ORDER BY u.tbl)
    INTO _differ
    FROM ci_checksums AS u
    JOIN ci_checksums AS s ON s.tbl = u.tbl AND s.run = 'sharded'
    WHERE u.run = 'unsharded' AND (u.rows, u.checksum) IS DISTINCT FROM (s.rows, s.checksum);
    IF _differ IS NOT NULL THEN
        RAISE EXCEPTION 'content shards: the shards and rollups wrote other rows than the unsharded processors: %', _differ;
    END IF;
    SELECT string_agg(format('%s (%s rows)', c.tbl, c.rows), ', ' ORDER BY c.tbl) INTO _left
    FROM ci_checksums AS c
    WHERE c.run = 'sharded' AND c.rows > 0 AND c.tbl::REGCLASS IN (SELECT * FROM pg_temp.ci_contributions());
    IF _left IS NOT NULL THEN
        RAISE EXCEPTION 'content shards: contributions left after the rollups: %', _left;
    END IF;
    RAISE NOTICE 'content shards: % tables identical after the fixtures'' batches by four votes and four content shards and their rollups, as by the unsharded processors (% rows in comment_registry, % in account_community_daily, % in post_engagement_votes)',
        (SELECT COUNT(*) FROM ci_checksums WHERE run = 'sharded'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.comment_registry'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.account_community_daily'),
        (SELECT rows FROM ci_checksums WHERE run = 'sharded' AND tbl = 'haf_stats_backend.post_engagement_votes');
END
$$;

ROLLBACK;

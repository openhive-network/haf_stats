SET ROLE haf_stats_owner;

-- Feature: content & engagement stats. Two processors, four consumers that share
-- the same comment-op and vote-op scans (so the two highest-volume op streams are
-- read once per batch, not once per feature): process_content_stats reads the comment
-- ops, process_content_votes the vote ops, and no table is written by both (see
-- "Processor" below):
--   * get_account_content_stats    — per-account posts/comments/votes/replies
--                                    (tables account_content_daily + account_vote_daily)
--   * get_network_content_volume   — network-wide created posts/comments + authors
--                                    (tables network_content_daily +
--                                    network_author_daily, state comment_registry)
--   * get_network_vote_stats       — network-wide vote activity
--                                    (tables network_vote_daily + network_voter_daily)
--   * get_network_engagement       — per-post vote/reply counts for engagement quality
--                                    metrics (avg votes/comments per post, zero-
--                                    engagement percentages; tables post_engagement +
--                                    post_engagement_votes, or hivemind's posts and votes
--                                    on the hivemind source)
--
-- Author rewards are NOT stored here: they already live in
-- haf_stats_backend.account_financial_daily (process_financial.sql) and the
-- account endpoint JOINs them in, so there is nothing to re-process.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS haf_stats_backend.account_content_daily (
    account_id INT NOT NULL,
    day DATE NOT NULL,
    posts INT NOT NULL DEFAULT 0,
    comments INT NOT NULL DEFAULT 0,
    replies_received INT NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, day)
);

-- No secondary index: the primary key (account_id, day) already serves the
-- endpoint's predicate (account_id = X AND day BETWEEN a AND b) and nothing orders
-- these rows by day, so the DESC on the old idx_acd_account_day bought nothing a
-- btree cannot get from a backward scan. Dropped rather than just deleted so
-- deployed nodes reclaim its 4.0 GB on the next install (issue #53); CONCURRENTLY
-- is permitted here for the same reason as idx_acm_created_at in
-- process_account_cohorts.sql. Re-running this finishes an interrupted drop.
DROP INDEX CONCURRENTLY IF EXISTS haf_stats_backend.idx_acd_account_day;

GRANT SELECT ON haf_stats_backend.account_content_daily TO haf_stats_user;

-- The per-account vote counts of get_account_content_stats: votes cast by the account
-- (voter) and received on its posts and comments (author), every vote op counted, unvotes
-- included. A table of their own, not columns of account_content_daily, so that
-- process_content_votes writes no row process_content_stats writes: the two run at once in
-- the parallel sync (db/process_block_range.sql, "Processor groups"), and upserts of the same
-- (account, day) rows would wait on each other's row locks until commit, or deadlock. The
-- endpoint adds the two tables' periods up.
CREATE TABLE IF NOT EXISTS haf_stats_backend.account_vote_daily (
    account_id INT NOT NULL,
    day DATE NOT NULL,
    votes_cast INT NOT NULL DEFAULT 0,
    votes_received INT NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, day)
);

GRANT SELECT ON haf_stats_backend.account_vote_daily TO haf_stats_user;

-- Content-volume state & aggregates (get_network_content_volume), populated from
-- the same comment-op scan as the per-account stats below.
--
-- The chain treats comment_operation as CREATE only when no comment with that
-- (author, permlink) exists; otherwise it is an EDIT of the stored comment. And
-- delete_comment_operation erases the comment object, so the same key can be
-- created again later (comment_evaluator / delete_comment_evaluator in hived,
-- libraries/chain/hive_evaluator_social.cpp). Raw op counts therefore overstate
-- created content by every edit (~24% of comment ops in the first 5M blocks are
-- edits). comment_registry mirrors the chain's live-comment set — the minimal
-- state needed to classify each op the way the chain itself does (find_comment
-- hit = edit), including re-creation after delete.
--
-- That is the INTERNAL content source. Where hivemind is co-located, its hive_posts already
-- holds the same creation set and the hivemind source reads it instead (see "Content source"
-- below); comment_registry then stays empty.

CREATE TABLE IF NOT EXISTS haf_stats_backend.comment_registry (
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    PRIMARY KEY (author_id, permlink)
);

GRANT SELECT ON haf_stats_backend.comment_registry TO haf_stats_user;

-- Community dimension for get_account_community_activity (issue #47, backend for
-- block_explorer_ui#761). NULL = not in a community (personal blog, or one of the
-- legacy tag categories that predate communities entirely).
--
-- This has to be materialized per comment because a raw comment_operation names only
-- its IMMEDIATE parent, while a reply belongs to its ROOT post's community — verified
-- on chain: @blocktrades/ticn6q sits at depth 6 with parent_permlink
-- 're-blocktrades-2026717t192753168z', yet carries category hive-139531, the root's
-- community. Every comment therefore stores its resolved community so the next reply
-- down inherits it in one lookup instead of a walk to the root.
--
-- It lives here rather than in a parallel table because this table's ~277 bytes/row
-- (951,749 rows / 264 MB over the first 5M blocks) is almost entirely the (author_id,
-- permlink) key and its index; a second table keyed the same way would pay all of that
-- again, where a column pays only the value bytes.
-- Guarded: no ACCESS EXCLUSIVE lock on a node that already has this column (#96).
SELECT haf_stats_app.apply_schema_migration(
    NOT EXISTS (
        SELECT 1
        FROM pg_attribute AS a
        WHERE
            a.attrelid = 'haf_stats_backend.comment_registry'::REGCLASS
            AND a.attname = 'community'
            AND NOT a.attisdropped
    ),
    'ALTER TABLE haf_stats_backend.comment_registry
     ADD COLUMN IF NOT EXISTS community TEXT',
    'comment_registry.community'
);

-- Per-account, per-community created content (get_account_community_activity).
-- Shape mirrors account_custom_json_daily (process_custom_json.sql): additive upsert,
-- exactly-once per block range, same as every other daily counter here.
--
-- Only community-affiliated activity is stored. The endpoint derives the
-- "Personal blog / No community" bucket by subtracting these from
-- account_content_daily, so the buckets reconcile with get_account_content_stats by
-- construction (both count creations off the same `classified` rows) and this table
-- stays empty for all pre-2019 history.
CREATE TABLE IF NOT EXISTS haf_stats_backend.account_community_daily (
    account_id INT NOT NULL,
    day DATE NOT NULL,
    community TEXT NOT NULL,
    posts INT NOT NULL DEFAULT 0,
    comments INT NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, day, community)
);

-- No secondary index: the primary key (account_id, day, community) already leads with the
-- endpoint's predicate (account_id = X AND day BETWEEN a AND b), so an (account_id, day)
-- index would be a redundant prefix that only costs write throughput on the hottest
-- processor path. (account_content_daily carried exactly that redundancy until issue
-- #53 dropped it; it was never a reason to copy it forward.)
GRANT SELECT ON haf_stats_backend.account_community_daily TO haf_stats_user;

-- Drop it where a previous revision of this branch created it.
DROP INDEX IF EXISTS haf_stats_backend.idx_acomd_account_day;

-- Per-post engagement state for get_network_engagement.
-- One row per unique root post (parent_author = ''). post_day is the FIRST
-- creation date: re-creation after a delete is ON CONFLICT DO NOTHING, so the
-- post keeps its original day and PK row. This means total_posts here counts
-- distinct posts dated by first creation, whereas network_content_daily.posts
-- counts every create event by its own day — the two diverge by the number of
-- re-creations (small; ~155 over the first 5M blocks).
-- reply_count accumulates across processor batches via bulk UPDATE; the vote count is in
-- post_engagement_votes below.
--
-- Written by the internal content source only. On the hivemind source the same per-post counts
-- are read from hivemind's hive_posts and hive_votes when the rollup is refreshed (see "Rollup
-- refresh" below), and this table stays empty -- emptied on upgrade by retire_post_engagement.
CREATE TABLE IF NOT EXISTS haf_stats_backend.post_engagement (
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    post_day DATE NOT NULL,
    reply_count INT NOT NULL DEFAULT 0,
    PRIMARY KEY (author_id, permlink)
);

-- CONCURRENTLY for the same reason as idx_acm_created_at in
-- process_account_cohorts.sql: install_app.sh loads this file with a plain
-- psql -f (no --single-transaction), so each statement autocommits and
-- CONCURRENTLY is permitted, avoiding an ACCESS EXCLUSIVE lock if the table is
-- already populated on an upgrade. (post_engagement is new, so this is
-- belt-and-suspenders, but keeps the index DDL uniform.)
--
-- Heal an INVALID leftover from an interrupted CONCURRENTLY build first;
-- otherwise CREATE ... IF NOT EXISTS would skip it forever (see the same guard
-- in process_account_cohorts.sql).
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'haf_stats_backend'
          AND c.relname = 'idx_pe_post_day'
          AND NOT i.indisvalid
    ) THEN
        DROP INDEX haf_stats_backend.idx_pe_post_day;
    END IF;
END $$;
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_pe_post_day
ON haf_stats_backend.post_engagement (post_day);

GRANT SELECT ON haf_stats_backend.post_engagement TO haf_stats_user;

-- Each root post's vote count for get_network_engagement: vote ops with a non-zero weight on
-- the post, from its first creation on (the batch that creates it included). A row only for a
-- post with such a vote: no row is a count of 0. Its own table rather than a column of
-- post_engagement for the reason account_vote_daily is: process_content_votes writes it while
-- process_content_stats inserts posts and adds replies. A vote counts when its post has a
-- post_engagement row, or is created as a root post in the vote's batch (see
-- process_content_votes for why that is the same set however the two processors' commits fall).
CREATE TABLE IF NOT EXISTS haf_stats_backend.post_engagement_votes (
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    vote_count INT NOT NULL,
    PRIMARY KEY (author_id, permlink)
);

GRANT SELECT ON haf_stats_backend.post_engagement_votes TO haf_stats_user;

-- Pre-aggregated endpoint rollup for get_network_engagement. One row per (period_type, period)
-- with five additive metrics; the endpoint reconstructs avg_votes_per_post = sum_votes /
-- total_posts, avg_comments_per_post = sum_replies / total_posts, and the zero-engagement
-- percentages, so a wide range is a single indexed range scan instead of a COUNT/AVG/FILTER over
-- the whole post set. period is DATE_TRUNC(period_type, day); period_type is 'day'|'week'|'month'.
-- Every post belongs to exactly one creation-day, so all five metrics are ADDITIVE across days:
-- the 'week'/'month' rows are just the SUM of their period's 'day' rows (including the
-- zero_vote_posts / zero_comment_posts "created that period with no votes/replies yet" counts,
-- which split per creation-day with no double counting). That is what lets the refresh roll
-- day -> week/month by summing this table's own tiny 'day' slice (~one row per day) rather than
-- re-scanning the millions-of-rows post_engagement per period.
CREATE TABLE IF NOT EXISTS haf_stats_backend.engagement_period_counts (
    period_type TEXT NOT NULL,
    period DATE NOT NULL,
    total_posts BIGINT NOT NULL DEFAULT 0,
    sum_votes BIGINT NOT NULL DEFAULT 0,
    sum_replies BIGINT NOT NULL DEFAULT 0,
    zero_vote_posts BIGINT NOT NULL DEFAULT 0,
    zero_comment_posts BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (period_type, period)
);

GRANT SELECT ON haf_stats_backend.engagement_period_counts TO haf_stats_user;

-- Staging set of post CREATION days whose post_engagement counts changed since the last rollup
-- refresh. Unlike votes/content (keyed by activity day = current block day), a vote or reply
-- landing on an OLD post mutates that post's old creation-day period, which the forward
-- block-window refresh would never revisit. So every post_engagement insert/update records its
-- post_day here (see the processor), and the ~1200-block boundary drains this set: it recomputes
-- the 'day' rollup rows for exactly these (possibly scattered, possibly ancient) days and re-rolls
-- their week/month periods - exact, and bounded by the days actually touched this window, NOT a
-- contiguous genesis..now range. A regular (logged) table so a crash cannot silently drop
-- un-drained days and leave the rollup permanently behind (it is tiny - a few days per hour).
CREATE TABLE IF NOT EXISTS haf_stats_backend.engagement_touched_days (
    day DATE NOT NULL PRIMARY KEY
);

GRANT SELECT ON haf_stats_backend.engagement_touched_days TO haf_stats_user;

-- The creation-days process_content_votes touches (a post_engagement_votes count changed),
-- drained with engagement_touched_days by refresh_engagement_touched. Apart from it because the
-- two processors run at once in the parallel sync: inserts of the same day by both would wait
-- on each other until commit, or deadlock.
CREATE TABLE IF NOT EXISTS haf_stats_backend.engagement_vote_touched_days (
    day DATE NOT NULL PRIMARY KEY
);

GRANT SELECT ON haf_stats_backend.engagement_vote_touched_days TO haf_stats_user;

-- A deployment synced before the vote counts had tables of their own keeps them in
-- account_content_daily.votes_cast/votes_received and post_engagement.vote_count. Each is moved
-- once, in one transaction with the DROP COLUMN, so an install interrupted part way leaves the
-- columns and nothing moved, and the next install moves them again. Rows as the processors
-- write them: an account-day with no vote, or a post with no non-zero vote, gets no vote row,
-- and an account_content_daily row left with no content count is deleted (the processor never
-- writes one, and rebuild_content_volume.sh's parity check holds it to that). The DROPs are the
-- only steps that take the table's ACCESS EXCLUSIVE lock, under apply_schema_migration's
-- lock_timeout; a last failed attempt rolls the move back with it.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_attribute AS a
        WHERE a.attrelid = 'haf_stats_backend.account_content_daily'::REGCLASS
          AND a.attname = 'votes_cast' AND NOT a.attisdropped
    ) THEN
        INSERT INTO haf_stats_backend.account_vote_daily (account_id, day, votes_cast, votes_received)
        SELECT acd.account_id, acd.day, acd.votes_cast, acd.votes_received
        FROM haf_stats_backend.account_content_daily AS acd
        WHERE acd.votes_cast <> 0 OR acd.votes_received <> 0;
        DELETE FROM haf_stats_backend.account_content_daily AS acd
        WHERE acd.posts = 0 AND acd.comments = 0 AND acd.replies_received = 0;
        PERFORM haf_stats_app.apply_schema_migration(
            TRUE,
            'ALTER TABLE haf_stats_backend.account_content_daily DROP COLUMN IF EXISTS votes_cast',
            'account_content_daily.votes_cast moved to account_vote_daily');
        PERFORM haf_stats_app.apply_schema_migration(
            TRUE,
            'ALTER TABLE haf_stats_backend.account_content_daily DROP COLUMN IF EXISTS votes_received',
            'account_content_daily.votes_received moved to account_vote_daily');
    END IF;
    IF EXISTS (
        SELECT 1 FROM pg_attribute AS a
        WHERE a.attrelid = 'haf_stats_backend.post_engagement'::REGCLASS
          AND a.attname = 'vote_count' AND NOT a.attisdropped
    ) THEN
        INSERT INTO haf_stats_backend.post_engagement_votes (author_id, permlink, vote_count)
        SELECT pe.author_id, pe.permlink, pe.vote_count
        FROM haf_stats_backend.post_engagement AS pe
        WHERE pe.vote_count <> 0;
        PERFORM haf_stats_app.apply_schema_migration(
            TRUE,
            'ALTER TABLE haf_stats_backend.post_engagement DROP COLUMN IF EXISTS vote_count',
            'post_engagement.vote_count moved to post_engagement_votes');
    END IF;
END
$$;

-- Daily created-content counters (additive across batches). edits is stored too
-- so the invariant posts + comments + edits = raw comment_operation count stays
-- verifiable per day against hive.operations_view.
CREATE TABLE IF NOT EXISTS haf_stats_backend.network_content_daily (
    day DATE NOT NULL,
    posts INT NOT NULL DEFAULT 0,
    comments INT NOT NULL DEFAULT 0,
    edits INT NOT NULL DEFAULT 0,
    PRIMARY KEY (day)
);

GRANT SELECT ON haf_stats_backend.network_content_daily TO haf_stats_user;

-- One row per (day, author) that created content; unique_authors is NOT additive
-- (an author active in two batches on the same day must count once), so the
-- endpoint COUNT(DISTINCT)s this set at the requested grain — same membership
-- pattern as network_voter_daily below. A dedicated table beats a partial index
-- on account_content_daily (day, account_id) WHERE posts > 0 OR comments > 0:
-- partial-index predicate columns are HOT-blocking, so that index would turn
-- every counter update on the busiest table into a non-HOT update.
CREATE TABLE IF NOT EXISTS haf_stats_backend.network_author_daily (
    day DATE NOT NULL,
    author_id INT NOT NULL,
    PRIMARY KEY (day, author_id)
);

GRANT SELECT ON haf_stats_backend.network_author_daily TO haf_stats_user;

-- Pre-aggregated endpoint rollup for get_network_content_volume. posts/comments are
-- additive across days, but unique_authors is NOT (an author active on several days in a
-- week/month counts once), so the endpoint previously COUNT(DISTINCT author_id)-scanned the
-- whole network_author_daily membership on every request - fine at the 30-day daily default
-- but several seconds on wide week/month ranges (past the Wax 2s client timeout). Mirroring
-- network_vote_period_counts below, we precompute one row per (period_type, period): the
-- additive posts/comments summed and the distinct author count materialised. period is
-- DATE_TRUNC(period_type, day); period_type is 'day' | 'week' | 'month'. PK (period_type,
-- period) makes the endpoint's period-range read a single index range scan.
CREATE TABLE IF NOT EXISTS haf_stats_backend.network_content_period_counts (
    period_type TEXT NOT NULL,
    period DATE NOT NULL,
    posts BIGINT NOT NULL DEFAULT 0,
    comments BIGINT NOT NULL DEFAULT 0,
    unique_authors BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (period_type, period)
);

GRANT SELECT ON haf_stats_backend.network_content_period_counts TO haf_stats_user;

-- Network-wide vote aggregates (get_network_vote_stats), populated from the same
-- vote-op scan as the per-account stats below. Two tables, because the metrics
-- split by how they combine across block-range batches:
--   network_vote_daily   — additive per-day counters (ON CONFLICT ... col = col + ...).
--   network_voter_daily  — one row per (day, voter); unique_voters is NOT additive
--                          (a voter active in two batches on the same day must count
--                          once), so we store the distinct (day, voter) set
--                          idempotently and COUNT(DISTINCT) in the endpoint at the
--                          requested grain. Same membership-table pattern as account
--                          cohorts (process_account_cohorts.sql).

CREATE TABLE IF NOT EXISTS haf_stats_backend.network_vote_daily (
    day DATE NOT NULL,
    upvotes INT NOT NULL DEFAULT 0,
    downvotes INT NOT NULL DEFAULT 0,
    unvotes INT NOT NULL DEFAULT 0,
    self_votes INT NOT NULL DEFAULT 0,
    PRIMARY KEY (day)
);

GRANT SELECT ON haf_stats_backend.network_vote_daily TO haf_stats_user;

CREATE TABLE IF NOT EXISTS haf_stats_backend.network_voter_daily (
    day DATE NOT NULL,
    voter_id INT NOT NULL,
    PRIMARY KEY (day, voter_id)
);

GRANT SELECT ON haf_stats_backend.network_voter_daily TO haf_stats_user;

-- Pre-aggregated endpoint rollup for get_network_vote_stats. unique_voters is
-- non-additive (a voter active on several days in a week/month counts once), so the
-- endpoint cannot sum daily counts and previously COUNT(DISTINCT voter_id)-scanned the
-- whole network_voter_daily membership on every request - fine at 90-day daily grain
-- but several seconds for 52-week / all-time ranges (past the Wax 2s client timeout).
-- Mirroring active_users_period_counts (process_active_users), we precompute one row per
-- (period_type, period): the additive vote counters summed and the distinct voter count
-- materialised. period is DATE_TRUNC(period_type, day); period_type is 'day' | 'week' |
-- 'month'. downvote_pct is derived in the endpoint, not stored. The refresh is exact - a
-- full re-aggregation of affected periods, no approximation. PK (period_type, period)
-- makes the endpoint's period-range read a single index range scan.
CREATE TABLE IF NOT EXISTS haf_stats_backend.network_vote_period_counts (
    period_type TEXT NOT NULL,
    period DATE NOT NULL,
    upvotes BIGINT NOT NULL DEFAULT 0,
    downvotes BIGINT NOT NULL DEFAULT 0,
    unvotes BIGINT NOT NULL DEFAULT 0,
    self_votes BIGINT NOT NULL DEFAULT 0,
    unique_voters BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (period_type, period)
);

GRANT SELECT ON haf_stats_backend.network_vote_period_counts TO haf_stats_user;

-- ---------------------------------------------------------------------------
-- Shard contributions
--
-- The votes and content processor groups are split into account shards (votes_shards(),
-- content_shards(), db/process_block_range.sql), which run at once on connections of their own,
-- each writing only its accounts' rows. What a shard derives for a row it does not own -- keyed
-- by a day, by another account (a reply's parent author), by a community, or by a post's author
-- other than the comment's -- it adds here under its shard number instead, and the group's rollup
-- (process_content_votes_rollup, process_content_rollup) applies it once every shard has applied
-- the batch, and empties the tables. Two shards upserting one row would wait on each other's row
-- lock until commit, or deadlock; a row keyed by its shard is one shard's alone. Regular logged
-- tables: a shard's rows commit with its progress row, and wait, through a failed or crashed
-- delivery of the batch, for the shards still to apply it. Called with no shard (_shard NULL), as
-- the rebuild path and the tests call them, the processors add their rows as shard 0 and apply
-- them themselves.
-- ---------------------------------------------------------------------------

-- network_vote_daily's counts of the votes of the shard's voters, per day.
CREATE TABLE IF NOT EXISTS haf_stats_app.vote_shard_days (
    shard SMALLINT NOT NULL,
    day DATE NOT NULL,
    upvotes INT NOT NULL,
    downvotes INT NOT NULL,
    unvotes INT NOT NULL,
    self_votes INT NOT NULL,
    PRIMARY KEY (shard, day)
);

-- engagement_vote_touched_days' days of the shard's authors' posts whose vote count changed.
CREATE TABLE IF NOT EXISTS haf_stats_app.vote_shard_touched_days (
    shard SMALLINT NOT NULL,
    day DATE NOT NULL,
    PRIMARY KEY (shard, day)
);

-- network_content_daily's counts of the shard's authors' comment ops, per day, and whether the
-- shard inserted a post into post_engagement on that day (its creation-day, for
-- engagement_touched_days).
CREATE TABLE IF NOT EXISTS haf_stats_app.content_shard_days (
    shard SMALLINT NOT NULL,
    day DATE NOT NULL,
    posts INT NOT NULL,
    comments INT NOT NULL,
    edits INT NOT NULL,
    new_posts BOOLEAN NOT NULL,
    PRIMARY KEY (shard, day)
);

-- The replies the shard's authors created, per parent comment and day: the parent author's
-- replies_received, and the parent post's post_engagement.reply_count.
CREATE TABLE IF NOT EXISTS haf_stats_app.content_shard_replies (
    shard SMALLINT NOT NULL,
    parent_author_id INT NOT NULL,
    parent_permlink TEXT NOT NULL,
    day DATE NOT NULL,
    replies INT NOT NULL,
    PRIMARY KEY (shard, parent_author_id, parent_permlink, day)
);

-- The rows of haf_stats_community_batch_stage (prepare_community_batch_stage) for the shard's
-- creations, but own_community, which the rollup derives from community_registry and block_num:
-- a reply's community is its parent's, which another shard may create in the same batch.
CREATE TABLE IF NOT EXISTS haf_stats_app.content_shard_creations (
    id BIGINT PRIMARY KEY,
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    parent_author_id INT,
    parent_permlink TEXT,
    is_root BOOLEAN NOT NULL,
    day DATE NOT NULL,
    block_num INT NOT NULL
);

-- The rows of haf_stats_community_batch_removed: the communities of the comments the shard
-- deleted from comment_registry, which a reply of another shard made before the deletion inherits.
CREATE TABLE IF NOT EXISTS haf_stats_app.content_shard_removed (
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    community TEXT,
    PRIMARY KEY (author_id, permlink)
);

-- The key vote_shard_of reduces modulo the number of shards: hashtext of the name, made
-- non-negative; NULL for no name. Staged with each vote and comment op (fill_batch_content_ops), so
-- a shard compares it rather than hash every name of the batch.
DROP FUNCTION IF EXISTS haf_stats_app.vote_shard_key;
CREATE OR REPLACE FUNCTION haf_stats_app.vote_shard_key(
    _name TEXT
)
RETURNS INT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT hashtext(_name) & 2147483647;
$$;

-- The votes shard, of _shards, of the account named _name. hashtext of the name, as a vote op
-- names its accounts (votes_shards(), db/process_block_range.sql). A vote that names no voter
-- still counts in the daily counters, as the unsharded statement counts it: in shard 0.
DROP FUNCTION IF EXISTS haf_stats_app.vote_shard_of;
CREATE OR REPLACE FUNCTION haf_stats_app.vote_shard_of(
    _name TEXT,
    _shards INT
)
RETURNS INT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT COALESCE(haf_stats_app.vote_shard_key(_name) % _shards, 0);
$$;

-- ---------------------------------------------------------------------------
-- Content source: where the comment create-vs-edit classification comes from
--
--   'internal'  replays the chain's own decision through comment_registry (above).
--   'hivemind'  reads the creations hivemind already stores. hivemind_app.hive_posts holds one
--               row per creation -- a re-creation after delete gets a new row (unique key
--               (author_id, permlink_id, counter_deleted)) -- with block_num_created, depth,
--               parent_id and the thread's community_id. tests/parity/content_vs_hivemind.sql
--               shows its posts match ours exactly per day and per author over all of history.
--
-- Decided ONCE per deployment, by install_app.sh (select_content_source), and recorded here;
-- never per batch. The two cannot be mixed: blocks processed from hivemind leave
-- comment_registry without their state, so the internal path would misclassify every later
-- edit of them. Switching an existing deployment therefore takes scripts/rebuild_content_volume.sh
-- (which passes _allow_switch) or a replay.
--
-- Known difference on the hivemind source: hivemind's massive sync drops a re-created reply
-- whose parent is also deleted and re-created in the same batch (hive/hivemind#394; on 52 days
-- of 2016-2021, at most 1.33% of a day's comments). That creation is missing here too, and its
-- comment op is counted as an edit.
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS haf_stats_app.content_source_config (
    source TEXT NOT NULL CHECK (source IN ('internal', 'hivemind'))
);

-- Singleton, by the same constant-expression index as app_status (db/haf_stats_app.sql).
CREATE UNIQUE INDEX IF NOT EXISTS uq_content_source_config_singleton
ON haf_stats_app.content_source_config ((TRUE));

-- No row reads as 'internal': the stub lane, and a database no install has decided for.
DROP FUNCTION IF EXISTS haf_stats_app.content_source;
CREATE OR REPLACE FUNCTION haf_stats_app.content_source()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE((SELECT c.source FROM haf_stats_app.content_source_config AS c), 'internal');
$$;

-- Records the deployment's source and returns it. _requested is 'auto', 'internal' or
-- 'hivemind' (install_app.sh's HAF_STATS_CONTENT_SOURCE). auto keeps a recorded source; with
-- none recorded it takes hivemind when haf_stats_owner -- the processor -- can read every
-- hivemind_app column the hivemind path uses, and internal otherwise. A deployment that has
-- processed blocks without a record was installed before the choice existed, so its tables came
-- from the internal path and it counts as recorded 'internal'.
--
-- A change of source on a deployment that has processed blocks is refused unless _allow_switch
-- (scripts/rebuild_content_volume.sh, which rebuilds the content tables from the new source).
DROP FUNCTION IF EXISTS haf_stats_app.select_content_source;
CREATE OR REPLACE FUNCTION haf_stats_app.select_content_source(
    _requested TEXT,
    _allow_switch BOOLEAN DEFAULT FALSE
)
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _processed CONSTANT BOOLEAN := (
        SELECT COALESCE(MAX(s.last_processed_block), 0) > 0 FROM haf_stats_app.app_status AS s
    );
    _recorded TEXT := (SELECT c.source FROM haf_stats_app.content_source_config AS c);
    _unreadable TEXT;
    _chosen TEXT;
BEGIN
    IF _requested IS NULL OR _requested NOT IN ('auto', 'internal', 'hivemind') THEN
        RAISE EXCEPTION 'haf_stats: the content source must be auto, internal or hivemind, got %', COALESCE(_requested, '(null)');
    END IF;
    IF _recorded IS NULL AND _processed THEN
        _recorded := 'internal';
    END IF;

    -- Each probe is a CASE arm rather than an AND: has_schema_privilege and has_column_privilege
    -- raise on an object that does not exist, and SQL does not promise to short-circuit.
    SELECT string_agg(format('%s.%s', r.rel, r.col), ', ' ORDER BY r.rel, r.col) INTO _unreadable
    FROM (
        VALUES
        ('hive_posts', 'id'), ('hive_posts', 'author_id'), ('hive_posts', 'permlink_id'),
        ('hive_posts', 'parent_id'), ('hive_posts', 'depth'), ('hive_posts', 'community_id'),
        ('hive_posts', 'block_num_created'), ('hive_posts', 'root_id'),
        ('hive_votes', 'post_id'), ('hive_votes', 'num_changes'), ('hive_votes', 'vote_percent'),
        ('hive_accounts', 'id'), ('hive_accounts', 'name'),
        ('hive_permlink_data', 'id'), ('hive_permlink_data', 'permlink'),
        ('hive_communities', 'id'), ('hive_communities', 'name')
    ) AS r (rel, col)
    WHERE NOT CASE
        WHEN to_regnamespace('hivemind_app') IS NULL THEN FALSE
        WHEN NOT has_schema_privilege('haf_stats_owner', 'hivemind_app', 'USAGE') THEN FALSE
        WHEN NOT EXISTS (
            SELECT 1 FROM pg_attribute AS a
            WHERE a.attrelid = to_regclass('hivemind_app.' || r.rel)
              AND a.attname = r.col
              AND NOT a.attisdropped
        ) THEN FALSE
        ELSE has_column_privilege('haf_stats_owner', to_regclass('hivemind_app.' || r.rel), r.col, 'SELECT')
    END;

    _chosen := CASE
        WHEN _requested <> 'auto' THEN _requested
        WHEN _recorded IS NOT NULL THEN _recorded
        WHEN _unreadable IS NULL THEN 'hivemind'
        ELSE 'internal'
    END;

    IF _chosen = 'hivemind' AND _unreadable IS NOT NULL THEN
        RAISE EXCEPTION 'haf_stats: the hivemind content source needs haf_stats_owner to read hivemind_app, and it cannot read: %', _unreadable
            USING HINT = 'Install hivemind, then re-run scripts/install_app.sh as the schema owner or a superuser so db/builtin_roles.sql grants the reads; or install with HAF_STATS_CONTENT_SOURCE=internal.';
    END IF;

    IF _chosen IS DISTINCT FROM _recorded AND _recorded IS NOT NULL AND _processed AND NOT _allow_switch THEN
        RAISE EXCEPTION 'haf_stats: this deployment''s content tables were built from the % content source; switching to % needs a content rebuild', _recorded, _chosen
            USING HINT = format('Stop the processor and run HAF_STATS_CONTENT_SOURCE=%s scripts/rebuild_content_volume.sh (or replay from genesis); or install with HAF_STATS_CONTENT_SOURCE=%s.', _chosen, _recorded);
    END IF;

    UPDATE haf_stats_app.content_source_config SET source = _chosen WHERE source IS DISTINCT FROM _chosen;
    INSERT INTO haf_stats_app.content_source_config (source)
    SELECT _chosen
    WHERE NOT EXISTS (SELECT 1 FROM haf_stats_app.content_source_config);

    IF _chosen = 'internal' AND _requested = 'auto' AND _unreadable IS NULL THEN
        RAISE NOTICE 'haf_stats: content source internal (recorded); hivemind_app is readable, but switching to it needs HAF_STATS_CONTENT_SOURCE=hivemind scripts/rebuild_content_volume.sh or a replay';
    ELSE
        RAISE NOTICE 'haf_stats: content source %', _chosen;
    END IF;
    RETURN _chosen;
END;
$$;

-- The highest block the hivemind source may read now. Never waits.
--
-- hivemind's context head (hafd.contexts.current_block_num), capped by its own completion marker
-- (hive_state.last_completed_block_num) where it has one: in massive sync hivemind advances its
-- head before that batch's rows are written. While hive_posts has no valid index leading with
-- block_num_created -- hivemind drops it for its own massive sync -- the read would be a full
-- scan of hive_posts per batch, so that reads as 0, "nothing yet".
--
-- It reads hafd.contexts, the catalog and hive_state, and releases hive_state's lock before it
-- returns, so it leaves its caller holding no lock on any hivemind table (#118).
DROP FUNCTION IF EXISTS haf_stats_app.hivemind_usable_through;
CREATE OR REPLACE FUNCTION haf_stats_app.hivemind_usable_through()
RETURNS INT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _head INT;
    _completed INT;
BEGIN
    SELECT c.current_block_num INTO _head FROM hafd.contexts AS c WHERE c.name = 'hivemind_app';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'haf_stats: the content source is hivemind, but hafd.contexts shows haf_stats_owner no hivemind_app context'
            USING HINT = 'hivemind is not installed as a HAF app here, or haf_stats_owner lost hive_applications_group (row-level security hides the row). See README, "Content source".';
    END IF;

    IF to_regclass('hivemind_app.hive_state') IS NOT NULL THEN
        -- Read in a subtransaction that is then rolled back on purpose: that releases the
        -- lock the read took on hive_state (#118). _completed keeps its value; plpgsql
        -- variables are not rolled back.
        BEGIN
            SELECT MAX(s.last_completed_block_num) INTO _completed FROM hivemind_app.hive_state AS s;
            RAISE EXCEPTION USING ERRCODE = 'ZH118';
        EXCEPTION WHEN SQLSTATE 'ZH118' THEN
            NULL;
        END;
        _head := LEAST(_head, COALESCE(_completed, _head));
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_index AS i
        JOIN pg_attribute AS a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
        WHERE i.indrelid = to_regclass('hivemind_app.hive_posts')
          AND a.attname = 'block_num_created'
          AND i.indisvalid
          AND i.indisready
    ) THEN
        _head := 0;
    END IF;

    RETURN _head;
END;
$$;

-- NULL when a batch ending at _last_block can read its content source now: always on the
-- internal source, and on hivemind once hivemind_usable_through() has reached _last_block.
-- Otherwise how far hivemind is usable. Never waits.
DROP FUNCTION IF EXISTS haf_stats_app.hivemind_behind;
CREATE OR REPLACE FUNCTION haf_stats_app.hivemind_behind(_last_block INT)
RETURNS INT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _usable INT;
BEGIN
    IF haf_stats_app.content_source() <> 'hivemind' THEN
        RETURN NULL;
    END IF;
    _usable := haf_stats_app.hivemind_usable_through();
    RETURN CASE WHEN _usable < _last_block THEN _usable END;
END;
$$;

-- The block driver's gate (#123): process_blocks calls it first, before any processor runs.
-- While hivemind has not reached the delivered range it raises SQLSTATE 55R23, so the driver
-- rolls the range back and asks for it again later, instead of the batch sleeping inside the
-- driver's transaction for as long as hivemind takes.
--
-- The code is in class 55, "object not in prerequisite state". psycopg2 has no exception of
-- its own for 55R23 and raises its class's, OperationalError -- one of the two that
-- haf_app_driver.py retries: it logs "database connection problem: <this message>", reconnects
-- and calls hive.app_next_iteration again after --retry-delay (5 s). A driver with
-- RETRY_LATER_SQLSTATE (common-ci-configuration!419) retries 55R23 on the same connection
-- instead, logging the wait when it starts and every 10 minutes. Any other error ends the driver.
-- tests/ci_driver_hivemind_retry.py runs the shipped driver against it.
DROP FUNCTION IF EXISTS haf_stats_app.require_content_source;
CREATE OR REPLACE FUNCTION haf_stats_app.require_content_source(_first_block INT, _last_block INT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _usable CONSTANT INT := haf_stats_app.hivemind_behind(_last_block);
BEGIN
    IF _usable IS NOT NULL THEN
        RAISE EXCEPTION 'haf_stats: hivemind has not reached block % (usable through %); blocks %..% are left for a retry', _last_block, _usable, _first_block, _last_block
            USING ERRCODE = '55R23',
                  HINT = 'Expected while hivemind catches up: the block driver rolls the range back and retries it. See README, "Content source".';
    END IF;
END;
$$;

-- Waits until the hivemind source may read through _block, and returns the highest block it
-- may read. scripts/rebuild_content_volume.sh calls it once as a pre-check, and
-- process_content_stats with a batch's last block before reading anything from hivemind.
-- Both block drivers check first (require_content_source, main()), so in the block path it
-- normally returns at once. It still waits, inside the batch's transaction, if hivemind goes
-- back between that check and this call -- a fork, or a restart into massive sync that drops
-- the block_num_created index.
--
-- Waits, never falls back: a batch processed from the other source would mix the two (see the
-- section header). haf_stats.hivemind_wait_timeout (seconds) turns a wait longer than that into
-- an error; unset, it waits as long as hivemind takes. Each pass is a fresh statement, so it
-- sees what hivemind has committed since (READ COMMITTED, as both block drivers run).
DROP FUNCTION IF EXISTS haf_stats_app.wait_for_hivemind;
CREATE OR REPLACE FUNCTION haf_stats_app.wait_for_hivemind(_block INT)
RETURNS INT
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    _timeout CONSTANT NUMERIC := NULLIF(current_setting('haf_stats.hivemind_wait_timeout', TRUE), '')::NUMERIC;
    _started CONSTANT TIMESTAMPTZ := clock_timestamp();
    _head INT;
    _waiting BOOLEAN := FALSE;
BEGIN
    LOOP
        _head := haf_stats_app.hivemind_usable_through();
        EXIT WHEN _head >= _block;

        IF _timeout IS NOT NULL AND clock_timestamp() - _started >= make_interval(secs => _timeout) THEN
            RAISE EXCEPTION 'haf_stats: hivemind has not reached block % (usable through %) within haf_stats.hivemind_wait_timeout = % s', _block, _head, _timeout;
        END IF;
        IF NOT _waiting THEN
            RAISE NOTICE 'haf_stats: waiting for hivemind to reach block % (usable through %)', _block, _head;
            _waiting := TRUE;
        END IF;
        PERFORM pg_sleep(1);
    END LOOP;
    RETURN _head;
END;
$$;

-- The batch's creations from hivemind, one row per hive_posts row created in the range, in the
-- shape the processors' `classified` rows take: author and parent resolved to hafd account ids
-- and names ('' as the parent author of a root post, as in comment_operation), the day by block
-- time (hivemind's own created_at is 3 s before it), and the community the creation belongs to
-- (hivemind stores the root's community on every reply in the thread).
--
-- Created on both sources -- left empty on the internal one -- because the processors' single
-- statement names it either way. ON COMMIT DROP, like the other per-batch stages.
--
-- _shard, when given, is a content shard (content_shards(), db/process_block_range.sql): only the
-- creations of its authors, so a shard joins only its own posts' permlinks, parents and
-- communities rather than the whole batch's.
DROP FUNCTION IF EXISTS haf_stats_app.prepare_batch_creations;
CREATE OR REPLACE FUNCTION haf_stats_app.prepare_batch_creations(
    _first_block INT,
    _last_block INT,
    _hivemind BOOLEAN,
    _shard INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _shards CONSTANT INT := cardinality(haf_stats_app.content_shards());
BEGIN
    IF TO_REGCLASS('pg_temp.haf_stats_batch_creations') IS NULL THEN
        CREATE TEMP TABLE haf_stats_batch_creations (
            -- hive_posts.id, which hivemind assigns in creation order.
            id BIGINT PRIMARY KEY,
            author_id INT NOT NULL,
            permlink TEXT NOT NULL,
            parent_author TEXT NOT NULL,
            parent_permlink TEXT,
            day DATE NOT NULL,
            block_num INT NOT NULL,
            community TEXT
        ) ON COMMIT DROP;
    ELSE
        TRUNCATE haf_stats_batch_creations;
    END IF;

    IF NOT _hivemind THEN
        RETURN;
    END IF;

    INSERT INTO haf_stats_batch_creations
        (id, author_id, permlink, parent_author, parent_permlink, day, block_num, community)
    SELECT
        hp.id,
        a.id,
        pd.permlink,
        CASE WHEN hp.depth = 0 THEN '' ELSE ppa.name END,
        CASE WHEN hp.depth = 0 THEN NULL ELSE ppd.permlink END,
        b.created_at::DATE,
        hp.block_num_created,
        hc.name
    FROM hivemind_app.hive_posts AS hp
    JOIN hafd.blocks AS b ON b.num = hp.block_num_created
    JOIN hivemind_app.hive_accounts AS ha ON ha.id = hp.author_id
    JOIN hafd.accounts AS a ON a.name = ha.name
    JOIN hivemind_app.hive_permlink_data AS pd ON pd.id = hp.permlink_id
    LEFT JOIN hivemind_app.hive_posts AS pp ON pp.id = hp.parent_id AND hp.depth > 0
    LEFT JOIN hivemind_app.hive_accounts AS ppa ON ppa.id = pp.author_id
    LEFT JOIN hivemind_app.hive_permlink_data AS ppd ON ppd.id = pp.permlink_id
    LEFT JOIN hivemind_app.hive_communities AS hc ON hc.id = hp.community_id
    WHERE hp.block_num_created BETWEEN _first_block AND _last_block
      -- Row 0 is hivemind's placeholder parent of every root post, not a creation.
      AND hp.id > 0
      AND (_shard IS NULL OR a.id % _shards = _shard);

    ANALYZE haf_stats_batch_creations;
END;
$$;

-- ---------------------------------------------------------------------------
-- Content ops: the batch's comment and vote ops, decoded once
--
-- The content and votes processor groups are split into shards, each applying the batch to its
-- own accounts (content_shards(), votes_shards(), db/process_block_range.sql). Read from the
-- staged ops, every shard would decode every comment and vote op's body -- a comment's carries
-- its text, so reading one field of it reads the whole body -- and resolve every comment author
-- before it could tell its own ops apart: work that does not divide by the number of shards
-- (#196). So the fields the processors read are decoded here once per batch, with each comment
-- or delete author's account id (the content shard key) and each name's vote_shard_key (the votes
-- shard key), and a shard only compares keys:
--   haf_stats_batch_comment_ops  comment (1), delete_comment (17) and ineffective_delete_comment
--                                (73) ops: process_content_stats, process_content_cohorts, and
--                                the root posts process_content_votes reads
--   haf_stats_batch_vote_ops     vote (0) ops: process_content_votes
-- Every row of the staged ops of those types, a name the body lacks as NULL, as ->> reads it; an
-- author no account has gets a NULL author_id, which the processors leave out, as their join to
-- the accounts did. Loaded with the batch's shared staging too (stage_shared_batch: the
-- authored_ops parts load the content ops' parts), and otherwise by prepare_batch_content_ops.
-- ---------------------------------------------------------------------------

-- Loads the content ops of whatever haf_stats_batch_ops names -- the batch's staged ops, or an
-- authored_ops part's view of its sub-range of the shared ops table -- into whatever
-- haf_stats_batch_comment_ops and haf_stats_batch_vote_ops name. Returns the number of rows loaded.
DROP FUNCTION IF EXISTS haf_stats_app.fill_batch_content_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.fill_batch_content_ops()
RETURNS BIGINT
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _comments BIGINT;
    _votes BIGINT;
BEGIN
    -- One scan of the staged ops for both tables: in the shared staging's part it reads every ops
    -- part loaded so far, not only its own (stage_shared_batch). One accounts lookup per author,
    -- not per op: the scalar subquery is an index probe, which a misestimated join could turn into
    -- a scan of every account.
    WITH ops AS MATERIALIZED (
        SELECT
            ov.op_id,
            ov.op_type_id,
            ov.block_num,
            ov.op_time,
            ov.day,
            ov.body_value ->> 'author'      AS author,
            ov.body_value ->> 'permlink'    AS permlink,
            CASE WHEN ov.op_type_id = 1 THEN ov.body_value ->> 'parent_author' END   AS parent_author,
            CASE WHEN ov.op_type_id = 1 THEN ov.body_value ->> 'parent_permlink' END AS parent_permlink,
            CASE WHEN ov.op_type_id = 0 THEN ov.body_value ->> 'voter' END           AS voter,
            CASE WHEN ov.op_type_id = 0 THEN (ov.body_value ->> 'weight')::INT END   AS weight
        FROM haf_stats_batch_ops ov
        -- vote, comment, delete_comment, ineffective_delete_comment
        WHERE ov.op_type_id IN (0, 1, 17, 73)
    ),
    votes AS (
        INSERT INTO haf_stats_batch_vote_ops
            (op_id, block_num, day, voter, author, permlink, weight, voter_key, author_key)
        SELECT
            o.op_id,
            o.block_num,
            o.day,
            o.voter,
            o.author,
            o.permlink,
            o.weight,
            haf_stats_app.vote_shard_key(o.voter),
            haf_stats_app.vote_shard_key(o.author)
        FROM ops o
        WHERE o.op_type_id = 0
        RETURNING 1
    ),
    author_ids AS MATERIALIZED (
        SELECT k.author, (SELECT a.id FROM hafd.accounts a WHERE a.name = k.author) AS author_id
        FROM (SELECT DISTINCT o.author FROM ops o WHERE o.op_type_id <> 0 AND o.author IS NOT NULL) k
    ),
    comments AS (
        INSERT INTO haf_stats_batch_comment_ops
            (op_id, op_type_id, block_num, op_time, day, author, permlink, parent_author, parent_permlink,
             author_id, author_key)
        SELECT
            o.op_id,
            o.op_type_id,
            o.block_num,
            o.op_time,
            o.day,
            o.author,
            o.permlink,
            o.parent_author,
            o.parent_permlink,
            ai.author_id,
            haf_stats_app.vote_shard_key(o.author)
        FROM ops o
        LEFT JOIN author_ids ai ON ai.author = o.author
        WHERE o.op_type_id <> 0
        RETURNING 1
    )
    SELECT (SELECT COUNT(*) FROM votes), (SELECT COUNT(*) FROM comments) INTO _votes, _comments;

    RETURN _comments + _votes;
END;
$$;

-- The batch's content ops of _first_block.._last_block (see "Content ops" above), staged once
-- per batch: a no-op when the session has them, from its own staging or attached from the shared
-- one (attach_shared_batch_stage). ON COMMIT DROP, like the other per-batch stages.
DROP FUNCTION IF EXISTS haf_stats_app.prepare_batch_content_ops;
CREATE OR REPLACE FUNCTION haf_stats_app.prepare_batch_content_ops(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _range_key TEXT := _first_block::TEXT || ':' || _last_block::TEXT;
BEGIN
    IF current_setting('haf_stats.batch_comment_ops_range', TRUE) = _range_key
       AND current_setting('haf_stats.batch_vote_ops_range', TRUE) = _range_key
       AND TO_REGCLASS('pg_temp.haf_stats_batch_comment_ops') IS NOT NULL
       AND TO_REGCLASS('pg_temp.haf_stats_batch_vote_ops') IS NOT NULL THEN
        RETURN;
    END IF;

    PERFORM haf_stats_app.prepare_batch_ops(_first_block, _last_block, ARRAY[0, 1, 17, 73]);

    CREATE TEMP TABLE IF NOT EXISTS haf_stats_batch_comment_ops (
        op_id BIGINT NOT NULL,
        op_type_id SMALLINT NOT NULL,
        block_num INT NOT NULL,
        op_time TIMESTAMP NOT NULL,
        day DATE NOT NULL,
        author TEXT,
        permlink TEXT,
        -- Of a comment op only.
        parent_author TEXT,
        parent_permlink TEXT,
        author_id INT,
        author_key INT
    ) ON COMMIT DROP;
    CREATE TEMP TABLE IF NOT EXISTS haf_stats_batch_vote_ops (
        op_id BIGINT NOT NULL,
        block_num INT NOT NULL,
        day DATE NOT NULL,
        voter TEXT,
        author TEXT,
        permlink TEXT,
        weight INT,
        voter_key INT,
        author_key INT
    ) ON COMMIT DROP;
    TRUNCATE haf_stats_batch_comment_ops, haf_stats_batch_vote_ops;

    PERFORM haf_stats_app.fill_batch_content_ops();

    ANALYZE haf_stats_batch_comment_ops;
    ANALYZE haf_stats_batch_vote_ops;
    PERFORM set_config('haf_stats.batch_comment_ops_range', _range_key, TRUE);
    PERFORM set_config('haf_stats.batch_vote_ops_range', _range_key, TRUE);
END;
$$;

-- ---------------------------------------------------------------------------
-- Presence-set retention
--
-- network_voter_daily and network_author_daily are read only by the processors: the period
-- refreshes re-aggregate the day/week/month periods a batch touches, and process_content_cohorts
-- reads the author set over its own batch's days. Called on every batch that crosses a refresh
-- boundary, these delete the rows no later read can reach:
--   * voters before the start of the oldest week or month of _refresh_lo, the day the batch's
--     refresh starts from (a later batch's refresh starts at or after it);
--   * authors before that day, or the cohort window (181 days) before _batch_first, whichever
--     is earlier -- bounded by the batch's FIRST block, since a massive-sync batch spans days;
--   * neither before the oldest period a deferred refresh still has to restate.
--
-- That last bound would keep everything for a whole replay: during massive sync the refreshes
-- are recorded from the first batch's day instead of run (defer_rollup_refresh). So once
-- _refresh_lo has moved into a later month than the record, the periods before _refresh_lo --
-- complete, since every block before this batch is processed -- are restated here, once, and
-- the record moves up to _refresh_lo. A week or month that _refresh_lo is still in is restated
-- again from the record later, and from its start every row is kept.
--
-- The author set is process_content_stats' (prune_content_presence, its record
-- 'process_content_stats'), the voter set process_content_votes' (prune_vote_presence, its record
-- 'process_content_votes'): each processor prunes and restates only what it writes, so the two
-- never write the same row when they run at once. Both records are kept from the same day by
-- the same batches, so each set keeps the rows it kept when one processor pruned both.
--
-- So a full refresh from genesis (refresh_network_*_periods(<genesis>, NULL)) can no longer
-- restate the unique voters/authors of a pruned period: the rollups it would rewrite are the
-- only record of them. scripts/rebuild_content_volume.sh restores the author set's history.
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS haf_stats_app.prune_content_presence;
CREATE OR REPLACE FUNCTION haf_stats_app.prune_content_presence(
    _refresh_lo DATE,
    _batch_first DATE
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _deferred DATE := (
        SELECT d.dirty_from FROM haf_stats_app.deferred_rollup_refreshes AS d
        WHERE d.processor = 'process_content_stats'
    );
    _lo DATE;
    _keep DATE;
BEGIN
    IF _refresh_lo IS NULL OR _batch_first IS NULL THEN
        RETURN;
    END IF;

    IF DATE_TRUNC('month', _deferred) < DATE_TRUNC('month', _refresh_lo) THEN
        PERFORM haf_stats_app.refresh_network_content_periods(_deferred, _refresh_lo - 1);
        UPDATE haf_stats_app.deferred_rollup_refreshes SET dirty_from = _refresh_lo
        WHERE processor = 'process_content_stats';
        _deferred := _refresh_lo;
    END IF;

    -- LEAST ignores the NULL of "nothing deferred".
    _lo := LEAST(_refresh_lo, _deferred);
    _keep := LEAST(DATE_TRUNC('week', _lo), DATE_TRUNC('month', _lo))::DATE;
    DELETE FROM haf_stats_backend.network_author_daily WHERE day < LEAST(_keep, _batch_first - 181);
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.prune_vote_presence;
CREATE OR REPLACE FUNCTION haf_stats_app.prune_vote_presence(
    _refresh_lo DATE
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _deferred DATE := (
        SELECT d.dirty_from FROM haf_stats_app.deferred_rollup_refreshes AS d
        WHERE d.processor = 'process_content_votes'
    );
    _lo DATE;
BEGIN
    IF _refresh_lo IS NULL THEN
        RETURN;
    END IF;

    IF DATE_TRUNC('month', _deferred) < DATE_TRUNC('month', _refresh_lo) THEN
        PERFORM haf_stats_app.refresh_network_vote_periods(_deferred, _refresh_lo - 1);
        UPDATE haf_stats_app.deferred_rollup_refreshes SET dirty_from = _refresh_lo
        WHERE processor = 'process_content_votes';
        _deferred := _refresh_lo;
    END IF;

    _lo := LEAST(_refresh_lo, _deferred);
    DELETE FROM haf_stats_backend.network_voter_daily
    WHERE day < LEAST(DATE_TRUNC('week', _lo), DATE_TRUNC('month', _lo))::DATE;
END;
$$;

-- ---------------------------------------------------------------------------
-- Community resolution (issue #47) — shared by BOTH comment-scan paths
--
-- The hard part is not the pattern match, it is that the whole batch is written by a
-- single statement whose data-modifying CTEs all see the pre-statement snapshot (see
-- the comment on insert_posts below). A reply looking its parent up in comment_registry
-- therefore MISSES every parent created in the same batch — and with 1,000,000-block
-- rebuild batches (rebuild_content_volume.sh) a post and its whole reply tree normally
-- land together, so that is the common case, not an edge case.
--
-- So the comment scan stages this batch's created comments into a per-transaction temp
-- table, and a SECOND statement resolves communities over stage + registry with a
-- recursive walk that follows in-batch parent chains to any depth. Staging off
-- `classified` rather than re-scanning the op stream is what keeps this to zero extra
-- scans AND reuses the create-vs-edit decision instead of re-deriving it — re-deriving
-- it independently is exactly how issues #13/#42/#45 happened.
--
-- The stage holds ONE ROW PER CREATION EVENT, keyed by the operation id. Any coarser
-- grain silently merges creations that belong in different buckets, and every such
-- merge was a real bug:
--   * a key created as a ROOT, deleted, and re-created as a REPLY on the same day —
--     this exists on mainnet (testing001/'testing6', blocks 4010780 / 4011017 / 4011023,
--     all 2016-08-12) — was counted twice as a reply and never as a post, so the
--     endpoint's buckets stopped summing to get_account_content_stats;
--   * a key created outside a community and re-created inside one (or vice versa) on the
--     same day had BOTH creations credited to the community.
-- Per-event staging also lets inheritance be resolved at the child's own point in time
-- rather than against the parent's end-of-batch state.
--
-- Temp + ON COMMIT DROP is the same per-batch scratch pattern as
-- haf_stats_batch_authored_ops (process_block_range.sql): no WAL, no bloat, and the
-- rebuild script's one-transaction-per-batch loop cleans up after itself.
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS haf_stats_app.prepare_community_batch_stage;
CREATE OR REPLACE FUNCTION haf_stats_app.prepare_community_batch_stage()
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    -- Probe first rather than leaning on IF NOT EXISTS: the tables survive for the life of
    -- the transaction, so a multi-batch rebuild loop would otherwise emit one "already
    -- exists, skipping" NOTICE per batch. Same guard shape as prepare_batch_authored_ops.
    IF TO_REGCLASS('pg_temp.haf_stats_community_batch_stage') IS NOT NULL THEN
        TRUNCATE haf_stats_community_batch_stage;
        TRUNCATE haf_stats_community_batch_removed;
        RETURN;
    END IF;

    CREATE TEMP TABLE haf_stats_community_batch_stage (
        -- The creation's operation id. One row per CREATION EVENT, never per key or per
        -- day: see the header above for the merges this prevents. It also orders events,
        -- which is what makes point-in-time inheritance possible.
        id BIGINT PRIMARY KEY,
        author_id INT NOT NULL,
        permlink TEXT NOT NULL,
        -- NULL for a root post; otherwise the parent comment's key.
        parent_author_id INT,
        parent_permlink TEXT,
        is_root BOOLEAN NOT NULL,
        day DATE NOT NULL,
        -- The community this creation addressed DIRECTLY: set only for a root post whose
        -- category is a registered community. Replies inherit instead.
        own_community TEXT
    ) ON COMMIT DROP;

    -- Both walk directions are index lookups; without these the resolver re-scans the
    -- whole stage once per recursion level.
    CREATE INDEX ON haf_stats_community_batch_stage (author_id, permlink, id);
    CREATE INDEX ON haf_stats_community_batch_stage (parent_author_id, parent_permlink, id);

    -- Communities of comments this batch DELETED, captured before the row disappears.
    -- A reply created earlier in the same batch than its parent's deletion still belongs
    -- to that parent's community, but by the time the resolver runs the registry row is
    -- already gone.
    CREATE TEMP TABLE haf_stats_community_batch_removed (
        author_id INT NOT NULL,
        permlink TEXT NOT NULL,
        community TEXT,
        PRIMARY KEY (author_id, permlink)
    ) ON COMMIT DROP;
END;
$$;

-- Resolve every staged creation's community, then write both outputs. Runs as its own
-- statement AFTER the comment scan, so this batch's rows are already in comment_registry
-- (with community still NULL) — which is why the earlier-batch base case below must
-- exclude parents that have a staged creation of their own, or an in-batch parent would
-- resolve to its own not-yet-computed NULL.
DROP FUNCTION IF EXISTS haf_stats_app.resolve_community_batch;
CREATE OR REPLACE FUNCTION haf_stats_app.resolve_community_batch()
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
BEGIN

WITH RECURSIVE resolved AS (
    -- Base 1: root creations. own_community is already the answer (NULL when the category
    -- is not a registered community).
    SELECT s.id, s.author_id, s.permlink, s.own_community AS community
    FROM haf_stats_community_batch_stage s
    WHERE s.is_root
    UNION ALL
    -- Base 2: replies with no staged creation of their parent BEFORE them, so the parent
    -- dates from an earlier batch: take its stored community, or the value captured just
    -- before this batch deleted it.
    SELECT s.id, s.author_id, s.permlink, COALESCE(r.community, rm.community)
    FROM haf_stats_community_batch_stage s
    LEFT JOIN haf_stats_backend.comment_registry r
        ON r.author_id = s.parent_author_id AND r.permlink = s.parent_permlink
    LEFT JOIN haf_stats_community_batch_removed rm
        ON rm.author_id = s.parent_author_id AND rm.permlink = s.parent_permlink
    WHERE NOT s.is_root
      AND NOT EXISTS (
          SELECT 1
          FROM haf_stats_community_batch_stage p
          WHERE p.author_id = s.parent_author_id
            AND p.permlink = s.parent_permlink
            AND p.id < s.id
      )
    UNION ALL
    -- Recursive: replies inherit from the parent creation that was LIVE when the reply was
    -- made - the parent's latest staged creation before this reply, not its end-of-batch
    -- state. A parent deleted and re-created into another community mid-batch therefore
    -- does not retroactively move the replies that were made under the earlier one.
    -- Terminates: every step strictly increases id and the parent relation is a forest.
    SELECT s.id, s.author_id, s.permlink, res.community
    FROM resolved res
    JOIN haf_stats_community_batch_stage s
        ON s.parent_author_id = res.author_id
       AND s.parent_permlink = res.permlink
       AND s.id > res.id
    WHERE NOT s.is_root
      AND NOT EXISTS (
          SELECT 1
          FROM haf_stats_community_batch_stage p
          WHERE p.author_id = s.parent_author_id
            AND p.permlink = s.parent_permlink
            AND p.id < s.id
            AND p.id > res.id
      )
),
-- The key's state after this batch is its LAST creation's community. Written even when
-- NULL: a comment re-created outside any community must CLEAR the stored value, or the
-- whole reply subtree beneath it keeps inheriting a community it no longer belongs to.
final_state AS (
    SELECT DISTINCT ON (author_id, permlink) author_id, permlink, community
    FROM resolved
    ORDER BY author_id, permlink, id DESC
),
mark_registry AS (
    UPDATE haf_stats_backend.comment_registry r
    SET community = f.community
    FROM final_state f
    WHERE r.author_id = f.author_id
      AND r.permlink = f.permlink
      AND r.community IS DISTINCT FROM f.community
)
-- Every creation is bucketed by the community IT went to: for a root that is its own
-- category, for a reply the community it inherited at that moment. COUNT(*) FILTER is 0
-- (never NULL) for an empty filter, unlike SUM.
INSERT INTO haf_stats_backend.account_community_daily AS acd
    (account_id, day, community, posts, comments)
SELECT
    s.author_id,
    s.day,
    res.community,
    COUNT(*) FILTER (WHERE s.is_root)::INT,
    COUNT(*) FILTER (WHERE NOT s.is_root)::INT
FROM resolved res
JOIN haf_stats_community_batch_stage s ON s.id = res.id
WHERE res.community IS NOT NULL
GROUP BY s.author_id, s.day, res.community
ON CONFLICT (account_id, day, community) DO UPDATE SET
    posts    = acd.posts    + EXCLUDED.posts,
    comments = acd.comments + EXCLUDED.comments;

END;
$$;

-- ---------------------------------------------------------------------------
-- Rollup refresh (feeds get_network_vote_stats)
--
-- Recomputes network_vote_period_counts for every day/week/month period touched
-- by [_lo, _hi], exactly (re-aggregates network_vote_daily counters +
-- network_voter_daily voter set). Passing NULL _hi keeps the old full-refresh
-- behavior from _lo forward for one-time repairs on already-synced nodes. Daily
-- unique_voters needs no DISTINCT (the (day, voter) PK already gives one row per
-- voter per day, so COUNT(*)); week/month need COUNT(DISTINCT voter_id). Counters
-- come from the additive table, voters from the membership table, FULL JOIN per
-- period so a period present in only one table is still written.
-- ---------------------------------------------------------------------------

-- A previous app version defined this as a 1-argument function. An in-place upgrade runs
-- CREATE OR REPLACE for the 2-arg form below but leaves that legacy 1-arg overload in
-- place, and a 1-arg call would then be ambiguous between them ("function ... is not
-- unique"). Drop the legacy signature so only the single 2-arg form (with a defaulted
-- _hi) remains; 1-arg callers (install_app.sh full refresh) resolve to it unambiguously.
DROP FUNCTION IF EXISTS haf_stats_app.refresh_network_vote_periods(DATE);

CREATE OR REPLACE FUNCTION haf_stats_app.refresh_network_vote_periods(
    _lo DATE,
    _hi DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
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
    -- day: distinct-per-day unique_voters == row count of the (day, voter) PK
    INSERT INTO haf_stats_backend.network_vote_period_counts
        (period_type, period, upvotes, downvotes, unvotes, self_votes, unique_voters)
    SELECT 'day', COALESCE(c.period, v.period),
           COALESCE(c.upvotes, 0), COALESCE(c.downvotes, 0), COALESCE(c.unvotes, 0),
           COALESCE(c.self_votes, 0), COALESCE(v.voters, 0)
    FROM (
        SELECT day AS period, upvotes, downvotes, unvotes, self_votes
        FROM haf_stats_backend.network_vote_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
    ) c
    FULL JOIN (
        SELECT day AS period, COUNT(*) AS voters
        FROM haf_stats_backend.network_voter_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
        GROUP BY day
    ) v ON v.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        upvotes = EXCLUDED.upvotes, downvotes = EXCLUDED.downvotes,
        unvotes = EXCLUDED.unvotes, self_votes = EXCLUDED.self_votes,
        unique_voters = EXCLUDED.unique_voters;

    -- week
    INSERT INTO haf_stats_backend.network_vote_period_counts
        (period_type, period, upvotes, downvotes, unvotes, self_votes, unique_voters)
    SELECT 'week', COALESCE(c.period, v.period),
           COALESCE(c.upvotes, 0), COALESCE(c.downvotes, 0), COALESCE(c.unvotes, 0),
           COALESCE(c.self_votes, 0), COALESCE(v.voters, 0)
    FROM (
        SELECT DATE_TRUNC('week', day)::DATE AS period,
               SUM(upvotes) AS upvotes, SUM(downvotes) AS downvotes,
               SUM(unvotes) AS unvotes, SUM(self_votes) AS self_votes
        FROM haf_stats_backend.network_vote_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1
    ) c
    FULL JOIN (
        SELECT DATE_TRUNC('week', day)::DATE AS period, COUNT(DISTINCT voter_id) AS voters
        FROM haf_stats_backend.network_voter_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1
    ) v ON v.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        upvotes = EXCLUDED.upvotes, downvotes = EXCLUDED.downvotes,
        unvotes = EXCLUDED.unvotes, self_votes = EXCLUDED.self_votes,
        unique_voters = EXCLUDED.unique_voters;

    -- month
    INSERT INTO haf_stats_backend.network_vote_period_counts
        (period_type, period, upvotes, downvotes, unvotes, self_votes, unique_voters)
    SELECT 'month', COALESCE(c.period, v.period),
           COALESCE(c.upvotes, 0), COALESCE(c.downvotes, 0), COALESCE(c.unvotes, 0),
           COALESCE(c.self_votes, 0), COALESCE(v.voters, 0)
    FROM (
        SELECT DATE_TRUNC('month', day)::DATE AS period,
               SUM(upvotes) AS upvotes, SUM(downvotes) AS downvotes,
               SUM(unvotes) AS unvotes, SUM(self_votes) AS self_votes
        FROM haf_stats_backend.network_vote_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1
    ) c
    FULL JOIN (
        SELECT DATE_TRUNC('month', day)::DATE AS period, COUNT(DISTINCT voter_id) AS voters
        FROM haf_stats_backend.network_voter_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1
    ) v ON v.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        upvotes = EXCLUDED.upvotes, downvotes = EXCLUDED.downvotes,
        unvotes = EXCLUDED.unvotes, self_votes = EXCLUDED.self_votes,
        unique_voters = EXCLUDED.unique_voters;
END;
$$;

-- ---------------------------------------------------------------------------
-- Rollup refresh (feeds get_network_content_volume)
--
-- Recomputes network_content_period_counts for every day/week/month period touched by
-- [_lo, _hi], exactly (re-aggregates network_content_daily counters + network_author_daily
-- author set). Direct sibling of refresh_network_vote_periods above: posts/comments come
-- from the additive counter table, unique_authors from the (day, author) membership. Daily
-- unique_authors needs no DISTINCT (the (day, author) PK gives one row per author per day,
-- so COUNT(*)); week/month need COUNT(DISTINCT author_id). FULL JOIN per period so a period
-- present in only one table is still written. Passing NULL _hi keeps the full-refresh-from-
-- _lo behaviour for one-time backfills on already-synced nodes.
-- ---------------------------------------------------------------------------

-- Drop the legacy 1-arg signature (see refresh_network_vote_periods) so a 1-arg call
-- resolves unambiguously to the 2-arg form below.
DROP FUNCTION IF EXISTS haf_stats_app.refresh_network_content_periods(DATE);

CREATE OR REPLACE FUNCTION haf_stats_app.refresh_network_content_periods(
    _lo DATE,
    _hi DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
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
    -- day: distinct-per-day unique_authors == row count of the (day, author) PK
    INSERT INTO haf_stats_backend.network_content_period_counts
        (period_type, period, posts, comments, unique_authors)
    SELECT 'day', COALESCE(c.period, a.period),
           COALESCE(c.posts, 0), COALESCE(c.comments, 0), COALESCE(a.authors, 0)
    FROM (
        SELECT day AS period, posts, comments
        FROM haf_stats_backend.network_content_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
    ) c
    FULL JOIN (
        SELECT day AS period, COUNT(*) AS authors
        FROM haf_stats_backend.network_author_daily
        WHERE day >= _lo
          AND (_hi IS NULL OR day <= _hi)
        GROUP BY day
    ) a ON a.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        posts = EXCLUDED.posts, comments = EXCLUDED.comments,
        unique_authors = EXCLUDED.unique_authors;

    -- week
    INSERT INTO haf_stats_backend.network_content_period_counts
        (period_type, period, posts, comments, unique_authors)
    SELECT 'week', COALESCE(c.period, a.period),
           COALESCE(c.posts, 0), COALESCE(c.comments, 0), COALESCE(a.authors, 0)
    FROM (
        SELECT DATE_TRUNC('week', day)::DATE AS period,
               SUM(posts) AS posts, SUM(comments) AS comments
        FROM haf_stats_backend.network_content_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1
    ) c
    FULL JOIN (
        SELECT DATE_TRUNC('week', day)::DATE AS period, COUNT(DISTINCT author_id) AS authors
        FROM haf_stats_backend.network_author_daily
        WHERE day >= _week_lo
          AND (_week_hi IS NULL OR day < _week_hi)
        GROUP BY 1
    ) a ON a.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        posts = EXCLUDED.posts, comments = EXCLUDED.comments,
        unique_authors = EXCLUDED.unique_authors;

    -- month
    INSERT INTO haf_stats_backend.network_content_period_counts
        (period_type, period, posts, comments, unique_authors)
    SELECT 'month', COALESCE(c.period, a.period),
           COALESCE(c.posts, 0), COALESCE(c.comments, 0), COALESCE(a.authors, 0)
    FROM (
        SELECT DATE_TRUNC('month', day)::DATE AS period,
               SUM(posts) AS posts, SUM(comments) AS comments
        FROM haf_stats_backend.network_content_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1
    ) c
    FULL JOIN (
        SELECT DATE_TRUNC('month', day)::DATE AS period, COUNT(DISTINCT author_id) AS authors
        FROM haf_stats_backend.network_author_daily
        WHERE day >= _month_lo
          AND (_month_hi IS NULL OR day < _month_hi)
        GROUP BY 1
    ) a ON a.period = c.period
    ON CONFLICT (period_type, period) DO UPDATE SET
        posts = EXCLUDED.posts, comments = EXCLUDED.comments,
        unique_authors = EXCLUDED.unique_authors;
END;
$$;

-- ---------------------------------------------------------------------------
-- Rollup refresh (feeds get_network_engagement)
--
-- Two entry points that maintain engagement_period_counts:
--   refresh_engagement_full()     — rebuild everything. Install-time backfill on an already-synced
--                                   node + manual repairs. Clears the rollup, stages every
--                                   creation-day, and delegates to refresh_engagement_touched (so the
--                                   roll-up logic lives once). Costs two post_engagement scans (one
--                                   to stage the distinct days, one in touched to recompute them) vs
--                                   the endpoint/hot path's zero - acceptable for a one-time backfill.
--   refresh_engagement_touched()  — forward path, called on the ~1200-block boundary: recompute the
--                                   'day' rows for the creation-days staged in
--                                   engagement_touched_days, re-roll their week/month periods from
--                                   those 'day' rows, then drain the staging set.
-- Both roll week/month by summing the rollup's own 'day' slice (~one row per day) rather than
-- re-scanning the millions-of-rows post set per period.
--
-- The 'day' rows come from post_engagement on the internal content source, and from hivemind on
-- the hivemind source (refresh_engagement_days_from_hivemind), which already holds every post,
-- reply and vote; post_engagement is not written there. What hivemind gives for post_engagement's
-- counts:
--   * the post set and post_day: a root post's (author, permlink) dated by the block of its FIRST
--     root creation -- exact;
--   * reply_count: direct replies created under any root incarnation of that key from its first
--     root creation on, deleted ones included -- exact (hive_posts keeps a deleted reply's row);
--   * the vote count: post_engagement_votes counts vote ops with a non-zero weight. hive_votes keeps one row
--     per (voter, post) with its current vote_percent and num_changes (vote ops after the first),
--     so the count is each row's 1 + num_changes, less one where the vote now stands at 0%. That
--     is exact unless a voter unvoted and then voted again (each such unvote counts here) or
--     hivemind dropped a vote cast on an earlier incarnation of a re-created post. Measured on
--     steem-20 (README, "Content source"): within 0.05% of post_engagement's sum_votes per day.
-- The counts are hivemind's as of its head, which is never behind the processor's (the content
-- source waits for it), so a refresh may already include a vote or reply from a block the
-- processor has yet to reach; that block re-stages the day, so the next refresh restates it.
--
-- So on the hivemind source a refresh reads hivemind only after a hivemind check in its own
-- transaction (#118, #126): inside a batch after process_content_stats' guard,
-- wait_for_hivemind, and outside one only once hivemind_unusable_reason() finds hivemind usable
-- through every processed block. Where that order cannot be kept -- the deferred drain at the
-- start of a batch (run_deferred_rollup_refreshes, db/deferred_rollup_refreshes.sql), whose
-- hive_posts locks would be held through the later guard (the block drivers' pre-check, #123,
-- makes the guard return at once, but it still waits if hivemind goes back), or an install while
-- hivemind is behind -- the drain is recorded in deferred_rollup_refreshes as
-- 'engagement_after_hivemind_wait', with the creation-days left staged, and the next batch's
-- process_content_stats runs it after the guard (drain_deferred_engagement_refresh).
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS haf_stats_app.refresh_engagement_full;
CREATE OR REPLACE FUNCTION haf_stats_app.refresh_engagement_full()
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _unusable TEXT;
BEGIN
    -- Rebuild from scratch: clear the rollup, stage every creation-day, then let the touched path
    -- (which computes the 'day' rows and rolls week/month from them) fill it all. Keeps the
    -- day/week/month roll-up SQL in one place (refresh_engagement_touched).
    TRUNCATE haf_stats_backend.engagement_period_counts;

    -- On the hivemind source every day with a post creation: a day whose posts are all
    -- re-creations stages, computes no 'day' row, and leaves nothing behind after the TRUNCATE.
    IF haf_stats_app.content_source() = 'hivemind' THEN
        INSERT INTO haf_stats_backend.engagement_touched_days (day)
        SELECT ncd.day FROM haf_stats_backend.network_content_daily AS ncd
        WHERE ncd.posts > 0
        ON CONFLICT (day) DO NOTHING;

        -- Not over blocks hivemind has yet to write: left to the next batch, which starts only
        -- once hivemind has reached it.
        _unusable := haf_stats_app.hivemind_unusable_reason();
        IF _unusable IS NOT NULL THEN
            INSERT INTO haf_stats_app.deferred_rollup_refreshes (processor, dirty_from)
            SELECT 'engagement_after_hivemind_wait', MIN(t.day)
            FROM haf_stats_backend.engagement_touched_days AS t
            HAVING COUNT(*) > 0
            ON CONFLICT (processor) DO NOTHING;
            RAISE NOTICE 'haf_stats: engagement_period_counts is computed by the next batch, once hivemind has reached it: %', _unusable;
            RETURN;
        END IF;
    ELSE
        INSERT INTO haf_stats_backend.engagement_touched_days (day)
        SELECT DISTINCT post_day FROM haf_stats_backend.post_engagement
        ON CONFLICT (day) DO NOTHING;
    END IF;

    PERFORM haf_stats_app.refresh_engagement_touched();
END;
$$;

-- NULL when hivemind is usable through every block haf_stats has processed -- what
-- wait_for_hivemind would return at once for -- and otherwise wait_for_hivemind's reason. Never
-- waits, so a caller outside the block path can tell whether it may read hivemind now.
DROP FUNCTION IF EXISTS haf_stats_app.hivemind_unusable_reason;
CREATE OR REPLACE FUNCTION haf_stats_app.hivemind_unusable_reason()
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    _timeout CONSTANT TEXT := current_setting('haf_stats.hivemind_wait_timeout', TRUE);
BEGIN
    PERFORM set_config('haf_stats.hivemind_wait_timeout', '0', TRUE);
    BEGIN
        PERFORM haf_stats_app.wait_for_hivemind(
            (SELECT GREATEST(COALESCE(MAX(s.last_processed_block), 0), 1) FROM haf_stats_app.app_status AS s));
    EXCEPTION WHEN raise_exception THEN
        PERFORM set_config('haf_stats.hivemind_wait_timeout', COALESCE(_timeout, ''), TRUE);
        RETURN SQLERRM;
    END;
    PERFORM set_config('haf_stats.hivemind_wait_timeout', COALESCE(_timeout, ''), TRUE);
    RETURN NULL;
END;
$$;

-- The engagement drain recorded for after a hivemind wait (see the section header), in the batch:
-- called by process_content_stats_range on the hivemind source, after process_content_stats'
-- wait. Clears the record and drains engagement_touched_days; a no-op when nothing is recorded.
DROP FUNCTION IF EXISTS haf_stats_app.drain_deferred_engagement_refresh;
CREATE OR REPLACE FUNCTION haf_stats_app.drain_deferred_engagement_refresh()
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    DELETE FROM haf_stats_app.deferred_rollup_refreshes WHERE processor = 'engagement_after_hivemind_wait';
    IF FOUND THEN
        PERFORM haf_stats_app.refresh_engagement_touched();
    END IF;
END;
$$;

-- The same drain outside a batch (install_app.sh through run_deferred_rollup_refreshes_past_massive,
-- or a sync stopped short of its first live batch), when hivemind is usable through the processed
-- blocks now; otherwise it stays recorded for the next batch. Never waits.
DROP FUNCTION IF EXISTS haf_stats_app.run_deferred_engagement_refresh;
CREATE OR REPLACE FUNCTION haf_stats_app.run_deferred_engagement_refresh()
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _unusable TEXT;
    _t TIMESTAMPTZ := clock_timestamp();
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM haf_stats_app.deferred_rollup_refreshes AS d
        WHERE d.processor = 'engagement_after_hivemind_wait'
    ) THEN
        RETURN;
    END IF;
    _unusable := haf_stats_app.hivemind_unusable_reason();
    IF _unusable IS NOT NULL THEN
        RAISE NOTICE 'haf_stats: the deferred engagement refresh runs on the next batch, once hivemind has reached it: %', _unusable;
        RETURN;
    END IF;
    PERFORM haf_stats_app.drain_deferred_engagement_refresh();
    IF current_setting('haf_stats.processor_timings', TRUE) = 'on' THEN
        PERFORM haf_stats_app.report_deferred_refresh_timing('refresh_engagement_touched', NULL, NULL, _t);
    END IF;
END;
$$;

DROP FUNCTION IF EXISTS haf_stats_app.refresh_engagement_touched;
CREATE OR REPLACE FUNCTION haf_stats_app.refresh_engagement_touched()
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    -- The days process_content_votes touched join the rest here, where neither processor runs.
    WITH moved AS (
        DELETE FROM haf_stats_backend.engagement_vote_touched_days RETURNING day
    )
    INSERT INTO haf_stats_backend.engagement_touched_days (day)
    SELECT day FROM moved
    ON CONFLICT (day) DO NOTHING;

    -- Nothing mutated since the last refresh -> nothing to do (cheap common case for a LIVE
    -- batch on the boundary that produced no comments/votes).
    IF NOT EXISTS (SELECT 1 FROM haf_stats_backend.engagement_touched_days) THEN
        RETURN;
    END IF;

    -- 1. Recompute the 'day' rollup rows for exactly the touched creation-days. A day is only
    -- staged when a post first created that day was inserted or had its vote/reply count changed,
    -- and posts are never removed (neither post_engagement rows nor hive_posts rows), so every
    -- touched day still has >= 1 post - a 'day' row can only need upsert, never removal.
    IF haf_stats_app.content_source() = 'hivemind' THEN
        PERFORM haf_stats_app.refresh_engagement_days_from_hivemind();
    ELSE
        -- Each touched day is an idx_pe_post_day range; a post without a vote row has 0 votes.
        INSERT INTO haf_stats_backend.engagement_period_counts
            (period_type, period, total_posts, sum_votes, sum_replies, zero_vote_posts, zero_comment_posts)
        SELECT 'day', pe.post_day,
               COUNT(*),
               COALESCE(SUM(pv.vote_count), 0),
               SUM(pe.reply_count),
               COUNT(*) FILTER (WHERE pv.vote_count IS NULL),
               COUNT(*) FILTER (WHERE pe.reply_count = 0)
        FROM haf_stats_backend.post_engagement pe
        LEFT JOIN haf_stats_backend.post_engagement_votes pv
            ON pv.author_id = pe.author_id AND pv.permlink = pe.permlink
        WHERE pe.post_day IN (SELECT day FROM haf_stats_backend.engagement_touched_days)
        GROUP BY pe.post_day
        ON CONFLICT (period_type, period) DO UPDATE SET
            total_posts = EXCLUDED.total_posts, sum_votes = EXCLUDED.sum_votes,
            sum_replies = EXCLUDED.sum_replies, zero_vote_posts = EXCLUDED.zero_vote_posts,
            zero_comment_posts = EXCLUDED.zero_comment_posts;
    END IF;

    -- 2. Re-roll every week/month a touched day falls in by summing the rollup's own 'day' rows for
    -- that period - ALL of the period's days, not just the touched ones, so the totals stay exact
    -- even when only some of the period's days changed this window. The 'day' rows read here include
    -- the ones just upserted in step 1 (a later statement in the same function sees them); reading
    -- and writing engagement_period_counts in one statement is safe because the SELECT filters
    -- period_type = 'day' while the INSERT only writes 'week'/'month' rows.
    INSERT INTO haf_stats_backend.engagement_period_counts
        (period_type, period, total_posts, sum_votes, sum_replies, zero_vote_posts, zero_comment_posts)
    SELECT 'week', DATE_TRUNC('week', d.period)::DATE,
           SUM(d.total_posts), SUM(d.sum_votes), SUM(d.sum_replies),
           SUM(d.zero_vote_posts), SUM(d.zero_comment_posts)
    FROM haf_stats_backend.engagement_period_counts d
    WHERE d.period_type = 'day'
      AND DATE_TRUNC('week', d.period)::DATE IN (
          SELECT DISTINCT DATE_TRUNC('week', day)::DATE FROM haf_stats_backend.engagement_touched_days)
    GROUP BY 2   -- col 1 is the literal 'week'; group by the truncated date (col 2)
    ON CONFLICT (period_type, period) DO UPDATE SET
        total_posts = EXCLUDED.total_posts, sum_votes = EXCLUDED.sum_votes,
        sum_replies = EXCLUDED.sum_replies, zero_vote_posts = EXCLUDED.zero_vote_posts,
        zero_comment_posts = EXCLUDED.zero_comment_posts;

    INSERT INTO haf_stats_backend.engagement_period_counts
        (period_type, period, total_posts, sum_votes, sum_replies, zero_vote_posts, zero_comment_posts)
    SELECT 'month', DATE_TRUNC('month', d.period)::DATE,
           SUM(d.total_posts), SUM(d.sum_votes), SUM(d.sum_replies),
           SUM(d.zero_vote_posts), SUM(d.zero_comment_posts)
    FROM haf_stats_backend.engagement_period_counts d
    WHERE d.period_type = 'day'
      AND DATE_TRUNC('month', d.period)::DATE IN (
          SELECT DISTINCT DATE_TRUNC('month', day)::DATE FROM haf_stats_backend.engagement_touched_days)
    GROUP BY 2   -- col 1 is the literal 'month'; group by the truncated date (col 2)
    ON CONFLICT (period_type, period) DO UPDATE SET
        total_posts = EXCLUDED.total_posts, sum_votes = EXCLUDED.sum_votes,
        sum_replies = EXCLUDED.sum_replies, zero_vote_posts = EXCLUDED.zero_vote_posts,
        zero_comment_posts = EXCLUDED.zero_comment_posts;

    DELETE FROM haf_stats_backend.engagement_touched_days;
END;
$$;

-- Step 1 of refresh_engagement_touched on the hivemind source: the 'day' rows of the touched
-- creation-days, from hive_posts and hive_votes (see the section header for what each count is).
-- Its own plpgsql function so that an install without hivemind_app never plans a statement that
-- names it.
DROP FUNCTION IF EXISTS haf_stats_app.refresh_engagement_days_from_hivemind;
CREATE OR REPLACE FUNCTION haf_stats_app.refresh_engagement_days_from_hivemind()
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
BEGIN
    INSERT INTO haf_stats_backend.engagement_period_counts
        (period_type, period, total_posts, sum_votes, sum_replies, zero_vote_posts, zero_comment_posts)
    WITH day_blocks AS MATERIALIZED (
        -- Each day's block range: its first and last block time through hafd.blocks' created_at
        -- index, then the blocks stamped with exactly that time. A MIN(num) over a created_at
        -- RANGE is planned as a walk of the primary key instead, tens of seconds per day.
        SELECT
            t.day,
            (SELECT MIN(b.num) FROM hafd.blocks AS b
             WHERE b.created_at = (SELECT MIN(f.created_at) FROM hafd.blocks AS f WHERE f.created_at >= t.day)) AS lo,
            (SELECT MAX(b.num) FROM hafd.blocks AS b
             WHERE b.created_at = (SELECT MAX(l.created_at) FROM hafd.blocks AS l WHERE l.created_at < t.day + 1)) AS hi
        FROM haf_stats_backend.engagement_touched_days AS t
    ),
    -- Every creation of those days, read by block_num_created alone: MATERIALIZED keeps the
    -- depth = 0 filter below out of this scan, where the planner would AND in hivemind's index on
    -- depth (every root post of the chain) at a cost of most of a second per day.
    created AS MATERIALIZED (
        SELECT d.day, hp.id, hp.author_id, hp.permlink_id, hp.block_num_created, hp.depth
        FROM day_blocks AS d
        JOIN hivemind_app.hive_posts AS hp ON hp.block_num_created BETWEEN d.lo AND d.hi
    ),
    -- The posts of those days: each key's first root creation. A later root creation of the same
    -- key is a re-creation, which keeps the first one's day. A scalar subquery, one probe of the
    -- key's few rows each: as NOT EXISTS the planner hash-anti-joins every root post of the chain.
    posts AS (
        SELECT c.day, c.author_id, c.permlink_id, c.block_num_created
        FROM created AS c
        WHERE c.depth = 0
          -- Row 0 is hivemind's placeholder parent of every root post, not a creation.
          AND c.id > 0
          AND c.block_num_created = (
              SELECT MIN(e.block_num_created) FROM hivemind_app.hive_posts AS e
              WHERE e.author_id = c.author_id AND e.permlink_id = c.permlink_id AND e.depth = 0
          )
    ),
    per_post AS (
        SELECT
            p.day,
            (SELECT COALESCE(SUM(1 + v.num_changes) - COUNT(*) FILTER (WHERE v.vote_percent = 0), 0)
             FROM hivemind_app.hive_posts AS i
             JOIN hivemind_app.hive_votes AS v ON v.post_id = i.id
             WHERE i.author_id = p.author_id AND i.permlink_id = p.permlink_id
               AND i.block_num_created >= p.block_num_created) AS votes,
            -- A direct reply shares its parent's root, which is the parent itself for a root
            -- incarnation; root_id, unlike parent_id, has an index that keeps deleted replies.
            (SELECT COUNT(*)
             FROM hivemind_app.hive_posts AS i
             JOIN hivemind_app.hive_posts AS r ON r.root_id = i.root_id AND r.parent_id = i.id
             WHERE i.author_id = p.author_id AND i.permlink_id = p.permlink_id
               AND i.block_num_created >= p.block_num_created) AS replies
        FROM posts AS p
    )
    SELECT 'day', pp.day,
           COUNT(*),
           SUM(pp.votes),
           SUM(pp.replies),
           COUNT(*) FILTER (WHERE pp.votes = 0),
           COUNT(*) FILTER (WHERE pp.replies = 0)
    FROM per_post AS pp
    GROUP BY pp.day
    ON CONFLICT (period_type, period) DO UPDATE SET
        total_posts = EXCLUDED.total_posts, sum_votes = EXCLUDED.sum_votes,
        sum_replies = EXCLUDED.sum_replies, zero_vote_posts = EXCLUDED.zero_vote_posts,
        zero_comment_posts = EXCLUDED.zero_comment_posts;
END;
$$;

-- The hivemind source's counterpart of the processor's post_engagement staging: records in
-- engagement_touched_days the creation-day of every root post this batch created, replied to or
-- voted on (a vote with a non-zero weight, as post_engagement counts them). A key's day is that of
-- its first root creation in hive_posts; a key that never was a root post stages nothing. Reads
-- the batch's stages (haf_stats_batch_creations, haf_stats_batch_ops), so it runs inside
-- process_content_rollup, after it fills them.
DROP FUNCTION IF EXISTS haf_stats_app.stage_engagement_days_from_hivemind;
CREATE OR REPLACE FUNCTION haf_stats_app.stage_engagement_days_from_hivemind()
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
BEGIN
    INSERT INTO haf_stats_backend.engagement_touched_days (day)
    WITH engaged AS (
        SELECT hp.author_id, hp.permlink_id
        FROM haf_stats_batch_creations AS c
        JOIN hivemind_app.hive_posts AS hp ON hp.id = c.id
        WHERE c.parent_author = ''
        UNION
        SELECT pp.author_id, pp.permlink_id
        FROM haf_stats_batch_creations AS c
        JOIN hivemind_app.hive_posts AS hp ON hp.id = c.id
        JOIN hivemind_app.hive_posts AS pp ON pp.id = hp.parent_id
        WHERE c.parent_author <> ''
        UNION
        SELECT ha.id, pd.id
        FROM (
            SELECT DISTINCT ov.body_value ->> 'author' AS author, ov.body_value ->> 'permlink' AS permlink
            FROM haf_stats_batch_ops AS ov
            WHERE ov.op_type_id = 0   -- hive::protocol::vote_operation
              AND (ov.body_value ->> 'weight')::INT <> 0
        ) AS v
        JOIN hivemind_app.hive_accounts AS ha ON ha.name = v.author
        JOIN hivemind_app.hive_permlink_data AS pd ON pd.permlink = v.permlink
    )
    SELECT DISTINCT b.created_at::DATE
    FROM engaged AS e
    CROSS JOIN LATERAL (
        SELECT MIN(r.block_num_created) AS block_num
        FROM hivemind_app.hive_posts AS r
        WHERE r.author_id = e.author_id AND r.permlink_id = e.permlink_id AND r.depth = 0
    ) AS f
    JOIN hafd.blocks AS b ON b.num = f.block_num
    ON CONFLICT (day) DO NOTHING;
END;
$$;

-- Empties post_engagement and post_engagement_votes on a deployment that has switched to the
-- hivemind source -- upgraded
-- from a release that wrote it there, or rebuilt from the internal source -- once
-- engagement_period_counts has been rebuilt from hivemind. Both in the caller's transaction, so a
-- failed rebuild keeps the table. Reports the rollup's all-time totals before and after, the
-- difference the switch made (see "Rollup refresh" above for why votes can differ). A no-op on
-- the internal source and once the table is empty. While hivemind is not usable through the
-- processed blocks (wait_for_hivemind: behind, or in its own massive sync without its indexes) it
-- keeps the table and says so, rather than wait or rebuild over unindexed tables; the next install
-- retires it.
DROP FUNCTION IF EXISTS haf_stats_app.retire_post_engagement;
CREATE OR REPLACE FUNCTION haf_stats_app.retire_post_engagement()
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _size CONSTANT TEXT := pg_size_pretty(pg_total_relation_size('haf_stats_backend.post_engagement')
                                          + pg_total_relation_size('haf_stats_backend.post_engagement_votes'));
    _unusable TEXT;
    _before TEXT;
    _after TEXT;
BEGIN
    IF haf_stats_app.content_source() <> 'hivemind'
       OR NOT EXISTS (SELECT 1 FROM haf_stats_backend.post_engagement) THEN
        RETURN;
    END IF;

    _unusable := haf_stats_app.hivemind_unusable_reason();
    IF _unusable IS NOT NULL THEN
        RAISE NOTICE 'haf_stats: post_engagement (%) kept: hivemind is not usable through the processed blocks yet (%); the next install retires it', _size, _unusable;
        RETURN;
    END IF;

    SELECT format('%s posts, %s votes, %s replies, %s with no vote, %s with no reply',
                  SUM(total_posts), SUM(sum_votes), SUM(sum_replies), SUM(zero_vote_posts), SUM(zero_comment_posts))
    INTO _before
    FROM haf_stats_backend.engagement_period_counts WHERE period_type = 'day';

    PERFORM haf_stats_app.refresh_engagement_full();

    SELECT format('%s posts, %s votes, %s replies, %s with no vote, %s with no reply',
                  SUM(total_posts), SUM(sum_votes), SUM(sum_replies), SUM(zero_vote_posts), SUM(zero_comment_posts))
    INTO _after
    FROM haf_stats_backend.engagement_period_counts WHERE period_type = 'day';

    TRUNCATE haf_stats_backend.post_engagement, haf_stats_backend.post_engagement_votes;
    RAISE NOTICE 'haf_stats: engagement_period_counts rebuilt from hivemind (before: %; after: %); post_engagement and its votes (%) emptied',
        COALESCE(_before, 'empty'), COALESCE(_after, 'empty'), _size;
END;
$$;

-- ---------------------------------------------------------------------------
-- Processor
--
-- Optimisation notes (patterns borrowed from haf_block_explorer / balance_tracker
-- HAF processors, which run over the same high-volume operation stream):
--
--  * Two processors, one statement each, each table written once and by one of them. The
--    comment and vote ops come from the batch's staged rows (prepare_batch_ops,
--    db/process_block_range.sql), each read ONCE into a MATERIALIZED CTE that fans out to
--    every consumer (PG would otherwise inline the CTE and re-read per consumer). In
--    process_content_stats the comment ops feed the comment_registry state, the
--    network_author_daily author set, account_content_daily (the author's posts/comments),
--    post_engagement (new root posts) and the shard contributions: the network_content_daily
--    counters, the parent author's replies_received and the posts' reply counts, which
--    process_content_rollup applies. delete_comment/ineffective_delete ops are read too, but
--    their volume is negligible. In process_content_votes the vote ops feed account_vote_daily
--    (votes_cast/received), the network_voter_daily voter set, post_engagement_votes
--    (per-post vote counts) and the network_vote_daily counters' contributions.
--
--  * Shards. Each processor's group is split into account shards that run at once
--    (db/process_block_range.sql, "Processor groups"; "Shard contributions" above): a shard
--    writes only its accounts' rows, and leaves what another account or a day keys to its
--    group's rollup, which runs once every shard has applied the batch.
--
--  * Why two. Past block 55M the vote ops are most of the work, and the two run at once in
--    the parallel sync (db/process_block_range.sql, "Processor groups"). Nothing the votes
--    write depends on the create-vs-edit state, which is what keeps the comment side whole:
--    it reads comment_registry as it stood before the batch, and a reply's community is its
--    parent's row. So the vote counts have tables of their own, and no row is written by both.
--
--  * Count CREATES, not ops. comment_operation doubles as the edit op: the chain
--    decides create-vs-edit by whether (author, permlink) already exists, and an
--    account's post_count increments only in the create path
--    (comment_evaluator::do_apply). The processor replays exactly that decision
--    via comment_registry — including delete -> re-create (a new comment, counts
--    again) and ineffective deletes (the chain keeps a comment whose delete
--    emitted ineffective_delete_comment_operation; that vop is applied inside the
--    failed delete, so it pairs with the immediately preceding delete op by id).
--    posts / comments / replies_received / unique authors all count actual
--    creations; edits land only in network_content_daily.edits.
--
--  * prepare_batch_ops bounds its read by operation id: hafd.operation_id(b, 0) is the
--    first op id in block b, so the half-open id range [op_id(first,0), op_id(last+1,0))
--    is exactly this block range and range-scans the operations primary key — the
--    canonical haf_block_explorer idiom (process_account_stats.sql,
--    process_block_operations.sql). hive.account_operations_view is no alternative: it is
--    keyed by account_id, so a block-range scan there is a full seq scan — see
--    process_account_cohorts (#21) — and the roles (voter vs author, author vs
--    parent_author) are only in the op body anyway.
--
--  * Resolve hafd.accounts AFTER pre-aggregation. We GROUP BY account name + day
--    inside the CTE first, then join hafd.accounts on the (much smaller) aggregated
--    set, instead of probing accounts once per raw operation.
--
--  * GROUP BY collapses duplicates within a batch so the ON CONFLICT DO UPDATE never
--    targets the same (account_id, day) row twice within one statement.
--
--  * Use body_value (the op 'value' object) directly rather than body -> 'value'.
--
--  * jit = OFF: these are short, index-driven per-batch statements where JIT
--    compilation is pure overhead.
-- ---------------------------------------------------------------------------

-- Recurrence guard for issue #42. Every counter of both processors accumulates additively
-- (network_content_daily, account_content_daily, network_vote_daily, account_vote_daily), so
-- replaying an already-counted block range silently doubles it — that is exactly how #42
-- happened. The haf_stats HAF context is NON-FORKING (hive.app_context_set_non_forking,
-- haf_stats_app.sql), so blocks are delivered strictly forward and never re-delivered
-- by a reorg: the block path is the only caller (process_block_range <- main, or <-
-- process_blocks under the HAF driver) and always passes _first_block = last_processed_block + 1.
-- Any range overlapping the high-water mark is therefore an out-of-band reprocess, and
-- reprocessing is never what the caller wants here. Refuse it instead of silently double-counting.
DROP FUNCTION IF EXISTS haf_stats_app.refuse_content_reprocess;
CREATE OR REPLACE FUNCTION haf_stats_app.refuse_content_reprocess(
    _processor TEXT,
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    _high_water INT;
BEGIN
    SELECT COALESCE(MAX(last_processed_block), 0) INTO _high_water
    FROM haf_stats_app.app_status;

    IF _first_block <= _high_water THEN
        RAISE EXCEPTION '%: refusing to reprocess blocks %..% (already counted through %). Its counters are additive, so this would double-count them (issue #42).',
            _processor, _first_block, _last_block, _high_water
            USING HINT = 'To repair content volume, run scripts/rebuild_content_volume.sh (it TRUNCATEs and replays cleanly). To re-replay from scratch, reset haf_stats_app.app_status.last_processed_block to 0 first.';
    END IF;
END;
$$;

-- The batch's comment ops, and with _votes (the default, as a direct call makes it) first its
-- vote ops (process_content_votes), so that a call applies the whole batch as the one statement
-- did. The content processor group's shards pass FALSE: the votes group applies them.
--
-- _shard, when given, is a shard of the content processor group (content_shards(),
-- db/process_block_range.sql): only the comment ops of the authors whose id is _shard modulo the
-- number of shards, their contributions left for process_content_rollup. NULL is the whole batch,
-- the rollup included.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_stats;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_stats(
    _first_block INT,
    _last_block INT,
    _votes BOOLEAN DEFAULT TRUE,
    _shard INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
BEGIN

PERFORM haf_stats_app.refuse_content_reprocess('process_content_stats', _first_block, _last_block);

-- First, so that this batch's boundary refresh below reads its vote counts.
IF _votes THEN
    PERFORM haf_stats_app.process_content_votes(_first_block, _last_block);
END IF;

-- On the hivemind source no batch may read hive_posts past what hivemind has written, so the
-- whole range waits until hivemind has reached its last block (wait_for_hivemind), and only
-- then reads hivemind's tables; never past it, and never from the other source.
--
-- Both block drivers check that first and retry the range later rather than wait here (#123),
-- so this wait normally returns at once. It stays as the guard for hivemind going back after
-- that check (see wait_for_hivemind).
--
-- Wait first, read after, never the other way round (#118). A wait here sleeps inside the
-- caller's transaction, which keeps every lock it has taken until it commits. hivemind drops
-- hive_posts' foreign keys (ACCESS EXCLUSIVE, no lock_timeout) whenever it enters massive
-- sync -- 101 or more blocks behind -- and its indexes as well at 2,000,000 or more. That is
-- when this waits for it: a lock on hive_posts held through the wait would leave the two
-- waiting on each other for good, with every hive_posts reader queued behind hivemind.
IF haf_stats_app.content_source() = 'hivemind' THEN
    PERFORM haf_stats_app.wait_for_hivemind(_last_block);
    PERFORM haf_stats_app.process_content_stats_range(_first_block, _last_block, TRUE, _shard);
ELSE
    PERFORM haf_stats_app.process_content_stats_range(_first_block, _last_block, FALSE, _shard);
END IF;

IF _shard IS NULL THEN
    PERFORM haf_stats_app.process_content_rollup(_first_block, _last_block);
END IF;

END;
$$;

-- The days a batch refreshes its content and vote rollups from and to, when it crosses a
-- 1200-block (~1h) bucket boundary; NULLs when it does not. Every block processed since the
-- previous refresh lies either in the bucket containing the batch's first block (LIVE batches
-- that did not cross a boundary accumulate there, and can spill into the previous calendar day)
-- or in the batch itself (a MASSIVE catch-up batch may span many buckets); the lower bound
-- reaches back to that bucket's start, ((_first_block - 1) / 1200) * 1200, anchored on
-- _first_block (not _last_block) so coverage stays correct even when a firing batch spans
-- several buckets after a skipped one. See process_active_users for the full rationale.
DROP FUNCTION IF EXISTS haf_stats_app.content_refresh_window;
CREATE OR REPLACE FUNCTION haf_stats_app.content_refresh_window(
    _first_block INT,
    _last_block INT,
    OUT first_day DATE,
    OUT last_day DATE
)
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
    IF (_last_block / 1200) = ((_first_block - 1) / 1200) THEN
        RETURN;
    END IF;
    SELECT created_at::DATE INTO first_day FROM hafd.blocks WHERE num = GREATEST(((_first_block - 1) / 1200) * 1200, 1);
    SELECT created_at::DATE INTO last_day FROM hafd.blocks WHERE num = _last_block;
    -- The bucket's first block and _last_block are already-processed blocks, so their rows
    -- normally exist. Guard the pathological case (a missing hafd.blocks row from a gap or
    -- partial replay): a NULL first day would make the refresh silently roll up nothing, so fall
    -- back to the batch's own first block (always present) to keep the touched days covered.
    IF first_day IS NULL THEN
        SELECT created_at::DATE INTO first_day FROM hafd.blocks WHERE num = _first_block;
    END IF;
END;
$$;

-- One range of process_content_stats, from the given source (see "Content source" above), for the
-- authors of _shard (every author when NULL): each table written once, but what another shard's
-- accounts or a day key, which goes to the shard contributions for process_content_rollup.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_stats_range;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_stats_range(
    _first_block INT,
    _last_block INT,
    _hivemind BOOLEAN,
    _shard INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _shards CONSTANT INT := cardinality(haf_stats_app.content_shards());
    _contributor CONSTANT SMALLINT := COALESCE(_shard, 0);
BEGIN

PERFORM haf_stats_app.prepare_batch_content_ops(_first_block, _last_block);
PERFORM haf_stats_app.prepare_batch_creations(_first_block, _last_block, _hivemind, _shard);

-- Comment ops: ONE statement over the batch's staged ops, each table written once.
--   comment_registry      — live-comment set, the create-vs-edit decision state
--   network_author_daily  — distinct (day, author) set for exact unique authors
--   account_content_daily — author's posts/comments
--   post_engagement       — new root posts; the internal source only, as hivemind holds them on
--                           the other
--   contributions         — per-day counts and new posts' days (content_shard_days), the replies
--                           per parent (content_shard_replies), the created comments and the
--                           communities of the deleted ones (content_shard_creations,
--                           content_shard_removed) for resolve_community_batch()
-- A comment's create-or-edit decision reads only its own comment_registry row and its own ops, so
-- a shard decides its authors' comments as the whole batch would. The ops are the batch's content
-- ops (prepare_batch_content_ops), decoded and their authors resolved once per batch: a shard
-- reads only its authors' rows by their account id.
WITH comment_ops AS MATERIALIZED (
    SELECT
        c.op_id AS id,
        c.author,
        c.author_id,
        c.permlink,
        c.parent_author,
        c.parent_permlink,
        c.day,
        c.block_num
    FROM haf_stats_batch_comment_ops c
    WHERE c.op_type_id = 1   -- hive::protocol::comment_operation
      AND c.author_id IS NOT NULL
      AND (_shard IS NULL OR c.author_id % _shards = _shard)
),
-- delete_comment ops (17) interleaved with ineffective_delete_comment vops (73).
-- The vop is emitted while the failed delete applies, so its id is the very next
-- event for that comment; a delete immediately followed by its vop did nothing.
delete_events AS (
    SELECT
        c.author,
        c.author_id,
        c.permlink,
        c.op_id            AS id,
        c.op_type_id = 73  AS is_vop
    FROM haf_stats_batch_comment_ops c
    WHERE c.op_type_id IN (17, 73)
      AND c.author_id IS NOT NULL
      AND (_shard IS NULL OR c.author_id % _shards = _shard)
),
-- The authors this call applies, each with its account id.
authors AS MATERIALIZED (
    SELECT author, author_id FROM comment_ops
    UNION
    SELECT author, author_id FROM delete_events
),
effective_deletes AS (
    SELECT author, permlink, id
    FROM (
        SELECT
            author,
            permlink,
            id,
            is_vop,
            LEAD(is_vop) OVER (PARTITION BY author, permlink ORDER BY id) AS next_is_vop
        FROM delete_events
    ) d
    WHERE NOT is_vop AND next_is_vop IS DISTINCT FROM TRUE
),
-- Interleave comment + effective-delete events per comment in op order: after a
-- comment op the comment exists (created or edited), after an effective delete
-- it does not. So a comment op is a CREATE iff the previous event is a delete —
-- or it has no previous event in the batch and no registry row from earlier ones.
seq AS (
    SELECT
        id,
        author,
        permlink,
        parent_author,
        parent_permlink,
        day,
        block_num,
        is_comment,
        LAG(is_comment) OVER w  AS prev_is_comment,
        LEAD(id) OVER w IS NULL AS is_last
    FROM (
        SELECT id, author, permlink, parent_author, parent_permlink, day, block_num, TRUE AS is_comment
        FROM comment_ops
        UNION ALL
        SELECT id, author, permlink, NULL, NULL, NULL, NULL, FALSE
        FROM effective_deletes
    ) e
    WINDOW w AS (PARTITION BY author, permlink ORDER BY id)
),
-- One registry probe per distinct comment, not per op.
comment_keys AS (
    SELECT
        k.author,
        k.permlink,
        au.author_id,
        r.author_id IS NOT NULL AS pre_exists
    FROM (SELECT DISTINCT author, permlink FROM seq) k
    JOIN authors au ON au.author = k.author
    LEFT JOIN haf_stats_backend.comment_registry r
        ON r.author_id = au.author_id AND r.permlink = k.permlink
),
classified AS (
    SELECT
        s.id,
        s.parent_author,
        s.parent_permlink,
        s.day,
        s.block_num,
        s.is_comment,
        s.is_last,
        k.author_id,
        k.permlink,
        s.is_comment AND COALESCE(NOT s.prev_is_comment, NOT k.pre_exists) AS is_create,
        NULL::TEXT AS community
    FROM seq s
    JOIN comment_keys k ON k.author = s.author AND k.permlink = s.permlink
    WHERE NOT _hivemind
    UNION ALL
    -- The hivemind source: its creations, already classified, with their community. Only
    -- creations are rows here (edits are counted by shard_days from the comment ops), and
    -- is_last is FALSE so no comment_registry state is written.
    SELECT c.id, c.parent_author, c.parent_permlink, c.day, c.block_num, TRUE, FALSE,
           c.author_id, c.permlink, TRUE, c.community
    FROM haf_stats_batch_creations c
    WHERE _hivemind
      AND (_shard IS NULL OR c.author_id % _shards = _shard)
),
-- Stage this batch's comment CREATIONS for resolve_community_batch() (issue #47) — one
-- row per creation event, keyed by op id. Any coarser grain merges creations that belong
-- in different buckets (root vs reply, community vs personal blog) and silently breaks
-- the endpoint's sum-to-get_account_content_stats invariant; see the header on
-- prepare_community_batch_stage. A root post's own community is the rollup's to decide
-- (process_content_rollup), against community_registry once the batch's is in it.
-- The block_num floor makes the whole community feature free for pre-2019 ranges: no
-- community can exist before hivemind's start block, so nothing is staged at all.
community_stage AS (
    INSERT INTO haf_stats_app.content_shard_creations
        (id, author_id, permlink, parent_author_id, parent_permlink,
         is_root, day, block_num)
    SELECT
        c.id,
        c.author_id,
        c.permlink,
        pa.id,
        c.parent_permlink,
        c.parent_author = '',
        c.day,
        c.block_num
    FROM classified c
    LEFT JOIN hafd.accounts pa ON pa.name = c.parent_author
    WHERE c.is_create
      AND c.block_num >= haf_stats_app.community_start_block()
      AND NOT _hivemind
),
-- The hivemind source already carries each creation's community, so it is bucketed directly
-- instead of through the stage and resolve_community_batch().
hivemind_communities AS (
    INSERT INTO haf_stats_backend.account_community_daily AS acd
        (account_id, day, community, posts, comments)
    SELECT
        author_id,
        day,
        community,
        COUNT(*) FILTER (WHERE parent_author = '')::INT,
        COUNT(*) FILTER (WHERE parent_author <> '')::INT
    FROM classified
    WHERE _hivemind AND community IS NOT NULL
    GROUP BY author_id, day, community
    ON CONFLICT (account_id, day, community) DO UPDATE SET
        posts    = acd.posts    + EXCLUDED.posts,
        comments = acd.comments + EXCLUDED.comments
),
-- End-of-batch registry state: a comment is present iff its last event is a
-- comment op. The add/remove key sets are disjoint (is_last is unique per key),
-- so the two data-modifying CTEs cannot touch the same row.
registry_add AS (
    INSERT INTO haf_stats_backend.comment_registry (author_id, permlink)
    SELECT author_id, permlink
    FROM classified
    WHERE is_last AND is_comment
    ON CONFLICT (author_id, permlink) DO NOTHING
),
registry_remove AS (
    DELETE FROM haf_stats_backend.comment_registry r
    USING classified c
    WHERE c.is_last AND NOT c.is_comment
      AND r.author_id = c.author_id AND r.permlink = c.permlink
    RETURNING r.author_id, r.permlink, r.community
),
-- Keep the deleted comments' communities for resolve_community_batch: a reply made
-- earlier in this same batch still inherits from the parent that is being removed here,
-- but the registry row it would have read is gone by the time the resolver runs.
stage_removed_communities AS (
    INSERT INTO haf_stats_app.content_shard_removed (author_id, permlink, community)
    SELECT author_id, permlink, community
    FROM registry_remove
    ON CONFLICT (author_id, permlink) DO NOTHING
),
network_authors AS (
    INSERT INTO haf_stats_backend.network_author_daily (day, author_id)
    SELECT DISTINCT day, author_id
    FROM classified
    WHERE is_create
    ON CONFLICT (day, author_id) DO NOTHING
),
-- Insert new root posts with no replies: process_content_rollup adds the batch's replies to
-- every post, these included, once every shard has applied the batch. ON CONFLICT DO NOTHING:
-- is_create also fires on re-creation after a delete, but the PK row already exists, so the post
-- keeps its original day and PK row. A post created, deleted and created again within the batch
-- has two creations here; DISTINCT ON keeps the first, so its post_day is the day it was first
-- created, as it is when the re-creation lands in a later batch.
insert_posts AS (
    INSERT INTO haf_stats_backend.post_engagement (author_id, permlink, post_day, reply_count)
    SELECT DISTINCT ON (c.author_id, c.permlink)
        c.author_id, c.permlink, c.day, 0
    FROM classified c
    WHERE c.is_create AND c.parent_author = ''
      AND NOT _hivemind
    ORDER BY c.author_id, c.permlink, c.id
    ON CONFLICT (author_id, permlink) DO NOTHING
    -- RETURNING yields only genuinely-inserted rows (ON CONFLICT skips re-creations),
    -- i.e. this batch's new posts, so their creation-day gets total_posts refreshed.
    RETURNING post_day
),
-- network_content_daily's counts and the new posts' creation-days, one row per day.
shard_days AS (
    INSERT INTO haf_stats_app.content_shard_days AS d (shard, day, posts, comments, edits, new_posts)
    SELECT _contributor, day, SUM(posts), SUM(comments), SUM(edits), bool_or(new_posts)
    FROM (
        SELECT
            day,
            COUNT(*) FILTER (WHERE is_create AND parent_author = '')  AS posts,
            COUNT(*) FILTER (WHERE is_create AND parent_author <> '') AS comments,
            COUNT(*) FILTER (WHERE NOT is_create)                     AS edits,
            FALSE                                                     AS new_posts
        FROM classified
        WHERE is_comment
        GROUP BY day
        UNION ALL
        -- The hivemind source's classified rows are creations only: every other comment op
        -- of the day is an edit.
        SELECT day, 0, 0, COUNT(*), FALSE
        FROM comment_ops
        WHERE _hivemind
        GROUP BY day
        UNION ALL
        SELECT day, 0, 0, -COUNT(*), FALSE
        FROM classified
        WHERE _hivemind
        GROUP BY day
        UNION ALL
        SELECT post_day, 0, 0, 0, TRUE
        FROM insert_posts
    ) per_day
    GROUP BY day
    ON CONFLICT (shard, day) DO UPDATE SET
        posts     = d.posts     + EXCLUDED.posts,
        comments  = d.comments  + EXCLUDED.comments,
        edits     = d.edits     + EXCLUDED.edits,
        new_posts = d.new_posts OR EXCLUDED.new_posts
),
-- The created replies per parent comment and day, the parent resolved to its account once per
-- pair, not per reply. parent_permlink rides through seq -> classified, so this counts straight
-- off classified — one row per created reply. Replies-to-replies fall out for free in the
-- rollup: only root posts (parent_author = '') ever enter post_engagement, so a comment parent
-- matches no post there.
shard_replies AS (
    INSERT INTO haf_stats_app.content_shard_replies AS sr (shard, parent_author_id, parent_permlink, day, replies)
    SELECT _contributor, a.id, agg.parent_permlink, agg.day, agg.cnt
    FROM (
        SELECT parent_author, parent_permlink, day, COUNT(*) AS cnt
        FROM classified
        WHERE is_create AND parent_author <> ''
        GROUP BY parent_author, parent_permlink, day
    ) agg
    JOIN hafd.accounts a ON a.name = agg.parent_author
    ON CONFLICT (shard, parent_author_id, parent_permlink, day) DO UPDATE SET
        replies = sr.replies + EXCLUDED.replies
)
-- GROUP BY collapses the content contributions (already keyed by author id) to one row per
-- (account_id, day), so ON CONFLICT never hits a row twice.
INSERT INTO haf_stats_backend.account_content_daily
    (account_id, day, posts, comments, replies_received)
SELECT
    author_id,
    day,
    COUNT(*) FILTER (WHERE parent_author = '')::INT,
    COUNT(*) FILTER (WHERE parent_author <> '')::INT,
    0
FROM classified
WHERE is_create
GROUP BY author_id, day
ON CONFLICT (account_id, day) DO UPDATE SET
    posts    = account_content_daily.posts    + EXCLUDED.posts,
    comments = account_content_daily.comments + EXCLUDED.comments;

END;
$$;

-- What the content shards left in their contributions (see "Shard contributions" above) for the
-- batch _first_block.._last_block, once every shard has applied it, and the content rollups'
-- refreshes: process_content_stats with no shard runs it itself, and the content processor group
-- once its last shard has applied the batch (run_shard_rollup, db/process_block_range.sql). It
-- reads community_registry with the batch's communities in it, which the community_registry
-- processor group, or a direct caller, applies before.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_rollup;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_rollup(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _hivemind CONSTANT BOOLEAN := haf_stats_app.content_source() = 'hivemind';
    _first_day DATE;
    _last_day DATE;
    _timed BOOLEAN;
    _t TIMESTAMPTZ;
BEGIN

-- Resolve the batch's communities and write comment_registry.community +
-- account_community_daily (resolve_community_batch), from every shard's creations. A root
-- post's category is its community only if that community was already registered at its
-- block: a category can look like a community name years before (or without) the account ever
-- existing. Empty on the hivemind source, which wrote account_community_daily in the shards.
PERFORM haf_stats_app.prepare_community_batch_stage();
WITH creations AS (
    DELETE FROM haf_stats_app.content_shard_creations
    RETURNING id, author_id, permlink, parent_author_id, parent_permlink, is_root, day, block_num
)
INSERT INTO haf_stats_community_batch_stage
    (id, author_id, permlink, parent_author_id, parent_permlink, is_root, day, own_community)
SELECT
    c.id,
    c.author_id,
    c.permlink,
    c.parent_author_id,
    c.parent_permlink,
    c.is_root,
    c.day,
    CASE
        WHEN c.is_root
         AND EXISTS (
             SELECT 1
             FROM haf_stats_backend.community_registry cr
             WHERE cr.community = c.parent_permlink
               AND cr.created_block <= c.block_num
         )
            THEN c.parent_permlink
    END
FROM creations c;
WITH removed AS (
    DELETE FROM haf_stats_app.content_shard_removed
    RETURNING author_id, permlink, community
)
INSERT INTO haf_stats_community_batch_removed (author_id, permlink, community)
SELECT author_id, permlink, community FROM removed;
PERFORM haf_stats_app.resolve_community_batch();

-- The per-day counts, the replies, and the creation-days whose engagement changed:
--   network_content_daily  — daily created posts/comments + edits counters
--   account_content_daily  — parent's replies_received
--   post_engagement        — the batch's replies added to the posts' reply counts, posts the
--                            shards inserted in this batch included; the internal source only,
--                            as hivemind holds them on the other
--   engagement_touched_days — the new posts' and the replied-to posts' creation-days, for the
--                             boundary hook's refresh_engagement_touched();
--                             process_content_votes_rollup stages the voted ones
WITH days AS (
    DELETE FROM haf_stats_app.content_shard_days
    RETURNING day, posts, comments, edits, new_posts
),
network_counts AS (
    INSERT INTO haf_stats_backend.network_content_daily AS ncd (day, posts, comments, edits)
    SELECT day, SUM(posts), SUM(comments), SUM(edits)
    FROM days
    GROUP BY day
    ON CONFLICT (day) DO UPDATE SET
        posts    = ncd.posts    + EXCLUDED.posts,
        comments = ncd.comments + EXCLUDED.comments,
        edits    = ncd.edits    + EXCLUDED.edits
),
replies AS (
    DELETE FROM haf_stats_app.content_shard_replies
    RETURNING parent_author_id, parent_permlink, day, replies
),
received AS (
    INSERT INTO haf_stats_backend.account_content_daily AS acd
        (account_id, day, posts, comments, replies_received)
    SELECT parent_author_id, day, 0, 0, SUM(replies)
    FROM replies
    GROUP BY parent_author_id, day
    ON CONFLICT (account_id, day) DO UPDATE SET
        replies_received = acd.replies_received + EXCLUDED.replies_received
),
-- The post's creation-day may be old; record it so its engagement period is re-rolled by the
-- boundary hook (the forward block-window refresh would never revisit it).
update_engagement AS (
    UPDATE haf_stats_backend.post_engagement pe
    SET reply_count = pe.reply_count + r.cnt
    FROM (
        SELECT parent_author_id, parent_permlink, SUM(replies) AS cnt
        FROM replies
        GROUP BY parent_author_id, parent_permlink
    ) r
    WHERE pe.author_id = r.parent_author_id
      AND pe.permlink  = r.parent_permlink
      AND NOT _hivemind
    RETURNING pe.post_day
)
INSERT INTO haf_stats_backend.engagement_touched_days (day)
SELECT day FROM days WHERE new_posts
UNION
SELECT post_day FROM update_engagement
ON CONFLICT (day) DO NOTHING;

-- The hivemind source writes no post_engagement, so the creation-days it would have staged come
-- from hivemind instead (see "Rollup refresh" above). The vote ops only for this.
IF _hivemind THEN
    PERFORM haf_stats_app.prepare_batch_ops(_first_block, _last_block, ARRAY[0]);
    PERFORM haf_stats_app.prepare_batch_creations(_first_block, _last_block, TRUE);
    PERFORM haf_stats_app.stage_engagement_days_from_hivemind();
END IF;

-- Refresh the get_network_content_volume and get_network_engagement rollups on a ~1200-block
-- (~1h) boundary (content_refresh_window), as process_content_votes_rollup refreshes the
-- get_network_vote_stats one. The content rollup keys on activity day = block day, so its
-- block-window [_first_day, _last_day] refresh is exact. Engagement is different: its lifetime
-- counts mutate posts by their (possibly old) creation-day, so it drives off the
-- engagement_touched_days set staged above (and process_content_votes_rollup's days) rather than the
-- block window - refresh_engagement_touched() ignores _first_day/_last_day and drains exactly
-- the touched creation-days. An already-synced node can still run full refreshes with
-- SELECT haf_stats_app.refresh_network_content_periods(<genesis day>, NULL) (and the
-- refresh_network_vote_periods sibling / refresh_engagement_full()).
SELECT w.first_day, w.last_day INTO _first_day, _last_day
FROM haf_stats_app.content_refresh_window(_first_block, _last_block) AS w;
IF _first_day IS NOT NULL THEN
    -- During massive sync, recorded instead (see defer_rollup_refresh, db/deferred_rollup_refreshes.sql);
    -- engagement_touched_days keeps every creation-day staged meanwhile for the deferred drain.
    IF haf_stats_app.defer_rollup_refresh('process_content_stats', _first_day) THEN
        -- Restates the periods that can no longer change, once a month of chain time, so the
        -- presence sets do not keep a whole replay's rows until the deferred refresh.
        PERFORM haf_stats_app.prune_content_presence(
            _first_day, (SELECT created_at::DATE FROM hafd.blocks WHERE num = _first_block));
    ELSE
        -- Per-refresh timings: see report_processor_timing (db/process_block_range.sql).
        _timed := current_setting('haf_stats.processor_timings', TRUE) = 'on';
        IF _timed THEN _t := clock_timestamp(); END IF;
        PERFORM haf_stats_app.refresh_network_content_periods(_first_day, _last_day);
        IF _timed THEN _t := haf_stats_app.report_processor_timing('refresh_network_content_periods', _first_block, _last_block, _t, '{}', 'process_content_rollup'); END IF;

        -- Engagement drain. Drains every boundary, same as the content refresh above and the
        -- staging set is emptied each time, so a boundary only re-aggregates the creation-days actually
        -- touched since the last drain. It re-aggregates by creation-day rather than block-day, so a
        -- lifetime count on an old post refreshes that post's old period - the reason for the
        -- engagement_touched_days staging. (A previous version deferred this during full-bucket
        -- catch-up, but a bulk replay-then-serve flow - e.g. sync to head then run the API - never
        -- produced the small LIVE batch that would trigger its drain, leaving the rollup permanently
        -- empty. The massive-sync deferral above is drained by run_deferred_rollup_refreshes on the
        -- first LIVE batch of any size and at install over a context past massive sync -- on the
        -- hivemind source by that batch after its hivemind guard, below; a sync stopped while still in
        -- massive sync (--stop-at-block) has to call it itself.)
        IF _timed THEN _t := clock_timestamp(); END IF;
        PERFORM haf_stats_app.refresh_engagement_touched();
        IF _timed THEN _t := haf_stats_app.report_processor_timing('refresh_engagement_touched', _first_block, _last_block, _t, '{}', 'process_content_rollup'); END IF;

        -- The author set's rows the refreshes above were the last to need.
        PERFORM haf_stats_app.prune_content_presence(
            _first_day, (SELECT created_at::DATE FROM hafd.blocks WHERE num = _first_block));
    END IF;
END IF;

-- The engagement drain left recorded for after a hivemind check (see "Rollup refresh" above): this
-- batch has passed wait_for_hivemind (normally at once since #123), so it runs it now, unless
-- this batch defers its refreshes (massive sync).
-- When the boundary refresh above ran, there is nothing left to drain and this only clears the record.
IF _hivemind AND current_setting('haf_stats.defer_rollup_refreshes', TRUE) IS DISTINCT FROM 'on' THEN
    PERFORM haf_stats_app.drain_deferred_engagement_refresh();
END IF;

END;
$$;

-- The batch's vote ops: ONE statement over its staged vote ops, each table written once.
--   account_vote_daily     — voter's votes_cast + author's votes_received
--   network_voter_daily    — distinct (day, voter) set for exact unique voters
--   post_engagement_votes  — per-post vote counts; the internal source only, as hivemind holds
--                            them on the other
--   contributions          — daily up/down/un/self counters (vote_shard_days) and the
--                            creation-days of the posts whose count changed
--                            (vote_shard_touched_days), for process_content_votes_rollup
--
-- It reads nothing process_content_stats writes in the same batch, so the two apply a batch in
-- either order, or at once, and write the same rows. A vote counts toward post_engagement_votes
-- when its post is a root post: one with a post_engagement row, or one the batch creates. The
-- second it cannot read, as process_content_stats may not have inserted (or committed) the
-- post's row yet, so it takes the posts the batch has a root comment op for: a key with no
-- post_engagement row is no live root post, and a root comment op on a key that is no live root
-- post creates it (the chain refuses one on a live reply). Those are the posts the batch inserts,
-- the set the one statement counted votes on, whichever of their rows are visible. A voted post's
-- creation-day is its row's, or the day of its first root comment op in the batch, which is the
-- day process_content_stats gives the row it inserts: the same days, visible or not.
--
-- _batch_first is the first block of the batch _first_block.._last_block is the rest of, when
-- an earlier delivery applied the votes of _batch_first.._first_block - 1 (processor_group_from,
-- db/process_block_range.sql): a vote here on a post created there counts whether or not
-- process_content_stats has committed that post's row, so the root comment ops are read from
-- _batch_first on.
--
-- _shard, when given, is a shard of the votes processor group (votes_shards(),
-- db/process_block_range.sql): only the rows of the accounts whose name is in the shard
-- (vote_shard_of): a vote counts in its voter's shard for votes_cast, network_voter_daily and the
-- daily counters, and in its author's shard for votes_received and post_engagement_votes. NULL is
-- the whole batch, process_content_votes_rollup included.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_votes;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_votes(
    _first_block INT,
    _last_block INT,
    _batch_first INT DEFAULT NULL,
    _shard INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _hivemind CONSTANT BOOLEAN := haf_stats_app.content_source() = 'hivemind';
    _shards CONSTANT INT := cardinality(haf_stats_app.votes_shards());
    _contributor CONSTANT SMALLINT := COALESCE(_shard, 0);
BEGIN

PERFORM haf_stats_app.refuse_content_reprocess('process_content_votes', _first_block, _last_block);
-- The batch's content ops (prepare_batch_content_ops), decoded and shard-keyed once per batch: a
-- shard compares each vote's staged keys, as vote_shard_of reduces them.
PERFORM haf_stats_app.prepare_batch_content_ops(COALESCE(_batch_first, _first_block), _last_block);

WITH vote_ops AS MATERIALIZED (
    SELECT *
    FROM (
        SELECT
            v.voter,
            v.author,
            v.permlink,
            v.weight,
            v.voter = v.author                                                      AS is_self,
            v.day,
            _shard IS NULL OR COALESCE(v.voter_key % _shards, 0) = _shard  AS voter_here,
            _shard IS NULL OR COALESCE(v.author_key % _shards, 0) = _shard AS author_here
        FROM haf_stats_batch_vote_ops v
        WHERE v.block_num >= _first_block
    ) f
    WHERE f.voter_here OR f.author_here
),
-- post_engagement_votes: this batch's votes per voted post (upvotes + downvotes; unvotes
-- (weight=0) are retractions not engagement). Pre-aggregate to distinct (author, permlink)
-- pairs first, then resolve author_id once per pair — O(distinct voted posts) not O(raw vote ops).
batch_votes AS (
    SELECT agg.author, a.id AS author_id, agg.permlink, agg.cnt
    FROM (
        SELECT vo.author, vo.permlink, COUNT(*) AS cnt
        FROM vote_ops vo
        WHERE vo.weight != 0 AND vo.author_here AND NOT _hivemind
        GROUP BY vo.author, vo.permlink
    ) agg
    JOIN hafd.accounts a ON a.name = agg.author
),
-- The day of each key's first root comment op in the batch (see the header), of the shard's
-- authors.
batch_roots AS (
    SELECT DISTINCT ON (r.author, r.permlink)
        r.author,
        r.permlink,
        r.day
    FROM haf_stats_batch_comment_ops r
    WHERE r.op_type_id = 1   -- hive::protocol::comment_operation
      AND r.parent_author = ''
      AND NOT _hivemind
      AND (_shard IS NULL OR COALESCE(r.author_key % _shards, 0) = _shard)
    ORDER BY r.author, r.permlink, r.op_id
),
voted_posts AS (
    SELECT bv.author_id, bv.permlink, bv.cnt, COALESCE(pe.post_day, br.day) AS post_day
    FROM batch_votes bv
    LEFT JOIN haf_stats_backend.post_engagement pe
        ON pe.author_id = bv.author_id AND pe.permlink = bv.permlink
    LEFT JOIN batch_roots br
        ON br.author = bv.author AND br.permlink = bv.permlink
    WHERE pe.author_id IS NOT NULL OR br.author IS NOT NULL
),
post_votes AS (
    INSERT INTO haf_stats_backend.post_engagement_votes AS pv (author_id, permlink, vote_count)
    SELECT vp.author_id, vp.permlink, vp.cnt
    FROM voted_posts vp
    ON CONFLICT (author_id, permlink) DO UPDATE SET
        vote_count = pv.vote_count + EXCLUDED.vote_count
),
-- The post's creation-day may be old; record it so its engagement period is re-rolled by the
-- boundary hook (the forward block-window refresh would never revisit it).
stage_touched_engagement AS (
    INSERT INTO haf_stats_app.vote_shard_touched_days (shard, day)
    SELECT DISTINCT _contributor, vp.post_day FROM voted_posts vp
    ON CONFLICT (shard, day) DO NOTHING
),
-- Per-account: votes cast (voter) and votes received (author).
vote_contrib AS (
    SELECT voter AS account_name, day, COUNT(*) AS votes_cast, 0::BIGINT AS votes_received
    FROM vote_ops
    WHERE voter_here
    GROUP BY voter, day
    UNION ALL
    SELECT author AS account_name, day, 0, COUNT(*)
    FROM vote_ops
    WHERE author_here
    GROUP BY author, day
),
-- Network-wide daily counters (additive across batches), each vote in its voter's shard.
shard_days AS (
    INSERT INTO haf_stats_app.vote_shard_days AS d (shard, day, upvotes, downvotes, unvotes, self_votes)
    SELECT
        _contributor,
        day,
        COUNT(*) FILTER (WHERE weight > 0),
        COUNT(*) FILTER (WHERE weight < 0),
        COUNT(*) FILTER (WHERE weight = 0),
        COUNT(*) FILTER (WHERE is_self)
    FROM vote_ops
    WHERE voter_here
    GROUP BY day
    ON CONFLICT (shard, day) DO UPDATE SET
        upvotes    = d.upvotes    + EXCLUDED.upvotes,
        downvotes  = d.downvotes  + EXCLUDED.downvotes,
        unvotes    = d.unvotes    + EXCLUDED.unvotes,
        self_votes = d.self_votes + EXCLUDED.self_votes
),
-- Distinct (day, voter) presence set, resolved to account id once per pair. The
-- counters above never touch hafd.accounts, so an (impossible) unknown voter can
-- never drop a counted vote. The scalar subquery is one index lookup per pair: as a
-- join, a misestimate of vote_ops let the planner merge-join the whole accounts name
-- index instead. MATERIALIZED, so the IS NOT NULL filter below does not repeat the
-- lookup. A name maps to one id, so the distinct pairs are those of the ids.
voter_ids AS MATERIALIZED (
    SELECT
        vd.day,
        (SELECT a.id FROM hafd.accounts a WHERE a.name = vd.voter) AS voter_id
    FROM (
        SELECT DISTINCT vo.day, vo.voter
        FROM vote_ops vo
        WHERE vo.voter_here
    ) vd
),
network_voters AS (
    INSERT INTO haf_stats_backend.network_voter_daily (day, voter_id)
    SELECT vi.day, vi.voter_id
    FROM voter_ids vi
    WHERE vi.voter_id IS NOT NULL
    ON CONFLICT (day, voter_id) DO NOTHING
)
-- GROUP BY collapses the voter and author contributions to one row per (account_id, day), so
-- ON CONFLICT never hits a row twice.
INSERT INTO haf_stats_backend.account_vote_daily AS avd
    (account_id, day, votes_cast, votes_received)
SELECT
    a.id,
    vc.day,
    SUM(vc.votes_cast)::INT,
    SUM(vc.votes_received)::INT
FROM vote_contrib vc
JOIN hafd.accounts a ON a.name = vc.account_name
GROUP BY a.id, vc.day
ON CONFLICT (account_id, day) DO UPDATE SET
    votes_cast     = avd.votes_cast     + EXCLUDED.votes_cast,
    votes_received = avd.votes_received + EXCLUDED.votes_received;

IF _shard IS NULL THEN
    PERFORM haf_stats_app.process_content_votes_rollup(_first_block, _last_block);
END IF;

END;
$$;

-- What the votes shards left in their contributions (see "Shard contributions" above) for the
-- batch _first_block.._last_block, once every shard has applied it, and the get_network_vote_stats
-- rollup's refresh on the 1200-block boundary: process_content_votes with no shard runs it itself,
-- and the votes processor group once its last shard has applied the batch (run_shard_rollup,
-- db/process_block_range.sql).
DROP FUNCTION IF EXISTS haf_stats_app.process_content_votes_rollup;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_votes_rollup(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _first_day DATE;
    _last_day DATE;
    _timed BOOLEAN;
    _t TIMESTAMPTZ;
BEGIN

WITH days AS (
    DELETE FROM haf_stats_app.vote_shard_days
    RETURNING day, upvotes, downvotes, unvotes, self_votes
)
INSERT INTO haf_stats_backend.network_vote_daily AS nvd
    (day, upvotes, downvotes, unvotes, self_votes)
SELECT day, SUM(upvotes), SUM(downvotes), SUM(unvotes), SUM(self_votes)
FROM days
GROUP BY day
ON CONFLICT (day) DO UPDATE SET
    upvotes    = nvd.upvotes    + EXCLUDED.upvotes,
    downvotes  = nvd.downvotes  + EXCLUDED.downvotes,
    unvotes    = nvd.unvotes    + EXCLUDED.unvotes,
    self_votes = nvd.self_votes + EXCLUDED.self_votes;

-- Apart from engagement_touched_days, which process_content_rollup writes, maybe at once.
WITH touched AS (
    DELETE FROM haf_stats_app.vote_shard_touched_days
    RETURNING day
)
INSERT INTO haf_stats_backend.engagement_vote_touched_days (day)
SELECT DISTINCT day FROM touched
ON CONFLICT (day) DO NOTHING;

-- The get_network_vote_stats rollup, as process_content_rollup refreshes the content one: on its
-- own record, so the two never write the same deferred_rollup_refreshes row.
SELECT w.first_day, w.last_day INTO _first_day, _last_day
FROM haf_stats_app.content_refresh_window(_first_block, _last_block) AS w;
IF _first_day IS NOT NULL THEN
    IF NOT haf_stats_app.defer_rollup_refresh('process_content_votes', _first_day) THEN
        -- Per-refresh timings: see report_processor_timing (db/process_block_range.sql).
        _timed := current_setting('haf_stats.processor_timings', TRUE) = 'on';
        IF _timed THEN _t := clock_timestamp(); END IF;
        PERFORM haf_stats_app.refresh_network_vote_periods(_first_day, _last_day);
        IF _timed THEN PERFORM haf_stats_app.report_processor_timing('refresh_network_vote_periods', _first_block, _last_block, _t, '{}', 'process_content_votes_rollup'); END IF;
    END IF;
    -- During massive sync this restates the periods that can no longer change, once a month of
    -- chain time, so the voter set does not keep a whole replay's rows until the deferred refresh.
    PERFORM haf_stats_app.prune_vote_presence(_first_day);
END IF;

END;
$$;

-- Drop the orphaned function that caused issue #42. process_content_volume_backfill
-- was never in this repo (git has no record of it) but existed as DB-only drift on at
-- least one deployment: an owner-only, unguarded, additive upsert into exactly
-- comment_registry / network_content_daily / network_author_daily — the three tables
-- issue #42 found doubled, and nothing else. That match (posts/comments 2x, authors
-- untouched because their upsert is idempotent, siblings clean) makes it the
-- near-certain cause: someone called it over an already-counted range and it silently
-- added those counts a second time. Drop it on every install/migration, not just by
-- hand on the affected node, so the loaded gun cannot be reloaded or reused elsewhere.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_volume_backfill(INT, INT);

-- Content rebuild path for get_network_content_volume AND get_account_content_stats.
-- This is a NARROW DUPLICATE of the comment-op classification in process_content_stats
-- (the comment_ops … network_authors CTEs above): same scan, same create-vs-edit rule.
-- It writes the three network content-volume outputs — comment_registry,
-- network_content_daily, network_author_daily — plus the CONTENT columns of
-- account_content_daily (posts, comments, replies_received), all from the one shared
-- `classified` CTE. It writes nothing else: no vote counts (account_vote_daily, from
-- process_content_votes' scan, which the script leaves alone), no post_engagement, no boundary
-- rollup refresh. process_content_stats cannot be reused for a rebuild because its scan also
-- feeds engagement and re-running it would re-double it.
--
-- account_content_daily's content columns were added here to repair a stale over-report
-- (issue: account posts counted raw comment ops, incl. edits, before the create/edit
-- dedup landed in #13 — and account_content_daily had no rebuild path). The account
-- upsert MUST share this same genesis registry replay: is_create is comment_registry-
-- stateful, so a separate pass run after the network rebuild would see a fully-populated
-- registry and misclassify every op as an edit. Because both the network and account
-- counts read the identical `classified` rows, SUM(account.posts) == network.posts by
-- construction (the parity guard asserts it).
--
-- IMPORTANT: the classification below MUST stay in lockstep with the matching block in
-- process_content_stats. tests/parity/content_volume_rebuild_consistency.sql runs both
-- over the same blocks and fails CI on any drift.
--
-- Used by scripts/rebuild_content_volume.sh, which TRUNCATEs the three network tables
-- and ZEROES account_content_daily's content columns (then deletes the rows left all
-- zero), then calls
-- this for ascending, non-overlapping batches from block 1. All the counters stay
-- additive (a calendar day spans many batches); that is correct as long as the rebuild
-- starts from a truncated/zeroed slate and never reprocesses a block range. The script
-- reseals network_content_period_counts afterward (that endpoint reads only the rollup;
-- account_content_daily is read directly, no reseal needed).
--
-- This function is itself additive and just as unguarded as the one dropped above —
-- it is safe ONLY by the convention that rebuild_content_volume.sh always TRUNCATEs the
-- network tables and zeroes the account content columns before calling it. It is
-- owner-only and reachable solely through that script, so this is accepted as a second
-- "loaded gun" rather than fixed here; do not call it directly outside the script.
DROP FUNCTION IF EXISTS haf_stats_app.process_content_volume;
CREATE OR REPLACE FUNCTION haf_stats_app.process_content_volume(
    _first_block INT,
    _last_block INT
)
RETURNS VOID
LANGUAGE plpgsql
SET jit = OFF
AS $$
DECLARE
    _hivemind CONSTANT BOOLEAN := haf_stats_app.content_source() = 'hivemind';
BEGIN

PERFORM haf_stats_app.prepare_community_batch_stage();
PERFORM haf_stats_app.prepare_batch_ops(_first_block, _last_block, ARRAY[1, 17, 73]);
PERFORM haf_stats_app.prepare_batch_creations(_first_block, _last_block, _hivemind);

WITH comment_ops AS MATERIALIZED (
    SELECT
        ov.op_id                            AS id,
        ov.body_value ->> 'author'          AS author,
        ov.body_value ->> 'permlink'        AS permlink,
        ov.body_value ->> 'parent_author'   AS parent_author,
        ov.body_value ->> 'parent_permlink' AS parent_permlink,
        ov.day,
        ov.block_num
    FROM haf_stats_batch_ops ov
    WHERE ov.op_type_id = 1   -- hive::protocol::comment_operation
),
-- delete_comment ops (17) interleaved with ineffective_delete_comment vops (73).
-- The vop is emitted while the failed delete applies, so its id is the very next
-- event for that comment; a delete immediately followed by its vop did nothing.
delete_events AS (
    SELECT
        ov.body_value ->> 'author'   AS author,
        ov.body_value ->> 'permlink' AS permlink,
        ov.op_id                     AS id,
        ov.op_type_id = 73           AS is_vop
    FROM haf_stats_batch_ops ov
    WHERE ov.op_type_id IN (17, 73)
),
effective_deletes AS (
    SELECT author, permlink, id
    FROM (
        SELECT
            author,
            permlink,
            id,
            is_vop,
            LEAD(is_vop) OVER (PARTITION BY author, permlink ORDER BY id) AS next_is_vop
        FROM delete_events
    ) d
    WHERE NOT is_vop AND next_is_vop IS DISTINCT FROM TRUE
),
-- Interleave comment + effective-delete events per comment in op order: after a
-- comment op the comment exists (created or edited), after an effective delete
-- it does not. So a comment op is a CREATE iff the previous event is a delete —
-- or it has no previous event in the batch and no registry row from earlier ones.
seq AS (
    SELECT
        id,
        author,
        permlink,
        parent_author,
        parent_permlink,
        day,
        block_num,
        is_comment,
        LAG(is_comment) OVER w  AS prev_is_comment,
        LEAD(id) OVER w IS NULL AS is_last
    FROM (
        SELECT id, author, permlink, parent_author, parent_permlink, day, block_num, TRUE AS is_comment
        FROM comment_ops
        UNION ALL
        SELECT id, author, permlink, NULL, NULL, NULL, NULL, FALSE
        FROM effective_deletes
    ) e
    WINDOW w AS (PARTITION BY author, permlink ORDER BY id)
),
-- One accounts resolution + registry probe per distinct comment, not per op.
comment_keys AS (
    SELECT
        k.author,
        k.permlink,
        a.id AS author_id,
        r.author_id IS NOT NULL AS pre_exists
    FROM (SELECT DISTINCT author, permlink FROM seq) k
    JOIN hafd.accounts a ON a.name = k.author
    LEFT JOIN haf_stats_backend.comment_registry r
        ON r.author_id = a.id AND r.permlink = k.permlink
),
classified AS (
    SELECT
        s.id,
        s.parent_author,
        s.parent_permlink,
        s.day,
        s.block_num,
        s.is_comment,
        s.is_last,
        k.author_id,
        k.permlink,
        s.is_comment AND COALESCE(NOT s.prev_is_comment, NOT k.pre_exists) AS is_create,
        NULL::TEXT AS community
    FROM seq s
    JOIN comment_keys k ON k.author = s.author AND k.permlink = s.permlink
    WHERE NOT _hivemind
    UNION ALL
    -- The hivemind source: its creations, already classified, with their community. Only
    -- creations are rows here (edits are counted by network_counts from the comment ops), and
    -- is_last is FALSE so no comment_registry state is written.
    SELECT c.id, c.parent_author, c.parent_permlink, c.day, c.block_num, TRUE, FALSE,
           c.author_id, c.permlink, TRUE, c.community
    FROM haf_stats_batch_creations c
    WHERE _hivemind
),
-- Stage this batch's comment CREATIONS for resolve_community_batch() (issue #47) — one
-- row per creation event, keyed by op id. Any coarser grain merges creations that belong
-- in different buckets (root vs reply, community vs personal blog) and silently breaks
-- the endpoint's sum-to-get_account_content_stats invariant; see the header on
-- prepare_community_batch_stage.
-- The block_num floor makes the whole community feature free for pre-2019 ranges: no
-- community can exist before hivemind's start block, so nothing is staged at all.
community_stage AS (
    INSERT INTO haf_stats_community_batch_stage
        (id, author_id, permlink, parent_author_id, parent_permlink,
         is_root, day, own_community)
    SELECT
        c.id,
        c.author_id,
        c.permlink,
        pa.id,
        c.parent_permlink,
        c.parent_author = '',
        c.day,
        -- A root post's category is its community only if that community was already
        -- registered at this block: a category can look like a community name years
        -- before (or without) the account ever existing.
        CASE
            WHEN c.parent_author = ''
             AND EXISTS (
                 SELECT 1
                 FROM haf_stats_backend.community_registry cr
                 WHERE cr.community = c.parent_permlink
                   AND cr.created_block <= c.block_num
             )
                THEN c.parent_permlink
        END
    FROM classified c
    LEFT JOIN hafd.accounts pa ON pa.name = c.parent_author
    WHERE c.is_create
      AND c.block_num >= haf_stats_app.community_start_block()
      AND NOT _hivemind
),
-- The hivemind source already carries each creation's community, so it is bucketed directly
-- instead of through the stage and resolve_community_batch().
hivemind_communities AS (
    INSERT INTO haf_stats_backend.account_community_daily AS acd
        (account_id, day, community, posts, comments)
    SELECT
        author_id,
        day,
        community,
        COUNT(*) FILTER (WHERE parent_author = '')::INT,
        COUNT(*) FILTER (WHERE parent_author <> '')::INT
    FROM classified
    WHERE _hivemind AND community IS NOT NULL
    GROUP BY author_id, day, community
    ON CONFLICT (account_id, day, community) DO UPDATE SET
        posts    = acd.posts    + EXCLUDED.posts,
        comments = acd.comments + EXCLUDED.comments
),
-- End-of-batch registry state: a comment is present iff its last event is a
-- comment op. The add/remove key sets are disjoint (is_last is unique per key),
-- so the two data-modifying CTEs cannot touch the same row.
registry_add AS (
    INSERT INTO haf_stats_backend.comment_registry (author_id, permlink)
    SELECT author_id, permlink
    FROM classified
    WHERE is_last AND is_comment
    ON CONFLICT (author_id, permlink) DO NOTHING
),
registry_remove AS (
    DELETE FROM haf_stats_backend.comment_registry r
    USING classified c
    WHERE c.is_last AND NOT c.is_comment
      AND r.author_id = c.author_id AND r.permlink = c.permlink
    RETURNING r.author_id, r.permlink, r.community
),
-- Keep the deleted comments' communities for resolve_community_batch: a reply made
-- earlier in this same batch still inherits from the parent that is being removed here,
-- but the registry row it would have read is gone by the time the resolver runs.
stage_removed_communities AS (
    INSERT INTO haf_stats_community_batch_removed (author_id, permlink, community)
    SELECT author_id, permlink, community
    FROM registry_remove
    ON CONFLICT (author_id, permlink) DO NOTHING
),
network_counts AS (
    INSERT INTO haf_stats_backend.network_content_daily AS ncd (day, posts, comments, edits)
    SELECT day, SUM(posts), SUM(comments), SUM(edits)
    FROM (
        SELECT
            day,
            COUNT(*) FILTER (WHERE is_create AND parent_author = '')  AS posts,
            COUNT(*) FILTER (WHERE is_create AND parent_author <> '') AS comments,
            COUNT(*) FILTER (WHERE NOT is_create)                     AS edits
        FROM classified
        WHERE is_comment
        GROUP BY day
        UNION ALL
        -- The hivemind source's classified rows are creations only: every other comment op
        -- of the day is an edit.
        SELECT day, 0, 0, COUNT(*)
        FROM comment_ops
        WHERE _hivemind
        GROUP BY day
        UNION ALL
        SELECT day, 0, 0, -COUNT(*)
        FROM classified
        WHERE _hivemind
        GROUP BY day
    ) per_day
    GROUP BY day
    ON CONFLICT (day) DO UPDATE SET
        posts    = ncd.posts    + EXCLUDED.posts,
        comments = ncd.comments + EXCLUDED.comments,
        edits    = ncd.edits    + EXCLUDED.edits
),
-- Per-account created content — a byte-for-byte copy of the account path in
-- process_content_stats (its contrib CTE + account_content_daily INSERT), reading the
-- same `classified` set as network_counts above. Posts/comments regroup the identical
-- is_create rows network_counts counts, differing only in the GROUP BY dimension, so
-- SUM(account.posts) == network.posts by construction. replies_received credits the
-- parent author of each created reply. Additive; rebuild_content_volume.sh zeroes these
-- three columns before the batch loop so a day spanning batches accumulates from 0.
contrib AS (
    -- created content, already keyed by author id via comment_keys
    SELECT
        author_id AS account_id,
        day,
        COUNT(*) FILTER (WHERE parent_author = '')  AS posts,
        COUNT(*) FILTER (WHERE parent_author <> '') AS comments,
        0::BIGINT                                   AS replies_received
    FROM classified
    WHERE is_create
    GROUP BY author_id, day
    UNION ALL
    -- replies received, credited to the parent author of each created reply
    SELECT
        a.id,
        r.day,
        0, 0,
        r.replies
    FROM (
        SELECT parent_author, day, COUNT(*) AS replies
        FROM classified
        WHERE is_create AND parent_author <> ''
        GROUP BY parent_author, day
    ) r
    JOIN hafd.accounts a ON a.name = r.parent_author
),
-- Data-modifying CTE, unreferenced by the terminal INSERT below, so (like registry_add/
-- remove and network_counts) it executes exactly once. GROUP BY collapses the two contrib
-- branches into one row per (account_id, day) so ON CONFLICT never hits a row twice.
account_content_upsert AS (
    INSERT INTO haf_stats_backend.account_content_daily
        (account_id, day, posts, comments, replies_received)
    SELECT
        c.account_id,
        c.day,
        SUM(c.posts)::INT,
        SUM(c.comments)::INT,
        SUM(c.replies_received)::INT
    FROM contrib c
    GROUP BY c.account_id, c.day
    ON CONFLICT (account_id, day) DO UPDATE SET
        posts            = account_content_daily.posts            + EXCLUDED.posts,
        comments         = account_content_daily.comments         + EXCLUDED.comments,
        replies_received = account_content_daily.replies_received + EXCLUDED.replies_received
)
-- network_author_daily promoted to the main statement so the data-modifying CTEs above
-- (registry_add/remove, network_counts, account_content_upsert) all execute exactly once.
INSERT INTO haf_stats_backend.network_author_daily (day, author_id)
SELECT DISTINCT day, author_id
FROM classified
WHERE is_create
ON CONFLICT (day, author_id) DO NOTHING;

-- Same second statement as the live path, for the same reason: an in-batch parent's
-- community is only knowable once the statement above has landed. Keeping this in a
-- shared function (rather than a copy) is what stops the two paths drifting on the one
-- piece of logic the rebuild consistency test cannot express as a column comparison.
IF NOT _hivemind THEN
    PERFORM haf_stats_app.resolve_community_batch();
END IF;

END;
$$;

RESET ROLE;

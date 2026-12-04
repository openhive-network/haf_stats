-- The move of the vote counts out of account_content_daily and post_engagement into tables of
-- their own (#188), run by loading the SHIPPED processor file over tables in the old shape.
--
-- psql -v pcs_file=<db/process_content_stats.sql>: the path comes from the command line, where the
-- lane rewrites container paths.
--
--   1. account_content_daily's votes_cast/votes_received and post_engagement's vote_count are
--      dropped, every non-zero count is in account_vote_daily / post_engagement_votes under its
--      key, no zero count is, and the account_content_daily rows that held only votes are gone,
--      as a sync of the new processors would leave them.
--   2. Loading the file again changes nothing.
--
-- Autocommit, as install_app.sh loads the file. The lane's own tables are parked in a schema of
-- their own meanwhile and put back at the end.
\set ON_ERROR_STOP on

CREATE SCHEMA ci_cv_kept;
ALTER TABLE haf_stats_backend.account_content_daily SET SCHEMA ci_cv_kept;
ALTER TABLE haf_stats_backend.account_vote_daily SET SCHEMA ci_cv_kept;
ALTER TABLE haf_stats_backend.post_engagement SET SCHEMA ci_cv_kept;
ALTER TABLE haf_stats_backend.post_engagement_votes SET SCHEMA ci_cv_kept;

-- The old shape, as process_content_stats.sql created it before #188, owned as on a node.
SET ROLE haf_stats_owner;
CREATE TABLE haf_stats_backend.account_content_daily (
    account_id INT NOT NULL,
    day DATE NOT NULL,
    posts INT NOT NULL DEFAULT 0,
    comments INT NOT NULL DEFAULT 0,
    votes_cast INT NOT NULL DEFAULT 0,
    votes_received INT NOT NULL DEFAULT 0,
    replies_received INT NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, day)
);
CREATE TABLE haf_stats_backend.post_engagement (
    author_id INT NOT NULL,
    permlink TEXT NOT NULL,
    post_day DATE NOT NULL,
    vote_count INT NOT NULL DEFAULT 0,
    reply_count INT NOT NULL DEFAULT 0,
    PRIMARY KEY (author_id, permlink)
);
INSERT INTO haf_stats_backend.account_content_daily
    (account_id, day, posts, comments, votes_cast, votes_received, replies_received)
VALUES
    (18801, '2020-01-01', 1, 0, 5, 2, 0),   -- content and votes
    (18802, '2020-01-01', 0, 0, 3, 0, 0),   -- votes cast only
    (18803, '2020-01-02', 0, 0, 0, 4, 0),   -- votes received only
    (18804, '2020-01-02', 0, 1, 0, 0, 2),   -- content only
    (18805, '2020-01-03', 0, 0, 0, 0, 0);   -- nothing, which no processor writes
INSERT INTO haf_stats_backend.post_engagement (author_id, permlink, post_day, vote_count, reply_count)
VALUES
    (18801, 'voted', '2020-01-01', 7, 1),
    (18801, 'unvoted', '2020-01-01', 0, 3);
RESET ROLE;

\i :pcs_file

-- After the load: a SQL function's body is checked against the tables when it is created.
CREATE FUNCTION pg_temp.ci_votes_state()
RETURNS TEXT
LANGUAGE sql
AS $$
    SELECT concat_ws(' | ',
        (SELECT string_agg(a.attname, ',' ORDER BY a.attnum) FROM pg_attribute AS a
         WHERE a.attrelid = 'haf_stats_backend.account_content_daily'::REGCLASS AND a.attnum > 0 AND NOT a.attisdropped),
        (SELECT string_agg(t::TEXT, ',' ORDER BY t::TEXT) FROM haf_stats_backend.account_content_daily AS t),
        (SELECT string_agg(t::TEXT, ',' ORDER BY t::TEXT) FROM haf_stats_backend.account_vote_daily AS t),
        (SELECT string_agg(a.attname, ',' ORDER BY a.attnum) FROM pg_attribute AS a
         WHERE a.attrelid = 'haf_stats_backend.post_engagement'::REGCLASS AND a.attnum > 0 AND NOT a.attisdropped),
        (SELECT string_agg(t::TEXT, ',' ORDER BY t::TEXT) FROM haf_stats_backend.post_engagement AS t),
        (SELECT string_agg(t::TEXT, ',' ORDER BY t::TEXT) FROM haf_stats_backend.post_engagement_votes AS t));
$$;

CREATE TEMP TABLE ci_votes_moved AS SELECT pg_temp.ci_votes_state() AS state;

DO $moved$
DECLARE
    _want CONSTANT TEXT := concat_ws(' | ',
        'account_id,day,posts,comments,replies_received',
        '(18801,2020-01-01,1,0,0),(18804,2020-01-02,0,1,2)',
        '(18801,2020-01-01,5,2),(18802,2020-01-01,3,0),(18803,2020-01-02,0,4)',
        'author_id,permlink,post_day,reply_count',
        '(18801,unvoted,2020-01-01,3),(18801,voted,2020-01-01,1)',
        '(18801,voted,7)');
    _got CONSTANT TEXT := (SELECT m.state FROM ci_votes_moved AS m);
BEGIN
    IF _got IS DISTINCT FROM _want THEN
        RAISE EXCEPTION E'#188: the vote counts'' move left\n  %\nnot\n  %', _got, _want;
    END IF;
    RAISE NOTICE '#188: the vote counts moved to account_vote_daily and post_engagement_votes, their columns dropped';
END
$moved$;

\i :pcs_file

DO $again$
BEGIN
    IF pg_temp.ci_votes_state() IS DISTINCT FROM (SELECT m.state FROM ci_votes_moved AS m) THEN
        RAISE EXCEPTION E'#188: loading process_content_stats.sql again changed the moved tables:\n  %', pg_temp.ci_votes_state();
    END IF;
    RAISE NOTICE '#188: loading process_content_stats.sql again left the moved tables as they were';
END
$again$;

DROP TABLE haf_stats_backend.account_content_daily, haf_stats_backend.account_vote_daily,
    haf_stats_backend.post_engagement, haf_stats_backend.post_engagement_votes;
ALTER TABLE ci_cv_kept.account_content_daily SET SCHEMA haf_stats_backend;
ALTER TABLE ci_cv_kept.account_vote_daily SET SCHEMA haf_stats_backend;
ALTER TABLE ci_cv_kept.post_engagement SET SCHEMA haf_stats_backend;
ALTER TABLE ci_cv_kept.post_engagement_votes SET SCHEMA haf_stats_backend;
DROP SCHEMA ci_cv_kept;

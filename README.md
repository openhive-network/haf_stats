# haf_stats

A HAF application providing financial categorization, RC attribution, delegation graph traversal, proxy chain resolution, and supply time-series for the Hive blockchain.

## Scope

Serves as the backend data layer for:
- **Item 7** — HAF Backend APIs (financial analysis per user, RC footprint, network supply)
- **Item 4** — RC Footprint & DApp Usage Dashboard
- **Item 5** — Influence & Delegation Map (graph traversal only)
- **Item 6** — Hive Reporting Dashboard (supply, RC utilization, HP distribution)

### What this app covers

Only endpoints with **no equivalent in any existing HAF API**. Before adding anything new, check the existing APIs at `api.syncad.com`.

| Endpoint | Unique because |
|---|---|
| `get_account_financial_summary` | Categorized incoming/outgoing flows per account — not in any existing API |
| `get_account_rc_footprint` | RC cost by op type and DApp — not in any existing API |
| `get_account_content_stats` | Per-account posting & engagement (posts/comments/votes/replies) + author rewards — not aggregated in any existing API |
| `get_account_community_activity` | Per-account posts/comments grouped by community — hivemind's `bridge` API returns paginated post *lists* with a community field, never per-community counts |
| `get_account_interactions` | Per-account outgoing interactions grouped by counterparty — every existing API groups an account's activity by op type or DApp, never by *who it was with* |
| `get_network_rc_utilization` | Network-wide RC consumption by category — not in any existing API |
| `get_network_custom_json_usage` | Per-`id` network custom_json usage time-series (op counts, bytes, estimated RC) — no existing API breaks custom_json out by id |
| `get_network_top_custom_json` | Leaderboard of most-used custom_json ids / DApps / categories — no existing API ranks custom_json actions |
| `get_witness_missed_blocks` | Windowed missed-vs-produced blocks per witness, with the produced-slot denominator that makes a reliability rate meaningful — hafbe-api exposes only a **lifetime** cumulative `missed_blocks` counter on the witness list, never a time-bounded figure or a series |
| `get_network_supply` | HIVE/HBD/VESTS supply **time-series** — existing TVL endpoint is snapshot-only |
| `get_network_hp_distribution` | Bucketed HP stake distribution — existing top-holders is a ranked list, not bucketed |
| `get_network_vote_stats` | Network-wide vote activity time-series (up/down/unvotes, self-votes, unique voters) — no existing API aggregates votes |
| `get_network_content_volume` | Posts/comments **created** per period + unique authors (chain-exact: edits excluded, delete→re-create counted) — no existing API aggregates content volume |
| `get_network_author_retention` | First-post author cohorts + 30/90/180-day created-content retention (edits excluded) — distinct from all-account funnel retention |
| `get_network_top_accounts` | Time-bounded multi-metric account leaderboard (rewards, transfers, HP, op counts) — balance-api has per-account history only, hafbe has witness rankings only |
| `get_hp_delegation_graph` | Recursive delegation graph from a root account — per-account list exists in balance-api, recursive traversal does not |
| `get_governance_proxy_chains` | Recursive proxy chain traversal (A→B→C→D) — hafbe-api has single-level proxy-power only |

### What is covered elsewhere — do not re-implement

| Data | Covered by |
|---|---|
| HP delegations per account (list) | `balance-api /accounts/{account}/delegations` |
| RC delegations per account (list) | `balance-api /accounts/{account}/rc-delegations` |
| Witness list, current rank, voter counts, vote history | `hafbe-api /witnesses` and sub-routes — haf_stats owns only the missed-block **time series** (`get_witness_missed_blocks`), and deliberately returns no rank/is_active so the two never drift |
| DHF proposal vote history (per-proposal audit log) | `hafbe-api` — MR 485 (`get_proposal_votes_history`) |
| DHF proposal voter counts (aggregate) | `hafbe-api` — belongs there for governance consistency |
| Transaction throughput time-series | `hafbe-api /transaction-statistics` |
| Transfer volume aggregates | `balance-api /transfer-statistics` |
| DAU / total accounts | `hafbe-api` (in development) |
| TVL (current snapshot) | `balance-api /total-value-locked` |

## Architecture

Follows the standard HAF app pattern:

```
hived (consensus node)
  └─ sql_serializer → PostgreSQL (hafd schema)
                          └─ haf_stats (this app)
                               ├─ haf_stats_backend  (tables)
                               ├─ haf_stats_endpoints (PostgREST API)
                               └─ haf_stats_app       (control + main loop)
```

All business logic lives in PL/pgSQL. No application server.

## Directory Structure

```
db/
  builtin_roles.sql         Role definitions
  haf_stats_app.sql         Schemas, control tables, HAF context, main() loop
  process_block_range.sql   Block range dispatcher (calls all processors in order)
  op_type_registry.sql      Every hafd.operation_types name / hardcoded op id the processors
                            depend on, plus the install-time assertion that verifies them
  process_financial.sql     ✓ Author rewards, curation, interest, transfers, power-up/down
  process_rc.sql            RC estimate: calibrated per-op-type rates (rc_avg_cost, rc_rate) and the account seq-range helper
  exact_rc.sql              Exact per-operation RC from hafd.transactions.rc_cost where HAF records it (#44); see Exact RC
                            (also the range split the rollups use, and the rc_exact backfill)
  process_content_cohorts.sql
                            ✓ First-post author retention cohorts
  process_community_registry.sql
                            ✓ Community names/types/titles from account_created + community
                            custom_json ops (owner/admin gated)
  process_witness_blocks.sql
                            ✓ Per-witness blocks produced + scheduled slots missed, per day
  daily_retention.sql       The retention window of active_users_daily and account_custom_json_daily
                            (#124), and the in-place conversion of a database that predates it

Dockerfile                  App image (one image, three services, dispatched by verb)
Dockerfile.rewriter         The public REST surface: nginx + endpoints/rewrite_rules.conf
                            and endpoints/rpc_arguments.lua

endpoints/
  endpoint_schema.sql       All PostgREST-exposed SQL functions
  rewrite_rules.conf        nginx URL → RPC function mappings
  rpc_arguments.lua         Each RPC function's declared arguments, which the rewriter
                            forwards as a form POST body (common-ci-configuration's
                            hive.rpc_form), so a value like not.x is not read as a filter

scripts/
  common.sh                 Shared variables and helpers
  install_app.sh            One-time schema installation
  process_blocks.sh         Starts the infinite block-processing loop
  rebuild_account_cohorts.sh
                            Rebuilds account cohorts after definition changes
  rebuild_content_cohorts.sh
                            Rebuilds content-creator cohorts (required on already-synced nodes)
  rebuild_community_registry.sh
                            Re-derives community names/types/titles (idempotent; install
                            self-heals an empty registry, so this is for forced rebuilds)
  rebuild_content_volume.sh
                            Rebuilds network content-volume tables and per-account content
                            columns (repairs double-counts / stale post over-reporting) and
                            populates the community dimension on already-synced nodes
  rebuild_financial.sh      Rebuilds account financial aggregates after a shape or category change
  rebuild_network_custom_json.sh
                            Rebuilds network custom_json usage (network_custom_json_daily)
                            on already-synced nodes (forward-only otherwise)
  rebuild_witness_blocks.sh Rebuilds per-witness block production (witness_blocks_daily)
                            on already-synced nodes (install self-heals an empty table)

docker/
  docker-compose.yml        Production stack (5 services + a profiled teardown)
  docker-compose-test.yml   Fast test stack (pre-synced block_log; no rewriter)
  .env                      Image versions, registry and host ports
  haf_stats_nginx.conf.template
                            The rewriter's nginx config; the entrypoint substitutes
                            POSTGREST_HOST/PORT and RESOLVER (the DNS server nginx
                            re-resolves POSTGREST_HOST through per request; default
                            127.0.0.11, Docker's embedded DNS) and inlines
                            endpoints/rewrite_rules.conf. A POSTGREST_HOST listed
                            in /etc/hosts (localhost, a compose extra_hosts entry),
                            which nginx's resolver does not read, is replaced by its
                            hosts-file address at start and is not re-resolved
  rewriter_entrypoint.sh    Renders the template above, then execs nginx
  docker-compose-ci.yml     CI stub stack: builds Dockerfile.rewriter and runs the
                            tavern suite against it, with no HAF instance
  docker-compose-ci-test.yml
                            CI stack for the install/reinstall and regression lanes
  overrides/                Compose overrides layered on by CI (fast healthchecks, ci.yml)
  docker_entrypoint.sh      Dispatches install_app / process_blocks / uninstall_app
  block-processing-healthcheck.sh
                            In-image healthcheck for haf-stats-process

tests/
  tavern/                   API integration tests (pytest + Tavern)
  unit/                     Static tests, no database (PYTHONPATH=. pytest tests/unit/)
  privileges.sql            Lists haf_stats' owners and ACLs (functions, tables,
                            sequences, columns, schemas), its default privileges and
                            role memberships (#82)
  expected_privileges.txt   The committed result of privileges.sql. reinstall-test fails
                            when either install differs from it; and
                            unit/test_privileges_pinned.py fails when a GRANT in the
                            install sources is missing from it, or a REVOKE of PUBLIC
                            EXECUTE does not hold in it. An intended privilege change
                            means regenerating it (command in privileges.sql's header),
                            so the change shows up in review
```

## Resource requirements

Measured on 2026-10-23 on a full-history HAF 1.28.8 node (PostgreSQL 18), with haf_stats
at head (block 111,019,709) and develop `4a43cf5` installed. The figures are logical
PostgreSQL sizes (`pg_total_relation_size`: tables, indexes and TOAST together) in binary
units, as `pg_size_pretty` prints them: 1 GB here is 1024^3 bytes, so 254 GB is 273
decimal GB.

**Logical size: about 254 GB**, all of it in `haf_stats_backend` (106 GB of heap and
148 GB of indexes). `haf_stats_app` holds only bookkeeping (112 kB).

| Table | Size | Rows (approx.) |
|---|---:|---:|
| `active_users_daily` | 90 GB | 542 M |
| `account_custom_json_daily` | 78 GB | 561 M |
| `account_financial_daily` | 29 GB | 108 M |
| `comment_registry` | 28 GB | 133 M |
| the other 30 tables | 30 GB | |

These figures predate issue #110, which stores `account_financial_daily`'s category and
direction as compact codes, lets a node with hivemind leave `comment_registry` empty (see
[Content source](#content-source)) and prunes the processor-only `network_voter_daily` /
`network_author_daily` to the window the processor still reads. Measured on a replay at
block 44.8M that was ~11 GB of avoidable on-disk size (ZFS lz4); re-measure after a replay.

They also predate issue #124, which keeps the per-account rows of `active_users_daily` and
`account_custom_json_daily` only for a recent window (see
[Per-account daily rows](#per-account-daily-rows-a-recent-window-only)): from late 2021 the two
together grow by several hundred thousand rows a day, almost all of them custom_json bots.

They also predate issue #120, which keys `account_custom_json_daily` and
`network_custom_json_daily` on HAF's `custom_json_type_id` (SMALLINT, `hafd.custom_json_types`)
instead of the id text: ~13 bytes less per row, in the heap and again in the primary key. The
install converts an existing node's tables in place, once, keeping their rows. The account table's
rewrite holds its ACCESS EXCLUSIVE lock throughout and takes a while on a large node (~5 s per
million rows measured, so ~45 min at the 561 M rows above, plus the I/O); the install says so
before it starts, and an id with no `hafd.custom_json_types` entry fails it with nothing changed.

For comparison, the app schemas on the same node:

| Schema | Size |
|---|---:|
| `hivemind_app` | 558 GB |
| `haf_fyp_app` | 270 GB |
| **`haf_stats_backend`** | **254 GB** |
| `hafbe_bal` | 84 GB |
| `hafbe_app` | 80 GB |
| `hivesense_app` | 61 GB |
| `reptracker_app` | 27 GB |

The whole HAF database on that node is 5.3 TiB logical (HAF's own `hafd` schema is
4.0 TiB of it). On that node's compressed ZFS dataset it takes 2.6 TiB on disk: about 2x
for the database as a whole (the dataset's own compressratio, 2.19x, also counts files
outside the database). If haf_stats compresses like the rest, its on-disk share is
roughly 125 GB. Plan for the logical figure if your storage does not compress.

The tables grow with chain activity. The largest, `active_users_daily`, gained about
40,000 rows a day over the 30 days before the measurement, at about 180 bytes a row
(indexes included): roughly 7 MB a day. An earlier figure from another install (354 GB,
2026-09-04, quoted in #63) is superseded by this one.

**Initial sync: no clean from-zero measurement exists yet.** The one data point is a
catch-up on the node above: haf_stats went from block 77.05 M to head (about 34 M
blocks) in about 36 hours, an average of roughly 0.95 M blocks an hour, on an 8-core
machine shared with every other HAF app and partly slowed by another app's index build
(start block, duration and slowdown from the operator's notes of that rebuild). Read it as an
indication for the busy part of the chain only. Early blocks are much lighter, so a
from-zero sync does not scale linearly from it. The one-time rollup backfills that
`install_app.sh` step 8 runs on an already-synced node are also unmeasured at mainnet
scale (see the comment there).

**The period, monthly and retention rollups are empty during massive sync.** Outside it they
are refreshed whenever a batch crosses a 1200-block boundary; in massive sync each processor
records the earliest day it would have refreshed from instead
(`haf_stats_app.deferred_rollup_refreshes`), and the first batch outside massive sync runs each
refresh once from that day, before processing its blocks. On the hivemind content source the
engagement rollup is the exception: its refresh reads hivemind, which a batch may read only after
process_content_stats' hivemind guard (`wait_for_hivemind`, #118), so that batch runs it after
the guard instead. The guard normally returns at once, since the block drivers start a batch only
once hivemind has reached it (#123). `install_app.sh`
does the same over a context already past massive sync, the engagement refresh only when hivemind
has reached every processed block. A sync stopped while still in massive sync (e.g.
`--stop-at-block`) leaves them empty, so the period, monthly and retention endpoints answer
nothing meaningful, until the first live batch or the calls that batch makes:

```sql
SET ROLE haf_stats_owner;
SELECT haf_stats_app.prepare_rollup_refreshes(FALSE);
SELECT haf_stats_app.run_deferred_engagement_refresh();
```

On the 1→5M range that one call took about 4 s. CI's `sync` job, `.aidev/run-checks.sh`'s
sync step and `docker/docker-compose-test.yml` all stop at a block in massive sync and make
these calls before anything reads the rollups.

### Per-account daily rows: a recent window only

`active_users_daily` (one row per account, day and op class) and `account_custom_json_daily` (one
per account, day and custom_json id) keep their rows only for a recent window
(`db/daily_retention.sql`, #124). The window is `haf_stats_app.app_config.daily_retention_days`
(default 35, at least 7) and ends at a month start: the first day kept is the 1st of the month
that day count back reaches, so between 35 and about 66 days are kept and the month in progress is
always among them. A day leaves only once everything derived from it is final:

- for `active_users_daily`, its day, week and month in `active_users_period_counts` and its month
  in `active_users_account_monthly`. During massive sync, where those refreshes are deferred, the
  prune first restates the periods before the window and moves the deferred record up to it;
- for `account_custom_json_daily`, its `rc_exact`: a day whose custom_json rows are not all exact
  while its blocks record RC is filled by `haf_stats_app.backfill_rc_exact` first. Its rows then
  move to `account_custom_json_monthly`, one row per account, month and id, with the RC each day
  was priced at then (`rc_exact` where set, else the estimate at that day's rate), so a later rate
  recalibration does not reprice those months.

The batch that crosses the window's month boundary does the work; every other batch only checks
it. `haf_stats_app.daily_retention_floor` records the first day each table still holds.
`active_users_daily` is keyed `(op_class, day, account_id)`, the shape of its one remaining read.

What the endpoints do with it:

- `/network/daily-active-users` reads only `active_users_period_counts`, so it takes one
  `operation_types` class or `all`; a list of several classes is refused (400), since the union
  of their accounts cannot be counted from the per-class rows.
- `/network/top-accounts` `transaction_count`, `/account/{account}/dapp-footprint` and
  `/account/{account}/rc-footprint` with `group_by=app` or `category` widen a range that starts
  before the window to whole calendar months (from the 1st of `from_date`'s month, and to the end
  of `to_date`'s month when that is before the window too). `dapp-footprint` reports the range it
  summed in `from_date`/`to_date`. Ranges inside the window, and month-aligned ones, answer
  exactly as before. `rc-footprint` `group_by=op_type` and `/account/{account}/rc-footprint-timeline`
  read the operations and are never widened.
- A refresh from genesis (`refresh_active_users_periods('2016-03-24')`) restates only from the
  first kept day: the rollups are the only record of the periods before it.

Upgrading a node that ran an earlier version converts it in place, in steps that each commit, so
an interrupted install resumes: the active-user rollups owed before the window are restated a
month at a time, `active_users_daily` is rebuilt on its new key from its kept rows (dropping
`idx_aud_opclass_day`), and `account_custom_json_daily`'s older rows are rolled into months a range
of accounts at a time before the table is replaced by its kept rows. The end state is a fresh
replay's. `scripts/rebuild_custom_json.sh` rebuilds both custom_json tables and applies the window
again when its replay is done.

## Quick Start (Development)

**Prerequisites:** Docker, a pre-synced HAF `block_log` snapshot in `docker/blockchain/`.

```bash
cd docker
# edit docker/.env directly -- compose reads THAT file, not .env.local
docker compose -f docker-compose-test.yml up --abort-on-container-exit
```

**Production:**

```bash
cd docker
docker compose up -d
```

> ⚠️ **`latest` tracks develop HEAD, and it is the shipped default.** `.env` ships
> `HAF_STATS_VERSION=latest`, and since #66 CI republishes `latest` for both the app
> image and the rewriter on every green develop pipeline. So both lanes now work from a
> clean clone — and both follow develop unless you pin. Pin a version or a SHA for
> anything you need to reproduce.
>
> This block previously said no `latest` existed and told you to pin a published SHA;
> that was true until #66 and is why these lanes used to fail loudly instead of moving
> underneath you. One behaviour change worth knowing: `haf-stats-rewriter` is the one
> service with a `build:` stanza, so it used to fall back to building your working
> tree when the pull failed. It now pulls instead — edit the rewriter and run the
> documented command and your change is silently absent unless you pass `--build`. The
> **development** stack above has no rewriter and no `build:`; it reads
> `${HAF_STATS_VERSION}` from `.env` with no default of its own, so it follows `latest`
> the same way, and a pin that does not resolve has nothing to fall back on.
>
> To pin, one variable covers the app image and the rewriter:
>
> ```bash
> HAF_STATS_VERSION=<8-hex-sha> docker compose up -d
> ```
>
> **The rewriter image was renamed** from `haf_stats/rewriter` to
> `haf_stats/postgrest-rewriter`, the name the sibling apps use
> ([#83](https://gitlab.syncad.com/hive/haf_stats/-/issues/83)). CI publishes only the new
> name; the old one is no longer updated. A SHA built **before** the rename exists only
> under the old name, so pinning one of those needs the rewriter set explicitly — the
> whole reference, tag included:
>
> ```bash
> HAF_STATS_VERSION=<old-sha> \
> HAF_STATS_REWRITER_IMAGE=registry.gitlab.syncad.com/hive/haf_stats/rewriter:<old-sha> \
>   docker compose up -d
> ```
>
> Without it the rewriter pull fails and Compose quietly builds your working tree instead.
>
> This is **this repo's** Compose file, where `HAF_STATS_REWRITER_IMAGE` is the whole
> image reference. haf_api_node's variable of the same name takes **no tag** — its
> `haf_stats.yaml` appends `:${HAF_STATS_VERSION}` — so there the value is
> `registry.gitlab.syncad.com/hive/haf_stats/rewriter`, without `:<old-sha>`.

### Every rebuild refuses to run while the processor is connected

All eight `rebuild_*.sh` scripts `TRUNCATE` their tables and replay them. Each one now
refuses to start while a block processor is connected, names the session holding it, and
re-checks after the replay in case one started mid-rebuild (#98). The check keys on the
processor's CONNECTION — matched by its `haf_stats_block_processing` application name
under either loop — not on what that connection is doing, because under the generic HAF
driver an idle connection is a working processor between ranges.

**Stop the `haf-stats-process` container** and restart it after the rebuild. Neither
`SELECT haf_stats_app.stop_processing();` nor `SELECT hive.app_pause('haf_stats');`
clears the check: the first stops only the legacy `CALL main()` loop, and the second
leaves the driver connected.

If the container is already stopped and a rebuild still refuses, the session it names is
an orphaned backend left by an abrupt stop. It clears on TCP keepalive — commonly two
hours — or at once with `SELECT pg_terminate_backend(<pid>);`.

The predicate itself lives in `scripts/common.sh`, once, rather than in each script.

### Rebuilding account cohorts

Changes to account-creation or retention definitions require rebuilding the
historical cohort tables. Stop the block processor, then run:

```bash
./scripts/rebuild_account_cohorts.sh
```

`FROM_BLOCK`, `TO_BLOCK`, and `BATCH_SIZE` may be supplied as environment
variables. Restart the processor after the rebuild completes.

### Rebuilding content cohorts

`get_network_author_retention` builds its cohort membership
(`author_cohort_members`) only by processing blocks forward, so deploying it onto
an already-synced node leaves the historical cohorts empty — the install hook only
rebuilds the summary *from* that membership table. Run this one-time backfill
after install, with the block processor stopped:

```bash
./scripts/rebuild_content_cohorts.sh
```

It reads `network_author_daily`, so `get_network_content_volume` must already be
installed with its history present. The processor keeps only the last 181 days of that
table (the cohort window), so for a rebuild reaching further back run
`./scripts/rebuild_content_volume.sh` first, which restores its full history, and this
script right after it, before the processor starts. `FROM_BLOCK`, `TO_BLOCK`, and
`BATCH_SIZE` may be supplied as environment variables. Restart the processor after it
completes.

For a one-time full-history rebuild, raise `BATCH_SIZE` well above the `10000`
default — content cohorts are heavy per block (a `comment_operation` scan plus a
180-day pending-member rescan each batch), so `BATCH_SIZE=1000000` rebuilds full
mainnet history (~107.6M blocks) in roughly 1h35m versus ~10,760 batches at the
default. The script `TRUNCATE`s `author_cohort_retention` first, so on an
already-populated node `get_network_author_retention` returns `[]` until the
rebuild's final refresh — run it as a maintenance window.

### Rebuilding financial aggregates

`account_financial_daily` stores each row's category as its operation type id and its
direction as a boolean (issue #110); the endpoints still serve and accept the canonical
op-type names (`author_reward_operation`, ...) and `incoming`/`outgoing`. An install that
finds the table in an earlier shape -- TEXT `category`/`direction` columns, whichever
vocabulary they hold (issue #26 changed it) -- **drops it and creates it again, empty**,
and says so with a warning: no row is converted. Until it is repopulated the financial
endpoints, author rewards in `get_account_content_stats` and the bounded-range reward and
transfer leaderboards report nothing for history. To repopulate it, with the block processor
stopped throughout (with it up the install skips; see [Install lock](#install-lock)):

```bash
docker compose stop haf-stats-process
docker compose run --rm haf-stats-setup      # the install; `up -d` would start the processor again
./scripts/rebuild_financial.sh
docker compose start haf-stats-process
```

Outside compose, the same steps are: stop the processor, run `./scripts/install_app.sh`, run
`./scripts/rebuild_financial.sh`, start the processor.

`FROM_BLOCK`, `TO_BLOCK`, and `BATCH_SIZE` may be supplied as environment
variables. By default `TO_BLOCK` is the app's recorded `last_processed_block`,
not the HAF head; values beyond `last_processed_block` are rejected so restarting
the processor cannot process rebuilt blocks a second time. Restart the processor
after the rebuild completes.

### Rebuilding content volume

`get_network_content_volume`'s daily counters (`network_content_daily`) are
accumulated with an **additive** upsert (`posts = posts + EXCLUDED.posts`), because
a calendar day is assembled from many block-range batches. That makes the counters
non-idempotent: any out-of-band reprocess of an already-counted block range
double-counts posts/comments (issue #42). Author counts are a membership set and
stay correct. **Do not** repair by hand-running `SELECT process_content_stats(...)`
— that reintroduces the double-count (and re-doubles votes/engagement, which share
that scan). Use this script, which drives the narrow `process_content_volume` and
starts from a clean slate:

```bash
./scripts/rebuild_content_volume.sh
```

It replays from the deployment's [content source](#content-source): the
`comment_registry` replay, or hivemind's creations. `HAF_STATS_CONTENT_SOURCE=internal` or
`=hivemind` switches the recorded source first, which is how an existing deployment changes
source short of a replay; on the hivemind source the script refuses to start unless hivemind
has already reached the app's last processed block. It also restores
`network_author_daily`'s full history, which the processor otherwise keeps only for the
cohort window: if the content cohorts need rebuilding too, run
`rebuild_content_cohorts.sh` right after this one, before the processor starts.

This same script also repairs a stale over-report in **`account_content_daily`**'s
content columns (`get_account_content_stats`): before the create/edit dedup landed
(#13) the per-account path counted raw comment ops — edits included — as posts, and
unlike the network tables `account_content_daily` had no rebuild path, so affected
deployments kept the inflation permanently. `process_content_volume` now rebuilds its
`posts`/`comments`/`replies_received` creates-only from the same genesis registry
replay (so `SUM(account.posts) == network.posts` by construction). It **zeroes** those
three columns rather than truncating the table, because `votes_cast`/`votes_received`
come from a separate vote scan this path does not reproduce and are already correct —
they are preserved untouched. One rebuild therefore fixes both defects at once.

The rebuild covers exactly `[1, last_processed_block]`, clears the three network content
tables (and zeroes the account content columns), replays ascending batches, then reseals
the endpoint rollup `network_content_period_counts` in one transaction. Because the
network endpoint reads only that rollup — refreshed last — it keeps serving the previous
series until the reseal commits, so it never returns partial history. `account_content_daily`
is read directly (no rollup), so `get_account_content_stats` shows low/growing counts
during the offline rebuild window — the same accepted behavior as `rebuild_financial.sh`.

The range is fixed at both ends, not merely defaulted, because content volume carries
cross-batch state (`comment_registry`) that the other rebuild scripts do not:

* The start block is always `1` and is not configurable — create-vs-edit classification
  replays the registry from genesis, so a partial-range rebuild misclassifies.
* `TO_BLOCK` must equal `last_processed_block` (its default). A **short** rebuild
  strands the registry at `TO_BLOCK` while the processor resumes at
  `last_processed_block + 1` and never revisits the gap: the gap's days stay missing
  from `network_content_daily` forever, and later edits of comments created there are
  miscounted as new posts. A **long** one double-counts after restart.

> **If the rebuild fails or is interrupted part-way, do not start the processor.** The
> `TRUNCATE`/zeroing and every completed batch have already committed, so the tables
> describe only a prefix of history while `last_processed_block` still points at the tip
> (`account_content_daily`'s content columns are likewise zeroed-then-partially-rebuilt
> and under-report). Restarting the processor would resume past the gap with a stranded
> registry and corrupt the counts permanently. Re-run the script to completion first —
> each run re-`TRUNCATE`s the network tables and re-zeroes the account content columns
> from a clean slate, so re-running is always safe, and after a failure it is mandatory.

`BATCH_SIZE` defaults to `1000000`: content volume is heavy per block and each batch is
its own `psql` process, so full mainnet history (~107.6M blocks) is ~108 batches rather
than the ~10,760 the old `10000` default would have cost. Measured read-only against a
~108M-block mainnet node: ~1.5h for the scan/classify pipeline alone (throughput tracks
comment-op density, not block count — 2019 is the heaviest era, not 2023), plus the three
`INSERT`s (`network_author_daily` alone ends up ~21M rows) and per-batch connect/plan
overhead on top. **Budget ~2–4h wall-clock for a full genesis rebuild on a mainnet-sized
node.** The processor must stay stopped for the entire run — not just for the duration,
but because `haf_stats` falls behind on votes/engagement/account stats while it's down and
needs time to catch up afterward. Plan the maintenance window accordingly.

The script refuses to start while the block processor is connected — under either loop,
matched by its `haf_stats_block_processing` application name — and re-checks before the
reseal in case one started mid-rebuild. **Stop the `haf-stats-process` container first**
and restart it after the rebuild completes.

`SELECT haf_stats_app.stop_processing();` stops only the legacy `CALL main()` loop. Under
the generic HAF driver (#85) the registry-era equivalent is
`SELECT hive.app_pause('haf_stats');`, which needs a HAF carrying the application
registry. Stopping the container works under both, which is why it is the instruction.

Recurrence is also blocked at the database level: `process_content_stats` now refuses any
block range at or below `app_status.last_processed_block`, so the out-of-band reprocess
that caused #42 raises instead of silently double-counting. The HAF context is
non-forking, so the live loop only ever moves strictly forward and is unaffected.

The likely proximate cause of #42 — `process_content_volume_backfill`, an unguarded
additive-upsert function that was never committed to this repo but existed as drift on at
least one deployment, writing exactly the three tables found doubled — is dropped by
`install_app.sh` on every install/migration, not just by hand on the affected node.
`process_content_volume` (above) is itself additive and unguarded in the same way; it is
safe only because `rebuild_content_volume.sh` always `TRUNCATE`s first. Do not call either
function directly outside that script.

This is also the **only** way to populate the community dimension
(`comment_registry.community` + `account_community_daily`, feeding
`get_account_community_activity`) on a deployment that synced before that feature landed.
It cannot be self-healed at install time like the other rollups: a comment's community is
inherited from its root post, and the create-vs-edit classification that identifies
creations only replays correctly from genesis.

The community classification needs a populated `community_registry`, which
**`install_app.sh` has already backfilled** (step 8a, batched). So the upgrade recipe is:

```bash
./scripts/install_app.sh                     # processor stopped (with it up this skips); backfills community_registry, batched
psql -c "SELECT COUNT(*) FROM haf_stats_backend.community_registry"   # expect > 0
./scripts/rebuild_content_volume.sh          # derives the per-comment community dimension
```

Only run `rebuild_community_registry.sh` if that count is 0, or if the registry must be
re-derived after a rules change — running it routinely adds a second full-history sweep for
nothing.

### Rebuilding the community registry

`community_registry` / `community_role` hold community names and titles, plus the type
implied by the community's name at registration (hivemind's later `updateProps` type
changes are not tracked). Unlike the content rebuilds, `process_community_registry` is
**idempotent** — registration is `ON CONFLICT DO NOTHING` and roles/titles are
last-writer-wins over an ordered replay — which is why `install_app.sh` can backfill it
directly. Use the script only when the table is *not* empty and must be re-derived, e.g.
after changing the authorization rules:

```bash
./scripts/rebuild_community_registry.sh
```

The range starts at Hivemind's community start block (37,500,000), not block 1: no account
created before it is ever a community, so earlier blocks cannot contribute. `FROM_BLOCK` is
not configurable, because roles are ordered state — an account can only grant a role it
already holds — so a partial start would drop the grants that authorize later
`setRole`/`updateProps` ops.

## Operation-Type Dependencies

Processors resolve Hive operation types by **name**, not by literal id:

```sql
SELECT id FROM hafd.operation_types WHERE name = 'hive::protocol::producer_missed_operation'
```

That is deliberate. Non-virtual op ids are consensus-ordered and stable, but **virtual** ids are
assigned after the non-virtual block, so adding one non-virtual operation at a hardfork shifts
every virtual id at once.

The catch is that name resolution fails **silently**. A renamed op makes the lookup return `NULL`,
the aggregation arm matches no rows, and the endpoint reports zeros with no error anywhere. This is
a real failure mode, not a hypothetical one: `hive::protocol::sps_fund_operation` was renamed to
`dhf_funding_operation` and no longer resolves on any current node, and `docs/VERIFICATION.md` (D5)
records the same class of bug inside this app — `process_rc` looked up `'custom_json_operation'`
without the `hive::protocol::` prefix, got `NULL`, and silently lost every custom_json attribution.

**`db/op_type_registry.sql` is the single place these dependencies are declared** — both the names
resolved at runtime and the handful of op ids the code hardcodes (`0` vote, `1` comment,
`2` transfer, `17` delete_comment, `18` custom_json, and `73` `ineffective_delete_comment`, which is
*virtual* and therefore the unstable one). `scripts/install_app.sh` runs
`haf_stats_app.assert_op_types()` twice — once at step 3d, before anything writes data, and again at
step 8f once the endpoints exist.

The first call is positioned deliberately. Step 8 backfills `witness_blocks_daily`, and that
processor's produced arm writes a full table even when its missed arm has gone blind; since
`backfill_rollup_if_empty` only ever fires on an empty rollup, a late assertion would fail *after*
the wrong data became permanent.

### What aborts the install, and what only warns

**Fatal** — something is broken on this node *right now*, in a way that yields wrong or empty data
with no other symptom:

| | |
|---|---|
| a registered name no longer resolves | that lookup is `NULL` today |
| a registered id no longer carries its name | that filter reads a different operation |
| a name is looked up **without** the `hive::protocol::` prefix | that lookup is `NULL` today — this is D5 again |

**Warning** — the registry and the code have drifted apart, but nothing is broken on this node:
code resolves a name the registry does not declare; the registry declares a name no installed
function resolves any more; code hardcodes an op id the registry does not declare.

That split is a correctness decision, not a soft one. This app only drops the exact signatures it
immediately recreates — never a whole schema — so a *renamed* or *re-signatured* function's body
persists in `pg_proc`, and bodies accumulate across releases. If a later release renames a
processor and deletes its now-unused registry row, the orphaned body still carries that literal; a
*fatal* drift check would abort every subsequent install, and since `haf-stats-process` gates on
setup completing and `haf-stats-api` on process being healthy, the whole stack would stay down over
a bookkeeping mismatch — recoverable only by a manual `DROP FUNCTION` on the production node. Drift
is a code-review concern; broken data is an install concern.

The one fatal arm that *is* driven by the code scan — the unprefixed-lookup check — is therefore
scoped at step 3d to the schemas step 3 has just reloaded, and only runs across the endpoints at
step 8f, once step 6 has replaced those bodies. Without that, a release fixing a shipped unprefixed
lookup in an endpoint would abort against the stale body it was about to replace.

**Adding a processor that needs a new op type: add a row to
`haf_stats_app.expected_op_type_names()`.** The scan reads installed function bodies — both classic
`AS $$…$$` bodies and SQL-standard `BEGIN ATOMIC` ones, which keep their body in `prosqlbody` and
leave `prosrc` empty — so forgetting is not silent. It cannot see a name or id assembled at runtime
by `format()` or concatenation, or one that lives outside a function body (a view definition, a
column default); those still have to be registered by hand. Removing a dependency means deleting
its row, and the assertion warns when one is left behind.

`haf_stats_app.scanned_op_type_literals()` and `haf_stats_app.scanned_op_type_ids()` expose the two
scans directly, which is how the drift arms are tested (a `WARNING` is not catchable in plpgsql).

### If a fatal arm is blocking a node that must come up

`HAF_STATS_SKIP_OP_TYPE_ASSERT=1 ./scripts/install_app.sh` downgrades the fatal arms to a single
loud warning. The check still runs and still prints the whole diagnosis — it just does not stop the
install, and it does **not** report success. Fix the cause and unset it.

**On a compose deployment that invocation does nothing.** `install_app.sh` runs inside the
`haf-stats-setup` container, whose service definition (in `haf_api_node`, not this repo) declares no
pass-through for the variable — so setting it on the host leaves the container at the default and
the install aborts again with the same message. Measured: with the variable exported on the host, a
`compose up` of that service still saw `HAF_STATS_SKIP_OP_TYPE_ASSERT=0`. It has to reach the
container, with the block processor stopped (while it runs, the install skips; see
[Install lock](#install-lock)):

```bash
docker compose -p haf -f <compose-file> run --rm \
    -e HAF_STATS_SKIP_OP_TYPE_ASSERT=1 haf-stats-setup
```

`run` reuses the service's own `command`, so the `--swagger-url=` argument is preserved (verified),
and it honours `depends_on`, so it waits for HAF to be healthy exactly as the normal install does.
The alternative is to add `HAF_STATS_SKIP_OP_TYPE_ASSERT` to that service's `environment:` block,
which is the better fix if the node needs it more than once.

It is there for the one case the step-3d scoping cannot reach: an **orphaned** function body left in
`pg_proc` by an earlier release, carrying a lookup that no longer exists anywhere in the source
tree. Nothing in a new release can replace a body whose signature it no longer ships, so without the
hatch the only route back is a manual `DROP FUNCTION` on the node — while `haf-stats-process` and
`haf-stats-api` stay down. The arm-4 message names the function and the `DROP FUNCTION` recovery for
exactly that reason.

The assertion is read-only and safe to run by hand at any time:

```bash
psql -d haf_block_log -c "SELECT haf_stats_app.assert_op_types();"
```

It warns and returns — never fails — when `hafd.operation_types` is absent or when the caller lacks
`USAGE` on schema `hafd`; neither is a statement about the app. An *empty* catalog is a hard
failure: that is a HAF node on which every op-type lookup in every processor would return `NULL`.

## Container image contract

`Dockerfile` builds one image used by three services, dispatched by
`docker/docker_entrypoint.sh` — the same `install_app` / `process_blocks` /
`uninstall_app` trio every `haf_api_node` app image exposes, which is what lets a module
file say `command: ["install_app"]` rather than reaching into the image for a script
path.

| Verb | Runs | Notes |
|------|------|-------|
| `install_app [--swagger-url=BASE] [--host=] [--port=] [--user=] [--schema=haf_stats_app] [--is_forking=FALSE]` | `scripts/install_app.sh` | idempotent; skips (exit 0) while the block processor holds the [install lock](#install-lock); an upgrade fails instead (exit 1) |
| `process_blocks [--host=] [--port=] [--user=]` | `scripts/process_blocks.sh` | infinite loop |
| `uninstall_app [--force] [--host=] [--port=] [--user=]` | `scripts/uninstall_app.sh` | destructive |

Connection settings default from the environment (`POSTGRES_HOST`, `POSTGRES_PORT`,
`POSTGRES_DB`, `POSTGRES_USER`); `--host=` / `--port=` / `--user=` override them and the
entrypoint forwards them, so a runbook copied from an upstream app works here.
`--postgres-host=`, `--postgres-port=` and `--postgres-user=` are accepted as synonyms
because that is balance_tracker's spelling. An argument no option loop recognises is an
error rather than being silently discarded.

`--postgres-url=` (also spelled `--url=`) is **recognised and refused**, with a message
pointing at `--host`/`--port`/`--user`. `haf_api_node`'s `hivemind.yaml` does pass
`--postgres-url=postgresql://haf_admin@haf/haf_block_log` to its uninstall service, and
all three of balance_tracker's scripts take the flag -- so this is a real gap, tracked in
issue #59.

It is refused rather than honoured because honouring it moves only the psql connection.
That used to mean the script dropped schemas on the URI's host while every message
reported the discrete one; since #75 the teardown reports the server that **answered** and
its confirmation compares against `SELECT current_database()`, so that particular blindness
is gone. The flag stays refused because honouring it properly still means the healthcheck's
`application_name` tag, passing the conninfo through to it, a redactor that survives
`?password=` and keyword/value forms, and the other scripts -- none of which exist yet.
Refusing is safe here, unlike for `--schema`: the flag appears in exactly one upstream
module file, on a service with no `restart:` key.

Two more flags are accepted only for module-file compatibility, and **both warn and
continue** rather than refusing. `--schema=` naming anything but `haf_stats_app` is
ignored with a warning, because the three schema names are fixed in the SQL; so is
`--is_forking=TRUE`, because `db/haf_stats_app.sql` creates the context non-forking.

Refusing either would be worse than useless. Upstream module files put
`restart: on-failure` on their app services — `balance_tracker.yaml` carries it on
block-processing, which is also where it passes `--schema=` — so exiting non-zero over a
flag this app cannot act on either way is a permanent crash-loop that blocks the whole
stack. (This repo's own `docker/docker-compose.yml` has no `restart:` key at all; an
earlier version of this paragraph claimed `haf-stats-setup` carried one, which was
imported from the sibling app and is false here.)

Anything that is not a verb but *is* runnable is still executed, so the previous
`command: ["/app/scripts/process_blocks.sh"]` form keeps working, and an argument
starting with `-` goes to bash — except `--help`, `-h`, `-?`, which print the
dispatcher's own usage.

### Runtime user

The image runs as `haf_stats`, **uid/gid 10001**, not root
([#64](https://gitlab.syncad.com/hive/haf_stats/-/issues/64)), with no supplementary
groups, no sudo rule and **no home directory** (`HOME=/nonexistent`, which it cannot
create). `PYTHONNOUSERSITE=1` turns Python's per-user site off. `/app` and the PATH
directories are root-owned and read-only to it.

What the processes write:

- the healthcheck's startup timestamp, `/tmp/block_processing_startup_time.txt`, via a
  `.tmp.<pid>` file beside it that is renamed into place;
- `haf_app_driver.py`'s log file, only if `LOG_FILE` is set (it is not by default).

Operator overrides that used to work only because the image ran as root now fail with
`Permission denied`:

- `HAF_STATS_STARTUP_TIME_FILE` or `LOG_FILE` pointing at a root-owned path or volume;
- a root-owned volume mounted over `/tmp` itself, which breaks the default startup file
  when `HAF_STATS_STARTUP_TIME_FILE` is unset;
- bind-mounting root-owned `0600` files into `/app` -- they must be readable by uid 10001.

Nothing binds a port, and every connection names its role explicitly (`POSTGRES_USER`),
so the OS user does not reach the database -- only a `peer` rule in `pg_hba.conf` would
make it matter.

### Block-processing healthcheck

The image ships `/app/block-processing-healthcheck.sh` — the path
`reputation_tracker.yaml` and its siblings hardcode — and `docker/docker-compose.yml`
attaches it to `haf-stats-process`. It is **not** declared as a `HEALTHCHECK` in the
Dockerfile: upstream does not, and an image-level check would also land on the one-shot
install and uninstall containers.

It replaces `psql -U haf_stats_user -c 'SELECT 1'`, which proved PostgreSQL answers and
nothing about whether `haf_stats_app.main()` was still running — and which connected as
`haf_stats_user`, a role that cannot see `hafd.contexts` rows. The mechanism is RLS on a
role outside `hive_applications_group`, not the `NOINHERIT` flag: `db/builtin_roles.sql`
grants `SELECT` on `hafd` directly, and sets `NOINHERIT` only where it creates the role
itself. The installer keeps the role out of the group, removing a membership an earlier
install left behind ([#88](https://gitlab.syncad.com/hive/haf_stats/-/issues/88)).

The signal is `hafd.contexts.last_active_at`, HAF's own column, written once per
`hive.app_next_iteration`. Healthy when it is fresher than
`HAF_STATS_HEALTHCHECK_MAX_AGE_SECONDS` (default 300) **and** later than this
container's start, or when `hive.is_app_in_sync()`.

Be precise about that column: it is written with a clock **one iteration old**
(`__now := NOW()` is a DECLARE initializer taking `transaction_timestamp()` of the
caller's still-open transaction), so the observed age spans up to *two* iteration
durations — 300s tolerates iterations of roughly 150s. It is also not a sub-batch
heartbeat, so on a long MASSIVE batch this check **can report unhealthy on a healthy
replay**. The window is a deliberately wide guess; narrow it once a batch has been timed.

### Building the image

From the **repository root** (the examples above `cd docker` first, and `docker/` holds no
`Dockerfile`):

```bash
docker build --build-arg GIT_HASH="$(git rev-parse HEAD | cut -c1-8)" -t haf_stats:local .
```

`GIT_HASH` is what `GET /version` and `get_health.version` report.
An image AIDEV publishes is built without it and carries the commit in its environment
instead, as `HAF_STATS_GIT_HASH` (`.aidev/project.yaml`, `publish:`): `install_app` records
that value in place of the baked one, checked the same way. A container given
`HAF_STATS_GIT_HASH` reports it whichever way its image was built.

- **Pass the argument.** Omit it and the build bakes `unspecified`, which
  `install_app` warns about. It reads as unset on purpose: an earlier default of `unknown`
  looked like a value someone had chosen, so a node could claim a version it was not
  running. `hive/haf_fyp` uses the same placeholder for the same condition.
- **Pass something the build will accept.** Anything containing a character outside
  `[A-Za-z0-9._-]` is **rejected**, not scrubbed, and bakes `unspecified` too — a space, a
  quote, a semicolon. `$(git describe --tags --dirty)` can produce such a value, so it is
  not a drop-in substitute for the command above.
- **`cut -c1-8`, not `--short=8`.** `CI_COMMIT_SHORT_SHA` is unconditionally the first
  **eight** characters of the SHA. `--short=N` is a *minimum*, not a width: git extends the
  abbreviation until it is unambiguous in **your** clone, so `--short=3` returns `7b1f`
  here — four characters. In a clone where the eight-character prefix collides, `--short=8`
  bakes nine or more, which matches no registry tag **and** trips `install_app`'s width
  warning while you followed this page exactly. Plain `--short` is worse again: it follows
  `core.abbrev` (`auto` — seven for this repository today) and grows with the object
  count, so a hand-build reports `ab66896` where CI's image and its registry tag say
  `ab668960`.

**Then point the stack at it, or nothing will use it.** `HAF_STATS_IMAGE` means different
things in the two places it appears — the same inversion this file notes for the rewriter
variable:

```bash
# from docker/ -- this repository's compose file and its .env both live there, while the
# build above ran from the repository root
cd docker

# here: HAF_STATS_IMAGE is the WHOLE reference
HAF_STATS_IMAGE=haf_stats:local docker compose up -d

# hive/haf_api_node's haf_stats.yaml: the repository WITHOUT a tag, which it appends from
# HAF_STATS_VERSION
HAF_STATS_IMAGE=haf_stats HAF_STATS_VERSION=local
```

Skip that and `docker compose up -d` resolves `HAF_STATS_VERSION` (`latest`, from
`docker/.env`) against the registry and silently ignores the image you just built. The
`postgrest-rewriter` is a second image, built from `Dockerfile.rewriter` and pinned by
the same `HAF_STATS_VERSION` — move both or neither. Its own local build, again from the
repository root, is:

```bash
docker build -f Dockerfile.rewriter -t haf_stats-rewriter:local .
```

and `HAF_STATS_REWRITER_IMAGE` points the stack at it. (With the shipped
`HAF_STATS_VERSION=latest` there is no published `:latest` rewriter to skew against, and
`docker/docker-compose.yml` gives that service a `build:` stanza, so Compose builds it from
the working tree instead — the skew is real, but it is a *stale local build* rather than a
registry image.)

**A rebuild on its own changes nothing on a running node.** `GIT_HASH` is baked into
`db/version.sql` at build time, but the value an endpoint serves is written to
`haf_stats_app.app_version` by `install_app` (step 2b). Correcting a version is therefore a
rebuild **and** a re-install — which `docker compose up -d` does for you once the image
changed: the new image recreates `haf-stats-setup`, and compose stops `haf-stats-process`
first so the install can take its lock (see [Install lock](#install-lock)).

If a node already reports `unspecified`, or a hash that is not eight characters, that is
this defect rather than a mystery: it was built without the argument, with a value the
build rejected, or without the width. `install_app` says so on every install now.

`uninstall_app` also **refuses** if it cannot establish which server answered -- it asks
the database for its address, port, database, role and cluster id before any guard runs,
and exits rather than naming a target it cannot verify. `docker/docker-compose.yml` ships
`--force`, so an unattended teardown against a server that cannot answer one `SELECT` now
stops instead of proceeding ([#75](https://gitlab.syncad.com/hive/haf_stats/-/issues/75)).

## Parallel massive sync

`HAF_STATS_SYNC_PARALLELISM` (on `haf-stats-process`; default `1`) is how many database
connections the massive sync spreads each batch over. With `1` every batch runs in one
session, as it always has. Above `1`, `process_blocks` runs `haf_app_driver.py` with
`scripts/haf_stats_parallel.py` as its range processor: during `MASSIVE_PROCESSING` the
batch's processors run in twenty groups (`haf_stats_app.processor_groups()`, described in
`db/process_block_range.sql`), taken by that many connections at most, which run at once,
and live sync stays on the driver's one session. A value that is not a positive integer is
logged and treated as `1`. The legacy `CALL main()` loop ignores the setting. More than twenty
adds nothing, because there are twenty groups. Staging the next batch takes up to eight more
connections at once, and the batches' daily retention one more (below).

Four of the groups are shards of `process_custom_json`
([#166](https://gitlab.syncad.com/hive/haf_stats/-/issues/166)), `custom_json_0` to
`custom_json_3` (`haf_stats_app.custom_json_shards()`): shard *i* writes the
`account_custom_json_daily` rows of the accounts whose id is *i* modulo 4, so the shards write
disjoint keys and run at once. Each has its own progress row, and the single-session path runs
them one after another.

Four more are shards of the users group
([#186](https://gitlab.syncad.com/hive/haf_stats/-/issues/186)), `users_0` to `users_3`
(`haf_stats_app.users_shards()`): shard *i* writes the `active_users_daily` and
`account_cohort_members` rows of the accounts whose id is *i* modulo 4. Past 55M on steem-20 the
users group, then one group, was the slowest in most batches, 5 s of a 6.9 s batch, and raising
the parallelism did not help. The rows keyed by day are not split by shard. The batch's
operations are counted into `active_user_ops_daily` (an operation signed by accounts of several
shards counts once) by a group of its own, `users_ops`
([#190](https://gitlab.syncad.com/hive/haf_stats/-/issues/190)), so no shard carries work over
the whole batch beside its accounts'. Concurrent shards upserting the same `(day, op_class)` rows
would wait on each other's row locks until they commit. `users_3` refreshes
`active_users_period_counts`, `active_users_account_monthly` and `account_cohort_retention`, or
records them deferred during massive sync. The single-session path runs `users_ops` before the
shards and `users_3` last, so its refreshes read every shard's rows and the operation counts.
Redefining `users_shards()` as `{users}` makes the group one again, as it was; the CI sync
compares the two (`tests/ci_parallel_sync_equality.sh`).

Eight more are shards of the votes and content groups
([#194](https://gitlab.syncad.com/hive/haf_stats/-/issues/194)), `votes_0` to `votes_3`
(`haf_stats_app.votes_shards()`) and `content_0` to `content_3` (`content_shards()`). At 62.7M on
steem-20 they were the two longest groups, content 4.1-5.5 s and votes up to 4.4 s a batch, and set
the floor of the groups phase. A votes shard applies the votes of the accounts whose name hashes to
*i* modulo 4: votes cast to its voters' `account_vote_daily` rows and `network_voter_daily`, votes
received to its authors' `account_vote_daily` rows and their posts' `post_engagement_votes`. By the
name rather than the id because a vote names its accounts, and filtering by id would look every
name of the batch up in every shard. A content shard classifies the comment ops of the authors whose
id is *i* modulo 4: a comment's create-or-edit decision reads and writes only its own
`comment_registry` row, so it is its author's shard's alone, and the shard writes its authors'
`comment_registry`, `network_author_daily`, posts and comments in `account_content_daily`, new posts
in `post_engagement` and `author_cohort_members`. `community_registry` is a group of its own,
`community_registry` ([#196](https://gitlab.syncad.com/hive/haf_stats/-/issues/196)), rather than
the first content shard's work over the whole batch beside its accounts', as `users_ops` is for the
users shards; the content rollup reads it, so it waits for that group as for the content shards.

Read from the staged ops, every votes and content shard decoded every vote and comment op of the
batch -- a comment op's body carries its text -- and resolved every comment author, before it could
tell its own ops apart: on a steem-19 bench at 64M the four content shards together took 2.04 s a
batch against 1.13 s for the unsharded group, and the votes shards 0.50 s against 0.27 s. So the
fields they read are decoded once per batch, into two stages of their own
(`haf_stats_app.prepare_batch_content_ops`): `comment_ops`, the comment and delete ops with each
author's account id, the content shard key, and `vote_ops`, the vote ops; each name with its
`vote_shard_key`, the hash a votes shard reduces modulo the number of shards. A shard reads only
its own accounts' rows by those keys. In the parallel sync the `authored_ops_<k>` staging steps
load them, part k each, beside the authored ops, so no step and no connection is added; in one
session the first shard to read them stages them. On the hivemind source a content shard also reads
only its authors' creations from `hive_posts`.

What a shard derives for rows it does not own -- a reply's credit to its parent's author
(`replies_received`, `post_engagement.reply_count`), the communities, which a reply inherits from a
parent another shard may create in the same batch, the per-day counters (`network_content_daily`,
`network_vote_daily`) and touched days, and the rollup refreshes -- it adds to contribution tables
keyed by its shard number (`haf_stats_app.content_shard_*`, `vote_shard_*`). Each group's rollup
(`process_content_rollup` with `process_content_cohorts_rollup`, and `process_content_votes_rollup`)
applies them once every shard has applied the batch. In the parallel path the rollup runs in the
transaction of whichever shard commits last: each shard asks, under a lock held to its commit,
whether every other shard's progress row covers the batch. So the rollup runs beside the other
groups rather than after them, and a failure in it rolls that shard back with it. The
single-session path runs each rollup after its group's shards, the votes rollup before the content
one. A contribution row commits with its shard's progress row, so a batch delivered again after a
failure keeps what the committed shards contributed. Redefining `votes_shards()` as `{votes}` and
`content_shards()` as `{content}` makes them one group each again, which the CI sync compares with
the four shards.

Each batch's groups wait in one queue, longest first by the seconds each group took in the last
batch that reported them (`group_seconds`, below), and each connection takes the next group, in a
round trip of its own, as soon as it is free
([#199](https://gitlab.syncad.com/hive/haf_stats/-/issues/199)). The first batch goes by fixed
weights per group (about the past-55M times below, a group's split evenly among its shards), not by
call order, which put financial, content and network on one connection. A group's time changes by a
median 29% from one batch to the next (steem-20 at 64-76M), so dealing the groups to connections
before the batch by the last batch's times left the busiest connection at 3.2 s a batch where the
best deal of the batch's own times was 2.45 s; taken as connections free up, a group that runs long
only delays its own connection, and the others take the rest. A group's shards are as long as each
other, so they are next to each other in the queue and start on connections of their own; two run
one after another on one connection only once every other connection is busy too. So a batch's
groups take about the longest group, or the twenty groups' total divided by the parallelism,
whichever is more. A failed group does not stop the others: every group runs, and the batch fails
once they have. At 62.7M on steem-20 the groups added up to about 27 s a batch, with content at
4.1-5.5 s and votes up to 4.4 s as one group each; split four ways they are about 1.2 s and 0.9 s a
shard, and the longest group is financial's 2.1-3.4 s. At a parallelism of 7 the groups then take
about the total over 7, near 4 s, where content alone took 4.1-5.5 s before. The phases line logs
the groups each connection ran, in order (`connections`).

The vote side of the content processor is a group of its own, `votes`
([#188](https://gitlab.syncad.com/hive/haf_stats/-/issues/188), sharded since, as above): `process_content_votes` writes the
vote counts into tables only it writes, `account_vote_daily` (votes cast and received, per account
and day), `post_engagement_votes` (each root post's vote count) and
`engagement_vote_touched_days`, beside `network_vote_daily` and `network_voter_daily`. The
`content` group keeps the comment side. Before, one statement wrote both into
`account_content_daily` and `post_engagement`, and two groups upserting the same rows at once would
wait on each other's row locks until commit, or deadlock. `get_account_content_stats` adds the two
account tables up per period, and the engagement refresh joins the vote counts to
`post_engagement`, so the endpoints return what they did. A vote counts toward a post when the
post has a `post_engagement` row or the batch has a root comment op for it. That is the set the
one statement counted, whether or not `content` has committed the batch's new posts yet, so the
votes group needs nothing `content` writes in the same batch. The single-session path runs
`votes` before `content`, so content's engagement refresh reads the batch's vote counts. On blocks
3M-5M of CI's sync the vote side took 44.6 s of the 81.8 s the two took apart (37.2 s of it
content_stats), and the content group's total over 1-5M fell from 86.1 s to 52.4 s, with votes at
49.7 s beside it. Past 55M it has not been measured yet.

An install over a database synced before this moves the vote counts once: every non-zero
`votes_cast`/`votes_received` of `account_content_daily` into `account_vote_daily` and every non-zero
`post_engagement.vote_count` into `post_engagement_votes`, deletes the `account_content_daily` rows
that held only votes, and drops the three columns, all in one transaction. On a fully synced
node that copies and deletes most of `account_content_daily`'s rows (most account-days hold only
votes), so expect the install to take minutes there.

From about block 57M, where most operations are custom_json, the
custom_json group was the slowest: on steem-20 at 60M its batch took 14.5 s, against 12.7 s of
staging, 6 s for users and under 2 s each for financial and network. Almost all of that was its
join of signers to ops, which hashed op ids. `hashint8` folds an op id's block number onto its
position, so the ids of a dense batch share few hash values. That join is now planned without
hashing: 3 s for the whole batch and 0.6 s for one shard. The staging ahead is then what bounds
a dense batch.

Each group commits its writes together with a row in `haf_stats_app.processor_group_progress`.
The driver's transaction moves the HAF context only after every group has committed. That
transaction deletes the progress rows and records the batch.
If a group fails, or the process dies mid-batch, the context stays before the batch and the
batch is delivered again. Groups that already applied it skip it, so nothing is counted twice.
The single-session path honours the same rows, so switching back to `1` after a crash is safe.

The batch's `process_daily_retention` also runs once every group has committed, but not in the
driver's transaction ([#175](https://gitlab.syncad.com/hive/haf_stats/-/issues/175)). About once a
month of chain time it moves a month of `active_users_daily` and `account_custom_json_daily` rows
into the rollups. On steem-20, from about 58M blocks on, that took 120 to 280 s, and the whole sync
waited for it. Now it is sent to a worker connection of its own
(`haf_stats_app.process_parallel_retention`), in a transaction of its own, and the batch finishes
without waiting for it. The batches' retentions run one after another, in batch order. A
retention touches only days that no later batch writes. Each call catches up on what an earlier
call did not commit, so the tables end as the single-session path leaves them: the CI sync
(`tests/ci_parallel_sync_equality.sh`) holds every retention open, on the retention's lock, while
the batches go on past the first month the retention window moves, and the tables still equal the
single-session sync's. A failed retention is raised by the next batch, which is then delivered
again; when several failed by then, all of them are raised together. Before a live range, the
coordinator waits for every retention still running, and then `process_blocks` runs the live
batch's own retention, as it always has. When the driver exits, as it does at `--stop-at-block`,
the retentions still running are waited for, and if any of them failed each is logged and the
process exits with status 1.

Each batch is staged once for all its groups
([#145](https://gitlab.syncad.com/hive/haf_stats/-/issues/145)). The batch's operations, authored
ops, exact RC shares and custom_json ops go into UNLOGGED `haf_stats_app.shared_batch_*` tables.
Each staging step runs on a worker connection and commits on its own, never in the driver's
transaction, because that commit is what moves the HAF context. The groups then read those
rows instead of staging their own copies.

The staging is pipelined ([#148](https://gitlab.syncad.com/hive/haf_stats/-/issues/148)). While a
batch's groups run, one more connection stages the range the next batch is likely to be: right
after this one, as long as the longest batch so far. When the driver then delivers that range,
its groups start at once. Otherwise (the first batch, a shorter final batch, a staging ahead that
failed and was logged) the batch is staged before its groups, as before. So a batch takes the
longer of its slowest group and the next batch's staging, where it used to take their sum: with
#146 the whole staging ran on one connection before any group, and at around 56M blocks it was
most of each batch while the other connections sat idle. Splitting the staging across the group
connections would not have helped much: the ops step, which every other step reads, was the
largest part of it.

Two batches' stages are in the tables at once, so they come in two slots, `shared_batch_<stage>_0`
and `_1`, and a batch is staged into the slot that does not hold the batch before it. A row in
`haf_stats_app.shared_batch_marker` marks a stage of a slot as complete for one block range, and a
group reads a stage only for exactly its own range. The marker commits with the stage's rows and,
being UNLOGGED too, is emptied with them by crash recovery. So a batch delivered again after a
crash is staged again, and one delivered again after a failed group reuses the staged rows. A
group whose share of a batch starts past its first block stages its own copy. A range that reaches
past HAF's irreversible block is not staged ahead, since its blocks are not all in `hafd.blocks`
yet. The driver's transaction deletes the progress rows and the markers of every range the batch
moves the HAF context past; the markers of the range staged ahead stay.

A slot is claimed under the number of parts its stages are loaded in, which its slot marker
records: each part's block sub-range follows from that count. A slot staged by an image with
another count, as one upgraded in place with a batch staged ahead or half-staged leaves it, is not
reused: its slot step claims it again and the batch is staged again
([#195](https://gitlab.syncad.com/hive/haf_stats/-/issues/195)).

A slot's first staging step claims it for the range and empties its four tables with `TRUNCATE`,
and each load is analyzed, as the session-local staging is. #146 replaced the rows with
`DELETE`, because `TRUNCATE` gives a table new files every batch, whose commit drops the old
files' pages from `shared_buffers` ([#146](https://gitlab.syncad.com/hive/haf_stats/-/issues/146)).
That kept the staging on the critical path and left about 3.4 million dead rows and 3 GB in
`shared_batch_ops` by 56M blocks. Pipelined, the `TRUNCATE` runs beside the previous batch's
groups, and leaves autovacuum nothing to do, so the tables have it off. The single-session path
keeps its own session-local staging.

A batch whose range was staged ahead waits on three round trips to the server in a row:
`begin_parallel_range` and `finish_parallel_range` on the driver's connection, and the groups
between them; one that was not also waits on its staging before the groups. Each worker connection
gets its share of a staging in one query string, a `BEGIN; ...; COMMIT` block per staging step, so
each step still commits on its own
([#147](https://gitlab.syncad.com/hive/haf_stats/-/issues/147)), and each group it takes in a
round trip of its own, so the groups phase holds a round trip per group a connection runs, about
three at twenty groups on seven connections (#199). Where a round trip is slow this
is what a batch costs: in the gate, at about 0.14 s a round trip, the previous three round trips
per step and per group (fourteen a batch) took about 2 s a batch, not the staging tables. Each
batch logs a `haf_stats_batch_phases` line, whatever `haf_stats.processor_timings` says. It holds
the wall times of the four phases. "staging" is the wait for the staging ahead, plus the batch's
own staging when it needs one. The line also holds how long staging the batch's range took
(`stage_seconds`) and each group's seconds on its connection (`group_seconds`, kept in the group's
progress row). `critical` names the longest of the groups and the staging, which is what bounds
the batch. `scripts/processor_timings_report.py` splits the sync's wall time into the phases and the
driver's own work between batches. It also totals the groups and the staging and counts the
batches each was the longest in (`critical_path`). With the setting on, the staging ahead logs its
steps' timings under the range it staged; the report leaves out a range that only has those and
was never delivered.

In the dense blocks from about 57M on, the staging ahead is what bounds a batch once the
custom_json group is sharded: on steem-20 at 60M it took 12.7 s on its one connection, against
about 6 s for the slowest group (users)
([#167](https://gitlab.syncad.com/hive/haf_stats/-/issues/167)). So once staging a batch took
`HAF_STATS_SPLIT_STAGING_SECONDS` (default `2`) or longer, the next staging sends a round trip
per level of `haf_stats_app.shared_batch_stage_levels()` instead of one: the ops step, then
authored_ops and exact_rc at once, each on a connection of its own, one more than before. Below
that, as in the gate's 5M blocks, the staging stays in one round trip on one connection. Each step
still commits on its own, so a step that fails leaves the steps beside it committed, and a range
staged again reuses them.

The ops step, which every other step reads, was then most of a dense batch's staging: at 71M it
took 6.6-8.4 s of 10.6-13.3 s, nearly all of it one statement copying about 731,000 operations
with their bodies ([#171](https://gitlab.syncad.com/hive/haf_stats/-/issues/171)). So the slot is
claimed and emptied by a step of its own, the `slot` level, and the ops stage is loaded in
`haf_stats_app.shared_batch_ops_parts()` (4) parts, the `ops_0`..`ops_3` level: each part copies
one of as many consecutive block sub-ranges into the slot's one ops table, on a connection of its
own once the staging is split. Each part commits with its own marker row, and the last to commit
analyzes the table and marks the ops stage complete, so no step and no group reads the table
before every part is in. The rows are those the one ops step staged, the same as the
single-session path's (`tests/ci_shared_ops_parts_equality.sql`), also with the parts on
connections of their own committing out of order, and in a batch of fewer blocks than parts
(`tests/ci_shared_ops_parts_connections.sql`). The batch's line also holds each
staging round trip's seconds (`stage_level_seconds`): one per level once the staging is split, so
a rebuild shows each level's time.

That showed the level after the ops parts still bounding a dense batch: at 57-72M on steem-20
authored_ops took 4.2-6.0 s, against 2.5-2.9 s for the ops parts and 2.9-5.5 s for the slowest
group ([#172](https://gitlab.syncad.com/hive/haf_stats/-/issues/172)). So authored_ops and
exact_rc are loaded in parts too (`haf_stats_app.shared_batch_parted_stages()`), along the ops
parts' block sub-ranges: the `authored_ops_<k>` and `exact_rc_<k>` steps, eight at once in the
last level. Each reads only its sub-range's ops, through a view of the ops table filtered on their
op ids, and the `exact_rc_<k>` step then joins that sub-range's custom_json ops to its shares;
each stage is analyzed and marked complete by the part that commits last, as the ops stage is. A
transaction lies in one block, so splitting the range by blocks changes no share and no signer,
and the rows equal the single-session path's (`tests/ci_shared_ops_parts_equality.sql`), on parts
of a block each, of uneven sizes with multi-op transactions at their edges, and empty parts; with
the parts on connections of their own committing out of order, each stage is marked complete once
(`tests/ci_shared_ops_parts_connections.sql`). The
staging is then the ops level plus the slowest part of the last level, each part about a quarter
of its stage's work plus a scan of the ops table; the ops level, which every part reads, is what
remains of the staging's bound. Each part times its step on its own (`prepare_batch_ops`,
`prepare_batch_authored_ops`, `prepare_batch_exact_rc`, `prepare_batch_custom_json_ops`); for a
batch whose staging was split, `scripts/processor_timings_report.py` counts each such step as its
slowest part, its wall time, and reports the parts' sum apart (`concurrent_parts`); likewise `process_custom_json`, timed once per shard of the custom_json group, counts as its slowest shard in a batch of the parallel path, whose shards ran as processor groups at once. The custom_json ops step joins the ops to their exact RC shares by
merging them in op id order, not by hashing the op ids (1.6 s hashed, 0.44 s merged at 60M).

The levels still ran one after another, so at 68-76M on steem-20 a batch's staging was its ops
level (median 2.69 s) plus the level after it (2.19 s), against about 3 s for the slowest group,
and the staging bounded 785 of 800 batches
([#177](https://gitlab.syncad.com/hive/haf_stats/-/issues/177)). But part k of authored_ops and
exact_rc reads only ops part k's blocks, so it needs only that part, not the whole ops stage: it
starts once ops part k's marker row is in. A split staging therefore sends the slot level, then
the chains of `haf_stats_app.shared_batch_stage_chains()` at once: chain k is a round trip for ops
part k, then one for the parts k of authored_ops and exact_rc, each on a connection of its own.
The staging takes about its slowest chain instead of the slowest ops part plus the slowest part
after it. It holds at most two connections per chain, eight in all, as many as the last level held
before, so the pool is unchanged. The finish lock, the markers and the ANALYZE stay as they were:
whichever part of a stage commits last still marks it complete, and no group reads a stage before
that. A part that starts before the last ops part has committed plans with the ops table's column
statistics from the slot's previous range, which TRUNCATE keeps. The rows staged in chains equal
the single-session path's (`tests/ci_shared_ops_parts_equality.sql`), also with the chains on
connections of their own and the parts committing out of order
(`tests/ci_shared_ops_parts_connections.sql`), and with one chain's authored_ops and exact_rc
parts running and committing while another chain's ops part is still open, or the last ops part
is still in its ANALYZE, no stage marked complete early. For a split staging `stage_level_seconds`
holds the slot's round trip, then the slowest ops part's and the slowest reader part's, which may
be of different chains, so it traces no one path and may add up to more than `stage_seconds`.
`stage_chain_seconds` traces each chain's: one list per chain, in chain order, of its ops part's
round trip and its reader parts' round trip. The chain with the largest sum bounded the staging
after the slot. It is empty for a staging in one round trip.

The slot's ops table is also lighter to load
([#180](https://gitlab.syncad.com/hive/haf_stats/-/issues/180)). It has no index while the ops
parts load it: the slot step drops its `(op_type_id, op_id)` index, and the ops stage's last part
builds it, before its ANALYZE, once every part is in, as the session-local staging builds its own
after its load. The reader parts that start before then scan the table with their op id range
as a filter. And it keeps an op's body only where something parses it from the staged ops: the
types of `haf_stats_app.shared_batch_body_types()`, and the custom_json ops whose id is
`community`; of a comment op only its author, permlink and parents, not its text
([#196](https://gitlab.syncad.com/hive/haf_stats/-/issues/196)). For every other non-virtual op the load stores its signers instead
(`haf_stats_app.op_signers`), which is all the authored_ops parts read its body for, and still
computes `op_bytes` from the body. The staged and processed rows stay the single-session path's
(`tests/ci_shared_ops_parts_equality.sql`, `tests/ci_shared_ops_parts_connections.sql`). The parts
load with plain INSERTs, not COPY FREEZE, which needs the table truncated in the loading
transaction: four parts load the one table at once, and only the slot step truncates it.

On a HAF with its shared operation stage ([haf#561](https://gitlab.syncad.com/hive/haf/-/work_items/561)),
a batch's ops are copied from that stage rather than from `hafd.operations`
([#182](https://gitlab.syncad.com/hive/haf_stats/-/issues/182),
[#183](https://gitlab.syncad.com/hive/haf_stats/-/issues/183)). `hived` stages `hafd.operations`
once for every app, in frozen UNLOGGED 10,000-block chunks, and `hive.app_attach_staged_operations`
returns a view over the chunks covering a range, or NULL. The slot step attaches it for the whole
batch and records the answer as the batch's ops source. When the stage covers the batch, each ops
part attaches it for its own sub-range, in its own transaction (the view and the locks that keep
its chunks from being dropped last only that long), and fills its share of the slot's ops table
from it with the same projection and filters as from `hafd.operations`: no scan of
`hafd.operations`, and no hint bits or dirty pages set on it. A part whose attach no longer covers
its sub-range (HAF dropped a chunk since, its byte cap no longer retaining haf_stats) copies that
whole sub-range from `hafd.operations` and logs an INFO line saying so; no sub-range is read partly
from each. A batch the stage does not cover whole is copied from `hafd.operations`, as before.
Every reader, the authored_ops and exact_rc parts and the groups, reads the slot's table either
way, with its `(op_type_id, op_id)` index, its statistics and its pruned bodies. Reading HAF's
chunks directly ([#182](https://gitlab.syncad.com/hive/haf_stats/-/issues/182)) left the groups
scanning whole unindexed, never-analyzed chunks for their few types, 1.5-2x slower than on the
slot's copy. On a HAF without the stage nothing changes. haf_stats becomes a consumer of the stage
in the driver's transaction (`begin_parallel_range`): attaching updates the context's row, which
that transaction holds while the workers run, so the workers attach only once that has committed,
and the first batch is always copied from `hafd.operations`. Each batch's `haf_stats_batch_phases`
line names where its ops were copied from, `"ops_source": "haf_stage"` or `"own"`. The staged rows
and every group's writes are the same either way (`tests/ci_shared_ops_parts_equality.sql`, which
stubs the attach over a copy of `hafd.operations` it then revokes every privilege on, so a staging
that read it would fail, and records each attach to check that only the slot step and the ops parts
attach the stage).

With users sharded ([#186](https://gitlab.syncad.com/hive/haf_stats/-/issues/186)), staging was
still the longest step in 55% of the batches at 68-76M on steem-20 (3.5-4.3 s per 10,000-block
batch) ([#189](https://gitlab.syncad.com/hive/haf_stats/-/issues/189)). Timed step by step on the
densest batches of the workflow's 5M-block HAF (3.47-3.83M, about 130,000 ops each, one step at a
time), a batch's staging went to: the slot step about 16 ms with its commit; each ops part's load
0.07-0.18 s; the ops table's `CREATE INDEX` 0.043 s and its `ANALYZE` 0.048 s; each authored_ops
part 0.05-0.12 s and that stage's `ANALYZE` 0.018 s; each exact_rc part about 0.01 s, its
custom_json ops 0.001 s and their two `ANALYZE`s 0.001 s. The ops stage's index and `ANALYZE`, about
as long as one ops part's load, ran in the ops part that committed last, and so delayed that
chain's reader parts, though no reader part needs them: they scan the table on their op id range,
and only the groups read it through the index and its statistics. On a 1,040,000-op copy of the
ops table, about a 70M batch, they took 0.39 s and 0.10 s. So they are a step of their own in the
level after the ops parts: `ops_index_<k>`, in chain k beside its reader parts. The one that finds
every ops part's marker once it holds the ops-finish lock builds the index, analyzes the table and
marks the ops stage complete; the others find a part missing, or the stage complete, and return.
The chain of the ops part that commits last always finds every part in, so a staging whose ops
parts all commit is always completed. The ops parts no longer take the finish lock. A chain's
reader parts now start as soon as its ops part is in, and the index and `ANALYZE` run beside
them: the last chain takes the longer of its reader parts and its index step, not their sum. On the 5M HAF's six densest batches, each
staged twice in chains as the parallel sync splits them (but with a new connection per step), a
staging took 0.452 s on average (0.42-0.50 s), against 0.485 s (0.46-0.54 s) before: the slowest
ops part's round trip fell from 0.246 s to 0.163 s, the slowest reader round trip, now holding the
index step, rose from 0.191 s to 0.226 s.
A split staging holds three connections per chain, twelve in all, but three of the index steps
return at once. `prepare_batch_ops` now times the ops parts' load alone; no step times the index
step. The staged rows equal the single-session path's (`tests/ci_shared_ops_parts_equality.sql`),
and on connections of their own (`tests/ci_shared_ops_parts_connections.sql`) the ops parts wait
for nothing, an index step run before every part is in does nothing, and of two index steps at
once one builds while the other waits for its lock, then finds the stage complete.

That left staging the longest step still: at 62.7M on steem-20 (with #186, #189 and #190) a split
staging took 8.5-10.8 s against 5.6-7.1 s for the groups, its slot round trip 0.07-0.14 s, its
slowest ops part 5.2-6.7 s and its slowest reader parts 3.4-4.1 s
([#191](https://gitlab.syncad.com/hive/haf_stats/-/issues/191)). The slot step is not where the
time goes; the chains are, and each part's load is its share of the batch's blocks. So
`haf_stats_app.shared_batch_ops_parts()` is now 8: the chains are as many, each about half as
long, though each reader part still scans the whole ops table on its op id range. A split staging
holds three connections per chain, 24 in all beside the groups' `HAF_STATS_SYNC_PARALLELISM`, but
seven of the index steps return at once, so 17 steps work at once at the last level and 8 at the
ops level. Below `HAF_STATS_SPLIT_STAGING_SECONDS` the staging is still one round trip on one
connection. The fixtures of `tests/ci_shared_ops_parts_equality.sql` and
`tests/ci_shared_ops_parts_connections.sql` are laid out for eight parts: uneven parts of 1 and 2
blocks with multi-op transactions at their edges and an empty block, a part a block, a batch of
two blocks where six parts load nothing, and the chains run at once or out of order.

The comparison #148 asks for, at parallelism 1 and 5 with the same build on the same full-database
snapshot over blocks 56.0–57.0M and 58–62M, is recorded on that issue once it has run on steem-20.

The rows outlive a crash on purpose. A `rebuild_*.sh` run that falls between such a crash and
the processor's restart replays only up to the context's block. A progress row left for the
rebuilt group would then make that group skip the in-flight batch. So every `rebuild_*.sh`
**refuses** while `haf_stats_app.processor_group_progress` has any row, naming each group and
the blocks it applied, before it writes anything
([#143](https://gitlab.syncad.com/hive/haf_stats/-/issues/143)). To proceed, start the
processor until the batch commits (that deletes the rows), stop it again and re-run the script.
Leftover `shared_batch_*` rows do not matter to the rebuild scripts. The rebuild scripts stage
in their own session and never read them. Staged rows come from irreversible blocks only, so
they stay right for the block range they are marked with.

Why this design ([#140](https://gitlab.syncad.com/hive/haf_stats/-/issues/140)). The groups
were derived from each processor's read and write tables, so no group touches another
group's tables within a batch. The alternatives were rejected:

- **Connections opened from SQL (dblink)**: dblink is untrusted, and granting
  `dblink_connect_u` under the stack's trust auth would let `haf_stats_owner` connect as any role.
- **Two-phase commit**: `max_prepared_transactions` is 0 on steem-20, and is not a setting haf_stats controls.
- **Syncing disjoint block ranges** with the rebuild scripts: processors carry state across
  blocks (cohorts, registries, retention), so a range cannot start cold.

At first (#140) each worker staged the batch for itself, and shared staging was rejected as costing
CPU rather than wall time. Measured on steem-20 at blocks 61.2–61.9M with parallelism 5
(2026-11-08), it cost both. The rate was about 416 blocks/s against about 441 single-session
(different ranges, so not a clean A/B). Staging was over half of all haf_stats CPU:
`prepare_batch_ops` 35.4 % (about 18.5 calls per batch, against 11 single-session),
`prepare_batch_authored_ops` 17.1 %, `exact_rc_for_range` 8.1 % (twice per batch) and
`prepare_batch_custom_json_ops` 6.4 %. It was also on the critical path, because each group
staged before its own work. The custom_json group, the slowest, was the only one still running
in about 40 % of `pg_stat_activity` samples. Hence the shared staging above, done once instead of
once per group competing for the same cores, and since #148 beside the previous batch's groups.

The custom_json group bounds the speedup: at block 60M it takes about 15.6 s of a roughly
35 s single-session batch, so expect a little over 2x at most in that part of the history.

## Processing blocks while hived replays

`install_app` opts the `haf_stats` context into HAF's early block processing
(`haf_stats_app.enable_early_block_processing`, which calls
`hive.app_context_set_early_block_processing`; see HAF's `src/hive_fork_manager/Readme.md`,
"Processing blocks while hived replays"). It does so on every install, so a context created by
an earlier release is opted in on upgrade, and `hafd.contexts.early_block_processing` reads
`true` afterwards. On a HAF without that function the install logs a WARNING and haf_stats
waits for the end of the replay, as before.

With hived run with `--psql-massive-index-policy=keep-monotonic`, HAF delivers haf_stats
irreversible blocks from the start of the replay: `hive.app_next_iteration` gates the context on
`hive.is_instance_ready_for_block_processing()` instead of `hive.is_instance_ready()`, for the
legacy `CALL main()` loop and the driver alike. The block-processing container and its
healthcheck have no readiness gate of their own. Under the default `drop-all` policy nothing
changes. Either way each irreversible block is processed once, in order, from the same HAF
rows, through the same `MASSIVE_PROCESSING` path.

No block-processing read needs an index that keep-monotonic defers: every one is keyed by
operation id, block number or time, `(block_num, trx_in_block)`, or account name or id. The
list is in `db/haf_stats_app.sql`, above `enable_early_block_processing`. A new read in the block
path that needs a deferred index (an account's operation history, a transaction hash) has to
call `hive.wait_for_core_indexes` first.

**On the hivemind content source haf_stats tracks hivemind** (see "Content source"): a batch
waits until hivemind has made its blocks readable. While hivemind's own massive sync has
dropped the `hive_posts` `block_num_created` index, that is nothing. So early processing lets
haf_stats start at the start of the replay, but it gets only as far as hivemind allows. The
internal source has no such limit.

The reference stack (`docker/docker-compose.yml`) still starts `haf-stats-setup` once the
`haf` service is healthy, which its healthcheck reads as `hive.is_instance_ready()`. Starting
haf_stats at the start of the replay is the deployment's job, e.g. haf_api_node's
early-app-start overlay.

## Redeploying against a node under load

`install_app` re-runs on **every** `docker compose up -d` — `haf-stats-setup` starts
unconditionally. While `haf-stats-process` runs, that re-run skips ([Install lock](#install-lock));
when the image changed, compose stops the processor first and the install runs — while
PostgREST is *not* restarted with it. So a redeploy that installs replays the schema
underneath live traffic. ([#79](https://gitlab.syncad.com/hive/haf_stats/-/issues/79))

**Every function a request can reach is now replaced atomically.** `install_app` loads
these with `--single-transaction`:

| file | what it defines |
|---|---|
| `endpoints/endpoint_schema.sql` | all 25 `haf_stats_endpoints.*` functions, plus `to_filter_date` and 7 other helpers |
| `db/process_rc.sql` | `rc_rate`, `rc_avg_cost`, `account_op_seq_range` |
| `db/process_community_registry.sql` | `community_start_block` |
| `db/process_governance_concentration.sql`, `db/process_hp_distribution.sql` | their refresh functions (no request calls them; included because it costs nothing) |

`db/sync_status.sql` wraps *itself* in `BEGIN`/`COMMIT`, so `/sync-status` was always
safe. Those five files plus that one cover every `haf_stats_app` function the endpoint
schema actually calls — verified by parsing the SQL with comments and string literals
stripped, because grepping raw text counts commented-out mentions as call sites.

Inside one transaction the catalogue change is invisible to other sessions until commit,
so concurrent callers keep resolving the previous definition and then see the new one.
Callers do not block — not because functions take no lock, but because function *lookup
and execution* take none. (`DROP FUNCTION` does take an `ACCESS EXCLUSIVE` lock on the
`pg_proc` entry; that is why PostgreSQL can drop a function while it runs.) A failed load
now rolls back and leaves the previous definitions in place, where before it could leave
a function dropped.

**What this does not cover:**

- **Concurrent DDL.** Another session altering one of these functions now waits for the
  whole file rather than one statement. The teardown path documented in
  `docker/docker-compose.yml` is one such case; it degrades to `uninstall_app.sh`'s
  `lock_timeout` rather than hanging.
- **Processor-only functions** in the other `db/` files are still replayed
  statement-by-statement. Nothing serves them, so no request can land in the window.
- **A long-running call.** Catalogue lookups take a fresh snapshot per statement, so a
  single multi-statement PL/pgSQL call can plan some sub-statements before the commit
  and some after. Identical code either side makes that a no-op; a genuine upgrade can
  mix old and new within one request.
- **PostgREST's prepared statements.** If a redeploy changes an endpoint's *return
  type*, pooled connections raise `cached plan must not change result type` (`0A000`)
  until they are recycled. Atomic at the commit instant, but not prevented.

Four `db/` files — `process_account_cohorts`, `process_active_users`,
`process_content_stats`, `process_financial` — use `CREATE`/`DROP INDEX CONCURRENTLY`,
which PostgreSQL refuses inside a transaction block, so they can never be loaded this
way. `db/haf_stats_app.sql` is left non-atomic for a different reason: it writes the
`app_status` singleton and creates two unique indexes, so an atomic load takes `SHARE` on
tables `haf-stats-process` writes on every iteration. Nothing a request calls is defined
there.

**A hand-run load needs the flag too.** The guarantee comes from how the file is loaded,
not from the file:

```bash
psql -v ON_ERROR_STOP=on --single-transaction -f endpoints/endpoint_schema.sql
```

**If you are redeploying under real load** and want no exposure at all, drain the
HAProxy backend or stop the API container first:

```bash
cd docker
docker compose stop haf-stats-api   # or drain the backend at the proxy
docker compose up -d                # installs if the image changed, and restarts the API itself
```

A request that lands in one of the remaining windows gets `function ... does not exist`,
which PostgREST returns as **500** — not a retryable 503, so clients will not back off
and retry on their own.

## Install lock

The install and the block processor coordinate through HAF's application lock (#157). The
processor holds a **shared** lock on `haf_stats` for as long as it runs (the driver's
`--lock`, or the legacy `CALL main()` loop's own call in the same session). With
`HAF_STATS_SYNC_PARALLELISM` above 1, each of the massive sync's worker connections takes the
same shared lock when it opens, so a worker still committing after the driver's connection
drops also keeps the install out. `install_app.sh`
takes it **exclusively**, through the psql base image's `install_with_app_lock.py`, for the
whole install. An install therefore cannot run over a live processor. It used to race one:
the retention upgrade in `db/daily_retention.sql` copies a table and drops the original, and
lost whatever the processor committed in between.

While the processor runs, an install **skips and exits 0** (an upgrade fails instead; see
below). Its log has lines like:

```
... INFO  install_with_app_lock  NOTICE:  Skipping install: lock on haf_stats held by haf_stats_block_processing (pid=...)
... INFO  install_with_app_lock  Skipping haf_stats install — lock held by an active block-processor.
```

(On HAF develop, a second install running at the same time skips with "another installer of
haf_stats is running".)

A plain `docker compose up -d` with an unchanged image reruns `haf-stats-setup` without
restarting the processor, so that rerun skips; only a changed (recreated) setup makes compose
stop the processor first. That is compose's `depends_on: restart: true`, measured on compose
v5.1.3 for hive/haf_api_node!296; it needs **Docker Compose v2.17 or newer**. Without it nothing stops the
processor for a recreated setup, so the setup-only changes below skip.

`docker compose restart haf-stats-setup` (on hive/haf_api_node, `restart haf-stats-install`)
reruns the install under the running processor, too: it skips with exit 0, or fails on an
upgrade (below).

So every recipe here that says "stop the block processor first" means it: an install run
with the processor up does nothing.

**An upgrade is never skipped silently.** When the image's version (the git hash
`db/version.sql` records) is not the installed one, the install:

- waits up to `HAF_STATS_INSTALL_LOCK_WAIT` seconds (default 60) for the lock's holders to go
  ("Installing version ...: waiting up to 60s for the block processor to release HAF's lock");
- **fails** (exit 1, "version ... was NOT installed") if the wrapper skips anyway, so compose
  does not start the new processor on the old schema.

The wait is for the old processor's backend, which can hold the lock for a while after compose
stops its container: until its next connection check (up to 10 s) on PostgreSQL 14+, for the
legacy loop, the driver and a parallel sync's worker connections alike; on an older server, the
driver's until it finishes the range it is in. Rerunning the same version still skips with
exit 0, since there is nothing to apply. An image built without a usable `GIT_HASH`
(`unspecified`) cannot tell an upgrade from a rerun and keeps the plain skip.

The block processor refuses to start (exit 1, "this image is version ..., but the database has
... installed") when the installed version is another one, so a processor started by other
means (`up -d haf-stats-process`, a manual run) never runs one version's code on another's
schema either.

An image upgrade is otherwise unaffected: setup and the processor run the same image, so a new
image recreates both, and compose stops the old processor before it runs the new install.
`restart: true` (on `haf-stats-process` here) covers what recreates the setup alone -- a
change to its own environment or command -- which would otherwise find the lock held and skip.
`up -d haf-stats-setup` alone never stops the processor, and skips (or, with a new image,
fails; see below). hive/haf_api_node's `haf-stats-block-processing` has the same
`restart: true` on `haf-stats-install` (hive/haf_api_node!299). Any other holder of the lock — a PostgREST holding it while the API serves,
as hive/haf_api_node!296 proposes — has to be stopped too.

**The wrapper's own check.** A psql base image with the wrapper from
hive/common-ci-configuration#85 makes the same decision itself; this image's base, `psql:14-4`,
has it. The install hands the wrapper
the version this image installs (`HAF_APP_INSTALL_VERSION`: `HAF_STATS_GIT_HASH` when set,
else the baked `db/version.sql`) and how to read the installed one (`HAF_APP_INSTALLED_VERSION_QUERY`,
`SELECT git_hash FROM haf_stats_app.app_version LIMIT 1`). With the lock held:
- a rerun of the installed version still skips, exit 0;
- a different version, or none installed, exits 1 naming the holder, rather than leave the
  old schema under the new image;
- if the installed version cannot be read, the wrapper warns and skips, exit 0.

`haf-stats-process` waits for setup to complete successfully, so a blocked upgrade makes
`docker compose up -d` itself fail. The error names the lock's holders as HAF reports them
(hive/common-ci-configuration#86) and says to stop them. For haf_stats
the holder is the block processor (`haf-stats-process` here, `haf-stats-block-processing` in
hive/haf_api_node), plus any PostgREST holding the lock under hive/haf_api_node!296. Stop
those, rerun the install, then start them again.

Two images built without `GIT_HASH` both carry `unspecified`, so an upgrade between them still
looks like a rerun and skips. An image on the older `psql:14-3` base has a wrapper that ignores
both variables; there `install_app.sh`'s own check above fails the upgrade instead. A checkout has no `db/version.sql`, so `install_app.sh` sets
neither there.

If an install keeps skipping with no processor running, a leftover session still holds the
lock; its holder is named in the skip line, and `pg_stat_activity` shows it by that
`application_name`. A leftover worker connection of the parallel sync carries the processor's
name (`haf_stats_block_processing`), even with no processor running. The legacy loop, the
driver and the parallel sync's worker connections set
`client_connection_check_interval`, so their backends end within seconds of a killed container
on PostgreSQL 14+; anything else can be ended with
`SELECT pg_terminate_backend(<pid>)`.

What a held lock does depends on the HAF version:

| HAF | install while the lock is held |
|---|---|
| 1.28.6, 1.28.7 | no lock functions: installs unlocked, as before |
| 1.28.8 | skips, exit 0 (exit 1 when that leaves an upgrade unapplied, above) |
| develop, `haf_stats` registered and healthy | skips, exit 0 (likewise) |
| develop, registered but broken (its process procedure is gone) | waits ~10 s for the holders, then fails naming them |
| develop, not registered | waits ~10 s, then installs **without the lock**, under the live processor -- the race this lock exists to prevent. The wrapper still logs "Acquired install lock". A haf_stats that runs but is not registered (the install warned and skipped `register_app.sql`) needs its registration fixed |

A checkout run by hand, without the wrapper at `/usr/local/bin/install_with_app_lock.py`
(`HAF_STATS_INSTALL_LOCK_WRAPPER` overrides the path), installs unlocked and warns.

## Uninstalling

**Destructive and irreversible.** Drops the HAF context, the HAF application-registry
entry (on a HAF that has the registry), all three schemas `CASCADE` — including
`haf_stats_backend`, which holds the rollups — and both roles.

```bash
docker compose -f docker/docker-compose.yml stop haf-stats-process haf-stats-api
docker compose -f docker/docker-compose.yml run --rm haf-stats-uninstall
```

**`run --rm`, not `--profile haf-stats-uninstall up`.** Upstream documents the `up` form
and it is safe there because upstream profiles every app service; in this file nothing
else is profile-gated, so `up` would also start `haf-stats-setup` (whose command is
`install_app`) alongside the teardown. The session guard would not catch it either —
that service connects as `haf_admin`, which the guard does not count.

The script refuses while anything is connected as a `haf_stats` role, because
`DROP SCHEMA ... CASCADE` needs an `AccessExclusiveLock` and would otherwise block rather
than fail. Run `scripts/uninstall_app.sh` directly without `--force` to get a
type-the-database-name confirmation. It reports what it could not remove rather than
stopping at the first error, and re-running is safe.

## Base URL published in the OpenAPI document

`GET /` serves `haf_stats_endpoints.root()`, whose `servers:` entry tells every generated
client and every Swagger *Try it out* where to send requests. That value is
deployment-specific, so it is **not** baked into the image:

```sh
install_app --swagger-url=/haf-stats-api    # behind a haf_api_node route (the default)
install_app --swagger-url=/                 # this repo's stack, where the rewriter is the root
install_app --swagger-url=https://api.example.com   # an absolute origin
```

The value is stored in `haf_stats_app.app_config` at install time and read by `root()` on
every request. It must be an **absolute path** or an **`http(s)` origin**; anything else —
a bare hostname, say — is ignored and `/haf-stats-api` is used instead.

> That rejection is deliberate rather than fussy. `haf_api_node` passes
> `--swagger-url=${PUBLIC_HOSTNAME}`, and `PUBLIC_HOSTNAME` is a bare hostname, so taking
> it literally would publish `servers: [{url: "your.hostname.com"}]` — not a URL at all.
> Ignoring it leaves the correct node default in place, so this works with the node
> exactly as it is configured today. (An `http(s)` value must carry a path for the same
> reason: a bare origin would send clients to `https://host/network/engagement`, which a
> node does not route.)
>
> Before this, `--swagger-url` set `custom.swagger_url` on the installer's own psql
> session and **nothing ever read it** — PostgREST connects later on its own pool and
> could never have seen it. The flag looked like the way to set the base URL and did
> nothing at all.


## API Endpoints

`info.version` in the served OpenAPI document is the version of the API contract, bumped
by Semantic Versioning; `GET /version` is the build's git hash. What counts as breaking,
and every change a caller can observe, is in [CHANGELOG.md](CHANGELOG.md).

> **The development lane is different.** `docker/docker-compose-test.yml` (used by the
> Quick Start above) starts **no rewriter** and publishes PostgREST itself on
> `${TEST_API_PORT:-3001}`. The clean paths below exist only in the full
> `docker/docker-compose.yml` stack; on the test lane call `/rpc/<function>` directly.

Served by the **rewriter** (`haf-stats-rewriter`), which maps these clean paths onto PostgREST `/rpc/` calls. Base URL: `http://localhost:3001`.

`docker compose up -d` publishes the rewriter on `3001` and PostgREST itself on `3000`.

> ⚠️ **This changed.** PostgREST used to be published on `3001` (`docker/.env` shipped `API_PORT=3001`), which is why the base URL below looked right while every path under it 404'd. If you call `/rpc/` directly, it moved to **3000**. The paths below only exist on the rewriter -- calling them on `:3000` returns 404, because there they are `/rpc/<function>` instead. `GET /` on the rewriter serves the curated OpenAPI document (this needs `PGRST_DB_ROOT_SPEC=root`, which the shipped compose sets).

> The document's `servers:` entry follows the deployment. This stack installs with `--swagger-url=/`, because here the rewriter **is** the root, so Swagger UI's *Try it out* resolves against `localhost:3001` directly. Behind a node the argument is ignored and the default `/haf-stats-api` stands — see *Base URL published in the OpenAPI document* above. ([#70](https://gitlab.syncad.com/hive/haf_stats/-/issues/70))

| Endpoint | Status | Processor | Description |
|---|---|---|---|
| `GET /version` | ✅ Live | — | App git hash |
| `GET /health` | ✅ Live | — | Last processed block + version (the app's own `app_status` clock) |
| `GET /sync-status` | ✅ Live | — | Uniform HAF-app freshness signal: the block HAF's own context pointer says this node has consumed, plus its UTC timestamp |
| `GET /account/{account}/financial-summary` | ✅ Live | process_financial.sql | Per-account incoming/outgoing by category, granularity |
| `GET /account/{account}/content-stats` | ✅ Live | process_content_stats.sql | Per-account posts/comments/votes/replies + author rewards, granularity |
| `GET /account/{account}/community-activity` | ✅ Live | process_content_stats.sql + process_community_registry.sql | Per-account created posts/comments grouped by community (replies attributed to their ROOT post's community), plus a personal-blog bucket that makes the buckets sum to `get_account_content_stats` |
| `GET /account/{account}/interactions` | ✅ Live | *(on-demand, no processor)* | Per-account outgoing interactions by type (reply/vote/transfer/reblog/follow) and counterparty; Top-N partners per type plus an `Others` band |
| `GET /account/{account}/rc-footprint` | ✅ Live | process_rc.sql, exact_rc.sql | RC for an account's signed ops (exact where the node records it, see [Exact RC](#exact-rc)), grouped by op type or DApp (`group_by=app` resolves custom_json ids to DApp names via `custom_json_app_registry`); read-time rates (#32/#33) |
| `GET /account/{account}/rc-footprint-timeline` | ✅ Live | process_rc.sql, exact_rc.sql | Per-account RC (exact where recorded) as a paginated per-OPERATION ledger (timestamp, block_num, op_type, app, custom_json_id, rc_consumed, op_seq, rc_source) -- not a period series like `/network/rc-utilization`; op-type / DApp / category filters, `before_seq` paging |
| `GET /account/{account}/dapp-footprint` | ✅ Live | process_custom_json.sql | Per-account custom_json activity resolved to DApp names and categories |
| `GET /network/daily-active-users` | ✅ Live | process_active_users.sql | Distinct authoring accounts + operation volume per period, for one op class or all, by granularity |
| `GET /network/content-volume` | ✅ Live | process_content_stats.sql | Posts/comments created + unique authors per period (create-vs-edit aware), granularity |
| `GET /network/engagement` | ✅ Live | process_content_stats.sql | Network-wide posts, average votes/comments per post and zero-engagement shares, by period |
| `GET /network/vote-stats` | ✅ Live | process_content_stats.sql | Network-wide vote activity (up/down/unvotes, self-votes, unique voters), granularity |
| `GET /network/author-retention` | ✅ Live | process_content_cohorts.sql | First-post author cohorts with created-content retention at 30/90/180 days |
| `GET /network/account-funnel` | ✅ Live | process_account_cohorts.sql | New-account cohorts and how many stay active at 7/30/90 days |
| `GET /network/top-accounts` | ✅ Live | *(reads financial + active-users tables)* | Top N accounts by rewards, transfer volume, HP balance, or op count |
| `GET /network/hp-distribution` | ✅ Live | process_hp_distribution.sql | HP stake bucketed distribution, served from a precomputed snapshot (the processor is what reads `btracker_app`) |
| `GET /network/rc-utilization` | ✅ Live | process_network_ops.sql | Network-wide estimated RC per op type per period (read-time rates); op-type granularity, no per-DApp breakdown |
| `GET /network/custom-json-usage` | ✅ Live | process_network_custom_json.sql | Per-id network custom_json usage over time (op_count, op_bytes, estimated RC), granularity |
| `GET /network/top-custom-json` | ✅ Live | process_network_custom_json.sql | Most-used custom_json ids/DApps/categories by op_count, op_bytes, or estimated RC (`group_by=id/app/category`); `app`/`category` partition the window, so they append an `Others` band for everything past `limit_count` and always sum to the window total |
| `GET /governance/influence-concentration` | ✅ Live | process_governance_concentration.sql | Current HP concentration snapshot: Gini, top 1%/10% share, holder count, median and mean HP |
| `GET /witnesses/missed-blocks` | ✅ Live | process_witness_blocks.sql | Missed vs produced blocks per witness. Omit `granularity` for a leaderboard (`order_by=missed/rate/last_missed`), set it for a series; `witness=` filters to one. Includes zero-miss producers so `rate` has a baseline; no `rank`/`is_active` (hafbe owns those) |
| `GET /custom-json-app-registry` | ✅ Live | seed_data.sql | The custom_json id -> DApp name/category registry the resolvers use |

### `/health` and `/sync-status` report different clocks, on purpose

`get_health` reports `haf_stats_app.app_status.last_processed_block` — the app's own
bookkeeping row. `get_sync_status` reports `hafd.contexts.current_block_num` for the
`haf_stats` context — HAF's authoritative pointer, and the same source
`hafbe_backend.sync_status()` and haf_fyp's `/sync-status` expose, so a monitor can treat
every HAF app identically (#55).

They are one clock: `haf_stats_app.main()` writes both from the same variable in the same
transaction, so on a node the processor drives they agree exactly. A persistent
disagreement means the HAF context was reset out from under the data — re-running
`scripts/install_app.sh` repairs the pointer — **stop the block processor first**: an install
with `haf-stats-process` up does not run and fixes nothing (see
[Install lock](#install-lock)). Note
it *raises* a lagging pointer and cannot lower one, so it is not a way to force a replay (the
warning the function itself emits names that procedure). `tests/parity/context_vs_app_status.sql`
(guard 6 in `scripts/run_verification.sh`) fails if the two ever drift.

`/sync-status` reads through the SECURITY DEFINER `haf_stats_app.sync_status()`
(`db/sync_status.sql`), because `hafd.contexts` is protected by row-level security that
admits only `hive_applications_group` — a group carrying `TRUNCATE` on that table, which
the unauthenticated PostgREST role must not hold. `/sync-status` answers **503** rather than
200 when the HAF instance is in massive sync or the context is not visible; a 200 there
would hide a privilege misconfiguration behind a healthy-looking body.

The installer keeps the PostgREST role out of that group: it removes any direct membership
`haf_stats_user` has in `hive_applications_group` or `hive_applications_owner_group`, and
logs `haf_stats_user removed from …` when it does
([#88](https://gitlab.syncad.com/hive/haf_stats/-/issues/88)). On upgrade that affects any
health check that connects as `haf_stats_user` and reads `hafd.contexts` through a
`SECURITY INVOKER` function such as `hive.get_app_current_block_age()`: outside the group
it sees no context row, and the app looks decades behind. Point such a check at
`haf_stats_owner` — which also needs a `pg_hba` rule trusting `haf_stats_owner` from the
check's container. haf_api_node's own haf_stats check calls `/sync-status` over HTTP and is
unaffected. The group's `TRUNCATE` grant itself is HAF's —
[hive/haf#348](https://gitlab.syncad.com/hive/haf/-/work_items/348).

## Content source

Counting posts and comments means telling a `comment_operation` that creates a comment from
one that edits it, which only the chain's live-comment state can decide (a delete followed
by the same author/permlink is a new creation). haf_stats has two ways to know, chosen once
per deployment:

* **`internal`** replays that state in `comment_registry` (the largest per-row table at head,
  almost all of it the permlink key).
* **`hivemind`** reads the creations hivemind already stores: `hivemind_app.hive_posts` has
  one row per creation, a re-creation after delete included, with its block, depth, parent
  and community. `comment_registry` then stays empty. Content volume, the account content
  counts, community activity, unique authors and author retention all come out the same.
  `post_engagement` (4.4 GB at block 67.45M) is not written either: the engagement rollup
  behind `get_network_engagement` is computed from `hive_posts` and `hive_votes` instead (see
  "Engagement on the hivemind source" below).

`install_app.sh` decides and records it. With `--content-source=auto` (the default;
`HAF_STATS_CONTENT_SOURCE` sets it too) a new deployment takes `hivemind` when the
`hivemind_app` schema exists and `haf_stats_owner` can read the columns it needs, and
`internal` otherwise; a deployment that already has a source keeps it, and one that processed
blocks before the choice existed counts as `internal`. `--content-source=hivemind` or
`=internal` forces it. The reads are granted by `db/builtin_roles.sql` -- `USAGE` on
`hivemind_app` and `SELECT` on `hive_posts`, `hive_accounts`, `hive_permlink_data`,
`hive_communities`, `hive_state` and `hive_votes`, to `haf_stats_owner` only -- when hivemind is installed
and the installing role may grant them (its owner or a superuser). **A node that installs
hivemind after haf_stats gets them by re-running `install_app.sh`.**

The source is never switched per batch: blocks processed from hivemind leave
`comment_registry` without their state, so the two cannot be mixed. Changing it on a
deployment that has processed blocks is refused at install; do it with
`HAF_STATS_CONTENT_SOURCE=<source> ./scripts/rebuild_content_volume.sh` (processor stopped)
or a replay.

On the hivemind source the processor never reads past hivemind: a batch is processed only
once hivemind has reached its last block (`hafd.contexts.current_block_num`, capped by its
`hive_state.last_completed_block_num`). While hivemind is behind -- or has dropped the
`hive_posts` `block_num_created` index for its own massive sync -- the processor retries
the batch later rather than falling back. A haf_stats replay alongside a hivemind replay
therefore moves at hivemind's pace.

The processor checks this before it runs anything, and while hivemind is behind it rolls
the batch back and asks HAF for it again, so nothing stays open while it waits
([#123](https://gitlab.syncad.com/hive/haf_stats/-/issues/123)): no transaction ID (nothing
written), no lock on hivemind's tables or on haf_stats' own HAF context row, and a restarted
processor does not queue behind the old one.

* Under `haf_app_driver.py` the batch raises SQLSTATE `55R23`, which the driver retries. It
  logs `database connection problem: haf_stats: hivemind has not reached block N (usable
  through M); blocks A..B are left for a retry` with the HINT and CONTEXT lines PostgreSQL
  adds, then `reconnecting in 5.0s` and its connect banner, and tries again every 5 seconds
  (its `--retry-delay`). That repeats for as long as hivemind is behind. The "connection
  problem" wording is the driver's and cannot be changed from here. A driver with
  [common-ci-configuration!419](https://gitlab.syncad.com/hive/common-ci-configuration/-/merge_requests/419)
  retries `55R23` on the same connection instead, after 1 s doubling up to 5 s (its
  `--poll-interval` and `--retry-delay`), logging `blocks A..B not ready, retrying: <the
  message>` once, `blocks A..B still not ready after Ns: <the message>` every 10 minutes, and
  `range ready after Ns` when the batch goes through.
* The legacy `CALL main()` loop logs one `waiting for hivemind` notice, retries every
  second, and logs again when processing resumes.

Either way the block-processing healthcheck turns unhealthy once the wait passes
`HAF_STATS_HEALTHCHECK_MAX_AGE_SECONDS` (300 s), as it did when the wait was inside the
batch: after the first retry no HAF heartbeat is committed, since it is written in the
transaction that is rolled back. For the same reason a wait longer than HAF's dead-app
timeout (4 hours, its `dead_app_contexts_auto_detach` cron job) gets the haf_stats context
detached; HAF attaches it again in the first iteration that commits once hivemind has
caught up (in the LIVE stage, as it always does).

hivemind drops `hive_posts`' foreign keys (`ALTER TABLE ... DROP CONSTRAINT`, an ACCESS
EXCLUSIVE lock) whenever it falls back into massive sync -- 101 or more blocks behind, as
after about five minutes of downtime -- and its indexes as well at 2,000,000 or more. A
lock held through a wait would leave the two blocked on each other, with hivemind's API
queued behind them ([#118](https://gitlab.syncad.com/hive/haf_stats/-/issues/118)).
`haf_stats_app.wait_for_hivemind` waits that way, reading no hivemind table first. The
content-stats step still calls it as a guard, in case hivemind goes back after the batch's
check (a fork, or a restart into massive sync that drops the index); otherwise it returns
at once there. `haf_stats.hivemind_wait_timeout` (seconds, a session setting) bounds it, and
`rebuild_content_volume.sh` runs it as a pre-check with a timeout of 0.

This adds little delay: hivemind advances its completion marker only per live block and at
the end of its own massive sync, so while it catches up there was never a partial range to
read early. The difference is at most the part of haf_stats' last catch-up batch (up to
10,000 blocks in its `MASSIVE_PROCESSING` stage) that a live hivemind has not reached yet.

**Known difference on the hivemind source.** hivemind's massive sync drops a re-created
reply whose parent was also deleted and re-created in the same batch
([hivemind#394](https://gitlab.syncad.com/hive/hivemind/-/issues/394)): on 52 days of
2016–2021, up to 1.33% of a day's comments. A hivemind-sourced node inherits that -- those
comments are missing from its counts, and their operations are counted as edits -- where
the internal source matches hived's `post_count`. `tests/parity/content_vs_hivemind.sql`
reports `NOT RUN` on such a node, since both sides are then hivemind's.

**Engagement on the hivemind source.** `engagement_period_counts` (the per-day/week/month
post, vote and reply totals behind `get_network_engagement`) is refreshed for the creation-days a
batch touched, as on the internal source, but each day is recomputed from hivemind: its posts are
the `hive_posts` root rows that are the first root creation of their author/permlink, dated by
that block; a post's replies are the direct replies under any of its root creations, deleted ones
included; its votes are, per `hive_votes` row, `1 + num_changes`, less one where the vote now
stands at 0%. The batch stages the touched days from hivemind too (the root posts it created,
replied to or voted on). The post set, the post days and the reply counts are exactly
`post_engagement`'s. The vote count is not: `post_engagement_votes` counts vote ops with a non-zero
weight, and hivemind keeps no per-op history, so a voter who unvoted and voted again counts each
unvote here. Measured on steem-20 against its `post_engagement` (posts / votes / replies / posts
with no vote / posts with no reply):

| day | `post_engagement` | hivemind |
|---|---|---|
| 2016-09-10 | 1686 / 44630 / 4312 / 34 / 460 | 1686 / 44651 / 4313 / 34 / 459 |
| 2018-03-15 | 43931 / 619350 / 90867 / 3740 / 18800 | 43931 / 619615 / 90873 / (not measured) / 18800 |
| 2020-06-10 | 4044 / 235211 / 6746 / 172 / 1631 | 4044 / 235153 / 6758 / 172 / 1629 |

Votes are within 0.05% per day. The reply and zero-reply differences are replies made after
`post_engagement`'s last processed block, which hivemind already had (on 2020-06-10, 6747
replies up to the processor's head). Counting distinct voters instead would be 0.2-0.7% low.
hivemind is never behind the processor, so a refresh may count a vote or reply from a block the
processor has yet to reach; that block re-stages the day.

A refresh of the 22-23 creation-days a live hour of 2022 touched (84-90k posts) took 0.46-0.50 s
warm (0.5-1.0 s cold) on steem-20, against 25-28 ms from `post_engagement`; it runs once per
1200 blocks. Staging the touched days from hivemind costs 0.15 s for a 10,000-block batch, and
each batch no longer writes `post_engagement`.

An install over a hivemind-sourced deployment that still holds `post_engagement` (one upgraded
from a release that wrote it, or switched by `rebuild_content_volume.sh`) rebuilds the rollup from
hivemind and then empties it and `post_engagement_votes`, in one transaction, and reports the all-time totals before
and after (`retire_post_engagement`, step 7c). An internal-source deployment keeps it. Switching
from hivemind back to internal leaves `post_engagement` without the posts created before the
switch, so their later votes and replies are not counted; replay to have them.

`network_voter_daily` and `network_author_daily`, the sets the vote and content rollups
count unique voters and authors from, are read only by the processor, which deletes what it
can no longer reach: voters before the oldest week or month the next refresh can touch,
authors before that or the 181-day cohort window. A full refresh of
`network_vote_period_counts` / `network_content_period_counts` from genesis therefore cannot
restate unique counts for pruned periods; `rebuild_content_volume.sh` restores the author
set's history.

## Community Attribution

Communities are hivemind state, and there is no hivemind schema on a HAF node running this
app, so `get_account_community_activity` derives them from raw operations. The rules, taken
from hivemind's `hive/indexer/community.py` and verified against live chain data:

* A community is an account matching `^hive-[1-3][0-9]{4,6}$`, registered when that account
  is **created at or after block 37,500,000** (hivemind's `start_block`). An identically
  named account created earlier is never a community, so no pre-2019 content can belong to
  one — the whole feature is a no-op over that history.
* A **root post** belongs to the community named by its `parent_permlink` (its category),
  when that community was already registered at the post's block. Note this is the
  `parent_permlink`, *not* `json_metadata.community`: the old spec describes the latter, but
  live frontends use the former (`@behiver/hivepulseapp-…` posts to `hive-139531` with an
  empty `parent_author` and `parent_permlink = hive-139531`, and no `community` key in its
  metadata).
* A **reply** belongs to its **root post's** community, not its immediate parent's. Verified
  on chain: `@blocktrades/ticn6q` sits at depth 6 with `parent_permlink =
  re-blocktrades-2026717t192753168z`, yet carries `category: hive-139531` — the root's
  community. A raw `comment_operation` names only its immediate parent, so every comment's
  resolved community is stored on `comment_registry.community` and the next reply down
  inherits it in one lookup.
* **Titles** come from `custom_json` ops with `id: "community"` carrying
  `["updateProps", {"community": …, "props": {"title": …}}]`, and are accepted only from a
  signer holding owner/admin — otherwise any account could rename any community. Roles are
  tracked from `setRole` ops, seeded with the community account itself as owner.

Known divergences from hivemind, documented on the endpoint too:

* **Deleted content.** We count creations; hivemind's `hive_posts` holds what is currently
  live. This is the main reason a figure here can exceed hivemind's, and it is deliberate —
  it is what makes the buckets reconcile with `get_account_content_stats`.
* **Roles below admin.** Only owner/admin are modelled, since nothing but title
  authorization needs them, so a title set through a `mod` grant is not reproduced.
* **`type_id`** is derived from the community name at registration. Hivemind seeds it the
  same way but lets a later `updateProps` change it; we do not follow that.

Muting is explicitly **not** a divergence, contrary to a claim in an earlier revision of
this document: hivemind's `process_community_post` resolves `community_id` from the
category (root) or the parent (reply) *before* any role check, and a muted or non-member
author only sets `hive_posts.is_muted`. The post still belongs to the community on both
sides.

### Checking the derivation against hivemind

Hivemind is itself a HAF app, so on a node that runs it, `hivemind_app` sits in the **same
database**. haf_stats deliberately does not read it — a hard dependency would break this
app's standalone architecture, and hivemind counts currently-**live** content while we
count **creations**, which is exactly what makes the endpoint's buckets sum to
`get_account_content_stats`. But where it is present it makes an excellent **oracle**, and
it is the only way to exercise the community path on real data (the CI replay is 2016
history, which predates communities entirely):

```bash
psql -f tests/parity/community_vs_hivemind.sql      # also runs via run_verification.sh
```

Read-only, takes no locks, and skips cleanly when `hivemind_app` is absent. It fails on
communities we attribute content to that hivemind does not know, communities hivemind
registered that we missed, titles that disagree (the direct test of the owner/admin gate),
and any (account, community) pair where we counted **fewer** than hivemind. It only reports
— never fails on — the reverse, since our creations-based excess over hivemind's live
content is expected and equals the deleted content. `tests/hivemind_oracle_fixture.sql`
stubs a `hivemind_app` in the CI stack so the oracle's dynamic-SQL path is exercised there
rather than lying dormant until it first meets a production node.

### Checking post and comment counts against hivemind on a production node

Two count errors reached production and were found only by hand:
- [#42](https://gitlab.syncad.com/hive/haf_stats/-/issues/42): content volume was exactly 2x too high;
- [#45](https://gitlab.syncad.com/hive/haf_stats/-/issues/45): account post counts were about 19% too high.

Both were over 2020–2025, which the 2016 CI replay cannot reach. Where hivemind is co-located, this check catches that class.

Run the file on its own, as `haf_admin`, from the root of a checkout of this repository (the image does not ship `tests/`). With haf_api_node:

```bash
docker exec -i haf-haf-1 psql -U haf_admin -d haf_block_log -X -v ON_ERROR_STOP=1 \
    -f - < tests/parity/content_vs_hivemind.sql
```

Don't run `scripts/run_verification.sh` on a production node for this: its other guards take locks and rewrite tables inside rolled-back transactions.

What it compares:
- **Posts: exactly.** They matched on every one of 3,864 days (2016-03-24 to 2026-10-21) on a 1.28.8 node.
- **Comments: at least hivemind's, and at most 2% above it per day.** hivemind's massive sync drops a re-created reply when its parent was also deleted and re-created in the same batch ([hivemind#394](https://gitlab.syncad.com/hive/hivemind/-/issues/394)). On 52 days of 2016–2021 hivemind is short by up to 182 comments (1.33% of that day), and haf_stats matches hived's `post_count` there. A count below hivemind's always fails.
- **Days:** every complete day of the last 365, plus one day a month back to 2016-04. The day of the month is hashed from the run date, so successive runs cover different days. If no monthly day can be compared, the check fails: recent days alone are not a pass.
- **Authors:** up to 200 who posted on the last complete day, over the last 30 days, plus 20 for each monthly day, sampled by a hash of the run date. An author's comments may be above hivemind's by no more than the whole network is on those days. A sampled author missing from `hafd.accounts` fails the check.

How it behaves:
- **Creations on both sides.** `hive_posts` keeps deleted content as rows. This is unlike the community oracle above, which compares with live content.
- **Fully processed days only.** It stops at the last day both apps (and hivemind's own completion marker) have finished.
- **Says when it can't run.** It prints a `NOT RUN` warning, exit status 0, while hivemind is not in its live stage (e.g. massive sync) or a needed index is missing or invalid. It fails with an error when it can't read hivemind or `hafd.contexts` (wrong role, or a missing haf_stats/hivemind_app context row), when hivemind's schema lacks a column it needs, or when nothing was compared. It skips quietly only when `hivemind_app` is absent.
- **Read-only, but one long transaction.** It writes nothing and creates no temporary tables. It takes about 100 s on a 1.28.8 node (measured 2026-10-23: 480 days and 2,497 account checks) and holds read locks on the tables it reads for that long, so don't run it alongside `scripts/rebuild_content_volume.sh` or a hivemind upgrade.
- **On a mismatch:** it lists up to 20 differing days or accounts. A passing run lists up to 20 days inside the 2% band as a notice.

To run it regularly, call that command from the host's cron. psql writes warnings and notices to stderr, so capture it, and alert on a non-zero exit or a `NOT RUN` warning:

```bash
out=$(docker exec -i haf-haf-1 psql -U haf_admin -d haf_block_log -X -v ON_ERROR_STOP=1 \
    -f - < tests/parity/content_vs_hivemind.sql 2>&1); rc=$?
if [ "$rc" -ne 0 ] || printf '%s\n' "$out" | grep -q 'NOT RUN'; then
    printf '%s\n' "$out"   # -> your alerting
fi
```

A non-zero exit is either a mismatch (the message starts `content oracle: N mismatch(es)`), which is a correctness alarm, or an operational error (statement or lock timeout, connection, role). Read the message before treating it as a data bug.

### Real-data parity without a mainnet replay

Everything the resolver consumes for a comment — `author`, `permlink`, `parent_author`,
`parent_permlink` — is returned by `condenser_api.get_content` for any post, and hivemind
hands over the **answer** in the same response: `category` is the thread root's community,
propagated to every descendant. So real threads can be replayed as the raw
`comment_operation`s they came from and checked against hivemind's own verdict, without a
multi-TB mainnet HAF:

```bash
python3 tests/tools/gen_mainnet_community_fixture.py > tests/mainnet_community_fixture.sql
```

The generated fixture is **committed**, so CI needs no network. It currently holds 120 real
nodes across 8 communities and 2 legacy tag categories, up to **depth 8** — replayed in a
single batch, so most parent links resolve in-batch, which is the case a plain
`comment_registry` lookup gets wrong. It asserts our derived community equals hivemind's for
every node, and self-guards: it fails if a regenerated sample loses its deep replies, its
community content, or its legacy-category negatives. The same nodes are mirrored into the
`hivemind_app` stub, so the oracle above runs over real communities and accounts too.

## Interaction Graph

`get_account_interactions` (#48, backend for `block_explorer_ui#762`) answers "to whom do my
interactions flow?" — per-account **outgoing** interactions grouped by `(type, partner)` for
`reply`, `vote`, `transfer`, `reblog` and `follow`, as Top-N partners per type plus an
`Others` band. The unit is always an interaction **count**; transfer amounts and vote weights
never affect it, so the bands stay comparable.

It is the app's first **on-demand** aggregate — no table, no processor, no backfill. That is a
deliberate reversal of the usual pattern here, forced by measurement: over blocks 4,000,000–5,000,000
there are 1,924,303 vote ops but 715,119 distinct `(voter, author)` pairs and **1,455,953**
distinct `(voter, author, day)` rows — a daily rollup would compress the op stream only
**1.32×**, because the social graph is mostly a long tail (66% of pairs occur exactly once).
Extrapolated to mainnet that is a ~1-billion-row table for votes alone, to serve a widget that
only ever renders a handful of partners. Reading the ops directly instead reuses the same
`hive.account_operations_view` + `haf_stats_app.account_op_seq_range` path
`get_account_rc_footprint` already relies on.

**Budget the cold cache, not the warm one.** The cost is a random heap fetch per op, and those
bodies are scattered across the account's whole history. On a fully-resident test database a
50,000-op ceiling looked like ~0.5 s; measured on a full multi-TB node it cost ~0.6–0.9 ms/op
of random I/O, putting a *moderate* account (~43k ops) at **28 s cold** and heavy accounts near
**90 s** — past any sane proxy read timeout, and the exact random-read profile that starves
co-tenant apps on a shared node. Arbitrary account lookups on a multi-TB node are cold far more
often than warm, so the cold figure is the one that governs.

The ceiling is **4,000 ops per op type**, and the number that matters is `ntypes × cap`: a
default request budgets op types 0/1/2/18 independently, so its worst case is **16,000** bodies,
~10–14 s cold — inside the API `statement_timeout` with margin. (Per-type budgeting is what keeps
a band consistent with its own `type_filter` drill-down, but it does multiply the total: the same
structure at a 10,000 ceiling would be 40,000 ops, which straddles the timeout.)

When the ceiling bites, the oldest day inside the served set was only *partially* scanned, so its
ops are **dropped rather than counted**. Paying for rows and then discarding them is deliberate:
it makes the counts and the disclosed window describe exactly the same period, so re-deriving
totals over `[covered_from, to_date]` reproduces the endpoint's own answer.
`tests/parity/interactions_cap.sql` asserts precisely that, per band.

Rules worth knowing, all of them chosen against measurements rather than taste:

* **Outgoing** means the account SIGNED the op (`transacting_account_id = account_id`) — the
  same predicate the RC footprint uses for "who paid". Verified exact against a direct
  `hafd.operations` scan for all four op types, with no loss and no double count.
* **Self-interactions are excluded.** A `You → vote → You` ribbon is a self-loop the sankey
  cannot draw, and for some accounts self-votes would dominate the top partners.
  `network_vote_daily.self_votes` still reports them.
* **Delegations are excluded** — they belong to the Influence & Delegation Map. Only op types
  0/1/2/18 are ever scanned, so `delegate_vesting_shares` (40) cannot leak in.
* **`reply` and `reblog` are de-duplicated; `vote`, `transfer` and `follow` are not.** An edit
  reuses its comment's permlink, so raw op counts overstate replies by ~11% network-wide
  (18.6% for the account measured) — the same edits-are-not-creations rule `#13` established
  for content stats. A reblog is idempotent state in Hivemind. A re-vote or a
  follow→unfollow→re-follow, by contrast, is a genuinely repeated act. The de-dup key always
  includes the **partner**: `@calva`'s permlink `bitcoin-the-end-of-money-as-we-know-it` was
  created under one parent, deleted, then re-created under another — two real interactions
  with two different partners that a permlink-only key would silently collapse into one.
* **Retractions never count, in any band.** An unfollow (`what: []`), a mute
  (`what: ["ignore"]`), an un-reblog (the `delete` key) and an **unvote** (`weight = 0`,
  22,593 of the first 5M blocks' vote ops) all withdraw an action rather than perform one.
  `post_engagement` already refuses to count weight-0 votes as engagement; this applies the
  same rule uniformly.
* De-duplication is **window-scoped**, so an edit of a reply created before the window looks
  like an in-window creation. Measured at 0.012% of reply edges over 30 days and 0.195% over
  one day, and exactly zero for the default full-history window.

### Follows and reblogs without hivemind

Both are `custom_json`, which the issue flagged as possibly needing a hivemind join. They do
not: the counterparty is in the payload, and the same standalone-derivation argument as
[Community Attribution](#community-attribution) applies. Two shapes occur in real data and
**neither is rare** — over the first 5,000,000 blocks the split is **67% bare object** vs
**33% array-wrapped** `["follow", {...}]`, so a parser assuming either one drops a third to
two-thirds of the data:

```json
{"follower":"alice","following":"bob","what":["blog"]}
["reblog",{"account":"alice","author":"bob","permlink":"..."}]
```

The custom_json `id` is **not** a reliable discriminator (a reblog arrives under `id: "follow"`
in real data), so the operation is identified from the payload keys. Only a real follow counts,
and the test matches Hivemind's: it reads `what[0]` lower-cased, **not** "does `what` contain
blog". Containment would count `["posts","blog"]` — 254 such ops in the first 5M blocks — as a
follow, where Hivemind reads `posts` and does nothing. Hivemind also requires the payload's
self-declared actor (`follower` / `account`) to BE the signer and returns early otherwise, so
that check is applied too — without it the graph would be inflatable by the very account being
graphed, by signing a payload that names someone else.

Payloads are parsed with `haf_stats_app.try_jsonb`, a plpgsql exception trap — **not** SQL/JSON
`IS JSON`. That predicate is PostgreSQL 16+, and the stub endpoint-test gate runs
`postgres:14-alpine`; using it would fail `CREATE FUNCTION` there under `ON_ERROR_STOP` and take
down every stub-lane test, not just this endpoint's.

### Coverage disclosure

Because the work is done at read time, a very active account over a wide window could scan more
ops than is reasonable. Rather than failing such a request, the endpoint serves the most recent
`haf_stats_app.max_interaction_ops()` operations and reports the window it actually covered in
`covered_from` — partial **disclosure** rather than silent truncation, the pattern `#46`
established for author retention. Truncation is detected by **counting** the rows fetched (the
page asks for one more than the ceiling), not by comparing block numbers: when the boundary fell
inside a single block, "oldest kept" equalled "oldest available" and a truncated answer reported
full coverage. And because the boundary block's own day is only partly scanned, `covered_from`
starts the day *after* it rather than presenting a partial day as complete.

API queries run under a **30 s `statement_timeout`**, so a pathological request fails cleanly
instead of holding a PostgREST pool slot for minutes while the client has already given up —
PostgreSQL never notices a disconnect, since `client_connection_check_interval` defaults to 0.

**It is a role setting on `haf_stats_user`** (`db/builtin_roles.sql`), and it caps the API in
every deployment — measured on PostgREST v12.2.3:

| deployment | PostgREST logs in as | how the role setting applies |
|---|---|---|
| this repo's `docker/docker-compose.yml` | `haf_stats_owner`, and switches to `haf_stats_user` per request | PostgREST applies the settings of every role its login role is a member of **to each request**. That overrides the `options=-c statement_timeout=30s` on `PGRST_DB_URI` in both directions; the option stays only as a fallback in case the membership changes. |
| the haf_api_node stack (`haf_stats.yaml`) | `haf_stats_user`, **through PgBouncer** | at login. The URI option is not available here: the stack's PgBouncer rejects it with `FATAL: unsupported startup parameter in options: statement_timeout` (hive/haf_api_node!244). |
| a node that side-loads the app, e.g. testapi | `haf_stats_user`, direct | at login. testapi's URI carries no option, so its API was uncapped before #94. |

The sibling apps use the same mechanism (on testapi: `btracker_user` and `hafbe_user` 10 s,
`hafah_user` 15 s, `hivemind_user` 5000 ms); haf_stats' endpoints are heavier, hence 30 s.
Headroom, from testapi's PostgreSQL log (2026-07-14 → 09-16, every call of ≥ 1 s): the slowest
PostgREST calls took 21.9 s, 21.7 s and 21.5 s. The one call of 30 s or more took 48.8 s, 48.4 s
of it waiting for the lock the 03:30 UTC `refresh_top_accounts_alltime()` held while it rebuilt
the all-time tables with `TRUNCATE`. Since #95 it merges only the rows that changed and takes no lock a reader
waits for, so a top-accounts request no longer queues behind it.

A `SET statement_timeout` **attribute on a function** is not used. It does not arm when the
function is called directly in SQL — verified: a 2 s `pg_sleep` runs to completion under a
200 ms attribute — though PostgREST v12 does hoist it for RPC calls (measured: a 500 ms attribute
cancelled a 2 s sleep). One budget on the role is simpler to reason about than one per function.

The block processor logs in as `haf_stats_owner`, which deliberately carries **no** timeout —
its batches legitimately run long.

**Tested:** `install-test` logs in as `haf_stats_user` and asserts it gets 30 s, and as
`haf_stats_owner` and asserts it gets 0 — a superuser session cannot check either, since
`SET ROLE` does not apply role settings. That is a direct login to PostgreSQL 14; CI goes through
neither PostgREST nor PgBouncer. The PgBouncer path was measured separately in review of !97,
with haf_api_node's own PgBouncer image: the setting arms, and a 35 s sleep is cancelled.

**Deploying onto a running node.** A role setting is read when a connection is opened, so
connections already pooled keep their old value:

* this repo's compose, or a direct login like testapi: restart the PostgREST container.
* the haf_api_node stack: restarting PostgREST is **not** enough — PgBouncer hands the new client
  the same server connection. Run `RECONNECT haf_block_log` on PgBouncer's admin console (it
  cycles every app's server connections to that database), restart PgBouncer, or wait for its
  `server_lifetime` (3600 s in the stack's `pgbouncer.yaml`).

Every op type carries its **own** budget. A shared budget made the answer depend on the query:
votes sharing a page with replies and transfers reported a lower count than the same account
queried with `type_filter=vote`, where votes had the page to themselves — a band disagreeing with
its own drill-down. Per-type budgets also stop DApp `custom_json` (which yields no counterparty at
all) from ever evicting the vote, reply or transfer bands. The ceiling is a function rather than a
literal specifically so `tests/parity/interactions_cap.sql` can lower it and prove the guard both
fires and discloses — the busiest account in the CI corpus is far below any production-sane value,
so a hardcoded constant would leave the whole truncation path shipping unexecuted.

One limit is inherent: **`reblog` and `follow` both ride `custom_json`**, and share that budget
with every DApp `custom_json` the account signs. An account whose recent `custom_json` is
dominated by game or token traffic can lose both bands entirely, because the `id` that would let
us filter them lives in the op body — the very thing the budget exists to avoid fetching. Rather
than let that vanish silently, an empty band over a truncated window is reported as a single row
with a null partner, `interaction_count` 0 and `partners_merged` 0, carrying the `covered_from`
of the window that *was* scanned.

Read that row as *"nothing of this type inside the covered window, and the window is short"* — it
does **not** assert data was lost, because once the budget is exhausted the endpoint genuinely
cannot tell an account with no follows from one whose follows fell outside it. The guarantee runs
the other way: a band empty over a **fully covered** window emits no row at all, so an
unqualified absence is a real zero.

## Exact RC

HAF 1.28.8 records the RC each transaction actually cost, in `hafd.transactions.rc_cost`
(hive/haf!972). On a node replayed on 1.28.8 it is filled in every block window sampled from
hardfork 20 (block 26,256,744, when RC began) to the head, and NULL before it (measured on
2026-10-16; see #44). A HAF older than 1.28.8 has no such column.

`db/exact_rc.sql` turns that into a per-operation figure (#44). The cost belongs to the
transaction, while the endpoints report per operation, so:

- a transaction with one user operation gives that operation its whole cost. Near the chain head
  that is about 98% of RC spent (measured on 2026-10-16); some historical windows have far more
  in multi-operation transactions (half of it in one sampled window, see #44);
- a transaction with several splits its cost in proportion to the op-count estimate each
  operation would have been priced at (`rc_avg_cost` for its op type, on its day). Every user
  operation of the transaction counts, including ones another account signed; virtual operations
  take no share. hived charges a transaction's whole cost to one account, taken from the first
  operation that names one (usually the alphabetically first of its required active, else owner,
  else posting authorities; see `db/exact_rc.sql`), so an account's total here is the RC of the
  operations it signed, which differs from what it was charged only for transactions with
  operations of more than one signer;
- shares are whole RC units and add up to the transaction's cost exactly (each gets the floor of
  its share, the transaction's highest op id also takes the remainder).

Where there is no recorded cost (a HAF without the column, a transaction before hardfork 20) an
operation is priced with the estimate, as before. Nothing has to be installed or rebuilt to
switch: the function checks for the column when it runs.

**A cap on exact pricing (decided 2026-10-16).** Each exactly priced operation costs about three
random reads. Measured on a 1.28.8 node: ~0.2 ms an operation on recent blocks, ~0.9 ms on uncached
old ones, where one account's 50,587 operations in January 2022 took 42 s, past the API role's 30 s
`statement_timeout` (and 12,028 operations in October 2021 took 11.1 s). So when a window holds more than 15,000 operations the account signed
(`haf_stats_app.exact_rc_op_cap()`), `/account/{account}/rc-footprint` prices the whole response
with the estimate instead. Both groupings of one window decide alike. Every row returns the cap
(`rc_exact_op_cap`) and whether the window exceeded it (`rc_over_cap`), so a caller never has to
hardcode 15,000 (see below). Heavy accounts exceed the cap even in the default 30-day window. The timeline still prices
every event exactly (a page is at most 1,000 operations), so above the cap summing the timeline no
longer matches the footprint total. Exact figures for every window are part of moving the rollups
to exact RC.

For operators: the limit is `haf_stats_app.exact_rc_op_cap()`, redefined from `db/exact_rc.sql`
on every install, so change it there rather than in the database. If you lower `haf_stats_user`'s
`statement_timeout`, lower the cap with it (about 0.9 ms per operation on cold, old blocks).

**Which figures are exact.**

- **Priced at read time, up to the cap above:** `/account/{account}/rc-footprint` with
  `group_by=op_type`, its `non-custom_json` bucket under `group_by=app` and `group_by=category`,
  and every event of `/account/{account}/rc-footprint-timeline`.
- **Read from the daily rollups, per row, with no cap:** the custom_json buckets of
  `group_by=app`/`category`, `/account/{account}/dapp-footprint`, `/network/rc-utilization`,
  `/network/custom-json-usage` and `/network/top-custom-json`. Each daily row carries `rc_exact`
  (below); a response adds up exact rows and estimated ones as they come. The columns named
  `rc_estimate`/`total_rc_estimated` keep those names for compatibility.
- **Every response says which it got (#101).** `rc_source` is `recorded` (every op or rollup row
  priced exactly), `estimated` (none) or `mixed`, on each row of all the endpoints above and at
  the top level and on each item of `dapp-footprint` (`null` when the account has no ops). The
  timeline's events are `recorded` or `estimated`. `rc-footprint` and `dapp-footprint` also return
  `rc_exact_ops`, how many ops were priced exactly; `rc-footprint` returns `rc_exact_op_cap` and
  `rc_over_cap` too. `rc_over_cap` explains an `estimated` per-op row; a custom_json bucket from
  the uncapped rollup can be `recorded` while it is true, so read `rc_source` for each row. The
  rollup-backed network endpoints count `rc_source` in daily rows, not ops.

### Exact RC in the daily rollups

`network_op_daily`, `network_custom_json_daily` and `account_custom_json_daily` carry `rc_exact`,
filled by their processors from the same split (`haf_stats_app.exact_rc_for_range`, computed once per
batch for all three by `haf_stats_app.prepare_batch_exact_rc`, and joined to the batch's custom_json
operations once for both custom_json rollups by `haf_stats_app.prepare_batch_custom_json_ops`). A row's
`rc_exact` is set only when every operation it counts had a recorded cost; otherwise it is NULL and
the endpoints price that row with the estimate. A day that a batch without recorded costs touched
stays NULL, so a row is never half exact. In `account_custom_json_daily` a custom_json signed by
several accounts gives each signer its whole RC, as it already gives each its whole count and bytes.

Measured read-only on a 1.28.8 node, the split of 10,000 blocks takes ~1.7 s for recent blocks
(218,937 operations) and ~3.4 s for blocks from 2021 (392,913 operations), and in both its shares add
up exactly to the transactions' recorded RC. That is what a catch-up batch gains (its batches take
20-112 s on busy history); live processing is a block at a time. A range of more than 100,000
blocks is not split at all. The installer's one-time self-heal of an empty `network_custom_json_daily`
runs over the whole chain in steps of 100,000 blocks, so its rows get `rc_exact` as the processor's
do. `rebuild_custom_json.sh` and
`rebuild_network_custom_json.sh` refuse a `BATCH_SIZE` above 100,000 for the same reason: they
truncate first and would replace exact rows with NULL ones.

The split's weights come from `rc_op_stats_daily`, which the daily sampler extends, so a
multi-operation transaction of mixed op types computed again later may divide a few units
differently between its op types. Its total never changes, and a row's first exact value stands.

**After upgrading a synced node**, rows built before the column existed are NULL, and so is the row
of the day the upgrade happened in. Fill them with:

```bash
./scripts/backfill_rc_exact.sh
```

It works one day at a time (`haf_stats_app.backfill_rc_exact(day)`), from hardfork 20
(`FROM_DAY`, default 2018-09-25) to the last day the processor has finished (`TO_DAY`).

- It only fills rows whose `rc_exact` is NULL, and only where it reproduces the row's
  `op_count` and `op_bytes` from the chain. Per day it logs rows filled and NULL rows it found
  but could not fill because their counts differ (those keep the estimate). A NULL row the
  recomputed day has no group for is not counted.
- It refuses a day the processor has not finished, so it can run while the processor runs.
- It is resumable: set `FROM_DAY` to where it stopped. Re-running over days already filled
  recomputes them in full (and changes nothing), so prefer `FROM_DAY` to a plain re-run.
- On a node upgraded to 1.28.8 without a replay, history has no recorded cost. The script checks
  the first 10,000 blocks of hardfork 20 and stops; set `FROM_DAY` to the upgrade day instead.
- Time. A day is ~28,800 blocks, so from the per-batch figures above the split alone is ~5-10 s
  per day, ~4-8 hours over about 2,900 days. Each day also runs the three rollups' own day queries
  and its UPDATEs (~560M rows in all on a full node), so plan for well beyond that; a whole run has
  not been timed. Time one busy day first.
- Disk. Each filled row is an UPDATE. `account_custom_json_daily` (~560M rows, ~77 GB on a full
  node) has only its primary key and full pages, so most updates write a new row version AND a new
  index entry. Expect WAL of at least the order of 100 GB and the table and index to grow by tens of
  GB; autovacuum makes that space reusable but does not give it back (`pg_repack`, or
  `VACUUM FULL` and `REINDEX` under an exclusive lock, do). Check free disk first, and run it in chunks (`FROM_DAY`/`TO_DAY`) if disk or
  replicas need it.
- Load. It reads each day's operations cold, which pushes the live processor's and the API's data
  out of the cache. On a node serving traffic, run it in chunks at quiet hours and watch the
  processor's batch times.

## DApp Attribution

`custom_json` operations are attributed to DApps via `haf_stats_backend.custom_json_app_registry`, a longest-prefix `starts_with` match from a custom_json id to a DApp name + category. This drives `get_account_dapp_footprint` (full per-DApp/per-category dashboard) and the `group_by=app` mode of `get_account_rc_footprint` (ids that share a DApp roll up under one name; unmatched ids keep their raw id).

Apps are classified into a **9-category system** (8 assigned + the `Uncategorized` fallback for unmatched ids), shared with the block_explorer_ui RC Footprint dashboard:

| Category | Examples |
|---|---|
| Social Graph | follow, reblog, community |
| Social Front-Ends | PeakD, Ecency, InLeo, Liketu |
| Gaming | Splinterlands (`sm_`), Rising Star, dCity, Rabona, NextColony, Genesis League Sports (`gls-`), PeakMonsters (`pm_`) |
| DeFi & Tokens | Hive Engine (`ssc-`/`he_`/`scot_`), LeoDex, dLease, TribalDex |
| NFTs | NFT Showroom, NFTMart, DLUX |
| Media & Content | 3Speak, D.Buzz, Engrave |
| Community & Social DApps | Curangel, Actifit, OCD, TravelFeed |
| Governance & Infrastructure | RC delegations, SPK Network, Hive Keychain, VSC, Podping (`podping`/`pp_`) |

To add or recategorize a DApp:

```sql
INSERT INTO haf_stats_backend.custom_json_app_registry
    (app_id_pattern, app_name, category, homepage)
VALUES ('my_app_', 'My App', 'Gaming', NULL)
ON CONFLICT (app_id_pattern) DO UPDATE SET
    app_name = excluded.app_name, category = excluded.category, homepage = excluded.homepage;
```

Submit additions via MR to `db/seed_data.sql` (the registry upserts on install, so edits to existing rows are reconciled).

## Known TODOs

> **Verification status** (details in [`docs/VERIFICATION.md`](docs/VERIFICATION.md)):
> - **#1 supply columns** — RESOLVED: `total_vesting_shares`, `total_vesting_fund_hive`,
>   `total_reward_fund_hive`, `virtual_supply`, `current_supply`, `current_hbd_supply`
>   all exist on `hafd.blocks` on a live node.
> - **#2 rc_account_statuses body** — **BLOCKED, not just unverified:** that op type is
>   absent from HAF's catalog on 2016, mainnet, and the live deployment. RC consumption
>   lives in the `hive::plugins::rc` namespace, which `sql_serializer` does not capture,
>   so the RC footprint endpoints return `[]` on any standard HAF node.
> - **#3 app_next_iteration** — RESOLVED: the develop `main()` already matches the live
>   signature `(IN _context, OUT _blocks_range hive.blocks_range, IN max_batch, IN limit)`.
> - **#4 is_virtual** — moot: the code filters via `hafd.operation_types.is_virtual`
>   (which exists), not `hive.operations_view`.
>
> The original pre-verification text is kept below for history.

### 1. Verify `hafd.blocks` supply column names

**Applies to:** a supply-snapshot processor, which does not exist yet. An early draft, `db/process_network_stats.sql`, was deleted in #81: it was never installed, wrote to two tables nothing creates, and called `hive.get_op_type_id()`, which is not on either node this app runs on. It is in the git history if the work is picked up.

A supply snapshot reads supply figures directly from `hafd.blocks`. The column names below are confirmed on a live node (see the status note above); they can differ on another HAF version. To check one, run:

```sql
SELECT column_name FROM information_schema.columns
WHERE table_schema = 'hafd' AND table_name = 'blocks'
ORDER BY ordinal_position;
```

Columns found: `current_supply`, `virtual_supply`, `current_hbd_supply`,
`total_vesting_fund_hive`, `total_vesting_shares`, `total_reward_fund_hive`.
Write the processor's `SELECT` list to match what the query returns.

---

### 2. Confirm `rc_account_statuses_operation` body schema

**File:** `db/process_rc.sql` — `process_rc()` function

The processor currently assumes **one account per virtual op**, extracting:
```
body -> 'value' -> 'account'              (account name)
body -> 'value' -> 'previous_rc'          (mana before tx)
body -> 'value' -> 'rc' -> 'current_mana' (mana after tx)
```

On a live node, inspect a sample op to confirm:
```sql
SELECT body
FROM hive.operations_view
WHERE op_type_id = (SELECT id FROM hive.operation_types WHERE name = 'rc_account_statuses_operation' LIMIT 1)
LIMIT 5;
```

If the op instead batches accounts in an array under `body -> 'value' -> 'account_statuses'`,
replace the single-row extraction with `jsonb_array_elements(body -> 'value' -> 'account_statuses')`
(the `jsonb_array_elements` approach is already drafted in `-- Feature` comments in that file).

---

### 3. Confirm `hive.app_next_iteration` signature

**File:** `db/haf_stats_app.sql` — `main()` function

The main loop calls:
```sql
PERFORM hive.app_next_iteration(_context, _first_block, _last_block);
```

The exact signature (parameter names, OUT vs INOUT, return type) varies by HAF version. Confirm on a live node:
```sql
\df hive.app_next_iteration
```
or:
```sql
SELECT pg_get_functiondef(oid)
FROM pg_proc
WHERE proname = 'app_next_iteration' AND pronamespace = 'hive'::regnamespace;
```

If the signature differs — for example if `_first_block` / `_last_block` are returned as a composite type rather than INOUT parameters — adjust the `DECLARE` block and `PERFORM` call accordingly.

---

### 4. Confirm `is_virtual` column exists on `hive.operations_view`

**File:** `db/process_rc.sql` — `user_ops` CTE

The RC processor filters non-virtual ops with `AND is_virtual = FALSE`. If `hive.operations_view`
does not expose this column (some HAF versions route virtual ops to a separate
`hive.virtual_operations_view`), replace the filter with a join exclusion or switch
the RC event source to `hive.virtual_operations_view`:

```sql
-- Alternative if virtual_operations_view exists:
FROM hive.virtual_operations_view ov
WHERE ov.op_type_id = _rc_vop_type_id ...
```

Check available views with:
```sql
SELECT table_name FROM information_schema.views WHERE table_schema = 'hive';
```

---

### 5. Pending endpoints (not yet implemented)

The following are in scope but not yet added to `endpoint_schema.sql`:

| Endpoint | Processor needed | Notes |
|---|---|---|
| `get_network_supply` | none yet (a supply-snapshot processor and its table) | Not started. TODO #1 (the `hafd.blocks` column names) is resolved; what is missing is the processor |

Shelved (valid ideas, no concrete consumer identified yet):

| Endpoint | Reason |
|---|---|
| `get_hp_delegation_graph` | Recursive graph traversal — per-account list already in balance-api; no frontend consumer identified |
| `get_governance_proxy_chains` | Proxy chains are shallow in practice; single-level case covered by hafbe-api |

Endpoints confirmed out of scope for haf_stats:

| Endpoint | Reason |
|---|---|
| `get_governance_dhf_proposals` | DHF proposal vote history in hafbe MR 485; aggregate voter counts belong there too for governance consistency |
| `get_governance_witness_votes` | Fully covered by `hafbe-api /witnesses` and sub-routes |
| `get_hp_delegation_account` | Fully covered by `balance-api /accounts/{account}/delegations` |
| `get_account_rc_delegations` | Fully covered by `balance-api /accounts/{account}/rc-delegations` |
| `get_network_transactions` | Fully covered by `hafbe-api /transaction-statistics` |
| `get_network_transfer_volume` | Fully covered by `balance-api /transfer-statistics` |

---

### 6. Pin `HAF_VERSION` in `.env`

**File:** `docker/.env`

`HAF_VERSION` is currently set to `latest`. Before running against mainnet, pin it to a specific
image tag that matches the HAF node you are connecting to (e.g., `1.27.5`). A version mismatch
between the app's SQL assumptions and the running HAF node is the most likely source of
schema-related errors at startup.

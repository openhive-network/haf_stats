"""Parallel massive sync: haf_app_driver.py's range processor when HAF_STATS_SYNC_PARALLELISM > 1.

    haf_app_driver.py --app=haf_stats ... --process-python=haf_stats_parallel:process_blocks

The driver opens a transaction, calls hive.app_next_iteration, calls process_blocks(conn,
first, last) on the same connection, and commits; that commit is what moves the HAF context.
Here, for one range:

  * outside MASSIVE_PROCESSING (haf_stats_app.begin_parallel_range returns FALSE) the range goes
    to CALL haf_stats_app.process_blocks, exactly as the driver would call it without this
    module, so live sync keeps the single-session path;
  * during massive sync the range is staged once for every group: the steps of
    haf_stats_app.shared_batch_stage_levels(), in level order (or, once split, in the chains
    below), each in a transaction of its own that commits the staged rows
    (haf_stats_app.stage_shared_batch, db/process_block_range.sql, "Shared batch staging"). Then
    the processor groups (haf_stats_app.processor_groups()) are taken by at most
    HAF_STATS_SYNC_PARALLELISM worker connections (see "Taking the groups" below), which run at
    once; a connection runs the groups it takes one after another, each in a transaction of its
    own that reads the shared staging and commits the group's writes with its progress row
    (haf_stats_app.process_processor_group). Once every
    group has committed, haf_stats_app.finish_parallel_range runs in the driver's transaction and
    the driver commits. If a staging step fails, the steps after it on its connection do not run;
    a failed group leaves the other groups to run. The first failure is raised once every
    connection has finished, the
    driver rolls its transaction back, and the context stays before the range: the range is
    delivered again, the staging steps that committed are reused and the groups that committed
    skip it. Staging cannot run in the driver's transaction: the groups could not read it before
    that transaction commits, and its commit is what moves the HAF context.

The staging is pipelined: while a batch's groups run, one more worker connection stages the
range the next batch is likely to be -- as long as the longest range delivered so far, right
after this one -- and the next call waits for that staging before anything else. When the
staging ahead completed the range the driver delivers, the batch's groups start at once;
otherwise (the first batch, a shorter range, or a staging ahead that failed, which is logged)
the batch is staged before its groups, as above. The staging ahead is never waited for by its
own batch, so a batch takes the longer of its groups and the next batch's staging, not their
sum. The SQL side keeps it safe whatever the guess: two batches' stages live in separate slots,
a range past HAF's irreversible block is not staged, and a group reads only stages marked
complete for exactly its range.

The batch's daily retention (haf_stats_app.process_parallel_retention, db/haf_stats_app.sql) is
not in the driver's transaction either: once every group has committed, it is sent to a worker
connection of its own, in a transaction of its own, and the batch finishes without waiting for it.
About once a month of chain time it moves a month of daily rows into the rollups, which on the
dense blocks took 1 to 5 minutes in the driver's transaction while the whole sync waited (#175).
The batches' retentions run on one thread, one after another in batch order. One that failed is
logged, and raised by the next call once it has finished, so that call's range is delivered again
and its retention catches up on the failed one's work; when several have failed by then, every one
is raised, together. A range outside massive sync first waits for every retention still running,
so process_blocks, which runs the range's own, finds them committed. When the driver exits, as it
does once it reaches --stop-at-block, the retentions still running are waited for, and if any of
them failed each is logged and the process exits with status 1, whatever the driver returned.

A worker connection gets the staging it runs for a batch in one round trip, as one query string
of BEGIN; SELECT ...; COMMIT blocks, on a connection in autocommit mode, and each group it takes
in a round trip of its own. So a batch staged ahead waits on begin, the groups and finish, and
one that was not on the staging before the groups too; each connection adds a round trip per
group it takes after its first, about three in all at 20 groups on 7 connections, which is what
taking the groups as connections free up costs where a round trip to the server is slow.

So a worker connection is never idle inside a transaction: the server runs a round trip's BEGIN
blocks back to back, and a failed one is rolled back at once. The driver's connection is: its
transaction stays open, idle, while the workers stage and apply the batch, however long their
slowest part takes. A server's idle_in_transaction_session_timeout (60 s in haf_api_node) would end
it there, and the range would be rolled back and delivered again (#181). So the first round trip
of a range sets it to 0 for the driver's transaction only (SET LOCAL), beside begin_parallel_range.

Once staging a batch in one share took HAF_STATS_SPLIT_STAGING_SECONDS (default 2) or longer, as it
does in the dense blocks from about 57M on, the stagings after it are split instead: the first level's steps (the
slot) at once, then the chains of haf_stats_app.shared_batch_stage_chains() at once, each a round
trip per level -- ops part k, then the ops stage's index step k and the parts k of authored_ops
(which loads the content ops' part k too, #196) and exact_rc, which read only ops part k's
blocks -- and each step of a chain's level on a worker
connection of its own. A chain does not wait for the other chains' ops parts, so the staging takes
about its slowest chain, not the slowest ops part plus the slowest part after it (#177). The ops
stage's index and ANALYZE, which only the groups need, are the work of the one index step that
finds every ops part in, beside its chain's reader parts rather than before them (#189); the
others return at once. It holds a connection for each step running at once: at most three per
chain, the 24 steps of the last level of haf_stats_app.shared_batch_ops_parts()'s eight chains.
Each step still commits on its own, so a failed step leaves the steps that committed, on its connection or another, to be reused when the range is
staged again; the steps after it in its chain do not run, those of the other chains do. The value is a number of seconds; 0 splits every staging.

What decides is how long the last staging in one share took, never a split one's time: a split
staging of a dense batch takes well under the threshold (1.5 s at 76-84M), and judging by it would
stage the next batch in one share again, at 5.4 s, every other batch (#198). Staging stays split
while the last staging in one share took the threshold or longer. Only once 16 split stagings in a
row each took under a quarter of the threshold is the next one staged in one share, to measure it
again: it stays so while that is quick, and splits again, for at least another 16, while it is not.

Each batch writes one line with the wall time of each of those four phases, as the driver
measures the range processor's ("processed in"), and what bounds them:

    haf_stats_batch_phases {"first_block":..,"last_block":..,"seconds":{"begin":..,
                            "staging":..,"groups":..,"finish":..},"stage_seconds":..,
                            "stage_level_seconds":[..],"stage_chain_seconds":[[..],..],
                            "group_seconds":{"financial":..,..},"critical":"custom_json_0",
                            "ops_source":"haf_stage","connections":[["users_0","financial"],..]}

"begin" runs from the call to the staging's dispatch: begin_parallel_range, and on the first
batch the query for the groups and staging steps. "staging" is the wait for the staging ahead
and, when that did not stage the range, the batch's own staging. "stage_seconds" is how long
staging the batch's range took, ahead or not, and "stage_level_seconds" each of its round trips':
a single one for all of them, or, for a split staging, the slot's, then the slowest ops part's and
the slowest reader part's. Those two may be of different chains, so they need not trace one path
and may add up to more than "stage_seconds". "stage_chain_seconds" traces the paths: for a split
staging, each chain's round trips' seconds in chain order (chain k's ops part k, then its index
step k and parts k of authored_ops and exact_rc), so the chain with the largest sum is the one that
bounded the staging after the slot; it is empty for a staging in one round trip. "ops_source" is where the
batch's ops parts copied its ops from: "haf_stage" when HAF's shared operation stage (haf#561)
covered the batch as it was staged, "own" (hafd.operations) otherwise; every reader reads the
slot's copy either way (db/process_block_range.sql, "Shared batch staging"). An ops part that
finds HAF's stage gone since then copies its sub-range from hafd.operations, and its INFO line
says so. "connections" holds the groups each worker connection ran, in the order it ran them.
"group_seconds" each group's time on its worker connection (its
haf_stats_app.processor_group_progress row, as finish_parallel_range returns them; a group that
applied the batch in an earlier delivery reports that delivery's). A batch staged ahead takes the longer of its groups and the next
batch's staging, so "critical" names the longest of the groups and "staging". With
haf_stats.processor_timings on, the staging ahead also logs its steps' timings under the range it
staged, which may be a range the driver never delivers. scripts/processor_timings_report.py reads
both.

Taking the groups: each batch's groups wait in one queue, longest first by the seconds each took
in the last batch that reported them, and each worker connection takes the next group as soon as
it is free. A group no batch has reported yet, as every group of the first, goes by a fixed weight
(_FIRST_BATCH_SECONDS: about what each took per 10k-block batch past 55M on steem-20, a group's
split evenly among its shards), never by call order, which put financial, content and network on
one connection (#190). A group's time changes by a median 29% from one batch to the next (on
steem-20 at 64-76M), so a deal fixed before the batch by the last batch's times put a busiest
connection 0.8 s over the best deal of the batch's own times, 3.2 s against 2.45 s; taken as
connections free up, a group that runs long only delays the groups its own connection would have
taken, which the others take instead (#199). A shard is named <group>_<i>
(haf_stats_app.sharded_groups(): users, votes, content and custom_json); a group's shards are as
long as each other, so they are next to each other in the queue and start on connections of their
own, and two of them run one after another on one connection only once every other connection is
busy too, never while another waits for them with less (#190).

The worker connections use the driver's connection parameters (conn.get_dsn_parameters(), so
the same application_name the rebuild scripts look for) and the password the driver's
connection authenticated with (conn.info.password), whether it came from the URL, PGPASSWORD
or ~/.pgpass. conn.dsn is not used: psycopg2 masks a password in it as "password=xxx", which
would override PGPASSWORD and ~/.pgpass. Their server messages are written to stdout as the
driver writes its own.

Each worker connection, when it opens, takes HAF's shared lock on haf_stats the way the legacy
loop's session does, by running db/legacy_loop_lock.sql (#157). The driver's --lock covers only
the driver's own connection: when that drops, a worker's backend can still be committing a
group or a staging step, and without its own lock an install could start under it. With it, an
install waits for every worker backend too, and client_connection_check_interval ends a worker
backend whose process is gone. A worker connection that cannot take the lock is closed, not used.
"""

from __future__ import annotations

import atexit
import datetime
import json
import os
import queue
import re
import sys
import threading
import time
from collections import Counter
from collections.abc import Callable, Mapping, Sequence
from concurrent.futures import Future, ThreadPoolExecutor, wait
from itertools import zip_longest
from pathlib import Path
from typing import Any, NamedTuple, Protocol

PARALLELISM_ENV = "HAF_STATS_SYNC_PARALLELISM"
SPLIT_STAGING_ENV = "HAF_STATS_SPLIT_STAGING_SECONDS"
# Well above the gate's staging (a few tenths of a second a batch, where a round trip takes about
# 0.14 s), well below the dense era's (8-13 s on steem-20 at 57-70M).
_SPLIT_STAGING_SECONDS = 2.0
# Split stagings in a row, each under a quarter of the threshold, before one staging in one share
# measures again what that takes.
_QUICK_SPLITS_BEFORE_REMEASURE = 16

# The processor session's half of HAF's application lock, shared with the legacy loop.
SESSION_LOCK_SQL = (Path(__file__).resolve().parent.parent / "db" / "legacy_loop_lock.sql").read_text(encoding="utf-8")

# The driver's transaction waits idle on the workers; see the module docstring.
_BEGIN_SQL = ("SET LOCAL idle_in_transaction_session_timeout = 0;"
              " SELECT haf_stats_app.begin_parallel_range(%s, %s)")
_STAGE_SQL = "SELECT haf_stats_app.stage_shared_batch(%s, %s, %s)"
_STAGED_SQL = "SELECT haf_stats_app.shared_batch_ops_source(%s, %s)"
_GROUP_SQL = "SELECT haf_stats_app.process_processor_group(%s, %s, %s)"
_RETENTION_SQL = "BEGIN; SELECT haf_stats_app.process_parallel_retention(%s, %s); COMMIT"


# A staging round trip: the shares of steps sent at once, a worker connection each.
_Shares = Sequence[Sequence[str]]
# Round trips one after another, each starting once the one before it has committed.
_Chain = Sequence[_Shares]


class _Cursor(Protocol):
    def execute(self, sql: str, params: Sequence[object] = ...) -> Any: ...

    def fetchone(self) -> Any: ...


class RetentionsFailed(Exception):
    """Several daily retentions failed: each, in batch order, in `exceptions`. Not the builtin
    BaseExceptionGroup, which the image's Python 3.10 lacks."""

    def __init__(self, exceptions: list[BaseException]) -> None:
        super().__init__(f"{len(exceptions)} daily retentions failed")
        self.exceptions = tuple(exceptions)


class _Staged(NamedTuple):
    first_block: int
    last_block: int
    # Where the batch's ops parts copied its ops from: "own" or "haf_stage" (shared_batch_ops_source).
    ops_source: str
    seconds: float
    # Each round trip's seconds, in order.
    level_seconds: tuple[float, ...]
    # For a split staging, each chain's round trips' seconds, in chain order; empty otherwise.
    chain_seconds: tuple[tuple[float, ...], ...]
    split: bool


class _SplitDecision:
    """Whether to split the next staging, from how long the last staging in one share took; see
    the module docstring. Before any staging, the first is staged in one share unless the
    threshold is 0."""

    def __init__(self, threshold: float) -> None:
        self._threshold = threshold
        self._unsplit_seconds = 0.0
        self._quick_splits = 0

    def split(self) -> bool:
        return (self._unsplit_seconds >= self._threshold
                and self._quick_splits < _QUICK_SPLITS_BEFORE_REMEASURE)

    def record(self, seconds: float, split: bool) -> None:
        """A staging took `seconds`, split or in one share."""
        if not split:
            self._unsplit_seconds = seconds
            self._quick_splits = 0
        elif seconds < self._threshold / 4:
            self._quick_splits += 1
        else:
            self._quick_splits = 0


class _ConnectionInfo(Protocol):
    password: str | None


class _Connection(Protocol):
    info: _ConnectionInfo
    notices: list[str]
    autocommit: bool

    def get_dsn_parameters(self) -> dict[str, str]: ...

    def cursor(self) -> _Cursor: ...

    def close(self) -> None: ...


def parallelism_from_env(environ: Mapping[str, str] = os.environ) -> int:
    """HAF_STATS_SYNC_PARALLELISM as a positive integer; 1 when unset or empty.

    :raises ValueError: the value is not a positive integer.
    """
    raw = environ.get(PARALLELISM_ENV, "").strip()
    if not raw:
        return 1
    if not raw.isdigit() or int(raw) < 1:
        raise ValueError(f"{PARALLELISM_ENV} must be a positive integer, not {raw!r}")
    return int(raw)


def split_staging_seconds_from_env(environ: Mapping[str, str] = os.environ) -> float:
    """HAF_STATS_SPLIT_STAGING_SECONDS as a number of seconds, 0 or more; 2 when unset or empty.

    :raises ValueError: the value is not a finite number of seconds, 0 or more.
    """
    raw = environ.get(SPLIT_STAGING_ENV, "").strip()
    if not raw:
        return _SPLIT_STAGING_SECONDS
    refused = f"{SPLIT_STAGING_ENV} must be a number of seconds, 0 or more, not {raw!r}"
    try:
        seconds = float(raw)
    except ValueError:
        raise ValueError(refused) from None
    if not 0 <= seconds < float("inf"):
        raise ValueError(refused)
    return seconds


class ParallelCoordinator:
    """Runs a range's processor groups on up to `parallelism` connections of its own, and stages
    the next range ahead on one more, or on one per step of a staging level once staging a batch
    in one share took `split_staging_seconds` or longer. The batches' daily retentions run on one more.

    `connect` opens a worker connection from libpq connection parameters given as keyword
    arguments (psycopg2.connect); `db_error` is the base class of what its connections raise
    (psycopg2.Error).
    """

    def __init__(
        self,
        parallelism: int,
        connect: Callable[..., _Connection],
        db_error: type[Exception],
        split_staging_seconds: float = _SPLIT_STAGING_SECONDS,
    ) -> None:
        if parallelism < 1:
            raise ValueError(f"parallelism must be at least 1, not {parallelism}")
        if split_staging_seconds < 0:
            raise ValueError(f"split_staging_seconds must be 0 or more, not {split_staging_seconds}")
        self._parallelism = parallelism
        self._split = _SplitDecision(split_staging_seconds)
        self._connect = connect
        self._db_error = db_error
        self._idle: queue.SimpleQueue[_Connection] = queue.SimpleQueue()
        self._executor: ThreadPoolExecutor | None = None
        self._groups: list[str] | None = None
        self._workers = 0
        # Each group's seconds in the last batch that reported them, or its first batch weight.
        self._group_seconds: dict[str, float] = {}
        self._stage_levels: list[list[str]] | None = None
        self._stage_chains: list[list[list[str]]] | None = None
        self._out_lock = threading.Lock()
        self._batch_blocks = 0
        self._ahead: Future[_Staged | None] | None = None
        # One thread, so the retentions run one after another, in batch order, on its connection.
        self._retention: ThreadPoolExecutor | None = None
        self._retention_worker: _Connection | None = None
        self._retentions: list[Future[None]] = []

    def process(self, conn: _Connection, first_block: int, last_block: int) -> None:
        started = time.monotonic()
        cur = conn.cursor()
        massive = self._parallelism > 1 and self._begin(cur, first_block, last_block)
        if massive and self._executor is None:
            self._prepare(cur)
        self._finished_retentions(wait_all=not massive)
        staging_started = time.monotonic()
        staged_ahead = self._staged_ahead()
        if not massive:
            cur.execute("CALL haf_stats_app.process_blocks(%s::hive.blocks_range)", (f"({first_block},{last_block})",))
            return
        if self._groups is None or self._executor is None or self._retention is None:
            raise RuntimeError("the coordinator has no groups, staging steps or retention thread")
        params = _worker_connection_params(conn)
        if staged_ahead is not None and (staged_ahead.first_block, staged_ahead.last_block) == (first_block, last_block):
            stage_seconds, level_seconds = staged_ahead.seconds, staged_ahead.level_seconds
            chain_seconds, ops_source = staged_ahead.chain_seconds, staged_ahead.ops_source
            split = staged_ahead.split
        else:
            own_staging_started = time.monotonic()
            phases = self._stage_phases()
            staged_source, level_seconds, chain_seconds = self._stage(
                params, "batch staging steps", phases, first_block, last_block, check=_STAGED_SQL
            )
            stage_seconds = time.monotonic() - own_staging_started
            split = len(phases) > 1
            # A range the staging did not complete is staged by each group for itself.
            ops_source = staged_source or "own"
        self._split.record(stage_seconds, split)
        groups_started = time.monotonic()
        self._batch_blocks = max(self._batch_blocks, last_block - first_block + 1)
        self._ahead = self._executor.submit(
            self._stage_ahead, params, self._stage_phases(), last_block + 1, last_block + self._batch_blocks
        )
        shares = self._run_groups(params, _longest_first(self._groups, self._group_seconds), first_block, last_block)
        self._retentions.append(self._retention.submit(self._run_retention, params, first_block, last_block))
        finish_started = time.monotonic()
        cur.execute("SELECT haf_stats_app.finish_parallel_range(%s, %s)", (first_block, last_block))
        group_seconds: dict[str, float | None] = cur.fetchone()[0]
        self._group_seconds.update({g: t for g, t in group_seconds.items() if t is not None})
        phases = {
            "begin": staging_started - started,
            "staging": groups_started - staging_started,
            "groups": finish_started - groups_started,
            "finish": time.monotonic() - finish_started,
        }
        self._log("haf_stats_batch_phases " + json.dumps({
            "first_block": first_block,
            "last_block": last_block,
            "seconds": {phase: round(seconds, 6) for phase, seconds in phases.items()},
            "stage_seconds": round(stage_seconds, 6),
            "stage_level_seconds": [round(seconds, 6) for seconds in level_seconds],
            "stage_chain_seconds": [[round(seconds, 6) for seconds in chain] for chain in chain_seconds],
            "group_seconds": {g: None if t is None else round(t, 6) for g, t in group_seconds.items()},
            "critical": _critical(stage_seconds, group_seconds),
            "ops_source": ops_source,
            "connections": shares,
        }))

    def _run_at_once(
        self,
        params: Mapping[str, str],
        kind: str,
        sql: str,
        shares: Sequence[Sequence[str]],
        first_block: int,
        last_block: int,
        check: str | None = None,
    ) -> list[Any]:
        """`sql` for each name of each share and the range: each share on a worker connection of
        its own, in one round trip, each name's statement committed there on its own, then
        `check`. Returns each share's value of `check` (None without one)."""
        if self._executor is None:
            raise RuntimeError("the coordinator has no executor")
        return _results([
            self._executor.submit(self._run_on_worker, params, kind, sql, names, first_block, last_block, check)
            for names in shares
        ])

    def _run_groups(
        self, params: Mapping[str, str], groups: Sequence[str], first_block: int, last_block: int
    ) -> list[list[str]]:
        """Each of `groups` for the range, committed on its own, taken in order by the worker
        connections, each taking the next as soon as it is free. Returns the groups each connection
        ran, in the order it ran them; once every group has run, the first connection's first
        failure, in connection order, if any failed."""
        if self._executor is None:
            raise RuntimeError("the coordinator has no executor")
        pending: queue.SimpleQueue[str] = queue.SimpleQueue()
        for group in groups:
            pending.put(group)
        ran = _results([
            self._executor.submit(self._take_groups, params, pending, first_block, last_block)
            for _ in range(self._workers)
        ])
        return [share for share in ran if share]

    def _take_groups(
        self, params: Mapping[str, str], pending: queue.SimpleQueue[str], first_block: int, last_block: int
    ) -> list[str]:
        """Groups from `pending` for the range, one after another on one worker connection, each in
        a round trip of its own, until none is left; the groups it took, in order. A failed group
        does not stop it: its first failure is raised once `pending` is empty. A connection that
        could not roll back is replaced."""
        ran: list[str] = []
        failure: Exception | None = None
        kept: list[_Connection] = []
        try:
            while True:
                try:
                    group = pending.get_nowait()
                except queue.Empty:
                    break
                ran.append(group)
                try:
                    worker = kept.pop() if kept else self._idle_or_new(params, "processor groups")
                    self._send(worker, kept.append, "processor groups", f"{group}, blocks {first_block}..{last_block}",
                               f"BEGIN; {_GROUP_SQL}; COMMIT", [group, first_block, last_block], fetch=False)
                except self._db_error as e:
                    if failure is None:
                        failure = e
        finally:
            for worker in kept:
                self._idle.put(worker)
        if failure is not None:
            raise failure
        return ran

    def _stage_phases(self) -> list[list[_Chain]]:
        """The staging's phases, one after another, each the chains run at once. All the steps in
        one share unless _SplitDecision splits it; otherwise the first level's steps, then the
        chains, each a round trip per level and a share per step."""
        if self._stage_levels is None or self._stage_chains is None:
            raise RuntimeError("the coordinator has no staging steps")
        if not self._split.split():
            return [[[[[step for level in self._stage_levels for step in level]]]]]
        first_level: _Chain = [[[step] for step in self._stage_levels[0]]]
        return [[first_level], [[[[step] for step in level] for level in chain] for chain in self._stage_chains]]

    def _stage(
        self,
        params: Mapping[str, str],
        kind: str,
        phases: Sequence[Sequence[_Chain]],
        first_block: int,
        last_block: int,
        check: str | None = None,
    ) -> tuple[str | None, tuple[float, ...], tuple[tuple[float, ...], ...]]:
        """The staging steps for the range, phase by phase; then the value `check` found -- the
        ops source of the range once it is staged, None while it is not (or without a check) --
        each round trip's seconds -- of a phase of several chains, each level's of the slowest
        chain at that level -- and each chain's round trips' seconds, for the phases of several
        chains. Every share of each chain's last round trip in the last phase runs `check` after
        its own steps: the share whose check runs last sees what every share committed."""
        if self._executor is None:
            raise RuntimeError("the coordinator has no executor")
        checked: list[Any] = []
        seconds: list[float] = []
        chain_seconds: list[tuple[float, ...]] = []
        for i, chains in enumerate(phases):
            phase_check = check if i == len(phases) - 1 else None
            if len(chains) == 1:
                runs = [self._run_chain(params, kind, chains[0], first_block, last_block, phase_check)]
            else:
                runs = _results([
                    self._executor.submit(self._run_chain, params, kind, chain, first_block, last_block, phase_check)
                    for chain in chains
                ])
                chain_seconds += [tuple(levels) for _, levels in runs]
            checked = [value for values, _ in runs for value in values]
            seconds += [max(level) for level in zip_longest(*(levels for _, levels in runs), fillvalue=0.0)]
        return next((value for value in checked if value is not None), None), tuple(seconds), tuple(chain_seconds)

    def _run_chain(
        self,
        params: Mapping[str, str],
        kind: str,
        chain: _Chain,
        first_block: int,
        last_block: int,
        check: str | None,
    ) -> tuple[list[Any], list[float]]:
        """The chain's round trips for the range, one after another; then each share's value of
        `check`, which the last round trip runs, and each round trip's seconds. A failed round
        trip raises, and the round trips after it do not run."""
        values: list[Any] = []
        seconds: list[float] = []
        for i, shares in enumerate(chain):
            started = time.monotonic()
            values = self._run_at_once(
                params, kind, _STAGE_SQL, shares, first_block, last_block, check if i == len(chain) - 1 else None
            )
            seconds.append(time.monotonic() - started)
        return values, seconds

    def _prepare(self, cur: _Cursor) -> None:
        cur.execute("SELECT haf_stats_app.processor_groups(), haf_stats_app.shared_batch_stage_levels(),"
                    " haf_stats_app.shared_batch_stage_chains()")
        groups, levels, chains = cur.fetchone()
        workers = min(self._parallelism, len(groups))
        self._groups = list(groups)
        self._workers = workers
        self._group_seconds = _first_batch_seconds(self._groups)
        self._stage_levels = [list(level) for level in levels]
        self._stage_chains = [[list(level) for level in chain] for chain in chains]
        if (sorted(step for chain in self._stage_chains for level in chain for step in level)
                != sorted(step for level in self._stage_levels[1:] for step in level)):
            raise RuntimeError(f"the staging chains {chains} are not the steps of the levels after the first of {levels}")
        # Beside the groups' threads, the staging ahead's, waiting on a thread per chain, each
        # waiting on the threads of the shares it sends at once: the steps of its widest level.
        chain_threads = len(self._stage_chains) + sum(max(len(level) for level in chain) for chain in self._stage_chains)
        widest = max([len(level) for level in self._stage_levels] + [chain_threads])
        self._executor = ThreadPoolExecutor(max_workers=workers + 1 + widest, thread_name_prefix="haf_stats_group")
        self._retention = ThreadPoolExecutor(max_workers=1, thread_name_prefix="haf_stats_retention")

    def wait_for_retentions(self) -> bool:
        """Waits for every daily retention still running; whether none of them failed. Each one that
        failed is logged."""
        try:
            self._finished_retentions(wait_all=True)
        # Whatever a retention raised: the caller turns it into the process's exit status.
        except Exception as e:
            for failure in e.exceptions if isinstance(e, RetentionsFailed) else (e,):
                self._log(f"a daily retention failed: {str(failure).strip()}")
            return False
        return True

    def _finished_retentions(self, wait_all: bool) -> None:
        """Forgets the retentions that have finished, after waiting for every one when `wait_all`,
        and raises those that failed: the one, or a group of all of them, in batch order."""
        if wait_all:
            wait(self._retentions)
        finished = [f for f in self._retentions if f.done()]
        self._retentions = [f for f in self._retentions if f not in finished]
        failed = [e for e in (f.exception() for f in finished) if e is not None]
        if len(failed) == 1:
            raise failed[0]
        if failed:
            raise RetentionsFailed(failed)

    def _run_retention(self, params: Mapping[str, str], first_block: int, last_block: int) -> None:
        """The range's daily retention, committed on the retention's worker connection."""
        worker, self._retention_worker = self._retention_worker, None
        if worker is None:
            worker = self._open_worker(params, "daily retention")
        self._send(worker, self._keep_retention_worker, "daily retention", f"of blocks {first_block}..{last_block}",
                   _RETENTION_SQL, [first_block, last_block], fetch=False)

    def _keep_retention_worker(self, worker: _Connection) -> None:
        self._retention_worker = worker

    def _staged_ahead(self) -> _Staged | None:
        """The range the previous batch staged ahead and how long that took, once that staging has
        finished; None when it did not complete one (or there was none)."""
        ahead, self._ahead = self._ahead, None
        if ahead is None:
            return None
        try:
            return ahead.result()
        except self._db_error:
            # _run_on_worker logged it; the batch stages its range itself.
            return None

    def _stage_ahead(
        self,
        params: Mapping[str, str],
        phases: Sequence[Sequence[_Chain]],
        first_block: int,
        last_block: int,
    ) -> _Staged | None:
        started = time.monotonic()
        ops_source, level_seconds, chain_seconds = self._stage(
            params, "batch staging ahead", phases, first_block, last_block, check=_STAGED_SQL
        )
        if ops_source is None:
            return None
        return _Staged(first_block, last_block, ops_source, time.monotonic() - started, level_seconds, chain_seconds,
                       len(phases) > 1)

    @staticmethod
    def _begin(cur: _Cursor, first_block: int, last_block: int) -> bool:
        cur.execute(_BEGIN_SQL, (first_block, last_block))
        return bool(cur.fetchone()[0])

    def _run_on_worker(
        self,
        params: Mapping[str, str],
        kind: str,
        sql: str,
        names: Sequence[str],
        first_block: int,
        last_block: int,
        check: str | None = None,
    ) -> Any:
        """`sql` for each name and the range, each committed on its own; then `check`, given the
        range, whose value is returned (None without one)."""
        worker = self._idle_or_new(params, kind)
        # One query string, so one round trip. A statement that fails leaves its BEGIN block
        # aborted and the server skips the rest of the string; the blocks before it stay
        # committed.
        statements = [f"BEGIN; {sql}; COMMIT" for _ in names]
        values: list[object] = [value for name in names for value in (name, first_block, last_block)]
        if check is not None:
            statements.append(check)
            values += [first_block, last_block]
        return self._send(worker, self._idle.put, kind, f"{', '.join(names)}, blocks {first_block}..{last_block}",
                          "; ".join(statements), values, fetch=check is not None)

    def _send(
        self,
        worker: _Connection,
        release: Callable[[_Connection], None],
        kind: str,
        what: str,
        query: str,
        values: Sequence[object],
        fetch: bool,
    ) -> Any:
        """`query` in one round trip on `worker`; the first column of its row when `fetch`, None
        otherwise. A failure is logged as `kind` `what` and raised. The worker goes to `release`
        unless it could not roll back, when it is closed."""
        healthy = False
        try:
            cur = worker.cursor()
            cur.execute(query, values)
            result = cur.fetchone()[0] if fetch else None
            healthy = True
        except self._db_error as e:
            self._log(f"{kind} {what}, failed: {str(e).strip()}")
            healthy = self._rolled_back(worker)
            raise
        finally:
            self._forward_notices(worker)
            if healthy:
                release(worker)
            else:
                self._close(worker)
        return result

    def _idle_or_new(self, params: Mapping[str, str], kind: str) -> _Connection:
        try:
            return self._idle.get_nowait()
        except queue.Empty:
            return self._open_worker(params, kind)

    def _open_worker(self, params: Mapping[str, str], kind: str) -> _Connection:
        """A new worker connection in autocommit mode, holding HAF's shared lock on haf_stats."""
        worker = self._connect(**params)
        worker.autocommit = True
        worker.notices = []
        try:
            worker.cursor().execute(SESSION_LOCK_SQL)
        except self._db_error as e:
            self._log(f"{kind}: a new worker connection could not take HAF's lock on haf_stats: {str(e).strip()}")
            self._close(worker)
            raise
        finally:
            self._forward_notices(worker)
        return worker

    def _rolled_back(self, worker: _Connection) -> bool:
        """Whether the worker connection is still usable after a statement failed: one that
        cannot roll back (a lost connection) is closed and replaced on the next range. ROLLBACK
        as a statement: psycopg2's rollback() sends nothing on a connection in autocommit mode,
        which a failed BEGIN block leaves aborted."""
        try:
            worker.cursor().execute("ROLLBACK")
            return True
        except self._db_error as e:
            self._log(f"discarding a worker connection that could not roll back: {str(e).strip()}")
            return False

    def _close(self, worker: _Connection) -> None:
        try:
            worker.close()
        except self._db_error as e:
            self._log(f"closing a discarded worker connection failed: {str(e).strip()}")

    def _forward_notices(self, worker: _Connection) -> None:
        for notice in worker.notices:
            lines = [line.rstrip() for line in notice.rstrip("\n").split("\n") if line.strip()]
            if lines:
                self._emit(lines)
        del worker.notices[:]

    def _log(self, message: str) -> None:
        self._emit([f"haf_stats_parallel: {message}"])

    def _emit(self, lines: list[str]) -> None:
        ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        with self._out_lock:
            sys.stdout.write(f"{ts} {lines[0]}\n" + "".join(f"    {extra}\n" for extra in lines[1:]))
            sys.stdout.flush()


def _results(futures: Sequence[Future[Any]]) -> list[Any]:
    """Each future's result, once every one has finished; the first one's exception, in order, if
    any failed. Every one is waited for, failed or not, so no worker of this range is still
    running when the next phase starts, or when the driver rolls back and asks for the range
    again."""
    errors = [f.exception() for f in futures]
    failed = next((e for e in errors if e is not None), None)
    if failed is not None:
        raise failed
    return [f.result() for f in futures]


_SHARD_SUFFIX = re.compile(r"_\d+$")

# Seconds per 10k-block batch past 55M on steem-20 of each group (#186), all of a sharded group's
# shards together, and of one this does not name. votes and content are their mean over three
# batches at 62.7M, as one group each; community_registry, then part of content, an estimate: it
# parses only the batch's community custom_json ops.
_FIRST_BATCH_SECONDS: dict[str, float] = {
    "financial": 1.7,
    "users_ops": 0.3,
    "users": 5.0,
    "votes": 3.6,
    "community_registry": 0.1,
    "content": 4.7,
    "custom_json": 6.4,
    "network": 1.6,
}
_UNKNOWN_GROUP_SECONDS = 1.0


def _family(group: str) -> str:
    """The group a shard is of; any other group's own name."""
    return _SHARD_SUFFIX.sub("", group)


def _first_batch_seconds(groups: Sequence[str]) -> dict[str, float]:
    """Each of `groups`' weight before any batch has timed it: its group's _FIRST_BATCH_SECONDS,
    split evenly among that group's shards in `groups`."""
    shards = Counter(_family(g) for g in groups)
    return {g: _FIRST_BATCH_SECONDS.get(_family(g), _UNKNOWN_GROUP_SECONDS) / shards[_family(g)] for g in groups}


def _longest_first(groups: Sequence[str], seconds: Mapping[str, float]) -> list[str]:
    """`groups` by their `seconds`, longest first; groups as long as each other in call order."""
    order = {g: i for i, g in enumerate(groups)}
    return sorted(groups, key=lambda g: (-seconds[g], order[g]))


def _critical(stage_seconds: float, group_seconds: Mapping[str, float | None]) -> str:
    """The longest of the batch's staging ("staging") and its groups."""
    critical, longest = "staging", stage_seconds
    for group, seconds in group_seconds.items():
        if seconds is not None and seconds > longest:
            critical, longest = group, seconds
    return critical


def _worker_connection_params(conn: _Connection) -> dict[str, str]:
    params = dict(conn.get_dsn_parameters())
    password = conn.info.password
    # libpq reports "" for a connection that authenticated without a password.
    if password:
        params["password"] = password
    return params


_coordinator: ParallelCoordinator | None = None


def _exit_after_retentions() -> None:
    """At interpreter exit: waits for the daily retentions still running, and ends the process with
    status 1 if any of them failed. An exception raised here would only be printed, the exit status
    left as the driver returned it."""
    if _coordinator is not None and not _coordinator.wait_for_retentions():
        sys.stdout.flush()
        os._exit(1)


atexit.register(_exit_after_retentions)


def process_blocks(conn: _Connection, first_block: int, last_block: int) -> None:
    """haf_app_driver.py's --process-python entry point: one delivered range, in the driver's
    transaction on `conn`, which this does not commit."""
    global _coordinator
    if _coordinator is None:
        import psycopg2

        _coordinator = ParallelCoordinator(
            parallelism_from_env(), psycopg2.connect, psycopg2.Error, split_staging_seconds_from_env()
        )
    _coordinator.process(conn, first_block, last_block)

"""scripts/haf_stats_parallel.py, the parallel massive-sync range processor (#140), against a
fake database; and the wiring in scripts/process_blocks.sh that hands it to the driver.

What the fake stands in for is only the SQL interface the coordinator drives
(begin_parallel_range, processor_groups, shared_batch_stage_levels, shared_batch_stage_chains,
stage_shared_batch,
shared_batch_ops_source, process_processor_group, finish_parallel_range, process_parallel_retention,
process_blocks). Whether those functions keep the batch all-or-nothing in PostgreSQL is the synced
lane's check
(tests/ci_parallel_sync_equality.sh); this file checks that the coordinator calls them so that
it can: the batch staged in level order, or once split in chains that each wait only for their
own ops part, and committed on a worker connection before any group starts, unless the previous batch staged exactly its range ahead, beside its own groups; the
groups taken, longest first, by at most `parallelism` worker connections as each frees up and each
committed there in a round trip of its own, every worker connection's staging for a batch sent in
one round trip, the batch finished on the driver's
connection only after every group committed, never after a failure, each batch's line naming
the group times finish_parallel_range returned and the longest of them and the staging, each
batch's daily retention committed on a connection of its own after its groups, one batch's after
another and without the batch waiting for it, every one that failed raised, and live ranges left
to the single-session procedure once every retention has finished; and that the process, when the
driver exits, waits for the retentions and exits with status 1 if one failed.
"""

from __future__ import annotations

import importlib.util
import json
import queue
import random
import subprocess
import sys
import threading
import time
from collections.abc import Sequence
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest

from tests.unit.shell_harness import clean_env, require_bash, stub_bin, write_exec

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "haf_stats_parallel.py"
PROCESS_BLOCKS = ROOT / "scripts" / "process_blocks.sh"

GROUPS = ["financial", "users", "content", "custom_json", "network"]
# haf_stats_app.shared_batch_stage_levels(): the slot, the ops stage's parts, then the ops stage's
# index steps and the parts of the stages that read it.
OPS_PARTS = [f"ops_{k}" for k in range(4)]
READER_PARTS = [f"{stage}_{k}" for stage in ("ops_index", "authored_ops", "exact_rc") for k in range(4)]
STAGE_LEVELS = [["slot"], OPS_PARTS, READER_PARTS]
STAGE_STEPS = [step for level in STAGE_LEVELS for step in level]
# haf_stats_app.shared_batch_stage_chains(): ops part k, then index step k and the parts k of the
# stages that read it.
STAGE_CHAINS = [[[f"ops_{k}"], [f"ops_index_{k}", f"authored_ops_{k}", f"exact_rc_{k}"]] for k in range(4)]


def _load() -> ModuleType:
    spec = importlib.util.spec_from_file_location("haf_stats_parallel", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["haf_stats_parallel"] = module
    spec.loader.exec_module(module)
    return module


parallel = _load()


class FakeDbError(Exception):
    pass


class FakeDb:
    """The server side: what each connection ran, and the groups' committed progress."""

    def __init__(
        self,
        massive: bool = True,
        fail_group: str | None = None,
        barrier: threading.Barrier | None = None,
        fail_stage: str | None = None,  # fails once
        group_seconds: dict[str, float | None] | None = None,
        fail_stage_from: int | None = None,
        irreversible: int | None = None,
        barrier_stage_from: int | None = None,
        fail_session_lock: bool = False,
        stage_delay: float = 0.0,
        barrier_stage_steps: tuple[str, ...] = ("slot",),
        fail_retention_from: int | None = None,
        retention_failures: int = 1,
        stage_chains: list[list[list[str]]] | None = None,
        step_delays: dict[str, float] | None = None,
        ops_source: str = "own",
        groups: list[str] | None = None,
        barrier_groups: Sequence[str] | None = None,
        group_time_scale: float = 0.0,
    ) -> None:
        self.massive = massive
        # What processor_groups() returns.
        self.groups = list(GROUPS) if groups is None else groups
        # What shared_batch_ops_source reports for a range staged complete.
        self.ops_source = ops_source
        self.stage_chains = STAGE_CHAINS if stage_chains is None else stage_chains
        # The daily retentions of the first retention_failures batches from this first block fail.
        self.fail_retention_from = fail_retention_from
        self.retention_failures = retention_failures
        # A batch's daily retention waits on its first block's event, when there is one.
        self.retention_gates: dict[int, threading.Event] = {}
        # Each retention's first block as it starts.
        self.retention_started: queue.SimpleQueue[int] = queue.SimpleQueue()
        self.retentions_running = 0
        self.retentions_overlapped = False
        self.retained: list[str] = []
        # Staging steps that wait on their barrier, for ranges from barrier_stage_from on (any
        # range without it).
        self.step_barriers: dict[str, threading.Barrier] = {}
        # How long each ops part takes.
        self.stage_delay = stage_delay
        # How long a staging step takes on top of that, by name.
        self.step_delays = step_delays or {}
        self.fail_session_lock = fail_session_lock
        # What finish_parallel_range returns: each group's seconds from its progress row.
        self.group_seconds = dict.fromkeys(self.groups, 0.0) if group_seconds is None else group_seconds
        self.fail_group = fail_group
        self.fail_stage = fail_stage
        # Only the staging of ranges from this block on fails; their barrier_stage_steps wait on
        # the barrier.
        self.fail_stage_from = fail_stage_from
        self.barrier_stage_from = barrier_stage_from
        self.barrier_stage_steps = barrier_stage_steps
        # A staging step for a range past it stages nothing, as past HAF's irreversible block.
        self.irreversible = irreversible
        self.barrier = barrier
        # The groups that wait on the barrier; every group when None.
        self.barrier_groups = barrier_groups
        # A group takes its seconds in group_seconds times this.
        self.group_time_scale = group_time_scale
        self.lock = threading.Lock()
        self.log: list[tuple[str, str]] = []  # (connection name, event)
        self.committed: list[str] = []
        self.staged: list[tuple[str, int, int]] = []
        self.opened = 0

    def complete(self, first: int, last: int) -> bool:
        with self.lock:
            return {step for step, f, l in self.staged if (f, l) == (first, last)} == set(STAGE_STEPS)

    def staged_source(self, first: int, last: int) -> str | None:
        return self.ops_source if self.complete(first, last) else None

    def record(self, name: str, event: str) -> None:
        with self.lock:
            self.log.append((name, event))


class FakeCursor:
    def __init__(self, conn: FakeConn) -> None:
        self.conn = conn
        self.row: tuple[Any, ...] | None = None

    def execute(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        db = self.conn.db
        if "begin_parallel_range" in sql:
            for statement in (s.strip() for s in sql.split(";")):
                if statement.startswith("SET LOCAL idle_in_transaction_session_timeout = "):
                    self.conn.idle_in_transaction_timeout = statement.rsplit(" ", 1)[1]
            self.conn.db.record(self.conn.name, "begin")
            self.row = (db.massive,)
        elif "processor_groups(), haf_stats_app.shared_batch_stage_levels()" in sql:
            self.row = (list(db.groups), [list(level) for level in STAGE_LEVELS], db.stage_chains)
        elif sql == parallel.SESSION_LOCK_SQL:
            db.record(self.conn.name, "session lock")
            if db.fail_session_lock:
                raise FakeDbError("injected failure taking the session lock")
        elif sql == "ROLLBACK":
            db.record(self.conn.name, f"rollback {self.conn.pending}")
            self.conn.pending = None
        elif "stage_shared_batch" in sql or "process_processor_group" in sql or "process_parallel_retention" in sql:
            self.row = self.conn.run_query(sql, list(params))
        elif "finish_parallel_range" in sql:
            db.record(self.conn.name, f"finish {params[0]}..{params[1]}")
            self.row = (dict(db.group_seconds),)
        elif "CALL haf_stats_app.process_blocks" in sql:
            db.record(self.conn.name, f"process_blocks {params[0]}")
        else:
            raise AssertionError(f"unexpected SQL: {sql}")

    def fetchone(self) -> tuple[Any, ...] | None:
        return self.row


DRIVER_PARAMS = {"user": "haf_stats_owner", "dbname": "haf_block_log", "application_name": "haf_stats_block_processing"}


class FakeInfo:
    def __init__(self, password: str) -> None:
        self.password = password


class FakeConn:
    """A psycopg2 connection as it presents its parameters: get_dsn_parameters() leaves the
    password out, info.password is the one it authenticated with ("" for none), and dsn
    masks it as "password=xxx"."""

    def __init__(self, db: FakeDb, name: str, params: dict[str, str] | None = None) -> None:
        self.db = db
        self.name = name
        params = dict(DRIVER_PARAMS if params is None else params)
        self.info = FakeInfo(params.pop("password", ""))
        self.params = params
        self.dsn = " ".join(f"{k}={v}" for k, v in params.items()) + (" password=xxx" if self.info.password else "")
        self.pending: str | None = None
        self.autocommit = False
        self.closed = False
        self.notices: list[str] = []
        # The transaction's idle_in_transaction_session_timeout, once set LOCAL; None for the server's.
        self.idle_in_transaction_timeout: str | None = None

    def get_dsn_parameters(self) -> dict[str, str]:
        return dict(self.params)

    def cursor(self) -> FakeCursor:
        return FakeCursor(self)

    def run_query(self, sql: str, params: list[Any]) -> tuple[Any, ...] | None:
        """One query string of statements, as the server runs it on a connection in autocommit
        mode: in order, until one fails, which leaves its BEGIN block aborted. Returns the last
        statement's row."""
        assert self.autocommit, "a worker query on a connection that is not in autocommit mode"
        self.db.record(self.name, "round trip")
        row = None
        for statement in (s.strip() for s in sql.split(";")):
            if statement == "BEGIN":
                assert self.pending is None, "BEGIN inside a transaction"
                self.pending = ""
                row = None
            elif statement == "COMMIT":
                self.commit()
                row = None
            elif "process_parallel_retention" in statement:
                assert self.pending == "", "the daily retention outside its BEGIN block"
                first, last = params[:2]
                del params[:2]
                self.retain(first, last)
            elif "shared_batch_ops_source" in statement:
                assert self.pending is None, "the staging check inside a transaction"
                first, last = params[:2]
                del params[:2]
                row = (self.db.staged_source(first, last),)
            else:
                assert self.pending == "", "a statement outside its BEGIN block"
                name, first, last = params[:3]
                del params[:3]
                self.execute_one(statement, name, first, last)
        assert not params, "parameters left over"
        if self.pending is not None:
            self.db.record(self.name, "idle in transaction")
        return row

    def retain(self, first: int, last: int) -> None:
        db = self.db
        self.pending = f"retention {first}..{last}"
        db.record(self.name, f"retention {first}..{last}")
        with db.lock:
            db.retentions_running += 1
            db.retentions_overlapped |= db.retentions_running > 1
        try:
            db.retention_started.put(first)
            if first in db.retention_gates:
                assert db.retention_gates[first].wait(timeout=10), "the retention's gate was never opened"
            if db.fail_retention_from is not None and first >= db.fail_retention_from:
                db.retention_failures -= 1
                if db.retention_failures == 0:
                    db.fail_retention_from = None
                raise FakeDbError(f"injected failure in the daily retention of {first}..{last}")
        finally:
            with db.lock:
                db.retentions_running -= 1

    def execute_one(self, statement: str, name: str, first: int, last: int) -> None:
        db = self.db
        if "stage_shared_batch" in statement:
            self.pending = f"stage {name} {first}..{last}"
            db.record(self.name, f"stage {name} {first}..{last}")
            if (db.barrier is not None and db.barrier_stage_from is not None and name in db.barrier_stage_steps
                    and first >= db.barrier_stage_from):
                db.barrier.wait()
            if name in db.step_barriers and (db.barrier_stage_from is None or first >= db.barrier_stage_from):
                db.step_barriers[name].wait()
            if name in OPS_PARTS and db.stage_delay:
                time.sleep(db.stage_delay)
            if name in db.step_delays:
                time.sleep(db.step_delays[name])
            if name == db.fail_stage and (db.fail_stage_from is None or first >= db.fail_stage_from):
                db.fail_stage = None
                raise FakeDbError(f"injected failure in staging step {name}")
            if db.irreversible is not None and last > db.irreversible:
                self.pending = "stage nothing"
        elif "process_processor_group" in statement:
            self.pending = name
            db.record(self.name, f"group {name} {first}..{last}")
            if db.barrier is not None and (db.barrier_groups is None or name in db.barrier_groups):
                db.barrier.wait()
            if db.group_time_scale:
                time.sleep((db.group_seconds[name] or 0.0) * db.group_time_scale)
            if name == db.fail_group:
                raise FakeDbError(f"injected failure in {name}")
            self.notices.append(f"INFO:  haf_stats_processor_timing {{\"step\":\"{name}\"}}\n")
        else:
            raise AssertionError(f"unexpected statement: {statement}")

    def commit(self) -> None:
        assert self.pending, "COMMIT without a group or staging statement"
        with self.db.lock:
            if self.pending.startswith("stage "):
                if self.pending != "stage nothing":
                    step, blocks = self.pending.removeprefix("stage ").split(" ")
                    first, last = blocks.split("..")
                    self.db.staged.append((step, int(first), int(last)))
            elif self.pending.startswith("retention "):
                self.db.retained.append(self.pending.removeprefix("retention "))
            else:
                self.db.committed.append(self.pending)
        self.db.record(self.name, f"commit {self.pending}")
        self.pending = None

    def close(self) -> None:
        self.closed = True


def coordinator(
    db: FakeDb,
    parallelism: int = 4,
    opened_with: list[dict[str, str]] | None = None,
    split_staging_seconds: float | None = None,
) -> Any:
    def connect(**params: str) -> FakeConn:
        with db.lock:
            db.opened += 1
            n = db.opened
            if opened_with is not None:
                opened_with.append(params)
        assert params.get("application_name") == "haf_stats_block_processing", params
        return FakeConn(db, f"worker{n}", params)

    if split_staging_seconds is None:
        return parallel.ParallelCoordinator(parallelism, connect, FakeDbError)
    return parallel.ParallelCoordinator(parallelism, connect, FakeDbError, split_staging_seconds)


def driver_conn(db: FakeDb) -> FakeConn:
    return FakeConn(db, "driver")


def test_a_massive_range_runs_every_group_on_workers_and_finishes_after_all_committed() -> None:
    db = FakeDb()
    driver = driver_conn(db)
    coordinator(db).process(driver, 101, 10100)

    group_events = [(n, e) for n, e in db.log if e.startswith("group ")]
    assert sorted(e for _, e in group_events) == sorted(f"group {g} 101..10100" for g in GROUPS)
    assert all(n != "driver" for n, _ in group_events), "a group ran on the driver's connection"
    assert sorted(db.committed) == sorted(GROUPS)

    finish = db.log.index(("driver", "finish 101..10100"))
    last_commit = max(i for i, (_, e) in enumerate(db.log) if e.startswith("commit ") and e.split(" ")[1] in GROUPS)
    assert finish > last_commit, "the batch was finished before every group had committed"
    assert ("driver", "begin") in db.log[:1]
    assert not any(e.startswith("process_blocks") for _, e in db.log)


def test_the_driver_transaction_outlasts_an_idle_in_transaction_timeout_and_no_worker_waits_in_one() -> None:
    db = FakeDb()
    driver = driver_conn(db)
    c = coordinator(db, split_staging_seconds=0)
    for first in (101, 10101, 20101):
        c.process(driver, first, first + 9999)
        assert driver.idle_in_transaction_timeout == "0", "the driver's transaction keeps the server's timeout"
    assert c.wait_for_retentions()
    assert sum(e == "round trip" for _, e in db.log) > 3
    assert [n for n, e in db.log if e == "idle in transaction"] == [], "a worker round trip left a transaction open"


def _first(db: FakeDb, prefix: str) -> int:
    return min(i for i, (_, e) in enumerate(db.log) if e.startswith(prefix))


def _stage_events(db: FakeDb, blocks: str) -> list[str]:
    """Every staging step run for the range, on any connection. Counted over the whole log: the
    staging ahead runs on its own threads, so its steps can still be logged after the call that
    started it returned."""
    return sorted(e for _, e in db.log if e.startswith("stage ") and e.endswith(f" {blocks}"))


def test_the_first_batch_is_staged_once_in_level_order_before_any_group() -> None:
    db = FakeDb()
    coordinator(db).process(driver_conn(db), 101, 10100)

    assert [step for step, *blocks in db.staged if blocks == [101, 10100]] == STAGE_STEPS
    assert all(n != "driver" for n, e in db.log if e.startswith("stage ")), "staging ran on the driver's connection"
    last_staged = max(i for i, (_, e) in enumerate(db.log) if e.startswith("commit stage ") and e.endswith(" 101..10100"))
    assert last_staged < _first(db, "group "), "a group started before the staging committed"


def test_the_next_range_is_staged_ahead_beside_the_groups() -> None:
    # The five groups and the slot step of the next range's staging wait until all six are running
    # together; had the staging waited for the groups, or the groups for it, the barrier would break.
    db = FakeDb(barrier=threading.Barrier(len(GROUPS) + 1, timeout=10), barrier_stage_from=10001)
    c = coordinator(db, parallelism=len(GROUPS))
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert sorted(db.committed) == sorted(GROUPS * 2)
    assert [step for step, *blocks in db.staged if blocks == [10001, 20000]] == STAGE_STEPS
    assert db.opened <= len(GROUPS) + 2


def test_a_batch_staged_ahead_starts_its_groups_at_once() -> None:
    # The second batch's range was staged by the first batch's staging ahead: it waits on three
    # round trips, begin, its groups and finish, and its staging steps are not run again.
    db = FakeDb()
    c = coordinator(db, parallelism=4)
    c.process(driver_conn(db), 1, 10000)
    begin = len(db.log)
    c.process(driver_conn(db), 10001, 20000)
    c.process(driver_conn(db), 20001, 30000)

    assert [e for _, e in db.log].count("stage slot 10001..20000") == 1
    assert _first(db, "stage slot 10001..20000") < _first(db, "group financial 10001..20000")
    second = db.log[begin:db.log.index(("driver", "finish 10001..20000"))]
    assert [e for n, e in second if n == "driver"] == ["begin"]
    assert _stage_events(db, "10001..20000") == sorted(f"stage {s} 10001..20000" for s in STAGE_STEPS)
    assert sorted(e for _, e in second if e.startswith("group ")) == sorted(f"group {g} 10001..20000" for g in GROUPS)


@pytest.mark.parametrize("second,irreversible", [
    pytest.param((10001, 15000), None, id="a shorter range than staged ahead"),
    pytest.param((10001, 20000), 15000, id="a staging ahead that staged nothing"),
])
def test_a_range_not_staged_ahead_is_staged_before_its_groups(second: tuple[int, int], irreversible: int | None) -> None:
    db = FakeDb(irreversible=irreversible)
    c = coordinator(db, parallelism=4)
    c.process(driver_conn(db), 1, 10000)
    begin = len(db.log)
    c.process(driver_conn(db), *second)

    blocks = f"{second[0]}..{second[1]}"
    # The staging ahead may still be running when the first batch returns, so its steps are
    # counted over the whole log: the range staged ahead is staged twice, once ahead (staging
    # nothing) and once by the batch itself, and every step of both before the batch's groups.
    staged = [i for i, (_, e) in enumerate(db.log) if e.startswith("stage ") and e.endswith(f" {blocks}")]
    first_group = min(i for i, (_, e) in enumerate(db.log) if i >= begin and e.startswith("group "))
    stagings = 2 if second == (10001, 20000) else 1
    assert len(staged) == stagings * len(STAGE_STEPS) and max(staged) < first_group
    assert ("driver", f"finish {blocks}") in db.log[begin:]


def test_the_range_staged_ahead_is_as_long_as_the_longest_batch() -> None:
    db = FakeDb()
    c = coordinator(db, parallelism=4)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 15000)
    c.process(driver_conn(db), 15001, 25000)

    assert ("slot", 15001, 25000) in db.staged
    assert [e for _, e in db.log].count("stage slot 15001..25000") == 1


def test_a_failed_staging_ahead_is_logged_and_the_batch_stages_itself(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(fail_stage="authored_ops_1", fail_stage_from=10001)
    c = coordinator(db, parallelism=4)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert ("authored_ops_1", 10001, 20000) in db.staged
    assert sorted(db.committed) == sorted(GROUPS * 2)
    assert ("driver", "finish 10001..20000") in db.log
    out = capsys.readouterr().out
    assert (f"haf_stats_parallel: batch staging ahead {', '.join(STAGE_STEPS)}, blocks 10001..20000, failed: "
            "injected failure in staging step authored_ops_1") in out


def _staging_round_trips(db: FakeDb, blocks: str) -> list[list[tuple[str, str]]]:
    """The staging steps of the range on each worker connection, split where a connection's
    round trip starts: [[(connection, step), ...], ...] in the order the round trips started."""
    trips: list[list[tuple[str, str]]] = []
    open_trip: dict[str, list[tuple[str, str]]] = {}
    for name, event in db.log:
        if event == "round trip":
            open_trip[name] = []
            trips.append(open_trip[name])
        elif event.startswith("stage ") and event.endswith(f" {blocks}"):
            open_trip[name].append((name, event.split(" ")[1]))
    return [trip for trip in trips if trip]


def test_a_quick_staging_sends_every_step_in_one_round_trip() -> None:
    db = FakeDb()
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    for blocks in ("1..10000", "10001..20000"):
        [trip] = _staging_round_trips(db, blocks)
        assert [step for _, step in trip] == STAGE_STEPS


def test_a_staging_that_took_long_splits_the_next_into_chains_of_a_round_trip_per_level() -> None:
    # The first batch's staging is in one round trip; it took longer than the threshold, so the
    # staging ahead sends the slot step, then a chain per ops part: ops part k on a connection of
    # its own, then the parts k of authored_ops and exact_rc at once on two more. Each pair waits
    # on its barrier until both have started; chain 3's pair waits with ops part 0, so had the
    # chains waited for every ops part, as a barrier between the levels would, that barrier would
    # break.
    # The barriers are set before the first batch, whose staging ahead of the second's range runs
    # beside its groups and may still be running when it returns.
    db = FakeDb(stage_delay=0.05, barrier_stage_from=10001)
    for k in range(3):
        db.step_barriers |= dict.fromkeys([f"authored_ops_{k}", f"exact_rc_{k}"], threading.Barrier(2, timeout=10))
    db.step_barriers |= dict.fromkeys(["ops_0", "authored_ops_3", "exact_rc_3"], threading.Barrier(3, timeout=10))
    c = coordinator(db, split_staging_seconds=0.02)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert [[step for _, step in trip] for trip in _staging_round_trips(db, "1..10000")] == [STAGE_STEPS]
    slot, *trips = _staging_round_trips(db, "10001..20000")
    assert [step for _, step in slot] == ["slot"]
    assert all(len(trip) == 1 for trip in trips), "a split level sent two steps on one connection"
    assert sorted(step for [(_, step)] in trips) == sorted(OPS_PARTS + READER_PARTS)
    slot_commit = db.log.index((slot[0][0], "commit stage slot 10001..20000"))
    assert all(slot_commit < _first(db, f"stage {part} 10001..20000") for part in OPS_PARTS)
    ops_conns = {conn for [(conn, step)] in trips if step in OPS_PARTS}
    assert len(ops_conns) == len(OPS_PARTS), "the ops parts shared a connection"
    for k in range(4):
        part_commit = _first(db, f"commit stage ops_{k} 10001..20000")
        readers = [(conn, step) for [(conn, step)] in trips if step in (f"authored_ops_{k}", f"exact_rc_{k}")]
        assert len(readers) == 2 and all(part_commit < _first(db, f"stage {step} 10001..20000") for _, step in readers)
        assert len({conn for conn, _ in readers}) == 2, f"the parts of chain {k}'s level shared a connection"
    assert _first(db, "stage authored_ops_3 10001..20000") < _first(db, "commit stage ops_0 10001..20000")
    # Staged ahead completely: the second batch did not stage its range again.
    assert [e for _, e in db.log].count("stage slot 10001..20000") == 1
    assert sorted(db.committed) == sorted(GROUPS * 2)
    assert db.opened <= 4 + len(READER_PARTS) + 1


def test_the_pool_runs_every_group_beside_the_widest_level_staged_ahead() -> None:
    # The five groups and the eight parts of the next range's last level wait until all thirteen
    # are running together: the pool must hold a thread for each group, one for the staging ahead,
    # which waits on its shares, and one for each step of the widest level.
    db = FakeDb(barrier=threading.Barrier(len(GROUPS) + len(READER_PARTS), timeout=10), barrier_stage_from=10001,
                barrier_stage_steps=tuple(READER_PARTS))
    c = coordinator(db, parallelism=len(GROUPS), split_staging_seconds=0)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert sorted(db.committed) == sorted(GROUPS * 2)
    assert sorted(step for step, *blocks in db.staged if blocks == [10001, 20000]) == sorted(STAGE_STEPS)
    assert db.opened <= len(GROUPS) + len(READER_PARTS) + 1


def test_a_split_staging_ahead_starts_the_next_batch_at_once() -> None:
    db = FakeDb()
    c = coordinator(db, split_staging_seconds=0)
    c.process(driver_conn(db), 1, 10000)
    begin = len(db.log)
    c.process(driver_conn(db), 10001, 20000)

    second = db.log[begin:db.log.index(("driver", "finish 10001..20000"))]
    assert [e for n, e in second if n == "driver"] == ["begin"]
    assert _stage_events(db, "10001..20000") == sorted(f"stage {s} 10001..20000" for s in STAGE_STEPS)
    assert sorted(step for step, *blocks in db.staged if blocks == [10001, 20000]) == sorted(STAGE_STEPS)


def test_a_failed_step_of_a_split_level_keeps_the_others_and_the_retry_stages_the_rest() -> None:
    db = FakeDb(fail_stage="exact_rc_2")
    c = coordinator(db, split_staging_seconds=0)
    with pytest.raises(FakeDbError, match="injected failure in staging step exact_rc_2"):
        c.process(driver_conn(db), 101, 10100)

    assert sorted(step for step, *_ in db.staged) == sorted(s for s in STAGE_STEPS if s != "exact_rc_2")
    assert any(e == "rollback stage exact_rc_2 101..10100" for _, e in db.log)
    assert not any(e.startswith(("group ", "finish")) for _, e in db.log)

    c.process(driver_conn(db), 101, 10100)
    assert {step for step, *_ in db.staged} == set(STAGE_STEPS)
    assert sorted(db.committed) == sorted(GROUPS)
    assert ("driver", "finish 101..10100") in db.log


def test_a_failed_ops_part_stops_its_chain_and_the_other_chains_complete() -> None:
    db = FakeDb(fail_stage="ops_2")
    c = coordinator(db, split_staging_seconds=0)
    with pytest.raises(FakeDbError, match="injected failure in staging step ops_2"):
        c.process(driver_conn(db), 101, 10100)

    chain = {"ops_2", "ops_index_2", "authored_ops_2", "exact_rc_2"}
    assert sorted(step for step, *_ in db.staged) == sorted(s for s in STAGE_STEPS if s not in chain)
    assert not any(e.startswith(("stage ops_index_2 ", "stage authored_ops_2 ", "stage exact_rc_2 ")) for _, e in db.log)
    assert not any(e.startswith(("group ", "finish")) for _, e in db.log)

    c.process(driver_conn(db), 101, 10100)
    assert {step for step, *_ in db.staged} == set(STAGE_STEPS)
    assert sorted(db.committed) == sorted(GROUPS)


def test_chains_that_are_not_the_later_levels_steps_are_refused() -> None:
    db = FakeDb(stage_chains=STAGE_CHAINS[:-1])
    with pytest.raises(RuntimeError, match="staging chains"):
        coordinator(db).process(driver_conn(db), 101, 10100)


def test_a_failed_split_staging_ahead_is_logged_and_the_batch_stages_itself(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(fail_stage="authored_ops_1", fail_stage_from=10001)
    c = coordinator(db, split_staging_seconds=0)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert ("authored_ops_1", 10001, 20000) in db.staged
    assert ("driver", "finish 10001..20000") in db.log
    out = capsys.readouterr().out
    assert ("haf_stats_parallel: batch staging ahead authored_ops_1, blocks 10001..20000, failed: "
            "injected failure in staging step authored_ops_1") in out


def test_a_failed_group_leaves_the_groups_after_it_to_run_on_its_connection() -> None:
    # custom_json, the longest by the fixed weights, holds one connection while the other takes
    # the rest in order: users, content, financial, network. financial failing leaves network to
    # run after it, on the same connection once it rolled back.
    db = FakeDb(fail_group="financial", group_seconds={**dict.fromkeys(GROUPS, 0.0), "custom_json": 0.3},
                group_time_scale=1.0)
    with pytest.raises(FakeDbError, match="injected failure in financial"):
        coordinator(db, parallelism=2).process(driver_conn(db), 101, 10100)
    assert sorted(db.committed) == sorted(g for g in GROUPS if g != "financial")
    shares = _groups_by_connection(db, 101, 10100)
    assert shares == [["custom_json"], ["users", "content", "financial", "network"]]
    rest = next(n for n, e in db.log if e == "group users 101..10100")
    events = [e for n, e in db.log if n == rest]
    assert events.index("rollback financial") < events.index("group network 101..10100")


def _groups_by_connection(db: FakeDb, first: int, last: int) -> list[list[str]]:
    by_conn: dict[str, list[str]] = {}
    for name, event in db.log:
        parts = event.split(" ")
        if parts[0] == "group" and parts[2] == f"{first}..{last}":
            by_conn.setdefault(name, []).append(parts[1])
    return sorted(by_conn.values())


def _dealt(out: str, first: int) -> list[list[str]]:
    """The groups each connection ran in the batch from `first`, as its phases line logs them."""
    return sorted(next(r["connections"] for r in _batch_lines(out) if r["first_block"] == first))


def test_groups_are_taken_longest_first_by_the_last_batchs_seconds(capsys: pytest.CaptureFixture[str]) -> None:
    # custom_json, the longest by the fixed weights and by the first batch's seconds, runs longer
    # than every other group together, so the other connection takes those in the queue's order.
    # The first batch has no seconds to go by: the fixed weights. By the first batch's seconds
    # financial comes first.
    db = FakeDb(group_seconds={"financial": 2.0, "users": 1.25, "content": 0.75, "custom_json": 9.5, "network": 0.25},
                group_time_scale=0.03)
    c = coordinator(db, parallelism=2)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    out = capsys.readouterr().out
    assert _dealt(out, 1) == [["custom_json"], ["users", "content", "financial", "network"]]
    assert _dealt(out, 10001) == [["custom_json"], ["financial", "users", "content", "network"]]


def test_a_group_without_seconds_in_the_last_batch_keeps_those_it_had_before(
    capsys: pytest.CaptureFixture[str],
) -> None:
    db = FakeDb(group_seconds={"financial": 1.0, "users": 0.125, "content": 2.0, "custom_json": 6.0, "network": 1.0},
                group_time_scale=0.05)
    c = coordinator(db, parallelism=2)
    c.process(driver_conn(db), 1, 10000)
    db.group_seconds = {**db.group_seconds, "users": None}
    c.process(driver_conn(db), 10001, 20000)
    c.process(driver_conn(db), 20001, 30000)

    # By its first batch weight (5 s) users would come first after custom_json.
    assert _dealt(capsys.readouterr().out, 20001) == [["content", "financial", "network", "users"], ["custom_json"]]


# haf_stats_app.processor_groups() with four sharded groups, in call order.
SHARDED_GROUPS = ["financial", "users_ops", *(f"{f}_{i}" for f in ("users", "votes", "content", "custom_json")
                                              for i in range(4)), "network"]


def test_the_first_batch_is_taken_by_weight_not_call_order(capsys: pytest.CaptureFixture[str]) -> None:
    # A group's weight split among its shards: financial 1.7 s, custom_json 1.6 s a shard, network
    # 1.6 s, users 1.25 s, content 1.175 s and votes 0.9 s a shard, users_ops 0.3 s. financial
    # holds one connection while the other takes the rest in the queue's order.
    db = FakeDb(groups=list(SHARDED_GROUPS), group_seconds={**dict.fromkeys(SHARDED_GROUPS, 0.0), "financial": 0.3},
                group_time_scale=1.0)
    coordinator(db, parallelism=2).process(driver_conn(db), 1, 10000)

    assert _dealt(capsys.readouterr().out, 1) == [[
        *(f"custom_json_{i}" for i in range(4)), "network", *(f"users_{i}" for i in range(4)),
        *(f"content_{i}" for i in range(4)), *(f"votes_{i}" for i in range(4)), "users_ops"], ["financial"]]


def test_a_connection_held_by_a_long_group_takes_no_more_while_the_others_take_the_rest(
    capsys: pytest.CaptureFixture[str],
) -> None:
    # By the fixed weights financial and network are the last two; financial runs far longer than
    # its weight, so network goes to the other connection, not after financial, where a deal fixed
    # by the weights would have put it.
    seconds: dict[str, float | None] = {**dict.fromkeys(GROUPS, 0.0), "financial": 0.4}
    db = FakeDb(group_seconds=seconds, group_time_scale=1.0)
    coordinator(db, parallelism=2).process(driver_conn(db), 1, 10000)

    shares = _dealt(capsys.readouterr().out, 1)
    held = next(share for share in shares if "financial" in share)
    assert held[-1] == "financial" and "network" not in held, shares
    assert sorted(g for share in shares for g in share) == sorted(GROUPS)


def test_a_groups_shards_run_at_once_on_connections_of_their_own() -> None:
    # The shards wait until all four are running together: one connection taking two of them one
    # after another would break the barrier.
    groups = ["financial", *(f"users_{i}" for i in range(4)), "network"]
    db = FakeDb(groups=groups, barrier=threading.Barrier(4, timeout=10), barrier_groups=groups[1:5])
    coordinator(db, parallelism=4).process(driver_conn(db), 1, 10000)

    assert sorted(db.committed) == sorted(groups)
    assert all(sum(g.startswith("users_") for g in share) == 1 for share in _groups_by_connection(db, 1, 10000))


# Each group's mean seconds per batch on steem-20 at 64-76M (P=7, #199): 15.5 s a batch together,
# financial the longest at 1.95 s.
PAST_64M_SECONDS: dict[str, float] = {
    "financial": 1.95, "users_ops": 0.25, **{f"users_{i}": 0.9 for i in range(4)},
    **{f"votes_{i}": 0.5 for i in range(4)}, **{f"content_{i}": 0.6 for i in range(4)},
    **{f"custom_json_{i}": 0.8 for i in range(4)}, "network": 1.5, "community_registry": 0.6}


def _noisy_batches(count: int, seed: int) -> list[dict[str, float | None]]:
    """`count` batches' group seconds about PAST_64M_SECONDS, each a log-normal draw (sigma 0.3)
    about its group's mean: a group's time changes by a median 28% from one batch to the next."""
    rng = random.Random(seed)
    return [{g: mean * rng.lognormvariate(0.0, 0.3) for g, mean in PAST_64M_SECONDS.items()} for _ in range(count)]


def _busiest(shares: Sequence[Sequence[str]], seconds: dict[str, float | None]) -> float:
    return max(sum(seconds[g] or 0.0 for g in share) for share in shares)


def _deal_by(estimates: dict[str, float | None], workers: int) -> list[list[str]]:
    """The groups dealt to `workers` connections before the batch: longest estimate first, each
    to the connection whose estimates add up to the least so far."""
    shares: list[list[str]] = [[] for _ in range(workers)]
    loads = [0.0] * workers
    for group in sorted(estimates, key=lambda g: -(estimates[g] or 0.0)):
        i = min(range(workers), key=loads.__getitem__)
        shares[i].append(group)
        loads[i] += estimates[group] or 0.0
    return shares


def test_groups_taken_as_connections_free_up_load_the_busiest_connection_near_the_best_deal(
    capsys: pytest.CaptureFixture[str],
) -> None:
    # Each group runs its batch's seconds (scaled down) on its connection. Over the batches after
    # the first, the busiest connection's mean load must be within 10% of the best deal of each
    # batch's own seconds, and below a deal fixed by the last batch's.
    batches = _noisy_batches(41, seed=199)
    db = FakeDb(groups=list(PAST_64M_SECONDS), group_time_scale=0.02)
    c = coordinator(db, parallelism=7)
    for i, seconds in enumerate(batches):
        db.group_seconds = seconds
        c.process(driver_conn(db), i * 10000 + 1, (i + 1) * 10000)

    records = _batch_lines(capsys.readouterr().out)
    assert len(records) == len(batches)
    taken = [_busiest(r["connections"], batches[i]) for i, r in enumerate(records) if i > 0]
    oracle = [_busiest(_deal_by(batches[i], 7), batches[i]) for i in range(1, len(batches))]
    static = [_busiest(_deal_by(batches[i - 1], 7), batches[i]) for i in range(1, len(batches))]
    mean_taken, mean_oracle, mean_static = (sum(v) / len(v) for v in (taken, oracle, static))
    assert all(len(r["connections"]) <= 7 for r in records)
    assert mean_taken <= 1.1 * mean_oracle, (mean_taken, mean_oracle, mean_static)
    assert mean_taken < mean_static, (mean_taken, mean_oracle, mean_static)


def test_a_failed_staging_step_runs_no_group_and_does_not_finish_the_batch() -> None:
    db = FakeDb(fail_stage="slot")
    with pytest.raises(FakeDbError, match="injected failure in staging step slot"):
        coordinator(db).process(driver_conn(db), 101, 10100)

    assert not any(e.startswith(("group ", "finish", "stage ops_", "stage authored_ops", "stage exact_rc"))
                   for _, e in db.log)
    assert ("worker1", "rollback stage slot 101..10100") in db.log
    assert db.committed == [] and db.staged == []


def test_the_groups_run_at_once() -> None:
    # Every group waits until all five are inside process_processor_group together; run one at
    # a time they would never all arrive and the barrier breaks.
    db = FakeDb(barrier=threading.Barrier(len(GROUPS), timeout=10))
    coordinator(db, parallelism=len(GROUPS)).process(driver_conn(db), 1, 10000)
    assert sorted(db.committed) == sorted(GROUPS)
    assert len(GROUPS) <= db.opened <= len(GROUPS) + 2


def test_no_more_connections_than_the_parallelism_one_for_staging_ahead_and_one_for_retention() -> None:
    db = FakeDb()
    c = coordinator(db, parallelism=2)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)
    c.process(driver_conn(db), 20001, 30000)
    assert db.opened <= 2 + 1 + 1
    assert sorted(db.committed) == sorted(GROUPS * 3)


def test_a_failed_group_stops_the_batch_before_it_is_finished() -> None:
    db = FakeDb(fail_group="content")
    with pytest.raises(FakeDbError, match="injected failure in content"):
        coordinator(db).process(driver_conn(db), 101, 10100)

    assert not any(e.startswith("finish") for _, e in db.log), "a batch with a failed group was finished"
    assert sorted(db.committed) == sorted(g for g in GROUPS if g != "content")
    assert any(e == "rollback content" for _, e in db.log)


def test_the_retry_after_a_failure_runs_the_batch_again() -> None:
    db = FakeDb(fail_group="network")
    c = coordinator(db)
    with pytest.raises(FakeDbError):
        c.process(driver_conn(db), 101, 10100)
    db.fail_group = None
    c.process(driver_conn(db), 101, 10100)
    assert ("driver", "finish 101..10100") in db.log


def _gate(db: FakeDb, first_block: int) -> threading.Event:
    db.retention_gates[first_block] = threading.Event()
    return db.retention_gates[first_block]


def _retention_connections(db: FakeDb) -> set[str]:
    return {n for n, e in db.log if e.startswith("retention ")}


def test_the_daily_retention_runs_after_the_groups_on_a_connection_of_its_own_and_the_batch_does_not_wait() -> None:
    # The retention is held until after the batch has finished: had the batch waited for it,
    # process() would not return.
    db = FakeDb()
    gate = _gate(db, 101)
    c = coordinator(db)
    c.process(driver_conn(db), 101, 10100)
    assert db.retention_started.get(timeout=10) == 101
    assert ("driver", "finish 101..10100") in db.log
    assert db.retained == []
    gate.set()
    c.process(driver_conn(db), 10101, 20100)
    c.process(driver_conn(db), 20101, 30100)
    db.massive = False
    c.process(driver_conn(db), 30101, 30101)

    assert db.retained == ["101..10100", "10101..20100", "20101..30100"]
    [connection] = _retention_connections(db)
    assert connection != "driver"
    assert not any(e.startswith(("group ", "stage ")) for n, e in db.log if n == connection), \
        "the retention's connection ran a group or a staging step"
    started = db.log.index((connection, "retention 101..10100"))
    group_commits = [e for _, e in db.log[:started] if e.startswith("commit ") and e.split(" ")[1] in GROUPS]
    assert len(group_commits) == len(GROUPS), "the retention started before every group of its batch committed"
    assert sorted(db.committed) == sorted(GROUPS * 3)


def test_the_batches_retentions_run_one_after_another_in_batch_order() -> None:
    # The first batch's retention is held while two more batches finish: theirs wait behind it.
    db = FakeDb()
    gate = _gate(db, 1)
    c = coordinator(db)
    for first in (1, 10001, 20001):
        c.process(driver_conn(db), first, first + 9999)
    assert db.retention_started.get(timeout=10) == 1
    assert db.retained == []
    gate.set()
    db.massive = False
    c.process(driver_conn(db), 30001, 30001)

    assert [db.retention_started.get(timeout=10) for _ in range(2)] == [10001, 20001]
    assert db.retained == ["1..10000", "10001..20000", "20001..30000"]
    assert not db.retentions_overlapped


def test_a_live_range_waits_for_the_retentions_still_running() -> None:
    db = FakeDb()
    gate = _gate(db, 1)
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    db.massive = False
    threading.Timer(0.2, gate.set).start()
    c.process(driver_conn(db), 10001, 10001)

    [connection] = _retention_connections(db)
    assert db.log.index((connection, "commit retention 1..10000")) < db.log.index(("driver", "process_blocks (10001,10001)"))


def test_a_failed_retention_is_raised_by_the_next_call_after_it_finished() -> None:
    # The first batch's retention fails once the second batch has finished, which therefore does
    # not raise it. The second batch's retention is held until the first's has failed: then the
    # third batch raises the failure before it runs anything, and its range is delivered again.
    db = FakeDb(fail_retention_from=1)
    first_gate, second_gate = _gate(db, 1), _gate(db, 10001)
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)
    first_gate.set()
    assert [db.retention_started.get(timeout=10) for _ in range(2)] == [1, 10001]
    begin = len(db.log)
    with pytest.raises(FakeDbError, match="injected failure in the daily retention of 1..10000"):
        c.process(driver_conn(db), 20001, 30000)
    assert not any(e.startswith(("group ", "finish")) for _, e in db.log[begin:])
    assert any(e == "rollback retention 1..10000" for _, e in db.log)

    second_gate.set()
    c.process(driver_conn(db), 20001, 30000)
    db.massive = False
    c.process(driver_conn(db), 30001, 30001)
    assert db.retained == ["10001..20000", "20001..30000"]
    assert ("driver", "finish 20001..30000") in db.log
    assert len(_retention_connections(db)) == 1, "the retention's connection rolled back but was replaced"


def test_a_failed_retention_is_raised_by_the_live_range_that_waited_for_it(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(fail_retention_from=1)
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    db.massive = False
    with pytest.raises(FakeDbError, match="injected failure in the daily retention of 1..10000"):
        c.process(driver_conn(db), 10001, 10001)
    assert not any(e.startswith("process_blocks") for _, e in db.log)
    assert "haf_stats_parallel: daily retention of blocks 1..10000, failed: injected failure" in capsys.readouterr().out

    c.process(driver_conn(db), 10001, 10001)
    assert ("driver", "process_blocks (10001,10001)") in db.log


def test_every_retention_that_failed_is_raised_together() -> None:
    # Both batches' retentions fail, the first held until the second batch has finished: the live
    # range that waits for them raises both, in batch order.
    db = FakeDb(fail_retention_from=1, retention_failures=2)
    gate = _gate(db, 1)
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)
    gate.set()
    db.massive = False
    with pytest.raises(parallel.RetentionsFailed) as raised:
        c.process(driver_conn(db), 20001, 20001)
    assert [str(e) for e in raised.value.exceptions] == [
        "injected failure in the daily retention of 1..10000",
        "injected failure in the daily retention of 10001..20000",
    ]
    assert all(isinstance(e, FakeDbError) for e in raised.value.exceptions)
    assert not any(e.startswith("process_blocks") for _, e in db.log)


def test_waiting_for_the_retentions_logs_each_that_failed(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(fail_retention_from=10001, retention_failures=2)
    gate = _gate(db, 1)
    c = coordinator(db)
    for first in (1, 10001, 20001):
        c.process(driver_conn(db), first, first + 9999)
    threading.Timer(0.2, gate.set).start()
    capsys.readouterr()

    assert c.wait_for_retentions() is False
    assert db.retained == ["1..10000"]
    out = capsys.readouterr().out
    assert "haf_stats_parallel: a daily retention failed: injected failure in the daily retention of 10001..20000" in out
    assert "haf_stats_parallel: a daily retention failed: injected failure in the daily retention of 20001..30000" in out
    # Each is raised once: waiting again finds nothing left.
    assert c.wait_for_retentions() is True


_EXITING_DRIVER = """
import atexit
import sys
import threading
from tests.unit import test_parallel_sync as t

db = t.FakeDb(fail_retention_from=int(sys.argv[1]), retention_failures=2)
gate = t._gate(db, 1)
t.parallel._coordinator = c = t.coordinator(db)
for first in (1, 10001, 20001):
    c.process(t.driver_conn(db), first, first + 9999)
# The first batch's retention is still held when the driver returns, as at --stop-at-block.
threading.Timer(0.5, gate.set).start()
atexit.register(lambda: print("retained", " ".join(db.retained), flush=True))
"""


@pytest.mark.parametrize("fail_from,status,retained", [
    pytest.param(10001, 1, "1..10000", id="two retentions failed"),
    pytest.param(10 ** 9, 0, "1..10000 10001..20000 20001..30000", id="every retention committed"),
])
def test_the_process_waits_for_the_retentions_at_exit_and_fails_if_any_did(fail_from: int, status: int, retained: str) -> None:
    result = subprocess.run([sys.executable, "-c", _EXITING_DRIVER, str(fail_from)], cwd=ROOT,
                            env={**clean_env(), "PYTHONPATH": str(ROOT)}, capture_output=True, text=True, timeout=30)
    assert result.returncode == status, result.stdout + result.stderr
    failed = [line for line in result.stdout.splitlines() if "a daily retention failed" in line]
    if status:
        assert [line.split("haf_stats_parallel: ", 1)[1] for line in failed] == [
            "a daily retention failed: injected failure in the daily retention of 10001..20000",
            "a daily retention failed: injected failure in the daily retention of 20001..30000",
        ]
    else:
        assert failed == []
    assert f"retained {retained}" in result.stdout.splitlines()


def test_a_batch_whose_group_failed_sends_no_retention() -> None:
    db = FakeDb(fail_group="users")
    c = coordinator(db)
    with pytest.raises(FakeDbError, match="injected failure in users"):
        c.process(driver_conn(db), 101, 10100)
    db.massive = False
    c.process(driver_conn(db), 101, 101)
    assert not any(e.startswith("retention ") for _, e in db.log)


def test_a_live_range_goes_to_the_single_session_procedure() -> None:
    db = FakeDb(massive=False)
    coordinator(db).process(driver_conn(db), 5000001, 5000001)
    assert db.log == [("driver", "begin"), ("driver", "process_blocks (5000001,5000001)")]
    assert db.opened == 0


def test_parallelism_one_is_the_single_session_path_even_in_massive_sync() -> None:
    db = FakeDb(massive=True)
    coordinator(db, parallelism=1).process(driver_conn(db), 101, 10100)
    assert db.log == [("driver", "process_blocks (101,10100)")]
    assert db.opened == 0


def test_every_worker_connection_takes_the_session_lock_once_before_its_first_round_trip() -> None:
    # The groups wait until all five are running together, so five worker connections are open
    # at once; the second batch reuses them.
    db = FakeDb(barrier=threading.Barrier(len(GROUPS), timeout=10))
    driver = driver_conn(db)
    c = coordinator(db, parallelism=len(GROUPS))
    c.process(driver, 101, 10100)
    c.process(driver, 10101, 20100)

    workers = sorted({n for n, _ in db.log if n != "driver"})
    assert len(workers) == db.opened >= len(GROUPS)
    assert db.log.count(("driver", "finish 10101..20100")) == 1
    assert sum(e == "round trip" for _, e in db.log) > db.opened, "no worker connection was reused"
    for w in workers:
        events = [e for n, e in db.log if n == w]
        assert events[0] == "session lock", f"{w} ran {events[0]!r} before taking HAF's lock"
        assert events.count("session lock") == 1, f"{w} took the lock again when it was reused"
    assert ("driver", "session lock") not in db.log, "the driver's connection holds --lock already"


def test_the_session_lock_is_the_legacy_loops_lock_file() -> None:
    # The same file the legacy loop runs and the install-test lane checks against a real
    # server, lock key included.
    assert parallel.SESSION_LOCK_SQL == (ROOT / "db" / "legacy_loop_lock.sql").read_text(encoding="utf-8")
    assert "acquire_app_block_processor_locks(ARRAY['haf_stats'])" in parallel.SESSION_LOCK_SQL


def test_a_worker_that_cannot_take_the_lock_is_closed_and_runs_nothing(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(fail_session_lock=True)
    opened: list[FakeConn] = []

    def connect(**params: str) -> FakeConn:
        with db.lock:
            db.opened += 1
            conn = FakeConn(db, f"worker{db.opened}", params)
            opened.append(conn)
        return conn

    with pytest.raises(FakeDbError):
        parallel.ParallelCoordinator(4, connect, FakeDbError).process(driver_conn(db), 101, 10100)

    assert opened and all(conn.closed for conn in opened)
    assert not any(e.startswith(("stage ", "group ", "round trip")) for _, e in db.log)
    assert ("driver", "finish 101..10100") not in db.log
    assert "could not take HAF's lock on haf_stats" in capsys.readouterr().out


def test_workers_connect_with_the_password_the_driver_authenticated_with() -> None:
    db = FakeDb()
    driver = FakeConn(db, "driver", {**DRIVER_PARAMS, "host": "haf", "password": "s3cret"})
    assert "password=xxx" in driver.dsn
    opened_with: list[dict[str, str]] = []
    coordinator(db, opened_with=opened_with).process(driver, 101, 10100)

    assert opened_with, "no worker connection was opened"
    assert all(p == {**DRIVER_PARAMS, "host": "haf", "password": "s3cret"} for p in opened_with), opened_with
    assert ("driver", "finish 101..10100") in db.log


def test_workers_pass_no_password_when_the_driver_had_none() -> None:
    # No password key, so libpq takes one from PGPASSWORD or ~/.pgpass as it did for the driver.
    db = FakeDb()
    opened_with: list[dict[str, str]] = []
    coordinator(db, opened_with=opened_with).process(driver_conn(db), 101, 10100)

    assert opened_with
    assert all(p == DRIVER_PARAMS for p in opened_with), opened_with


def test_worker_server_messages_reach_the_log(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb()
    coordinator(db).process(driver_conn(db), 101, 10100)
    out = capsys.readouterr().out
    for group in GROUPS:
        assert f'INFO:  haf_stats_processor_timing {{"step":"{group}"}}' in out


def _batch_lines(out: str) -> list[dict[str, Any]]:
    return [json.loads(line.split("haf_stats_batch_phases ", 1)[1])
            for line in out.splitlines() if "haf_stats_batch_phases" in line]


def test_every_massive_batch_reports_its_phases_and_group_times(capsys: pytest.CaptureFixture[str]) -> None:
    # No haf_stats.processor_timings: the line is written whatever the setting.
    seconds: dict[str, float | None] = {"financial": 0.5, "users": 1.25, "content": 0.75, "custom_json": 9.5, "network": 0.25}
    db = FakeDb(group_seconds=seconds)
    c = coordinator(db)
    c.process(driver_conn(db), 101, 10100)
    c.process(driver_conn(db), 10101, 20100)

    records = _batch_lines(capsys.readouterr().out)
    assert [(r["first_block"], r["last_block"]) for r in records] == [(101, 10100), (10101, 20100)]
    for record in records:
        assert sorted(record["seconds"]) == ["begin", "finish", "groups", "staging"]
        assert all(isinstance(v, float) and v >= 0 for v in record["seconds"].values())
        assert record["group_seconds"] == seconds
        assert record["critical"] == "custom_json"
        assert isinstance(record["stage_seconds"], float) and 0 <= record["stage_seconds"] < 9.5
        # Each connection's groups, in the order it ran them.
        assert sorted(record["connections"]) == _groups_by_connection(db, record["first_block"], record["last_block"])
        assert sorted(g for share in record["connections"] for g in share) == sorted(GROUPS)
    # The first batch staged its own range before its groups, so the phase it waited in holds it.
    assert records[0]["stage_seconds"] <= records[0]["seconds"]["staging"]


def test_the_phases_line_times_each_staging_round_trip(capsys: pytest.CaptureFixture[str]) -> None:
    # The first batch stages in one round trip, its ops parts one after another; it took longer
    # than the threshold, so the second batch's range, staged ahead, is split: the slot's round
    # trip, then each level's of the slowest chain, the ops parts' the slow one, at once.
    db = FakeDb(stage_delay=0.05)
    c = coordinator(db, split_staging_seconds=0.02)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    first, second = _batch_lines(capsys.readouterr().out)
    [whole] = first["stage_level_seconds"]
    assert 0.05 * len(OPS_PARTS) <= whole <= first["stage_seconds"]
    slot, ops, level = second["stage_level_seconds"]
    assert ops >= 0.05 and 0 <= slot < 0.05 and 0 <= level < 0.05
    assert slot + ops <= second["stage_seconds"] < 0.05 * len(OPS_PARTS)


def test_the_phases_line_times_each_staging_chain(capsys: pytest.CaptureFixture[str]) -> None:
    # Ops part 0 and the reader parts of chain 2 are each the slowest of their level, but chain 1,
    # whose ops part and authored_ops part are both nearly as slow, is the one that took longest:
    # the slowest-per-level seconds trace no chain, each chain's own seconds name it.
    db = FakeDb(stage_delay=0.05, step_delays={"ops_0": 0.2, "ops_1": 0.15, "authored_ops_1": 0.15, "exact_rc_2": 0.2})
    c = coordinator(db, split_staging_seconds=0.02)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    first, second = _batch_lines(capsys.readouterr().out)
    assert first["stage_chain_seconds"] == []
    chains = second["stage_chain_seconds"]
    assert len(chains) == len(STAGE_CHAINS) and all(len(chain) == 2 for chain in chains)
    assert max(range(len(chains)), key=lambda k: sum(chains[k])) == 1
    _, ops, level = second["stage_level_seconds"]
    assert ops == max(chain[0] for chain in chains) == chains[0][0]
    assert level == max(chain[1] for chain in chains) == chains[2][1]
    assert sum(chains[1]) <= second["stage_seconds"] < ops + level


def test_staging_is_the_critical_part_when_no_group_takes_longer(capsys: pytest.CaptureFixture[str]) -> None:
    # A group whose progress row has no time (written before it was recorded) reports null.
    db = FakeDb(group_seconds={**dict.fromkeys(GROUPS, 0.0), "network": None})
    coordinator(db).process(driver_conn(db), 101, 10100)

    [record] = _batch_lines(capsys.readouterr().out)
    assert record["group_seconds"]["network"] is None
    assert record["critical"] == "staging"


@pytest.mark.parametrize("ops_source", ["own", "haf_stage"])
def test_every_massive_batch_reports_where_its_ops_were_read_from(
    capsys: pytest.CaptureFixture[str], ops_source: str
) -> None:
    # The first batch stages its own range, the second was staged ahead: each reports the source
    # its staging recorded.
    db = FakeDb(ops_source=ops_source)
    c = coordinator(db)
    c.process(driver_conn(db), 1, 10000)
    c.process(driver_conn(db), 10001, 20000)

    assert [r["ops_source"] for r in _batch_lines(capsys.readouterr().out)] == [ops_source, ops_source]


def test_a_batch_its_staging_did_not_complete_reports_its_groups_own_ops(capsys: pytest.CaptureFixture[str]) -> None:
    # Past HAF's irreversible block nothing is staged, whatever HAF stages: each group stages its own.
    db = FakeDb(ops_source="haf_stage", irreversible=5000)
    coordinator(db).process(driver_conn(db), 1, 10000)

    [record] = _batch_lines(capsys.readouterr().out)
    assert record["ops_source"] == "own"


def test_a_live_batch_reports_no_phases(capsys: pytest.CaptureFixture[str]) -> None:
    db = FakeDb(massive=False)
    coordinator(db).process(driver_conn(db), 5000001, 5000001)
    assert "haf_stats_batch_phases" not in capsys.readouterr().out


def test_a_quick_split_staging_keeps_the_next_staging_split(capsys: pytest.CaptureFixture[str]) -> None:
    # Staged in one share, the four ops parts take 0.2 s, over the threshold; split, about 0.05 s,
    # under it but not under a quarter of it. Every staging after the first stays split.
    db = FakeDb(stage_delay=0.05)
    c = coordinator(db, split_staging_seconds=0.15)
    for first_block in range(1, 50001, 10000):
        c.process(driver_conn(db), first_block, first_block + 9999)

    first, *after = _batch_lines(capsys.readouterr().out)
    assert first["stage_chain_seconds"] == [] and first["stage_seconds"] >= 0.15
    assert all(record["stage_chain_seconds"] for record in after), "a staging after a split one was not split"


def _replay(threshold: float, timings: Sequence[tuple[float, float]], batches: int) -> str:
    """Each staging's kind -- "S" split, "u" in one share -- over `batches` stagings, each taking
    the first of `timings` (split seconds, unsplit seconds) when split, the second when not; one
    pair per staging, the last repeated."""
    decision = parallel._SplitDecision(threshold)
    kinds = ""
    for i in range(batches):
        split_seconds, unsplit_seconds = timings[min(i, len(timings) - 1)]
        split = decision.split()
        decision.record(split_seconds if split else unsplit_seconds, split)
        kinds += "S" if split else "u"
    return kinds


def test_dense_batches_stay_split_after_the_first_split_staging() -> None:
    # 76-84M on steem-20: split 1.48 s, in one share 5.39 s.
    assert _replay(2.0, [(1.48, 5.39)], 400) == "u" + "S" * 399


def test_sparse_batches_stay_in_one_share() -> None:
    assert _replay(2.0, [(0.1, 0.3)], 400) == "u" * 400


def test_batches_that_become_sparse_return_to_one_share_only_after_a_run_of_quick_splits() -> None:
    # Dense for 50 batches, then each split staging takes 0.4 s, under a quarter of the threshold:
    # one staging in one share measures again, and stays so while it is quick.
    dense = [(3.0, 8.0)] * 50
    assert _replay(2.0, dense + [(0.4, 2.5)], 400) == "u" + "S" * 49 + ("S" * 16 + "u") * 20 + "S" * 10
    assert _replay(2.0, dense + [(0.4, 1.2)], 400) == "u" + "S" * 65 + "u" * 334


def test_a_zero_threshold_splits_every_staging() -> None:
    assert _replay(0.0, [(0.0, 0.0)], 50) == "S" * 50


@pytest.mark.parametrize("value,expected", [("", 1), ("1", 1), ("4", 4), (" 8 ", 8)])
def test_parallelism_from_env(value: str, expected: int) -> None:
    assert parallel.parallelism_from_env({parallel.PARALLELISM_ENV: value}) == expected
    assert parallel.parallelism_from_env({}) == 1


@pytest.mark.parametrize("value", ["0", "-2", "four", "1.5"])
def test_a_bad_parallelism_is_refused(value: str) -> None:
    with pytest.raises(ValueError, match=parallel.PARALLELISM_ENV):
        parallel.parallelism_from_env({parallel.PARALLELISM_ENV: value})


@pytest.mark.parametrize("value,expected", [("", 2.0), ("0", 0.0), ("0.5", 0.5), (" 10 ", 10.0)])
def test_split_staging_seconds_from_env(value: str, expected: float) -> None:
    assert parallel.split_staging_seconds_from_env({parallel.SPLIT_STAGING_ENV: value}) == expected
    assert parallel.split_staging_seconds_from_env({}) == 2.0


@pytest.mark.parametrize("value", ["-1", "two", "nan", "inf"])
def test_a_bad_split_staging_seconds_is_refused(value: str) -> None:
    with pytest.raises(ValueError, match=parallel.SPLIT_STAGING_ENV):
        parallel.split_staging_seconds_from_env({parallel.SPLIT_STAGING_ENV: value})


# --- scripts/process_blocks.sh -----------------------------------------------------


def _run_process_blocks(tmp_path: Path, parallelism: str | None = None) -> tuple[list[str], str, str]:
    bash = require_bash()
    stub_bin(tmp_path)
    write_exec(
        tmp_path / "bin" / "psql",
        "#!/bin/sh\n"
        "cmd=''\nprev=''\n"
        'for a in "$@"; do case "$prev" in -c) cmd="$cmd$a" ;; esac; prev="$a"; done\n'
        'case "$cmd" in\n'
        '  *"now()"*) printf "2026-09-01 12:34:56" ;;\n'
        '  *to_regclass*|*"FROM hafd.applications"*) printf "t" ;;\n'
        "esac\nexit 0\n",
    )
    argv = tmp_path / "driver.log"
    write_exec(
        tmp_path / "bin" / "haf_app_driver.py",
        f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{argv.as_posix()}"\n'
        f'printf "%s|%s\\n" "${{PYTHONPATH-}}" "${{HAF_STATS_SYNC_PARALLELISM-}}" >> "{argv.as_posix()}"\nexit 0\n',
    )
    env = clean_env(stub_bin(tmp_path))
    env["HAF_STATS_STARTUP_TIME_FILE"] = str(tmp_path / "startup.txt")
    if parallelism is not None:
        env["HAF_STATS_SYNC_PARALLELISM"] = parallelism
    result = subprocess.run([bash, str(PROCESS_BLOCKS)], env=env, capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    args, environment = argv.read_text(encoding="utf-8").splitlines()
    return args.split(), environment, result.stdout + result.stderr


def test_the_driver_gets_the_parallel_range_processor_above_one(tmp_path: Path) -> None:
    args, environment, _ = _run_process_blocks(tmp_path, "4")
    assert "--process-python=haf_stats_parallel:process_blocks" in args
    pythonpath, value = environment.split("|")
    assert str(ROOT / "scripts") in pythonpath.split(":")
    assert value == "4"
    assert "--startup-marker=" in args


@pytest.mark.parametrize("value", [None, "1"])
def test_the_driver_keeps_its_registered_procedure_at_one(tmp_path: Path, value: str | None) -> None:
    args, _, _ = _run_process_blocks(tmp_path, value)
    assert not any(a.startswith("--process-python") for a in args)


@pytest.mark.parametrize("value", ["0", "four", "-3"])
def test_a_bad_value_falls_back_to_one_session(tmp_path: Path, value: str) -> None:
    args, _, output = _run_process_blocks(tmp_path, value)
    assert not any(a.startswith("--process-python") for a in args)
    assert "is not a positive integer; using 1" in output

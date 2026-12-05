#!/usr/bin/env python3
"""Per-processor timings of a block-processing run, as a JSON report and a table.

    processor_timings_report.py --log DRIVER_LOG --out REPORT.json
        --first-block N --last-block M --sync-seconds S
        [--deferred-log DEFERRED_LOG --deferred-seconds D]

DRIVER_LOG is haf_app_driver.py's output (with --server-messages=INFO) for a run with
haf_stats.processor_timings = on (db/process_block_range.sql): one
`haf_stats_processor_timing {...}` line per processor per batch (process_custom_json: one per
shard of the custom_json group; process_account_cohorts and process_active_users: one per shard
of the users group; process_content_votes: one per shard of the votes group;
process_content_stats and process_content_cohorts: one per shard of the content group; the
shared staging's steps: one per part of the stage they load; see below for how they add up), one
per rollup refresh a processor ran, and one `haf_stats_operation_counts {...}` line per batch. Every other line is ignored. The
batches must cover blocks N..M exactly, each with every processor timed once (or once per shard)
and its operations counted once; anything else -- no timings at all, a line that is not JSON, a
negative time, a missing or unknown step, a refresh credited to the wrong processor, a gap or an
overlap -- exits 1 naming the problem and writes no report.
A range with only shared staging steps timed (STAGING_STEPS) and no operation counts is not a
batch: the parallel path staged it ahead, and the driver delivered another range or none.

The report holds each processor's and each refresh's wall time over the whole run and per
1,000,000 blocks (a batch counts towards the million its first block is in), the rows
each processor read by op type, and the run's wall time as measured by the caller. A
refresh runs inside its processor, so its seconds are also part of that processor's.

The run's wall time is also split by where it went ("batch_wall"): the driver's own
`blocks A..B (N) processed in Ss` line gives each batch's time inside the range processor, so
the rest of the wall time is the driver's work between batches (hive.app_next_iteration, its
COMMIT, maintenance). On the parallel path (scripts/haf_stats_parallel.py) a
`haf_stats_batch_phases {...}` line per batch splits the range processor's time into the
phases that coordinator waits on in turn (PHASES). Both kinds of line are optional; one for a
range that is not a batch, a batch's second one, or a phase line that does not name every phase
with a non-negative time exits 1, as does more time inside the range processor than the wall
time.

A phase line also gives the batch's staging time and each processor group's time on its worker
connection. A batch takes the longer of its groups and the next batch's staging, so the report's
"critical_path" totals each of them over the batches and counts the batches each was the longest
in: the group, or the staging, that bounds the parallel sync.

A step timed in parts counts, in a batch whose parts ran at once, as its slowest part, the step's
wall time, and "concurrent_parts" holds, per such step, those batches' wall time beside the sum
of their parts' seconds; otherwise the parts ran one after another on one
connection, and the step counts as their sum. The custom_json, users, votes and content groups'
shards are processor groups of their own, so in a batch of the parallel path (one with a phase line) they ran on the worker
connections at once -- with fewer connections than groups, a connection runs its shards one after
another, and the slowest shard understates the step's wall time. A batch whose phase line has more
than one staging round trip ("stage_level_seconds") had its staging split: after the slot, the
staging's chains ran at once, chain k a round trip for ops part k and then one for the parts k of
authored_ops and exact_rc, each part on a connection of its own, beside the ops stage's index step
k. The index steps, one of which indexes and analyzes the ops table (#189), are timed by no step:
"prepare_batch_ops" is the ops parts' load alone. The ops parts started together;
a reader part started once its own chain's ops part was in, so the parts of authored_ops or
exact_rc overlap without starting at once, and their slowest part leaves out how much later
than the others it may have started. Such a line's "stage_level_seconds" holds the
slot's round trip, then the slowest ops part's and the slowest reader part's, possibly of
different chains; "stage_chain_seconds", where logged, holds each chain's round trips.

During massive sync the processors skip their refreshes and record them instead, and
haf_stats_app.run_deferred_rollup_refreshes() runs each once afterwards
(db/deferred_rollup_refreshes.sql). DEFERRED_LOG is that call's output, with one
`haf_stats_deferred_refresh_timing {...}` line per refresh it ran, and D its wall time;
the report then holds each one's seconds as well. They are outside the sync wall time.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import defaultdict
from collections.abc import Iterable, Mapping
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any

#: The steps db/process_block_range.sql calls, in call order.
PROCESSORS: tuple[str, ...] = (
    "prepare_batch_ops",
    "process_financial",
    "prepare_batch_authored_ops",
    "process_active_user_ops",
    "process_account_cohorts",
    "process_active_users",
    "process_content_votes",
    "process_community_registry",
    "process_content_stats",
    "process_content_cohorts",
    "prepare_batch_exact_rc",
    "prepare_batch_custom_json_ops",
    "process_custom_json",
    "process_network_ops",
    "process_network_custom_json",
    "process_witness_blocks",
    "process_content_votes_rollup",
    "process_content_rollup",
    "process_content_cohorts_rollup",
    "process_daily_retention",
)

#: The steps the parallel path's shared staging times, also for a range it stages ahead.
STAGING_STEPS: frozenset[str] = frozenset(
    {"prepare_batch_ops", "prepare_batch_authored_ops", "prepare_batch_exact_rc", "prepare_batch_custom_json_ops"}
)

#: Each rollup/period/retention refresh, and the processor it runs inside. A refresh runs
#: only on a batch that crosses its block boundary, so a batch may time none of them.
REFRESHES: dict[str, str] = {
    "refresh_financial_monthly": "process_financial",
    "refresh_account_cohort_retention": "process_account_cohorts",
    "refresh_active_users_periods": "process_active_users",
    "refresh_active_users_account_monthly": "process_active_users",
    "refresh_network_vote_periods": "process_content_votes_rollup",
    "refresh_network_content_periods": "process_content_rollup",
    "refresh_engagement_touched": "process_content_rollup",
    "refresh_author_cohort_retention": "process_content_cohorts_rollup",
}

#: The phases scripts/haf_stats_parallel.py times in each batch of the parallel path, in order.
PHASES: tuple[str, ...] = ("begin", "staging", "groups", "finish")

#: The steps timed once per part, and in which batches their parts ran at once: those of the
#: parallel path ("parallel"), or those whose staging was split ("split").
_CONCURRENT_PARTS: dict[str, str] = {
    **{step: "split" for step in PROCESSORS if step in STAGING_STEPS},
    **dict.fromkeys(("process_account_cohorts", "process_active_users", "process_custom_json", "process_content_votes",
                     "process_content_stats", "process_content_cohorts"), "parallel")}

#: The "reads" entry that stands for every non-virtual op type.
NON_VIRTUAL = "non_virtual"

BUCKET_BLOCKS = 1_000_000

_LINE = re.compile(r"\b(haf_stats_processor_timing|haf_stats_operation_counts) (.*?)\s*$")
_DEFERRED_LINE = re.compile(r"\bhaf_stats_deferred_refresh_timing (.*?)\s*$")
_PHASES_LINE = re.compile(r"\bhaf_stats_batch_phases (.*?)\s*$")
_PROCESSED_LINE = re.compile(r"\bblocks (\d+)\.\.(\d+) \(\d+\) processed in (\d+(?:\.\d+)?)s\b")


class TimingsError(Exception):
    """The timings cannot make a report: empty, malformed, or not covering the range."""


@dataclass(frozen=True)
class _Timing:
    first_block: int
    last_block: int
    step: str
    within: str | None
    seconds: float
    reads: tuple[str, ...]
    shard: int | None = None
    #: For a step whose parts ran at once: the sum of the parts' seconds, ``seconds`` the slowest's.
    summed_seconds: float | None = None


@dataclass(frozen=True)
class _Count:
    op_type: str
    virtual: bool
    rows: int


@dataclass(frozen=True)
class _Counts:
    first_block: int
    last_block: int
    seconds: float
    counts: tuple[_Count, ...]


@dataclass(frozen=True)
class _BatchWall:
    """A batch's seconds by phase (a haf_stats_batch_phases line), or its seconds inside the range
    processor as the driver logs them (phase None)."""

    first_block: int
    last_block: int
    phase: str | None
    seconds: float


@dataclass(frozen=True)
class _BatchBound:
    """A parallel batch's staging seconds, its staging's round trips and each processor group's
    seconds (a haf_stats_batch_phases line's stage_seconds, stage_level_seconds and
    group_seconds)."""

    first_block: int
    last_block: int
    stage_seconds: float
    group_seconds: tuple[tuple[str, float], ...]
    #: 0 for a line written before the round trips were logged.
    stage_round_trips: int = 0


def _field(record: Mapping[str, Any], key: str, kind: type | tuple[type, ...], where: str) -> Any:
    value = record.get(key)
    if (kind is not bool and isinstance(value, bool)) or not isinstance(value, kind):
        raise TimingsError(f"{where}: '{key}' is {value!r}")
    return value


def _seconds(record: Mapping[str, Any], where: str, key: str = "seconds") -> float:
    value = float(_field(record, key, (int, float), where))
    if value < 0:
        raise TimingsError(f"{where}: '{key}' is negative ({value})")
    return value


def _range(record: Mapping[str, Any], where: str) -> tuple[int, int]:
    first = _field(record, "first_block", int, where)
    last = _field(record, "last_block", int, where)
    if first < 1 or last < first:
        raise TimingsError(f"{where}: block range {first}..{last}")
    return first, last


def _timing(record: Mapping[str, Any], where: str) -> _Timing:
    first, last = _range(record, where)
    step = _field(record, "step", str, where)
    within = record.get("within")
    if step in PROCESSORS:
        if within is not None:
            raise TimingsError(f"{where}: processor {step} is timed within {within!r}")
    elif step in REFRESHES:
        if within != REFRESHES[step]:
            raise TimingsError(f"{where}: {step} is timed within {within!r}, not {REFRESHES[step]}")
    else:
        raise TimingsError(f"{where}: unknown step {step!r}")
    reads = _field(record, "reads", list, where)
    if not all(isinstance(r, str) for r in reads):
        raise TimingsError(f"{where}: 'reads' is {reads!r}")
    shard = record.get("shard")
    if shard is not None and (isinstance(shard, bool) or not isinstance(shard, int) or shard < 0):
        raise TimingsError(f"{where}: 'shard' is {shard!r}")
    return _Timing(first, last, step, within, _seconds(record, where), tuple(reads), shard)


def _counts(record: Mapping[str, Any], where: str) -> _Counts:
    first, last = _range(record, where)
    counts = []
    for c in _field(record, "counts", list, where):
        if not isinstance(c, dict):
            raise TimingsError(f"{where}: a count is {c!r}")
        rows = _field(c, "rows", int, where)
        if rows < 0:
            raise TimingsError(f"{where}: 'rows' is negative ({rows})")
        counts.append(_Count(_field(c, "op_type", str, where), _field(c, "virtual", bool, where), rows))
    return _Counts(first, last, _seconds(record, where), tuple(counts))


def _phases(record: Mapping[str, Any], where: str) -> list[_BatchWall]:
    first, last = _range(record, where)
    seconds = _field(record, "seconds", dict, where)
    if sorted(seconds) != sorted(PHASES):
        raise TimingsError(f"{where}: the phases are {sorted(seconds)}, not {list(PHASES)}")
    return [_BatchWall(first, last, phase, _seconds(seconds, where, phase)) for phase in PHASES]


def _bound(record: Mapping[str, Any], where: str) -> _BatchBound | None:
    """None for a phase line without the group times (one written before they were logged)."""
    if "group_seconds" not in record:
        return None
    first, last = _range(record, where)
    groups = _field(record, "group_seconds", dict, where)
    if not groups:
        raise TimingsError(f"{where}: no group seconds")
    # A group whose progress row predates its time has none.
    timed = tuple((g, _seconds(groups, where, g)) for g in sorted(groups) if groups[g] is not None)
    round_trips = 0
    if "stage_level_seconds" in record:
        levels = _field(record, "stage_level_seconds", list, where)
        if not levels or any(isinstance(v, bool) or not isinstance(v, (int, float)) or v < 0 for v in levels):
            raise TimingsError(f"{where}: 'stage_level_seconds' is {levels!r}")
        round_trips = len(levels)
    return _BatchBound(first, last, _seconds(record, where, "stage_seconds"), timed, round_trips)


def _json_object(text: str, where: str) -> dict[str, Any]:
    try:
        record = json.loads(text)
    except json.JSONDecodeError as exc:
        raise TimingsError(f"{where}: not JSON ({exc})") from exc
    if not isinstance(record, dict):
        raise TimingsError(f"{where}: not a JSON object")
    return record


def parse_log(lines: Iterable[str]) -> tuple[list[_Timing], list[_Counts], list[_BatchWall], list[_BatchBound]]:
    """The timing, operation-count, batch wall-time and batch bound records in a driver log,
    validated one by one.

    :raises TimingsError: a record is not JSON, or is not the shape its line names.
    """
    timings: list[_Timing] = []
    counts: list[_Counts] = []
    walls: list[_BatchWall] = []
    bounds: list[_BatchBound] = []
    for number, line in enumerate(lines, 1):
        where = f"line {number}"
        processed = _PROCESSED_LINE.search(line)
        if processed is not None:
            walls.append(_BatchWall(int(processed.group(1)), int(processed.group(2)), None,
                                    float(processed.group(3))))
            continue
        phases = _PHASES_LINE.search(line)
        if phases is not None:
            record = _json_object(phases.group(1), where)
            walls += _phases(record, where)
            bound = _bound(record, where)
            if bound is not None:
                bounds.append(bound)
            continue
        m = _LINE.search(line)
        if m is None:
            continue
        record = _json_object(m.group(2), where)
        if m.group(1) == "haf_stats_processor_timing":
            timings.append(_timing(record, where))
        else:
            counts.append(_counts(record, where))
    return timings, counts, walls, bounds


def parse_deferred_log(lines: Iterable[str]) -> dict[str, float]:
    """Each deferred refresh's seconds, from run_deferred_rollup_refreshes()'s output.

    :raises TimingsError: a line is not JSON, names a step that is not a refresh, times one
        twice, or there is no line at all.
    """
    seconds: dict[str, float] = {}
    for number, line in enumerate(lines, 1):
        m = _DEFERRED_LINE.search(line)
        if m is None:
            continue
        where = f"deferred log line {number}"
        try:
            record = json.loads(m.group(1))
        except json.JSONDecodeError as exc:
            raise TimingsError(f"{where}: not JSON ({exc})") from exc
        if not isinstance(record, dict):
            raise TimingsError(f"{where}: not a JSON object")
        step = _field(record, "step", str, where)
        if step not in REFRESHES:
            raise TimingsError(f"{where}: unknown refresh {step!r}")
        if step in seconds:
            raise TimingsError(f"{where}: {step} is timed twice")
        seconds[step] = _seconds(record, where)
    if not seconds:
        raise TimingsError("no deferred refresh timings: did the run record any, and was "
                           "haf_stats.processor_timings on for run_deferred_rollup_refreshes()?")
    return seconds


_Batch = tuple[tuple[int, int], dict[str, _Timing], _Counts]


def _batches(timings: list[_Timing], counts: list[_Counts], first_block: int, last_block: int,
             concurrent: Mapping[str, frozenset[tuple[int, int]]]) -> list[_Batch]:
    by_batch: dict[tuple[int, int], dict[str, _Timing]] = defaultdict(dict)
    shards: dict[tuple[int, int, str], set[int | None]] = defaultdict(set)
    shard_seconds: dict[tuple[int, int, str], list[float]] = defaultdict(list)
    for t in timings:
        batch = by_batch[(t.first_block, t.last_block)]
        seen = shards[(t.first_block, t.last_block, t.step)]
        if t.step in batch and (t.shard is None or None in seen or t.shard in seen):
            raise TimingsError(f"batch {t.first_block}..{t.last_block}: {t.step} is timed twice"
                               + ("" if t.shard is None else f" (shard {t.shard})"))
        seen.add(t.shard)
        shard_seconds[(t.first_block, t.last_block, t.step)].append(t.seconds)
        batch.setdefault(t.step, t)
    for (first, last, step), seconds in shard_seconds.items():
        if len(seconds) > 1 and (first, last) in concurrent.get(step, frozenset()):
            by_batch[(first, last)][step] = replace(by_batch[(first, last)][step], seconds=max(seconds),
                                                    summed_seconds=sum(seconds))
        else:
            by_batch[(first, last)][step] = replace(by_batch[(first, last)][step], seconds=sum(seconds))
    counts_by_batch: dict[tuple[int, int], _Counts] = {}
    for c in counts:
        key = (c.first_block, c.last_block)
        if key in counts_by_batch:
            raise TimingsError(f"batch {key[0]}..{key[1]}: operations are counted twice")
        counts_by_batch[key] = c
    for key in [k for k, steps in by_batch.items() if k not in counts_by_batch and steps.keys() <= STAGING_STEPS]:
        del by_batch[key]
    if not by_batch:
        raise TimingsError("no processor timings: was haf_stats.processor_timings on, and the driver's "
                           "--server-messages INFO, for the run?")
    for key in by_batch.keys() | counts_by_batch.keys():
        missing = [p for p in PROCESSORS if p not in by_batch.get(key, {})]
        if missing:
            raise TimingsError(f"batch {key[0]}..{key[1]}: no timing for {', '.join(missing)}")
        if key not in counts_by_batch:
            raise TimingsError(f"batch {key[0]}..{key[1]}: no operation counts")
    expected = first_block
    for first, last in sorted(by_batch):
        if first != expected:
            raise TimingsError(f"batch {first}..{last} follows block {expected - 1}: "
                               + ("a gap" if first > expected else "an overlap"))
        expected = last + 1
    if expected != last_block + 1:
        raise TimingsError(f"the batches end at block {expected - 1}, not {last_block}")
    return [(key, by_batch[key], counts_by_batch[key]) for key in sorted(by_batch)]


def _rounded(seconds: float) -> float:
    return round(seconds, 3)


def _batch_wall(walls: list[_BatchWall], batches: list[_Batch], sync_seconds: float) -> dict[str, Any] | None:
    """Where the wall time went: inside the range processor, by phase where it was timed, and
    outside it. None when the log has no driver batch line."""
    keys = {key for key, _, _ in batches}
    seen: set[tuple[int, int, str | None]] = set()
    inside = 0.0
    phases = dict.fromkeys(PHASES, 0.0)
    for w in walls:
        key = (w.first_block, w.last_block)
        what = "processing time" if w.phase is None else f"phase {w.phase}"
        if key not in keys:
            raise TimingsError(f"blocks {key[0]}..{key[1]}: a {what} for a range that is not a batch")
        if (*key, w.phase) in seen:
            raise TimingsError(f"batch {key[0]}..{key[1]}: {what} is logged twice")
        seen.add((*key, w.phase))
        if w.phase is None:
            inside += w.seconds
        else:
            phases[w.phase] += w.seconds
    if not any(phase is None for *_, phase in seen):
        return None
    phase_batches = sum(1 for *_, phase in seen if phase == PHASES[0])
    outside = sync_seconds - inside
    if outside < 0:
        raise TimingsError(f"the batches spent {inside:.2f}s in the range processor, more than the "
                           f"sync wall time {sync_seconds:.2f}s")
    attributed = outside + sum(phases.values())
    return {
        "range_processor_seconds": _rounded(inside),
        "outside_range_processor_seconds": _rounded(outside),
        "phase_batches": phase_batches,
        "phases": {p: _rounded(v) for p, v in phases.items()} if phase_batches else None,
        "attributed_share": round(attributed / sync_seconds, 4) if phase_batches and sync_seconds > 0 else None,
    }


def _critical_path(bounds: list[_BatchBound]) -> dict[str, Any] | None:
    """Each processor group's and the staging's seconds over the parallel batches, and how many
    batches each was the longest in. None when the log has no group seconds. The phase lines they
    come from are checked against the batches by _batch_wall."""
    if not bounds:
        return None
    staging = 0.0
    groups: dict[str, float] = defaultdict(float)
    longest: dict[str, int] = defaultdict(int)
    for b in bounds:
        staging += b.stage_seconds
        critical, most = "staging", b.stage_seconds
        for group, seconds in b.group_seconds:
            groups[group] += seconds
            if seconds > most:
                critical, most = group, seconds
        longest[critical] += 1
    ranked = sorted(longest.items(), key=lambda item: (-item[1], item[0]))
    return {
        "batches": len(bounds),
        "critical": ranked[0][0],
        "longest_in": dict(ranked),
        "staging_seconds": _rounded(staging),
        "group_seconds": {g: _rounded(v) for g, v in sorted(groups.items())},
    }


def _rows_read(reads: tuple[str, ...], per_type: Mapping[str, int], non_virtual: int) -> dict[str, int]:
    return {r: (non_virtual if r == NON_VIRTUAL else per_type.get(r, 0)) for r in reads}


def build_report(timings: list[_Timing], counts: list[_Counts], *, first_block: int, last_block: int,
                 sync_seconds: float, deferred: Mapping[str, float] | None = None,
                 deferred_seconds: float | None = None, walls: list[_BatchWall] | None = None,
                 bounds: list[_BatchBound] | None = None) -> dict[str, Any]:
    """The report for one run: totals, the per-million split and the rows read; given
    ``walls`` (parse_log), where the wall time went; given ``bounds`` (parse_log), which group or
    the staging bounded the parallel batches; given either, the batches in which a step's parts ran
    at once, where the step counts as its slowest part; and, given ``deferred`` (parse_deferred_log)
    and its wall time, the deferred refreshes' seconds.

    :raises TimingsError: the records do not tile ``first_block..last_block`` with every
        processor timed and the operations counted once per batch, a batch wall-time record
        is for no batch or logged twice, or a wall time is negative or shorter than the time
        inside the range processor.
    """
    if sync_seconds < 0 or (deferred_seconds is not None and deferred_seconds < 0):
        raise TimingsError("a wall time is negative")
    at_once = {
        "split": frozenset((b.first_block, b.last_block) for b in bounds or [] if b.stage_round_trips > 1),
        "parallel": frozenset((w.first_block, w.last_block) for w in walls or [] if w.phase is not None)
        | frozenset((b.first_block, b.last_block) for b in bounds or []),
    }
    batches = _batches(timings, counts, first_block, last_block,
                       {step: at_once[when] for step, when in _CONCURRENT_PARTS.items()})
    steps = PROCESSORS + tuple(REFRESHES)
    totals: dict[str, float] = dict.fromkeys(steps, 0.0)
    calls: dict[str, int] = dict.fromkeys(steps, 0)
    rows_read: dict[str, dict[str, int]] = {p: defaultdict(int) for p in PROCESSORS}
    operations: dict[str, int] = defaultdict(int)
    instrumentation = 0.0
    concurrent = {step: {"batches": 0, "wall_seconds": 0.0, "summed_seconds": 0.0} for step in _CONCURRENT_PARTS}
    buckets: dict[int, dict[str, Any]] = {}
    for (first, _last), by_step, batch_counts in batches:
        per_type: dict[str, int] = defaultdict(int)
        non_virtual = 0
        for c in batch_counts.counts:
            per_type[c.op_type] += c.rows
            operations[c.op_type] += c.rows
            if not c.virtual:
                non_virtual += c.rows
        instrumentation += batch_counts.seconds
        index = (first - 1) // BUCKET_BLOCKS
        bucket = buckets.setdefault(index, {
            "first_block": index * BUCKET_BLOCKS + 1,
            "last_block": (index + 1) * BUCKET_BLOCKS,
            "batches": 0,
            "seconds": dict.fromkeys(steps, 0.0),
        })
        bucket["batches"] += 1
        for step, parts in concurrent.items():
            parted = by_step[step]
            if parted.summed_seconds is not None:
                parts["batches"] += 1
                parts["wall_seconds"] += parted.seconds
                parts["summed_seconds"] += parted.summed_seconds
        for step, t in by_step.items():
            totals[step] += t.seconds
            calls[step] += 1
            bucket["seconds"][step] += t.seconds
            if step in rows_read:
                for op_type, rows in _rows_read(t.reads, per_type, non_virtual).items():
                    rows_read[step][op_type] += rows
    processing = sum(totals[p] for p in PROCESSORS)
    per_million = []
    for index in sorted(buckets):
        bucket = buckets[index]
        bucket["processing_seconds"] = _rounded(sum(bucket["seconds"][p] for p in PROCESSORS))
        bucket["seconds"] = {s: _rounded(v) for s, v in bucket["seconds"].items()}
        per_million.append(bucket)

    def entry(step: str) -> dict[str, Any]:
        return {"seconds": _rounded(totals[step]), "calls": calls[step],
                "share": round(totals[step] / processing, 4) if processing else 0.0}

    blocks = last_block - first_block + 1
    return {
        "first_block": first_block,
        "last_block": last_block,
        "batches": len(batches),
        "sync_wall_seconds": _rounded(sync_seconds),
        "blocks_per_second": round(blocks / sync_seconds, 1) if sync_seconds > 0 else None,
        "batch_wall": _batch_wall(walls or [], batches, sync_seconds),
        "critical_path": _critical_path(bounds or []),
        "processing_seconds": _rounded(processing),
        "instrumentation_seconds": _rounded(instrumentation),
        "processors": {p: entry(p) for p in PROCESSORS},
        "concurrent_parts": {
            step: {"batches": parts["batches"], "wall_seconds": _rounded(parts["wall_seconds"]),
                   "summed_seconds": _rounded(parts["summed_seconds"])}
            for step, parts in concurrent.items() if parts["batches"]
        } or None,
        "refreshes": {r: {**entry(r), "within": REFRESHES[r]} for r in REFRESHES},
        "per_million": per_million,
        "rows_read": {p: dict(sorted(r.items())) for p, r in rows_read.items()},
        "operations": dict(sorted(operations.items())),
        "deferred_refreshes": None if deferred is None else {
            "wall_seconds": _rounded(deferred_seconds or 0.0),
            "seconds": {r: _rounded(deferred.get(r, 0.0)) for r in REFRESHES},
        },
    }


def summary_table(report: Mapping[str, Any]) -> str:
    """The report's seconds per processor and per refresh, total and per million blocks, as text."""
    buckets = report["per_million"]
    heads = [f"{b['first_block'] // BUCKET_BLOCKS}M-{b['last_block'] // BUCKET_BLOCKS}M" for b in buckets]
    width = max(len(s) for s in (*PROCESSORS, *(f"  {r}" for r in REFRESHES), "all processors"))

    def row(label: str, entry: Mapping[str, Any], step: str) -> str:
        return (f"{label:<{width}}  {entry['seconds']:>9.2f}  {entry['share']:>6.1%}  {entry['calls']:>6}  "
                + "  ".join(f"{b['seconds'][step]:>9.2f}" for b in buckets))

    lines = [f"{'step':<{width}}  {'total s':>9}  {'share':>6}  {'calls':>6}  "
             + "  ".join(f"{h:>9}" for h in heads)]
    for p in PROCESSORS:
        lines.append(row(p, report["processors"][p], p))
        for r, parent in REFRESHES.items():
            if parent == p:
                lines.append(row(f"  {r}", report["refreshes"][r], r))
    lines.append(f"{'all processors':<{width}}  {report['processing_seconds']:>9.2f}  {'':>6}  {'':>6}  "
                 + "  ".join(f"{b['processing_seconds']:>9.2f}" for b in buckets))
    lines.append("(indented: refreshes, whose seconds are also in the processor above them)")
    for step, parts in (report.get("concurrent_parts") or {}).items():
        batches, ran = (("whose staging was split", "in chains that ran at once")
                        if _CONCURRENT_PARTS[step] == "split" else ("of the parallel path", "at once"))
        lines.append(f"({step}: in the {parts['batches']} batches {batches}, the slowest of"
                     f" its parts, which ran {ran}: {parts['wall_seconds']:.2f}s wall,"
                     f" {parts['summed_seconds']:.2f}s summed over the parts)")
    lines.append(f"sync wall {report['sync_wall_seconds']:.1f}s over {report['batches']} batches"
                 f" (blocks {report['first_block']}..{report['last_block']}),"
                 f" instrumentation {report['instrumentation_seconds']:.1f}s")
    wall = report.get("batch_wall")
    if wall is not None:
        lines.append(f"  in the range processor {wall['range_processor_seconds']:.1f}s,"
                     f" outside it (the driver between batches) {wall['outside_range_processor_seconds']:.1f}s")
        if wall["phases"] is not None:
            lines.append(f"  phases over {wall['phase_batches']} batches: "
                         + ", ".join(f"{p} {s:.1f}s" for p, s in wall["phases"].items())
                         + f"; with the driver's, {wall['attributed_share']:.1%} of the sync wall")
    critical = report.get("critical_path")
    if critical is not None:
        lines.append(f"critical path over {critical['batches']} parallel batches: {critical['critical']}; longest in "
                     + ", ".join(f"{name} {n}" for name, n in critical["longest_in"].items()))
        lines.append(f"  staging {critical['staging_seconds']:.1f}s, groups: "
                     + ", ".join(f"{g} {v:.1f}s" for g, v in critical["group_seconds"].items()))
    deferred = report.get("deferred_refreshes")
    if deferred is not None:
        lines.append(f"deferred refreshes, after the sync: {deferred['wall_seconds']:.1f}s wall")
        lines += [f"  {r:<{width - 2}}  {s:>9.2f}" for r, s in deferred["seconds"].items()]
    lines.append("rows read:")
    for p in PROCESSORS:
        read = report["rows_read"][p]
        if read:
            lines.append(f"  {p}: " + ", ".join(f"{op} {rows}" for op, rows in read.items()))
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    parser.add_argument("--log", required=True, type=Path, help="haf_app_driver.py's output")
    parser.add_argument("--out", required=True, type=Path, help="where the JSON report goes")
    parser.add_argument("--first-block", required=True, type=int)
    parser.add_argument("--last-block", required=True, type=int)
    parser.add_argument("--sync-seconds", required=True, type=float, help="the timed run's wall time")
    parser.add_argument("--deferred-log", type=Path, help="run_deferred_rollup_refreshes()'s output")
    parser.add_argument("--deferred-seconds", type=float, help="that call's wall time")
    args = parser.parse_args(argv)
    if (args.deferred_log is None) != (args.deferred_seconds is None):
        parser.error("--deferred-log and --deferred-seconds go together")
    try:
        with args.log.open(encoding="utf-8", errors="replace") as log:
            timings, counts, walls, bounds = parse_log(log)
        deferred = None
        if args.deferred_log is not None:
            with args.deferred_log.open(encoding="utf-8", errors="replace") as log:
                deferred = parse_deferred_log(log)
        report = build_report(timings, counts, first_block=args.first_block, last_block=args.last_block,
                              sync_seconds=args.sync_seconds, deferred=deferred,
                              deferred_seconds=args.deferred_seconds, walls=walls, bounds=bounds)
    except (OSError, TimingsError) as exc:
        print(f"no report: {exc}", file=sys.stderr)
        return 1
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(summary_table(report))
    print(f"report: {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

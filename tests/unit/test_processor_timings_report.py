"""scripts/processor_timings_report.py: the per-processor timings report of a replay.

The driver logs here are built line by line in haf_app_driver.py's shape (a timestamp,
then the server message), from batches whose seconds and op counts the tests choose, so
every expected number is known independently of the script. The last tests hold the
script's step lists to the SQL that emits the lines, so a processor or refresh added to
db/ without a timing, or timed under another name, fails here rather than in the lane.
"""

from __future__ import annotations

import importlib.util
import json
import re
import sys
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "processor_timings_report.py"


def _load() -> ModuleType:
    spec = importlib.util.spec_from_file_location("processor_timings_report", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["processor_timings_report"] = module
    spec.loader.exec_module(module)
    return module


report_script = _load()
PROCESSORS: tuple[str, ...] = report_script.PROCESSORS
REFRESHES: dict[str, str] = report_script.REFRESHES

READS = {
    "process_financial": ["transfer_operation"],
    "prepare_batch_authored_ops": ["non_virtual"],
    "process_custom_json": ["custom_json_operation"],
}
COUNTS = [
    {"op_type": "custom_json_operation", "virtual": False, "rows": 7},
    {"op_type": "producer_reward_operation", "virtual": True, "rows": 100},
    {"op_type": "transfer_operation", "virtual": False, "rows": 3},
    {"op_type": "vote_operation", "virtual": False, "rows": 20},
]


def _line(kind: str, record: dict[str, Any]) -> str:
    return f"2026-10-25T10:00:00.000Z INFO:  {kind} {json.dumps(record)}\n"


def _batch(first: int, last: int, seconds: float, refreshes: tuple[str, ...] = ()) -> list[str]:
    """One batch as the driver logs it: every processor at ``seconds``, each refresh named
    at ``seconds / 10``, the op counts (instrumentation 0.5 s) and the driver's own line."""
    lines = []
    for p in PROCESSORS:
        lines += [_line("haf_stats_processor_timing", {
            "first_block": first, "last_block": last, "step": r, "within": p, "seconds": seconds / 10, "reads": [],
        }) for r in refreshes if REFRESHES[r] == p]
        lines.append(_line("haf_stats_processor_timing", {
            "first_block": first, "last_block": last, "step": p, "within": None, "seconds": seconds,
            "reads": READS.get(p, []),
        }))
    lines.append(_line("haf_stats_operation_counts", {
        "first_block": first, "last_block": last, "seconds": 0.5, "counts": COUNTS,
    }))
    lines.append(f"2026-10-25T10:00:00.000Z blocks {first}..{last} ({last - first + 1}) processed in 1.00s\n")
    return lines


def _phases(first: int, last: int, begin: float = 0.01, staging: float = 0.3, groups: float = 0.6,
            finish: float = 0.05, bound: tuple[float, dict[str, float | None]] | None = None,
            levels: list[Any] | None = None) -> str:
    """scripts/haf_stats_parallel.py's line for one batch of the parallel path; with ``bound``,
    the batch's staging seconds and its groups' (a line written before those were logged has
    neither), and with ``levels`` its staging round trips' seconds."""
    record: dict[str, Any] = {"first_block": first, "last_block": last,
                              "seconds": {"begin": begin, "staging": staging, "groups": groups, "finish": finish}}
    if bound is not None:
        record |= {"stage_seconds": bound[0], "group_seconds": bound[1], "critical": "as the coordinator saw it"}
    if levels is not None:
        record["stage_level_seconds"] = levels
    return f"2026-10-25T10:00:00.000Z haf_stats_parallel: haf_stats_batch_phases {json.dumps(record)}\n"


def _run(tmp_path: Path, lines: list[str], first: int = 1, last: int = 2_000_000) -> tuple[int, Path]:
    log = tmp_path / "driver.log"
    log.write_text("2026-10-25T09:59:59.000Z application 'haf_stats': current block 0\n" + "".join(lines),
                   encoding="utf-8")
    out = tmp_path / "processor-timings.json"
    rc: int = report_script.main(["--log", str(log), "--out", str(out), "--first-block", str(first),
                                  "--last-block", str(last), "--sync-seconds", "100"])
    return rc, out


def _three_batches() -> list[str]:
    return (_batch(1, 1_000_000, 1.0)
            + _batch(1_000_001, 1_500_000, 2.0, ("refresh_financial_monthly", "refresh_engagement_touched"))
            + _batch(1_500_001, 2_000_000, 4.0, ("refresh_financial_monthly",)))


def test_a_timed_run_makes_the_report(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    rc, out = _run(tmp_path, _three_batches())

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["batches"] == 3
    assert report["sync_wall_seconds"] == 100.0
    assert report["blocks_per_second"] == 20000.0
    assert report["processors"]["process_witness_blocks"] == {"seconds": 7.0, "calls": 3, "share": 0.0667}
    assert report["processing_seconds"] == 7.0 * len(PROCESSORS)
    assert report["instrumentation_seconds"] == 1.5
    assert report["refreshes"]["refresh_financial_monthly"] == {
        "seconds": 0.6, "calls": 2, "share": 0.0057, "within": "process_financial"}
    assert report["refreshes"]["refresh_engagement_touched"]["calls"] == 1
    assert report["refreshes"]["refresh_author_cohort_retention"]["calls"] == 0
    # A batch counts towards the million its first block is in.
    assert [(b["first_block"], b["batches"]) for b in report["per_million"]] == [(1, 1), (1_000_001, 2)]
    assert report["per_million"][1]["seconds"]["process_financial"] == 6.0
    assert report["per_million"][1]["seconds"]["refresh_financial_monthly"] == 0.6
    assert report["per_million"][1]["processing_seconds"] == 6.0 * len(PROCESSORS)
    assert report["rows_read"]["process_financial"] == {"transfer_operation": 9}
    # non_virtual: custom_json + transfer + vote, not the virtual producer_reward.
    assert report["rows_read"]["prepare_batch_authored_ops"] == {"non_virtual": 90}
    assert report["rows_read"]["process_active_users"] == {}
    assert report["operations"]["producer_reward_operation"] == 300

    table = capsys.readouterr().out
    assert re.search(r"^process_financial +7\.00 +6\.7% +3 +1\.00 +6\.00$", table, re.M)
    assert re.search(r"^  refresh_financial_monthly +0\.60 +0\.6% +2 +0\.00 +0\.60$", table, re.M)
    assert "sync wall 100.0s over 3 batches (blocks 1..2000000)" in table
    assert "process_financial: transfer_operation 9" in table


@pytest.mark.parametrize(("lines", "problem"), [
    pytest.param([], "no processor timings", id="no timings at all"),
    pytest.param(["2026-10-25T10:00:00.000Z blocks 1..10 (10) processed in 1.00s\n"],
                 "no processor timings", id="an untimed run's log"),
    pytest.param(_batch(1, 999_999, 1.0) + _batch(1_000_001, 2_000_000, 1.0), "a gap", id="a gap"),
    pytest.param(_batch(1, 1_000_000, 1.0) + _batch(1_000_000, 2_000_000, 1.0), "an overlap", id="an overlap"),
    pytest.param(_batch(1, 1_500_000, 1.0), "end at block 1500000", id="ends short"),
    pytest.param([line for line in _batch(1, 2_000_000, 1.0) if '"process_network_ops"' not in line],
                 "no timing for process_network_ops", id="a processor missing"),
    pytest.param([line for line in _batch(1, 2_000_000, 1.0) if "haf_stats_operation_counts" not in line],
                 "no operation counts", id="counts missing"),
    pytest.param(_batch(1, 2_000_000, 1.0) + _batch(1, 2_000_000, 1.0)[:1], "timed twice", id="timed twice"),
    pytest.param(_batch(1, 2_000_000, -1.0), "negative", id="negative seconds"),
    pytest.param(_batch(1, 2_000_000, 1.0) + ["x INFO:  haf_stats_processor_timing {\"first_block\": 1,\n"],
                 "not JSON", id="a truncated line"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_line("haf_stats_processor_timing", {
        "first_block": 1, "last_block": 2_000_000, "step": "process_votes", "within": None, "seconds": 1,
        "reads": []})], "unknown step 'process_votes'", id="an unknown step"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_line("haf_stats_processor_timing", {
        "first_block": 1, "last_block": 2_000_000, "step": "refresh_financial_monthly",
        "within": "process_active_users", "seconds": 1, "reads": []})],
        "not process_financial", id="a refresh credited to another processor"),
    pytest.param([line.replace('"rows": 7', '"rows": "7"') for line in _batch(1, 2_000_000, 1.0)],
                 "'rows' is '7'", id="a count that is not a number"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000).replace(', "finish": 0.05', "")],
                 "the phases are ['begin', 'groups', 'staging']", id="a phase missing"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000, groups=-0.1)],
                 "'groups' is negative", id="a negative phase"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000, bound=(0.3, {"network": 0.1}), levels=[0.1, -0.2])],
                 "'stage_level_seconds' is [0.1, -0.2]", id="a negative staging round trip"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000, bound=(0.3, {"network": 0.1}), levels=[])],
                 "'stage_level_seconds' is []", id="no staging round trip"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 1_000_000)],
                 "blocks 1..1000000: a phase begin for a range that is not a batch", id="phases for no batch"),
    pytest.param(_batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000)] * 2,
                 "batch 1..2000000: phase begin is logged twice", id="phases twice"),
    pytest.param(_batch(1, 2_000_000, 1.0) + _batch(1, 2_000_000, 1.0)[-1:],
                 "batch 1..2000000: processing time is logged twice", id="processed twice"),
    pytest.param([line.replace("processed in 1.00s", "processed in 101.00s") for line in _batch(1, 2_000_000, 1.0)],
                 "more than the sync wall time 100.00s", id="more processing than wall time"),
])
def test_bad_input_fails_and_writes_nothing(tmp_path: Path, capsys: pytest.CaptureFixture[str],
                                            lines: list[str], problem: str) -> None:
    rc, out = _run(tmp_path, lines)

    assert rc == 1
    assert not out.exists()
    assert problem in capsys.readouterr().err


def test_the_wall_time_is_split_by_where_it_went(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    lines = (_batch(1, 1_000_000, 1.0) + [_phases(1, 1_000_000, groups=0.5, finish=0.1)]
             + _batch(1_000_001, 1_500_000, 1.0) + [_phases(1_000_001, 1_500_000, staging=0.32, groups=0.5, finish=0.1)]
             + _batch(1_500_001, 2_000_000, 1.0) + [_phases(1_500_001, 2_000_000, groups=0.52, finish=0.1)])
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    wall = json.loads(out.read_text(encoding="utf-8"))["batch_wall"]
    # Three batches of 1.00s in the range processor, out of a 100 s sync.
    assert wall["range_processor_seconds"] == 3.0
    assert wall["outside_range_processor_seconds"] == 97.0
    assert wall["phase_batches"] == 3
    assert wall["phases"] == {"begin": 0.03, "staging": 0.92, "groups": 1.52, "finish": 0.3}
    assert wall["attributed_share"] == 0.9977
    table = capsys.readouterr().out
    assert "in the range processor 3.0s, outside it (the driver between batches) 97.0s" in table
    assert ("phases over 3 batches: begin 0.0s, staging 0.9s, groups 1.5s, finish 0.3s;"
            " with the driver's, 99.8% of the sync wall") in table


def test_the_critical_path_is_the_longest_of_the_groups_and_the_staging(
        tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    lines = (_batch(1, 1_000_000, 1.0)
             + [_phases(1, 1_000_000, bound=(0.25, {"custom_json_0": 0.5, "network": 0.125}))]
             + _batch(1_000_001, 1_500_000, 1.0)
             + [_phases(1_000_001, 1_500_000, bound=(0.75, {"custom_json_0": 0.5, "network": None}))]
             + _batch(1_500_001, 2_000_000, 1.0)
             + [_phases(1_500_001, 2_000_000, bound=(0.25, {"custom_json_0": 1.0, "network": 0.125}))])
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    critical = json.loads(out.read_text(encoding="utf-8"))["critical_path"]
    assert critical == {
        "batches": 3,
        "critical": "custom_json_0",
        "longest_in": {"custom_json_0": 2, "staging": 1},
        "staging_seconds": 1.25,
        "group_seconds": {"custom_json_0": 2.0, "network": 0.25},
    }
    table = capsys.readouterr().out
    assert "critical path over 3 parallel batches: custom_json_0; longest in custom_json_0 2, staging 1" in table
    assert "  staging 1.2s, groups: custom_json_0 2.0s, network 0.2s" in table


def test_phase_lines_without_group_times_have_no_critical_path(tmp_path: Path) -> None:
    rc, out = _run(tmp_path, _batch(1, 2_000_000, 1.0) + [_phases(1, 2_000_000)])

    assert rc == 0
    assert json.loads(out.read_text(encoding="utf-8"))["critical_path"] is None


def _sharded(lines: list[str], shards: list[int | None], seconds: float) -> list[str]:
    """The batch with its process_custom_json line replaced by one per shard, at ``seconds``."""
    out = []
    for line in lines:
        if '"step": "process_custom_json"' in line:
            record = json.loads(line.split("haf_stats_processor_timing ", 1)[1])
            out += [_line("haf_stats_processor_timing", {**record, "seconds": seconds, "shard": shard})
                    for shard in shards]
        else:
            out.append(line)
    return out


def test_a_sharded_step_is_the_sum_of_its_shards(tmp_path: Path) -> None:
    lines = _sharded(_batch(1, 1_000_000, 1.0), [0, 1, 2, 3], 0.25) + _batch(1_000_001, 2_000_000, 1.0)
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["processors"]["process_custom_json"]["seconds"] == 2.0
    assert report["processors"]["process_custom_json"]["calls"] == 2
    assert report["rows_read"]["process_custom_json"] == {"custom_json_operation": 14}
    assert report["concurrent_parts"] is None


def test_the_shards_of_a_parallel_batch_count_as_the_slowest(
        tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    # The first batch ran in one session, its shards one after another; the second on the parallel
    # path, its shards as processor groups at once.
    shard_seconds = [0.25, 1.5, 0.5, 0.75]
    lines = _sharded(_batch(1, 1_000_000, 1.0), [0, 1, 2, 3], 0.25)
    for line in _batch(1_000_001, 2_000_000, 1.0):
        if '"step": "process_custom_json"' in line:
            record = json.loads(line.split("haf_stats_processor_timing ", 1)[1])
            lines += [_line("haf_stats_processor_timing", {**record, "seconds": s, "shard": shard})
                      for shard, s in enumerate(shard_seconds)]
        else:
            lines.append(line)
    lines.append(_phases(1_000_001, 2_000_000, bound=(0.5, {f"custom_json_{i}": s for i, s in enumerate(shard_seconds)})))
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert [b["seconds"]["process_custom_json"] for b in report["per_million"]] == [1.0, 1.5]
    assert report["processors"]["process_custom_json"]["seconds"] == 2.5
    assert report["concurrent_parts"] == {
        "process_custom_json": {"batches": 1, "wall_seconds": 1.5, "summed_seconds": 3.0},
    }
    table = capsys.readouterr().out
    assert ("(process_custom_json: in the 1 batches of the parallel path, the slowest of its parts, which ran"
            " at once: 1.50s wall, 3.00s summed over the parts)") in table


def test_a_phase_line_without_group_times_still_makes_the_batch_parallel(tmp_path: Path) -> None:
    lines = _sharded(_batch(1, 2_000_000, 1.0), [0, 1, 2, 3], 0.25) + [_phases(1, 2_000_000)]
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["processors"]["process_custom_json"]["seconds"] == 0.25
    assert report["concurrent_parts"]["process_custom_json"] == {"batches": 1, "wall_seconds": 0.25,
                                                                 "summed_seconds": 1.0}


def _parted(lines: list[str], seconds: list[float], step: str = "prepare_batch_ops") -> list[str]:
    """The batch with its ``step`` line replaced by one per part of the shared stage, part k at
    ``seconds[k]``."""
    out = []
    for line in lines:
        if f'"step": "{step}"' in line:
            record = json.loads(line.split("haf_stats_processor_timing ", 1)[1])
            out += [_line("haf_stats_processor_timing", {**record, "seconds": s, "shard": part})
                    for part, s in enumerate(seconds)]
        else:
            out.append(line)
    return out


@pytest.mark.parametrize("step", ["prepare_batch_ops", "prepare_batch_authored_ops", "prepare_batch_exact_rc",
                                  "prepare_batch_custom_json_ops"])
def test_the_parts_of_a_split_staging_count_as_the_slowest(
        tmp_path: Path, capsys: pytest.CaptureFixture[str], step: str) -> None:
    # The first batch's staging took one round trip, so its parts ran one after another; the
    # second's took one per level, so its parts ran at once.
    bound: tuple[float, dict[str, float | None]] = (2.5, {"custom_json_0": 3.0, "network": 0.5})
    lines = (_parted(_batch(1, 1_000_000, 1.0), [0.25, 0.25, 0.5, 0.25], step)
             + [_phases(1, 1_000_000, bound=bound, levels=[1.4])]
             + _parted(_batch(1_000_001, 2_000_000, 1.0), [0.5, 2.0, 1.0, 0.75], step)
             + [_phases(1_000_001, 2_000_000, bound=bound, levels=[0.1, 2.1, 0.3])])
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert [b["seconds"][step] for b in report["per_million"]] == [1.25, 2.0]
    assert report["processors"][step]["seconds"] == 3.25
    assert report["processors"][step]["calls"] == 2
    assert report["processing_seconds"] == 3.25 + 2.0 * (len(PROCESSORS) - 1)
    assert report["concurrent_parts"] == {step: {"batches": 1, "wall_seconds": 2.0, "summed_seconds": 4.25}}
    table = capsys.readouterr().out
    assert re.search(rf"^{step} +3\.25 +.* +2 +1\.25 +2\.00$", table, re.M)
    assert (f"({step}: in the 1 batches whose staging was split, the slowest of its parts, which ran"
            " at once: 2.00s wall, 4.25s summed over the parts)") in table


def test_the_ops_parts_are_summed_without_the_staging_round_trips(tmp_path: Path) -> None:
    # A phase line from before the round trips were logged does not say the staging was split.
    lines = (_parted(_batch(1, 2_000_000, 1.0), [0.5, 2.0, 1.0, 0.75])
             + [_phases(1, 2_000_000, bound=(2.5, {"network": 0.5}))])
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["processors"]["prepare_batch_ops"]["seconds"] == 4.25
    assert report["concurrent_parts"] is None


@pytest.mark.parametrize(("shards", "problem"), [
    pytest.param([0, 1, 1], "process_custom_json is timed twice (shard 1)", id="a shard twice"),
    pytest.param([0, None], "process_custom_json is timed twice", id="a shard and the whole step"),
    pytest.param([None, 0], "process_custom_json is timed twice (shard 0)", id="the whole step and a shard"),
    pytest.param([0, -1], "'shard' is -1", id="a negative shard"),
])
def test_bad_shards_fail(tmp_path: Path, capsys: pytest.CaptureFixture[str], shards: list[int | None],
                         problem: str) -> None:
    rc, out = _run(tmp_path, _sharded(_batch(1, 2_000_000, 1.0), shards, 0.5))

    assert rc == 1
    assert not out.exists()
    assert problem in capsys.readouterr().err


def _staged_ahead(first: int, last: int) -> list[str]:
    """The parallel path's staging of a range ahead of its batch: only the staging steps."""
    return [_line("haf_stats_processor_timing", {
        "first_block": first, "last_block": last, "step": step, "within": None, "seconds": 0.2, "reads": [],
    }) for step in sorted(report_script.STAGING_STEPS)]


def test_a_range_staged_ahead_but_never_delivered_is_not_a_batch(tmp_path: Path) -> None:
    # 1_500_001..2_500_000 was staged ahead, but the driver delivered 1_500_001..2_000_000, the
    # range's end; 2_000_001..3_000_000 was staged ahead after the last batch.
    lines = (_batch(1, 1_000_000, 1.0) + _batch(1_000_001, 1_500_000, 1.0) + _staged_ahead(1_500_001, 2_500_000)
             + _batch(1_500_001, 2_000_000, 1.0) + _staged_ahead(2_000_001, 3_000_000))
    rc, out = _run(tmp_path, lines)

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["batches"] == 3
    assert report["processors"]["prepare_batch_ops"]["calls"] == 3


def test_a_batch_with_only_its_staging_timed_is_still_refused(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    # Its operation counts were logged, so it was delivered and its processors must be timed.
    counts = [line for line in _batch(1_000_001, 2_000_000, 1.0) if "haf_stats_operation_counts" in line]
    rc, out = _run(tmp_path, _batch(1, 1_000_000, 1.0) + _staged_ahead(1_000_001, 2_000_000) + counts)

    assert rc == 1
    assert not out.exists()
    assert "batch 1000001..2000000: no timing for process_financial" in capsys.readouterr().err


def test_a_single_session_run_has_no_phases(tmp_path: Path) -> None:
    rc, out = _run(tmp_path, _three_batches())

    assert rc == 0
    wall = json.loads(out.read_text(encoding="utf-8"))["batch_wall"]
    assert wall == {"range_processor_seconds": 3.0, "outside_range_processor_seconds": 97.0,
                    "phase_batches": 0, "phases": None, "attributed_share": None}


def test_a_log_without_driver_batch_lines_has_no_batch_wall(tmp_path: Path) -> None:
    rc, out = _run(tmp_path, [line for line in _three_batches() if "processed in" not in line])

    assert rc == 0
    assert json.loads(out.read_text(encoding="utf-8"))["batch_wall"] is None


def test_a_missing_log_fails(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    out = tmp_path / "processor-timings.json"
    rc = report_script.main(["--log", str(tmp_path / "absent.log"), "--out", str(out), "--first-block", "1",
                             "--last-block", "10", "--sync-seconds", "1"])

    assert rc == 1
    assert not out.exists()
    assert "no report:" in capsys.readouterr().err


def _deferred_line(step: str, seconds: float) -> str:
    return (f"psql:<stdin>:1: INFO:  haf_stats_deferred_refresh_timing "
            f'{{"step" : "{step}", "dirty_from" : "2016-03-24", "as_of" : "2016-09-01T00:00:00", '
            f'"seconds" : {seconds}}}\n')


def _run_with_deferred(tmp_path: Path, deferred: list[str]) -> tuple[int, Path]:
    log = tmp_path / "driver.log"
    log.write_text("".join(_three_batches()), encoding="utf-8")
    deferred_log = tmp_path / "deferred-refresh.log"
    deferred_log.write_text("SET\n" + "".join(deferred) + " prepare_rollup_refreshes \n", encoding="utf-8")
    out = tmp_path / "processor-timings.json"
    rc: int = report_script.main(["--log", str(log), "--out", str(out), "--first-block", "1",
                                  "--last-block", "2000000", "--sync-seconds", "100",
                                  "--deferred-log", str(deferred_log), "--deferred-seconds", "9.5"])
    return rc, out


def test_the_deferred_refreshes_are_reported_apart_from_the_sync(
        tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    rc, out = _run_with_deferred(tmp_path, [_deferred_line("refresh_financial_monthly", 1.25),
                                            _deferred_line("refresh_author_cohort_retention", 4)])

    assert rc == 0
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["deferred_refreshes"]["wall_seconds"] == 9.5
    assert report["deferred_refreshes"]["seconds"]["refresh_financial_monthly"] == 1.25
    assert report["deferred_refreshes"]["seconds"]["refresh_author_cohort_retention"] == 4.0
    assert report["deferred_refreshes"]["seconds"]["refresh_engagement_touched"] == 0.0
    # The per-batch refresh totals are the driver log's alone.
    assert report["refreshes"]["refresh_financial_monthly"]["seconds"] == 0.6
    table = capsys.readouterr().out
    assert "deferred refreshes, after the sync: 9.5s wall" in table
    assert re.search(r"^  refresh_author_cohort_retention +4\.00$", table, re.M)


def test_a_report_without_a_deferred_log_has_no_deferred_section(tmp_path: Path) -> None:
    rc, out = _run(tmp_path, _three_batches())

    assert rc == 0
    assert json.loads(out.read_text(encoding="utf-8"))["deferred_refreshes"] is None


@pytest.mark.parametrize(("deferred", "problem"), [
    pytest.param([], "no deferred refresh timings", id="no timings"),
    pytest.param([_deferred_line("refresh_votes", 1)], "unknown refresh 'refresh_votes'", id="an unknown refresh"),
    pytest.param([_deferred_line("refresh_financial_monthly", 1)] * 2, "timed twice", id="timed twice"),
    pytest.param([_deferred_line("refresh_financial_monthly", -1)], "negative", id="negative seconds"),
    pytest.param(["INFO:  haf_stats_deferred_refresh_timing {\"step\"\n"], "not JSON", id="a truncated line"),
])
def test_a_bad_deferred_log_fails_and_writes_nothing(tmp_path: Path, capsys: pytest.CaptureFixture[str],
                                                    deferred: list[str], problem: str) -> None:
    rc, out = _run_with_deferred(tmp_path, deferred)

    assert rc == 1
    assert not out.exists()
    assert problem in capsys.readouterr().err


# --- the step lists against the SQL that emits the lines ------------------------------

_TIMING_CALL = re.compile(r"report_processor_timing\('(\w+)', _first_block, _last_block, _t, '\{([^}]*)\}', "
                          r"(NULL|'(\w+)')(?:, _shard|, _part)?\)")


def _sql(name: str) -> str:
    return (ROOT / "db" / name).read_text(encoding="utf-8")


def _dispatcher() -> str:
    """From the group dispatcher on: run_processor_group's groups in call order, then
    finish_block_range's process_daily_retention, then process_block_range, which calls both."""
    text = _sql("process_block_range.sql")
    return text[text.index("CREATE OR REPLACE FUNCTION haf_stats_app.run_processor_group("):]


def test_every_step_the_dispatcher_calls_is_timed_in_order() -> None:
    body = _dispatcher()
    called = re.findall(r"PERFORM haf_stats_app\.((?:process|prepare)_\w+)\(_first_block, _last_block(?:, _shard)?\);",
                        body)
    timed = [m.group(1) for m in _TIMING_CALL.finditer(body) if m.group(3) == "NULL"]

    assert called == list(PROCESSORS)
    assert timed == list(PROCESSORS)


def test_the_staging_steps_are_what_the_shared_staging_times() -> None:
    text = _sql("process_block_range.sql")
    body = text[text.index("CREATE OR REPLACE FUNCTION haf_stats_app.stage_shared_batch("):]
    body = body[:body.index("\n$$;")]

    assert {m.group(1) for m in _TIMING_CALL.finditer(body)} == report_script.STAGING_STEPS


def test_every_refresh_is_timed_inside_its_processor() -> None:
    timed: dict[str, str] = {}
    for path in sorted((ROOT / "db").glob("*.sql")):
        for m in _TIMING_CALL.finditer(path.read_text(encoding="utf-8")):
            if m.group(4) is not None:
                timed[m.group(1)] = m.group(4)
                assert f"PERFORM haf_stats_app.{m.group(1)}(" in path.read_text(encoding="utf-8")

    assert timed == REFRESHES


def test_the_reads_name_op_types_the_counts_can_report() -> None:
    reads = {r for m in _TIMING_CALL.finditer(_dispatcher()) for r in m.group(2).split(",") if r}

    assert reads, "the dispatcher names no op type it reads"
    for r in reads:
        assert r == report_script.NON_VIRTUAL or r.endswith("_operation"), r


_DEFERRED_CALL = re.compile(r"PERFORM haf_stats_app\.(refresh_\w+)\(.*\n.*report_deferred_refresh_timing\('(\w+)'")


def test_every_deferred_refresh_is_timed_under_its_own_name() -> None:
    body = _sql("deferred_rollup_refreshes.sql")
    body = body[body.index("CREATE OR REPLACE FUNCTION haf_stats_app.run_deferred_rollup_refreshes("):]
    timed = [(m.group(1), m.group(2)) for m in _DEFERRED_CALL.finditer(body)]

    assert [called for called, _ in timed] == [named for _, named in timed]
    assert sorted(named for _, named in timed) == sorted(REFRESHES)

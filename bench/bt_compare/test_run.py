import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import run


def measurement(scenario, round_no, value):
    return dict(scenario=scenario, round=round_no, success=True, **dict.fromkeys(run.METRICS, value))


class BenchmarkTest(unittest.TestCase):
    def test_comparison_handles_zero_baseline_for_each_metric(self):
        with tempfile.TemporaryDirectory() as directory:
            paths = [Path(directory) / f"{side}.json" for side in ("A", "B")]
            for baseline, candidate, delta in (
                (0, 0, "n/a (zero baseline)"),
                (0, 5, "n/a (zero baseline)"),
                (4, 0, "-100.00%"),
                (4, 6, "+50.00%"),
            ):
                with self.subTest(baseline=baseline, candidate=candidate):
                    for path, value in zip(paths, (baseline, candidate)):
                        rows = [measurement(scenario, 1, value) for scenario in run.SCENARIOS]
                        report = dict(side=path.stem, controls={}, rounds=1, rows=rows)
                        path.write_text(json.dumps(report), encoding="utf-8")
                    output = io.StringIO()
                    with contextlib.redirect_stdout(output):
                        run.compare(paths)
                    deltas = [line.split(maxsplit=4)[4] for line in output.getvalue().splitlines()
                              if line.startswith("  ")]
                    self.assertEqual(deltas, [delta] * (len(run.SCENARIOS) * len(run.METRICS)))

    def test_paired_rounds_rotate_scenarios_and_alternate_each_pair(self):
        all_scenarios = run.SCENARIOS
        for scenarios in (all_scenarios, all_scenarios[:3]):
            rounds = len(scenarios) * 2
            calls = []

            def attempt(executable, scenario, round_no):
                calls.append((round_no, scenario, executable.name))
                return measurement(scenario, round_no, 1)

            with self.subTest(scenarios=scenarios), tempfile.TemporaryDirectory() as directory:
                with contextlib.ExitStack() as stack:
                    for context in (
                        patch.object(run, "WORK", Path(directory)),
                        patch.object(run, "SCENARIOS", scenarios),
                        patch.dict(os.environ, {"TOGATA_TEST_FFMPEG": "fixture-ffmpeg"}),
                        patch.object(run, "build", side_effect=[(Path("B"), "new"), (Path("A"), "old")]),
                        patch.object(run, "fixture", return_value=Path("movie.ts")),
                        patch.object(run, "digest", return_value="fixture"),
                        patch.object(run.subprocess, "check_output", return_value="fixture-rustc"),
                        patch.object(run, "attempt", side_effect=attempt),
                        patch.object(run.time, "sleep"),
                        contextlib.redirect_stdout(io.StringIO()),
                    ):
                        stack.enter_context(context)
                    args = argparse.Namespace(side="B", source=None, rounds=rounds, paired=True)
                    self.assertFalse(run.measure(args))

                leaders = []
                previous = {}
                for round_no in range(1, rounds + 1):
                    order = [(scenario, side) for r, scenario, side in calls if r == round_no]
                    expected = [(scenario, side) for scenario in scenarios for side in ("A", "B")]
                    self.assertCountEqual(order, expected)
                    leaders.append(order[0][0])
                    for first, second in zip(order[::2], order[1::2]):
                        scenario, side = first
                        self.assertEqual(scenario, second[0])
                        if scenario in previous:
                            self.assertNotEqual(side, previous[scenario], (scenario, round_no))
                        previous[scenario] = side
                self.assertEqual(leaders, list(scenarios) * 2)


if __name__ == "__main__":
    unittest.main()

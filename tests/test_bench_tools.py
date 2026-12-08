#!/usr/bin/env python3
"""Tests of real-tool benchmark fixtures, quantiles, throughput and sample checks."""

import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import bench_tools as bench


class BenchmarkStatistics(unittest.TestCase):
    def test_nearest_rank_in_ms(self):
        self.assertEqual(bench.distribution([i * 1000000 for i in range(1, 101)]),
                         dict(n=100, p50_ms=50, p95_ms=95, p99_ms=99))
        self.assertEqual(bench.distribution([42]),
                         dict(n=1, p50_ms=0.000042, p95_ms=0.000042, p99_ms=0.000042))
        with self.assertRaises(ValueError):
            bench.distribution([])

    def test_fixtures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bench.fixtures(root)
            for tree, (count, size) in bench.TREE_SIZES.items():
                paths = sorted((root / f"tree-{tree}").glob("d*/*.zig"))
                self.assertEqual(len(paths), count)
                self.assertTrue(all(p.stat().st_size == size for p in paths))
                self.assertIn(f"BENCH_RARE_{count - 1:04}", paths[-1].read_text())
                self.assertNotIn("BENCH_RARE", paths[0].read_text())
            self.assertEqual((root / "payload-262144-7.txt").read_bytes(), b"H" * 262144)
        cases = bench.workloads()
        self.assertEqual(len({w["name"] for w in cases}), len(cases))
        self.assertEqual({w["tool"] for w in cases}, {"read", "bash", "grep", "glob"})
        self.assertEqual({w["recorded"] for w in cases if w["tool"] == "read"}, {True, False})

    def rows(self):
        yield dict(kind="conditions", sandbox="workspace", concurrency=8)
        slot = dict(enqueued=100, tool_begin=200, tool_end=300,
                    record_begin=330, record_end=370, bridge_begin=400, bridge_end=500, received=600)
        for traced in (False, True):
            for round in range(2):
                yield dict(kind="run", workload="large", traced=traced, round=round,
                           calls=2, run_ns=(round + 1) * 1000000,
                           eval_ns=(round + 1) * 1000000 - 2000, before_eval_ns=1000, record_finish_ns=1000,
                           result_bytes=bench.MIB, record_bytes=123,
                           slots=[slot.copy(), slot.copy()] if traced else [])

    def aggregate(self, rows):
        return bench.aggregate(map(json.dumps, rows),
                               [dict(name="large", tool="read", calls=2, recorded=True)], 2)

    def test_throughput_uses_untraced_sum_and_call_latencies(self):
        result = self.aggregate(self.rows())["workloads"][0]
        self.assertAlmostEqual(result["calls_per_second"], 4 / 0.003)
        self.assertAlmostEqual(result["result_mib_per_second"], 2 / 0.003)
        self.assertEqual(result["run"], dict(n=2, p50_ms=1, p95_ms=2, p99_ms=2))
        self.assertEqual(result["call"], dict(n=4, p50_ms=0.0005, p95_ms=0.0005, p99_ms=0.0005))
        self.assertEqual(result["host"]["p50_ms"], 0.0001)

    def test_search_phases_and_counts(self):
        rows = list(self.rows())
        for row in rows[1:]:
            for slot in row["slots"]:
                slot["search"] = dict.fromkeys(bench.SEARCH_TIMES + bench.SEARCH_COUNTS, 0)
                slot["search"].update(walk_ns=30, compile_ns=10, scan_wall_ns=40, collect_ns=10,
                                      files_listed=4, files_scanned=3, bytes_read=4096,
                                      read_ns=60, workers=2)
        cases = [dict(name="large", tool="grep", calls=2, recorded=True)]
        result = bench.aggregate(map(json.dumps, rows), cases, 2)["workloads"][0]["search"]
        self.assertEqual(result["read_ns"]["p50_ms"], 0.00006)
        self.assertEqual(result["files_scanned"], dict(min=3, mean=3, max=3))
        rows[-1]["slots"][0]["search"]["files_scanned"] = 5
        with self.assertRaises(ValueError):
            bench.aggregate(map(json.dumps, rows), cases, 2)

    def test_rejects_incomplete_duplicate_or_invalid_rows(self):
        rows = list(self.rows())
        for broken in (rows[:-1], rows + [rows[-1]], rows[1:]):
            with self.assertRaises(ValueError):
                self.aggregate(broken)
        for key, value in (("round", 2), ("calls", 1), ("record_bytes", 0), ("run_ns", 0),
                           ("slots", []), ("result_bytes", 0)):
            broken = copy.deepcopy(rows)
            broken[-1][key] = value
            with self.assertRaises(ValueError):
                self.aggregate(broken)
        broken = copy.deepcopy(rows)
        broken[-1]["slots"][0]["received"] = 1
        with self.assertRaises(ValueError):
            self.aggregate(broken)


if __name__ == "__main__":
    unittest.main()

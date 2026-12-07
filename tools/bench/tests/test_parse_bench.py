import json
import tempfile
import unittest
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import parse_bench


# Real larp log emission order (crates/larp-gpu/src/host.rs):
#   1. times between presents over N frames: ...
#   2. X.X fps, Y.Y ms/frame (...), D draws/frame
#   3. the card's time by what ran (LARP_CARD_TIMES), per frame over N frames: ...
SAMPLE_LOG_A = """\
INFO larp_gpu::host: times between presents over 600 frames: shortest 8.00 ms, median 8.30, 95th percentile 9.00, 99th 10.00, longest 11.00
\x1b[32mINFO\x1b[0m larp_gpu::host: 120.00 fps, 8.33 ms/frame (1.00 ms preparing: copies 0.10 ms 0.50 MB; 0.20 ms on the GPU; 0.05 ms copying back 0.01 MB), 11 draws/frame
INFO larp_gpu::host: times between presents over 250 frames: shortest 18.10 ms, median 19.90, 95th percentile 21.50, 99th 25.00, longest 28.00
\x1b[32mINFO\x1b[0m larp_gpu::host: 50.00 fps, 20.00 ms/frame (2.10 ms preparing: copies 0.40 ms 12.00 MB; 1.10 ms on the GPU; 0.20 ms copying back 0.50 MB), 2500 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 250 frames: graphics queue 16.40 ms in 12 kinds, compute queue 1.20 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): pixel 456f02b5 3.100 (1.0, 3.100); layer: FSR FG 1.800 (1.0, 1.800); between lists 1.500 (10.0, 0.200); the draws of all pipelines: 2500
INFO larp_gpu::host: times between presents over 250 frames: shortest 17.90 ms, median 19.10, 95th percentile 20.80, 99th 23.00, longest 26.00
INFO larp_gpu::host: 52.00 fps, 19.23 ms/frame (2.00 ms preparing: copies 0.35 ms 11.00 MB; 1.00 ms on the GPU; 0.15 ms copying back 0.40 MB), 2600 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 250 frames: graphics queue 16.00 ms in 12 kinds, compute queue 1.00 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): pixel 456f02b5 2.900 (1.0, 2.900); layer: FSR FG 1.600 (1.0, 1.600); between lists 1.300 (10.0, 0.180); the draws of all pipelines: 2600
"""

SAMPLE_LOG_B = """\
INFO larp_gpu::host: times between presents over 300 frames: shortest 15.00 ms, median 16.30, 95th percentile 17.50, 99th 20.00, longest 22.00
INFO larp_gpu::host: 61.20 fps, 16.34 ms/frame (1.70 ms preparing: copies 0.30 ms 10.00 MB; 0.80 ms on the GPU; 0.10 ms copying back 0.30 MB), 2550 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 300 frames: graphics queue 13.50 ms in 10 kinds, compute queue 1.50 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): pixel 456f02b5 2.400 (1.0, 2.400); between lists: a submission sent and not begun, no wait put on the queue 1.100 (1.0, 1.100); between lists: a list the queue had and not begun, after layer: copies back behind the lists 0.900 (1.0, 0.900); between lists 2.000 (8.0, 0.300); the draws of all pipelines: 2550
"""


class ParseBenchTests(unittest.TestCase):
    def test_parses_ansi_filters_menu_draws_and_aggregates(self) -> None:
        m = parse_bench.parse_lines(SAMPLE_LOG_A.splitlines(), label="base", min_draws=400)
        self.assertEqual(m.label, "base")
        self.assertEqual(m.windows, 2)
        self.assertEqual(m.frames, 500)
        self.assertEqual(m.missing_frame_count_windows, 0)
        # 250 frames @ 20.00 ms + 250 frames @ 19.23 ms => 19.615 ms/frame => 50.98 fps
        self.assertAlmostEqual(m.avg_ms, 19.61, places=2)
        self.assertAlmostEqual(m.avg_fps, 50.98, places=2)
        self.assertAlmostEqual(m.mean_window_p99_ms, 24.0, places=2)
        self.assertAlmostEqual(m.worst_window_p99_ms, 25.0, places=2)
        self.assertAlmostEqual(m.approx_1pct_low_fps, 1000.0 / 24.0, places=2)
        self.assertAlmostEqual(m.gfx_ms, 16.2, places=2)
        self.assertAlmostEqual(m.cmp_ms, 1.1, places=2)
        self.assertTrue(m.fg_marked)
        self.assertAlmostEqual(m.fg_ms, 1.7, places=2)
        self.assertAlmostEqual(m.between_lists_ms, 1.4, places=3)
        self.assertEqual(m.top_passes[0].name, "pixel 456f02b5")
        self.assertAlmostEqual(m.top_passes[0].ms, 3.0, places=3)

    def test_low_draw_menu_window_before_and_after_gameplay_excluded(self) -> None:
        # Real-order fixture: menu window BEFORE gameplay and a 600-frame menu
        # window AFTER two 250-frame gameplay windows must not contaminate
        # interval percentiles, frame counts, or card-zone timings.
        log = """\
INFO larp_gpu::host: times between presents over 600 frames: shortest 8.00 ms, median 8.30, 95th percentile 9.00, 99th 10.00, longest 11.00
INFO larp_gpu::host: 120.00 fps, 8.33 ms/frame (0.50 ms preparing: copies 0.05 ms 0.10 MB; 0.10 ms on the GPU; 0.02 ms copying back 0.01 MB), 11 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 600 frames: graphics queue 1.20 ms in 2 kinds, compute queue 0.00 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): menu_pass 0.900 (1.0, 0.900); layer: FSR FG 0.200 (1.0, 0.200); between lists 0.100 (1.0, 0.100); the draws of all pipelines: 11
INFO larp_gpu::host: times between presents over 250 frames: shortest 18.00 ms, median 20.00, 95th percentile 22.00, 99th 25.00, longest 28.00
INFO larp_gpu::host: 50.00 fps, 20.00 ms/frame (2.00 ms preparing: copies 0.30 ms 10.00 MB; 1.00 ms on the GPU; 0.10 ms copying back 0.30 MB), 2500 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 250 frames: graphics queue 16.00 ms in 10 kinds, compute queue 1.50 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): world_pass 4.000 (1.0, 4.000); layer: FSR FG 2.000 (1.0, 2.000); between lists 1.200 (8.0, 0.200); the draws of all pipelines: 2500
INFO larp_gpu::host: times between presents over 250 frames: shortest 18.00 ms, median 20.00, 95th percentile 22.00, 99th 24.00, longest 27.00
INFO larp_gpu::host: 50.00 fps, 20.00 ms/frame (2.00 ms preparing: copies 0.30 ms 10.00 MB; 1.00 ms on the GPU; 0.10 ms copying back 0.30 MB), 2500 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 250 frames: graphics queue 16.00 ms in 10 kinds, compute queue 1.50 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): world_pass 4.000 (1.0, 4.000); layer: FSR FG 2.000 (1.0, 2.000); between lists 1.200 (8.0, 0.200); the draws of all pipelines: 2500
INFO larp_gpu::host: times between presents over 600 frames: shortest 100.00 ms, median 180.00, 95th percentile 220.00, 99th 250.00, longest 300.00
INFO larp_gpu::host: 120.00 fps, 8.33 ms/frame (0.50 ms preparing: copies 0.05 ms 0.10 MB; 0.10 ms on the GPU; 0.02 ms copying back 0.01 MB), 11 draws/frame
INFO larp_gpu::cardzones: the card's time by what ran (LARP_CARD_TIMES), per frame over 600 frames: graphics queue 1.20 ms in 2 kinds, compute queue 0.00 ms; the heaviest as ms a frame (stretches a frame, the longest stretch in ms): pause_menu 0.900 (1.0, 0.900); the draws of all pipelines: 11
"""
        m = parse_bench.parse_lines(log.splitlines(), label="world", min_draws=400)
        self.assertEqual(m.windows, 2)
        self.assertEqual(m.frames, 500)
        self.assertEqual(m.missing_frame_count_windows, 0)
        self.assertAlmostEqual(m.avg_fps, 50.0, places=2)
        self.assertAlmostEqual(m.mean_window_p95_ms, 22.0, places=2)
        self.assertAlmostEqual(m.mean_window_p99_ms, 24.5, places=2)
        self.assertAlmostEqual(m.approx_1pct_low_fps, round(1000.0 / 24.5, 2), places=2)
        self.assertAlmostEqual(m.gfx_ms, 16.0, places=2)
        self.assertAlmostEqual(m.cmp_ms, 1.5, places=2)
        self.assertAlmostEqual(m.fg_ms, 2.0, places=2)
        self.assertEqual([p.name for p in m.top_passes], ["world_pass", "layer: FSR FG"])

    def test_unequal_windows_use_frame_weighted_average(self) -> None:
        log = """\
INFO larp_gpu::host: times between presents over 250 frames: shortest 19.00 ms, median 20.00, 95th percentile 21.00, 99th 22.00, longest 23.00
INFO larp_gpu::host: 50.00 fps, 20.00 ms/frame (2.00 ms preparing: copies 0.30 ms 10.00 MB; 1.00 ms on the GPU; 0.10 ms copying back 0.30 MB), 2500 draws/frame
INFO larp_gpu::host: times between presents over 100 frames: shortest 9.50 ms, median 10.00, 95th percentile 10.50, 99th 11.00, longest 11.50
INFO larp_gpu::host: 100.00 fps, 10.00 ms/frame (1.00 ms preparing: copies 0.15 ms 5.00 MB; 0.50 ms on the GPU; 0.05 ms copying back 0.15 MB), 2500 draws/frame
"""
        m = parse_bench.parse_lines(log.splitlines(), label="unequal", min_draws=400)
        # 250 * 20 ms + 100 * 10 ms = 6000 ms across 350 frames => 17.14 ms/frame, 58.33 fps (not 75.00 fps)
        self.assertEqual(m.frames, 350)
        self.assertEqual(m.missing_frame_count_windows, 0)
        self.assertAlmostEqual(m.avg_ms, 17.14, places=2)
        self.assertAlmostEqual(m.avg_fps, 58.33, places=2)
        self.assertNotAlmostEqual(m.avg_fps, 75.0, places=1)

    def test_partial_missing_frame_counts_weights_counted_windows_and_reports(self) -> None:
        # First window starts mid-slice without an interval or card-zone line;
        # the remaining two windows have counts and must still be frame-weighted
        # rather than silently falling back to an unweighted arithmetic mean.
        log = """\
INFO larp_gpu::host: 25.00 fps, 40.00 ms/frame (4.00 ms preparing: copies 0.50 ms 10.00 MB; 2.00 ms on the GPU; 0.10 ms copying back 0.30 MB), 2500 draws/frame
INFO larp_gpu::host: times between presents over 250 frames: shortest 19.00 ms, median 20.00, 95th percentile 21.00, 99th 22.00, longest 23.00
INFO larp_gpu::host: 50.00 fps, 20.00 ms/frame (2.00 ms preparing: copies 0.30 ms 10.00 MB; 1.00 ms on the GPU; 0.10 ms copying back 0.30 MB), 2500 draws/frame
INFO larp_gpu::host: times between presents over 100 frames: shortest 9.50 ms, median 10.00, 95th percentile 10.50, 99th 11.00, longest 11.50
INFO larp_gpu::host: 100.00 fps, 10.00 ms/frame (1.00 ms preparing: copies 0.15 ms 5.00 MB; 0.50 ms on the GPU; 0.05 ms copying back 0.15 MB), 2500 draws/frame
"""
        m = parse_bench.parse_lines(log.splitlines(), label="partial", min_draws=400)
        self.assertEqual(m.windows, 3)
        self.assertEqual(m.frames, 350)
        self.assertEqual(m.missing_frame_count_windows, 1)
        self.assertAlmostEqual(m.avg_ms, 17.14, places=2)
        self.assertAlmostEqual(m.avg_fps, 58.33, places=2)
        md = parse_bench.render_markdown([m])
        self.assertIn("lacked paired frame counts on 1/3 windows", md)

    def test_proxy_fg_cost_when_unmarked(self) -> None:
        m = parse_bench.parse_lines(SAMPLE_LOG_B.splitlines(), label="cand", min_draws=400)
        self.assertFalse(m.fg_marked)
        self.assertAlmostEqual(m.fg_ms, 2.0, places=2)
        self.assertAlmostEqual(m.approx_1pct_low_fps, 50.0, places=2)

    def test_reads_utf16_bom_logs_and_renders_markdown_and_csv(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p1 = Path(tmp) / "base.log"
            p2 = Path(tmp) / "cand.log"
            out_json = Path(tmp) / "out.json"
            out_csv = Path(tmp) / "out.csv"

            p1.write_bytes(b"\xff\xfe" + SAMPLE_LOG_A.encode("utf-16-le"))
            p2.write_text(SAMPLE_LOG_B, encoding="utf-8-sig")

            rc = parse_bench.main(
                [str(p1), str(p2), "--json", str(out_json), "--csv", str(out_csv)]
            )
            self.assertEqual(rc, 0)

            data = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(len(data), 2)
            self.assertEqual(data[0]["label"], "base")
            self.assertEqual(data[1]["label"], "cand")

            csv_text = out_csv.read_text(encoding="utf-8")
            self.assertIn("label,windows,frames,missing_frame_count_windows,avg_fps", csv_text)
            self.assertIn(
                "approx_1pct_low_fps,mean_window_p50_ms,mean_window_p95_ms,mean_window_p99_ms,worst_window_p99_ms",
                csv_text,
            )
            self.assertIn("cand,1,300,0,61.2", csv_text)

            md = parse_bench.render_markdown(
                [parse_bench.parse_file(p1, min_draws=400), parse_bench.parse_file(p2, min_draws=400)]
            )
            self.assertIn("| Approx 1% Low |", md)
            self.assertIn("| base | 50.98 | base |", md)
            self.assertIn("| cand | 61.20 | +20.05% |", md)

    def test_raises_when_no_fps_lines_match(self) -> None:
        with self.assertRaises(ValueError):
            parse_bench.parse_lines(["INFO unrelated line"], label="empty", min_draws=400)

    def test_powershell_cli_contract_matches_larp_run(self) -> None:
        ps1 = (Path(__file__).resolve().parents[1] / "Invoke-LarpBench.ps1").read_text(
            encoding="utf-8"
        )
        self.assertIn("$args.Add('--execute')", ps1)
        self.assertIn("$args.Add('--console')", ps1)
        self.assertIn("$envMap['LARP_DATA_DIR'] = $DataDir", ps1)
        self.assertNotIn("'--profile'", ps1)
        self.assertNotIn("'--data'", ps1)
        self.assertNotIn("Get-Process -Name larp | Stop-Process", ps1)
        self.assertNotIn("warm_stamp changed", ps1)
        self.assertNotIn("pipeline library: flushed", ps1)
        self.assertNotIn("LARP_BENCH_MODE", ps1)
        self.assertNotIn("LARP_MONITOR", ps1)


if __name__ == "__main__":
    unittest.main()

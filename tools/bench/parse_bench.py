#!/usr/bin/env python3
"""Parse larp stderr logs into reproducible FPS, window-percentile, and GPU-pass reports.

Standard-library only (Python 3.9+). Supports UTF-8, UTF-16 (with BOM), and
ANSI-colored logs produced by ``larp.exe run``.

Note: ``times between presents`` only reports per-window percentiles, so
``mean_window_p50_ms`` / ``mean_window_p95_ms`` / ``mean_window_p99_ms`` are
frame-count-weighted means of those window percentiles (not global percentiles
across raw frame timestamps), and ``approx_1pct_low_fps`` is
``1000 / mean_window_p99_ms``.
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import re
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Iterable, List, Optional, Sequence, Tuple

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")

FPS_RE = re.compile(
    r"(?P<fps>\d+\.\d+) fps, (?P<ms>\d+\.\d+) ms/frame "
    r"\((?P<prep>\d+\.\d+) ms preparing: copies (?P<copy_ms>\d+\.\d+) ms "
    r"(?P<copy_mb>\d+\.\d+) MB; (?P<gpu_wait>\d+\.\d+) ms on the GPU; "
    r"(?P<back_ms>\d+\.\d+) ms copying back (?P<back_mb>\d+\.\d+) MB\), "
    r"(?P<draws>\d+) draws/frame"
)

INTERVAL_RE = re.compile(
    r"times between presents over (?P<frames>\d+) frames: "
    r"shortest (?P<min>\d+\.\d+) ms, median (?P<p50>\d+\.\d+), "
    r"95th percentile (?P<p95>\d+\.\d+), 99th (?P<p99>\d+\.\d+), "
    r"longest (?P<max>\d+\.\d+)"
)

CARDZONES_RE = re.compile(
    r"the card's time by what ran \(LARP_CARD_TIMES\), per frame over "
    r"(?P<frames>\d+) frames: graphics queue (?P<gfx>\d+\.\d+) ms in \d+ kinds, "
    r"compute queue (?P<cmp>\d+\.\d+) ms"
)

PASS_ENTRY_RE = re.compile(
    r"^(?P<name>.+?)\s+(?P<ms>\d+\.\d+)\s+\((?P<stretches>\d+\.\d+),\s*(?P<longest>\d+\.\d+)\)$"
)

FG_DIRECT_RE = re.compile(
    r"(?i)layer:\s*(FG\b|FSR FG|DLSS FG|MVFG|upscaler)|frame gen|dlssfg"
)

CARDZONES_MARKER = (
    "the heaviest as ms a frame (stretches a frame, the longest stretch in ms): "
)
CARDZONES_END = "; the draws of all pipelines"


@dataclass
class PassTiming:
    name: str
    ms: float


@dataclass
class RunMetrics:
    label: str
    windows: int
    frames: int
    avg_fps: float
    avg_ms: float
    prep_ms: float
    gpu_wait_ms: float
    avg_draws: float
    missing_frame_count_windows: int = 0
    approx_1pct_low_fps: Optional[float] = None
    mean_window_p50_ms: Optional[float] = None
    mean_window_p95_ms: Optional[float] = None
    mean_window_p99_ms: Optional[float] = None
    worst_window_p99_ms: Optional[float] = None
    gfx_ms: Optional[float] = None
    cmp_ms: Optional[float] = None
    fg_ms: Optional[float] = None
    fg_marked: bool = False
    between_lists_ms: Optional[float] = None
    top_passes: List[PassTiming] = field(default_factory=list)


def strip_ansi(text: str) -> str:
    return ANSI_RE.sub("", text)


def read_log_text(path: Path) -> str:
    raw = path.read_bytes()
    if raw.startswith(b"\xff\xfe"):
        return raw[2:].decode("utf-16-le", errors="replace")
    if raw.startswith(b"\xfe\xff"):
        return raw[2:].decode("utf-16-be", errors="replace")
    if raw.startswith(b"\xef\xbb\xbf"):
        return raw[3:].decode("utf-8", errors="replace")
    return raw.decode("utf-8", errors="replace")


def parse_lines(
    lines: Iterable[str],
    label: str = "run",
    min_draws: int = 0,
    top_n: int = 10,
) -> RunMetrics:
    # Real larp logs emit per-window lines in this order (crates/larp-gpu/src/host.rs):
    #   1. times between presents over N frames: ...      (INTERVAL_RE)
    #   2. X.X fps, Y.Y ms/frame (...), D draws/frame     (FPS_RE)
    #   3. the card's time by what ran (LARP_CARD_TIMES)  (CARDZONES_RE)
    # Buffer the pending interval line and pair it with the following FPS line so
    # min_draws filters all three lines for the same telemetry window.
    # Each accepted telemetry window: [fps, ms, prep, gpu_wait, draws, frames_or_0]
    fps_samples: List[List[float]] = []
    interval_samples: List[Tuple[int, float, float, float]] = []
    cz_samples: List[Tuple[int, float, float]] = []
    pass_weighted: dict[str, float] = {}
    total_cz_frames = 0
    pending_interval: Optional[Tuple[int, float, float, float]] = None
    window_accepted = False

    for raw_line in lines:
        line = strip_ansi(raw_line).strip()
        if not line:
            continue

        m = INTERVAL_RE.search(line)
        if m:
            pending_interval = (
                int(m.group("frames")),
                float(m.group("p50")),
                float(m.group("p95")),
                float(m.group("p99")),
            )
            continue

        m = FPS_RE.search(line)
        if m:
            draws = int(m.group("draws"))
            window_accepted = draws >= min_draws
            iv = pending_interval
            pending_interval = None
            if window_accepted:
                frames = 0.0
                if iv is not None:
                    interval_samples.append(iv)
                    frames = float(iv[0])
                fps_samples.append(
                    [
                        float(m.group("fps")),
                        float(m.group("ms")),
                        float(m.group("prep")),
                        float(m.group("gpu_wait")),
                        float(draws),
                        frames,
                    ]
                )
            continue

        m = CARDZONES_RE.search(line)
        if m:
            if not window_accepted:
                continue
            cf = int(m.group("frames"))
            cz_samples.append((cf, float(m.group("gfx")), float(m.group("cmp"))))
            total_cz_frames += cf
            if fps_samples and fps_samples[-1][5] == 0.0:
                fps_samples[-1][5] = float(cf)
            idx = line.find(CARDZONES_MARKER)
            if idx >= 0:
                rest = line[idx + len(CARDZONES_MARKER) :]
                end_idx = rest.find(CARDZONES_END)
                if end_idx >= 0:
                    rest = rest[:end_idx]
                for entry in rest.split("; "):
                    pm = PASS_ENTRY_RE.match(entry.strip())
                    if pm:
                        name = pm.group("name").strip()
                        val = float(pm.group("ms"))
                        pass_weighted[name] = pass_weighted.get(name, 0.0) + val * cf
            continue

    if not fps_samples:
        raise ValueError(f"No FPS lines found for '{label}' (min_draws={min_draws})")

    n = len(fps_samples)
    weighted = [s for s in fps_samples if s[5] > 0.0]
    missing_frame_count_windows = n - len(weighted)
    if weighted:
        total_w = sum(s[5] for s in weighted)
        avg_ms = sum(s[1] * s[5] for s in weighted) / total_w
        avg_fps = (1000.0 / avg_ms) if avg_ms > 0.0 else 0.0
        prep_ms = sum(s[2] * s[5] for s in weighted) / total_w
        gpu_wait_ms = sum(s[3] * s[5] for s in weighted) / total_w
        avg_draws = sum(s[4] * s[5] for s in weighted) / total_w
    else:
        avg_ms = sum(s[1] for s in fps_samples) / n
        avg_fps = sum(s[0] for s in fps_samples) / n
        prep_ms = sum(s[2] for s in fps_samples) / n
        gpu_wait_ms = sum(s[3] for s in fps_samples) / n
        avg_draws = sum(s[4] for s in fps_samples) / n

    total_frames = int(sum(s[5] for s in weighted))
    interval_frames = sum(s[0] for s in interval_samples)
    mean_window_p50_ms = mean_window_p95_ms = mean_window_p99_ms = None
    worst_window_p99_ms = approx_1pct_low_fps = None
    if interval_frames > 0:
        mean_window_p50_ms = sum(s[1] * s[0] for s in interval_samples) / interval_frames
        mean_window_p95_ms = sum(s[2] * s[0] for s in interval_samples) / interval_frames
        mean_window_p99_ms = sum(s[3] * s[0] for s in interval_samples) / interval_frames
        worst_window_p99_ms = max(s[3] for s in interval_samples)
        approx_1pct_low_fps = (
            (1000.0 / mean_window_p99_ms) if mean_window_p99_ms > 0.0 else 0.0
        )

    gfx_ms = cmp_ms = fg_ms = between_lists_ms = None
    fg_marked = False
    top_passes: List[PassTiming] = []

    if total_cz_frames > 0:
        gfx_ms = sum(s[1] * s[0] for s in cz_samples) / total_cz_frames
        cmp_ms = sum(s[2] * s[0] for s in cz_samples) / total_cz_frames
        all_passes = sorted(
            (PassTiming(name=k, ms=v / total_cz_frames) for k, v in pass_weighted.items()),
            key=lambda p: p.ms,
            reverse=True,
        )
        fg_direct = [p for p in all_passes if FG_DIRECT_RE.search(p.name)]
        if fg_direct:
            fg_ms = sum(p.ms for p in fg_direct)
            fg_marked = True
        else:
            no_wait = next(
                (
                    p.ms
                    for p in all_passes
                    if p.name
                    == "between lists: a submission sent and not begun, no wait put on the queue"
                ),
                None,
            )
            after_cb = next(
                (
                    p.ms
                    for p in all_passes
                    if p.name
                    == "between lists: a list the queue had and not begun, after layer: copies back behind the lists"
                ),
                None,
            )
            if no_wait is not None or after_cb is not None:
                fg_ms = (no_wait or 0.0) + (after_cb or 0.0)

        between_lists_ms = next(
            (p.ms for p in all_passes if p.name == "between lists"), None
        )
        top_passes = [
            p for p in all_passes if not p.name.startswith("between lists")
        ][:top_n]

    return RunMetrics(
        label=label,
        windows=n,
        frames=total_frames,
        avg_fps=round(avg_fps, 2),
        avg_ms=round(avg_ms, 2),
        prep_ms=round(prep_ms, 2),
        gpu_wait_ms=round(gpu_wait_ms, 2),
        avg_draws=round(avg_draws, 1),
        missing_frame_count_windows=missing_frame_count_windows,
        approx_1pct_low_fps=(
            round(approx_1pct_low_fps, 2) if approx_1pct_low_fps is not None else None
        ),
        mean_window_p50_ms=(
            round(mean_window_p50_ms, 2) if mean_window_p50_ms is not None else None
        ),
        mean_window_p95_ms=(
            round(mean_window_p95_ms, 2) if mean_window_p95_ms is not None else None
        ),
        mean_window_p99_ms=(
            round(mean_window_p99_ms, 2) if mean_window_p99_ms is not None else None
        ),
        worst_window_p99_ms=(
            round(worst_window_p99_ms, 2) if worst_window_p99_ms is not None else None
        ),
        gfx_ms=round(gfx_ms, 2) if gfx_ms is not None else None,
        cmp_ms=round(cmp_ms, 2) if cmp_ms is not None else None,
        fg_ms=round(fg_ms, 2) if fg_ms is not None else None,
        fg_marked=fg_marked,
        between_lists_ms=round(between_lists_ms, 3) if between_lists_ms is not None else None,
        top_passes=[PassTiming(name=p.name, ms=round(p.ms, 3)) for p in top_passes],
    )


def parse_file(path: Path, label: Optional[str] = None, min_draws: int = 0) -> RunMetrics:
    text = read_log_text(path)
    return parse_lines(
        text.splitlines(),
        label=label or path.stem,
        min_draws=min_draws,
    )


def _fmt(value: Optional[float], suffix: str = "", digits: int = 2) -> str:
    if value is None:
        return "-"
    return f"{value:.{digits}f}{suffix}"


def _missing_count_note(r: RunMetrics) -> Optional[str]:
    if r.missing_frame_count_windows <= 0:
        return None
    if r.missing_frame_count_windows >= r.windows:
        return (
            f"Note: {r.label} had no paired frame counts (0/{r.windows} windows); "
            "averages fell back to unweighted window means."
        )
    weighted_n = r.windows - r.missing_frame_count_windows
    return (
        f"Note: {r.label} lacked paired frame counts on "
        f"{r.missing_frame_count_windows}/{r.windows} windows; "
        f"averages are frame-weighted over the remaining {weighted_n} windows."
    )


def render_markdown(runs: Sequence[RunMetrics]) -> str:
    if not runs:
        return ""
    base_fps = runs[0].avg_fps
    lines = [
        "| Run | Avg FPS | vs Base | Approx 1% Low | Frame ms | CPU Prep | GPU Gfx | GPU Cmp | Draws |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    notes: List[str] = []
    for i, r in enumerate(runs):
        if i == 0 or base_fps <= 0:
            delta = "base"
        else:
            pct = ((r.avg_fps - base_fps) / base_fps) * 100.0
            delta = f"{pct:+.2f}%"
        lines.append(
            f"| {r.label} | {r.avg_fps:.2f} | {delta} | "
            f"{_fmt(r.approx_1pct_low_fps)} | {r.avg_ms:.2f} ms | {r.prep_ms:.2f} ms | "
            f"{_fmt(r.gfx_ms, ' ms')} | {_fmt(r.cmp_ms, ' ms')} | {r.avg_draws:,.0f} |"
        )
        note = _missing_count_note(r)
        if note:
            notes.append(note)
    if notes:
        lines.append("")
        lines.extend(notes)
    return "\n".join(lines) + "\n"


CSV_FIELDS = [
    "label",
    "windows",
    "frames",
    "missing_frame_count_windows",
    "avg_fps",
    "avg_ms",
    "prep_ms",
    "gpu_wait_ms",
    "approx_1pct_low_fps",
    "mean_window_p50_ms",
    "mean_window_p95_ms",
    "mean_window_p99_ms",
    "worst_window_p99_ms",
    "gfx_ms",
    "cmp_ms",
    "fg_ms",
    "between_lists_ms",
    "avg_draws",
]


def render_csv(runs: Sequence[RunMetrics]) -> str:
    buf = io.StringIO()
    writer = csv.DictWriter(buf, fieldnames=CSV_FIELDS, lineterminator="\n")
    writer.writeheader()
    for r in runs:
        d = asdict(r)
        writer.writerow({k: d.get(k, "") for k in CSV_FIELDS})
    return buf.getvalue()


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Parse larp benchmark logs into JSON, CSV, or Markdown tables."
    )
    parser.add_argument(
        "logs",
        nargs="+",
        type=Path,
        help="One or more larp stderr log files (the first is the baseline for deltas).",
    )
    parser.add_argument(
        "--min-draws",
        type=int,
        default=400,
        help="Minimum draws/frame to count as in-world gameplay (default: 400; 0 includes all).",
    )
    parser.add_argument("--json", type=Path, help="Write full JSON metrics to this file.")
    parser.add_argument("--csv", type=Path, help="Write CSV summary to this file.")
    parser.add_argument("--markdown", action="store_true", help="Print a Markdown comparison table.")
    args = parser.parse_args(argv)

    runs = [parse_file(p, min_draws=args.min_draws) for p in args.logs]
    for r in runs:
        note = _missing_count_note(r)
        if note:
            sys.stderr.write(note + "\n")

    if args.json:
        args.json.write_text(
            json.dumps([asdict(r) for r in runs], indent=2) + "\n", encoding="utf-8"
        )
    if args.csv:
        args.csv.write_text(render_csv(runs), encoding="utf-8")

    if args.markdown or (not args.json and not args.csv):
        sys.stdout.write(render_markdown(runs))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

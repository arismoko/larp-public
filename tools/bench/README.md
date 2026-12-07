# Portable Benchmark Harness (`tools/bench`)

Machine-agnostic Windows benchmark and A/B comparison scripts for `larp`. Works on any Windows 10/11 PC (AMD, NVIDIA, or Intel) with PowerShell 5.1+ or PowerShell 7+ and requires no external capture tools.

## Features

- **Zero hardcoded paths or global mutations:** launches `larp.exe run <exe> --execute --console <series-s|series-x>` directly with isolated per-run child environment variables (`LARP_DATA_DIR`, `LARP_INPUT_SCRIPT`, etc.) and only stops its own launched PID.
- **Automated world entry & repeatable camera motion:** uses `larp`'s built-in `LARP_INPUT_SCRIPT` (pressing `A` to load the latest save, followed by a steady right-stick camera pan, or a custom input script via `-InputScript`).
- **Save backup & restore:** optionally backs up your real saves once to `<OutDir>\save-backups\bench-orig-*` (or `-SaveBackupRoot`), copies a dedicated benchmark save before each run, and restores your saves in `finally` on normal exit or Ctrl+C. If PowerShell is forcibly killed or power is lost (bypassing `finally`), the backup remains intact and can be restored immediately with `-RestoreSave` (and is reused automatically on the next benchmark run).
- **Cold-compile protection:** waits up to `-CompileTimeoutSeconds` for `pipelines: every queued one is made` and performs a single clean warm retry if the initial pipeline hold outlasted the menu input script.
- **Built-in telemetry parsing:** pairs each `times between presents` line with its following `larp_gpu::host` FPS/CPU prep/draws line and `LARP_CARD_TIMES` line (matching `crates/larp-gpu/src/host.rs` emission order), computes frame-weighted averages across windows with paired counts (reporting any windows missing frame counts), `mean_window_p50_ms`/`p95`/`p99` and an approximate 1% low `1000 / mean_window_p99_ms` (not global percentiles from raw frame samples), GPU queue + top-10 heaviest passes, and optional screenshot mean-RGB black-screen checks.
- **Outputs:** writes JSON, CSV, and GitHub-ready Markdown tables.

## Quickstart

### 1. Single or Multi-Run Benchmark

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpBench.ps1 `
  -LarpExe "C:\path\to\larp.exe" `
  -GameDir "D:\path\to\title" `
  -Profile series-s `
  -Runs 2 `
  -MeasureSeconds 30 `
  -SettleSeconds 15 `
  -Label main-baseline `
  -OutDir .\bench-out
```

Add `-BenchSaveDir` and `-GameSavesDir` to reset to a deterministic benchmark save before every run while safely backing up and restoring your personal saves:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpBench.ps1 `
  -LarpExe "C:\path\to\larp.exe" `
  -GameExe "D:\path\to\title\game.exe" `
  -BenchSaveDir "D:\bench-save\saves" `
  -GameSavesDir "C:\path\to\larp\data\<title-id>\saves" `
  -Resolution 2560x1440 `
  -FrameRate 240 `
  -NoTearing:$false `
  -CaptureScreenshot `
  -Runs 2 `
  -Label my-test
```

Validate your arguments and generated input script without launching anything:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpBench.ps1 `
  -LarpExe "C:\path\to\larp.exe" -GameDir "D:\path\to\title" -DryRun
```

Restore your personal saves manually after a forced termination or power loss:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpBench.ps1 `
  -RestoreSave -GameSavesDir "C:\path\to\larp\data\<title-id>\saves" -OutDir .\bench-out
```

### 2. Build-vs-Build A/B Comparison

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpAB.ps1 `
  -LarpExeA "C:\builds\main\larp.exe" -LabelA main `
  -LarpExeB "C:\builds\pr\larp.exe"   -LabelB pr-candidate `
  -GameDir "D:\path\to\title" `
  -RunsPerConfig 2 `
  -OutDir .\bench-ab-out
```

### 3. Flag Matrix A/B Comparison

Edit `tools/bench/examples/ab-matrix.example.json` and run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\bench\Invoke-LarpAB.ps1 `
  -LarpExe "C:\path\to\larp.exe" `
  -GameDir "D:\path\to\title" `
  -ConfigFile tools\bench\examples\ab-matrix.example.json `
  -RunsPerConfig 2
```

### 4. Standalone Log Parser (Python 3.9+, Standard Library Only)

Parse any saved `larp` stderr logs (UTF-8, UTF-16 BOM, or ANSI-colored) on Windows or Linux into Markdown, CSV, or JSON:

```bash
python tools/bench/parse_bench.py base.log candidate.log --markdown --csv compare.csv --json compare.json
```

Run the parser unit tests:

```bash
python -m unittest discover -s tools/bench/tests -v
```

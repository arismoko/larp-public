# Portable Benchmark Harness (`tools/bench`)

Machine-agnostic Windows benchmark and A/B comparison scripts for `larp`. Works on any Windows 10/11 PC (AMD, NVIDIA, or Intel) with PowerShell 5.1+ or PowerShell 7+ and requires no external capture tools.

## Features

- **Zero hardcoded paths or global mutations:** launches `larp.exe run` directly with isolated per-run child environment variables.
- **Automated world entry & repeatable camera motion:** uses `larp`'s built-in `LARP_INPUT_SCRIPT` (pressing `A` to load the latest save, followed by a steady right-stick camera pan, or a custom input script / `LARP_BENCH_MODE` when supported).
- **Crash-safe save backup & restore:** optionally backs up your real saves once, copies a dedicated benchmark save before each run, and restores your saves in `finally` (with leftover-backup recovery if a previous run was interrupted).
- **Cold-compile protection:** detects `warm_stamp changed` / long pipeline compilation holds and automatically performs a single warm retry after pipelines flush so cold compiles do not skew FPS numbers.
- **Built-in telemetry parsing:** parses `larp_gpu::host` FPS/CPU prep/draws, `times between presents` (p50/p95/p99 and 1% low FPS), `LARP_CARD_TIMES` GPU queue + top-10 heaviest passes, and optional screenshot mean-RGB black-screen checks.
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

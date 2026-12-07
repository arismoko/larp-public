<#
.SYNOPSIS
  Portable, repeatable Windows benchmark runner for larp.

.DESCRIPTION
  Launches larp.exe directly with isolated per-run environment variables (never
  mutating system or shell settings), optionally swaps in a deterministic save
  with backup/restore (plus standalone -RestoreSave recovery), automates menu
  entry and optional camera pan via LARP_INPUT_SCRIPT, detects in-world
  gameplay, settles, measures a fixed window, and exports JSON, CSV, and
  Markdown summaries (FPS, frame-weighted mean window percentiles / approximate
  1% low, CPU prep, LARP_CARD_TIMES GPU queue & top-10 pass timings, optional
  screenshot check).

  Works on any Windows 10/11 PC (AMD, NVIDIA, or Intel) with PowerShell 5.1+
  or PowerShell 7+. Requires no external capture tools.
#>
[CmdletBinding()]
param(
  [string]$LarpExe = '',

  [string]$GameExe = '',
  [string]$GameDir = '',
  [ValidateSet('series-s', 'series-x', '')]
  [string]$Profile = 'series-s',

  [string]$DataDir = '',
  [string]$OutDir = '.\bench-out',
  [string]$Label = 'bench',

  [int]$Runs = 1,
  [int]$SettleSeconds = 15,
  [int]$MeasureSeconds = 30,
  [int]$MinDraws = 400,
  [int]$EnterTimeoutSeconds = 180,
  [int]$CompileTimeoutSeconds = 1500,

  [string]$Resolution = '',
  [ValidateSet('', 'borderless', 'fullscreen', 'windowed')]
  [string]$DisplayMode = '',
  [string]$Monitor = '',
  [int]$FrameRate = 0,
  [Nullable[bool]]$NoTearing = $null,
  [string]$UpscalerScale = '',
  [string]$FrameGen = '',
  [bool]$CardTimes = $true,
  [bool]$PerfOverlay = $false,

  [string]$InputScript = '',
  [int[]]$InputAt = @(18, 23, 28, 34, 40),
  [double]$PanStickX = 0.35,
  [double]$PanStickY = 0.0,
  [int]$PanStartSec = 0,

  [ValidateSet('', 'flythrough', 'drive')]
  [string]$BenchMode = '',
  [double]$BenchSpeed = 0.0,
  [double]$BenchTraffic = 1.0,
  [double]$BenchAltitude = 35.0,
  [string]$BenchWaypoints = '',

  [string]$BenchSaveDir = '',
  [string]$GameSavesDir = '',
  [string]$SaveBackupRoot = '',
  [switch]$SkipSaveBackupRestore,
  [switch]$RestoreSave,

  [switch]$CaptureScreenshot,
  [switch]$ForceClose,
  [switch]$DryRun,

  [hashtable]$EnvOverrides = @{},
  [string[]]$ExtraArgs = @(),
  [string]$SummaryOut = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Log([string]$Message = '') {
  [Console]::WriteLine($Message)
}

function Strip-Ansi([string]$Text) {
  return ($Text -replace '\x1b\[[0-9;]*m', '')
}

function Copy-DirClean([string]$Src, [string]$Dst) {
  if (-not (Test-Path -LiteralPath $Src)) {
    throw "Source directory not found: $Src"
  }
  if (Test-Path -LiteralPath $Dst) {
    Remove-Item -LiteralPath $Dst -Recurse -Force
  }
  $parent = Split-Path -Parent $Dst
  if ($parent -and -not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
  }
  Copy-Item -LiteralPath $Src -Destination $Dst -Recurse -Force
}

function Stop-LarpProcess {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$TargetPid
  )
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'SilentlyContinue'
  try {
    $procs = @(Get-Process -Id $TargetPid)
    if ($procs.Count -gt 0) {
      $procs | ForEach-Object { $null = $_.CloseMainWindow() }
      for ($i = 0; $i -lt 10; $i++) {
        $alive = @(Get-Process -Id $TargetPid)
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Seconds 1
      }
      Get-Process -Id $TargetPid | Stop-Process -Force
      for ($i = 0; $i -lt 5; $i++) {
        $alive = @(Get-Process -Id $TargetPid)
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Seconds 1
      }
    }
  } finally {
    $ErrorActionPreference = $prev
  }
}

function Assert-NoLarpRunning([switch]$AllowClose) {
  $existing = @(Get-Process -Name larp -ErrorAction SilentlyContinue)
  if ($existing.Count -gt 0) {
    if ($AllowClose) {
      Write-Log "Existing larp.exe detected (PID $($existing.Id -join ', ')); closing (-ForceClose)..."
      foreach ($p in $existing) {
        Stop-LarpProcess -TargetPid $p.Id
      }
    } else {
      throw "Refusing to launch: larp.exe is already running (PID $($existing.Id -join ', ')). Close it first or pass -ForceClose."
    }
  }
}

function Get-HardwareSummary {
  $gpu = 'unknown'; $driver = 'unknown'; $cpu = 'unknown'; $ramGb = $null; $os = 'Windows'
  try {
    $vc = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -and $_.Name -notmatch 'Basic Display|Virtual|Remote|Indirect' } |
      Select-Object -First 1
    if ($vc) { $gpu = $vc.Name; $driver = $vc.DriverVersion }
    $pr = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pr) { $cpu = $pr.Name.Trim() }
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cs -and $cs.TotalPhysicalMemory) { $ramGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) }
    $osObj = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($osObj) { $os = "$($osObj.Caption) (build $($osObj.BuildNumber))" }
  } catch { }
  return [pscustomobject]@{
    Gpu    = $gpu
    Driver = $driver
    Cpu    = $cpu
    RamGb  = $ramGb
    Os     = $os
  }
}

function Resolve-TargetScreen([string]$Spec) {
  if (-not $Spec) { return $null }
  Add-Type -AssemblyName System.Windows.Forms
  $screens = [System.Windows.Forms.Screen]::AllScreens
  if ($Spec -match '^(?i)(secondary|virtual|non-primary)$') {
    return ($screens | Where-Object { -not $_.Primary } | Select-Object -First 1)
  }
  if ($Spec -match '^\d+$') {
    $idx = [int]$Spec - 1
    if ($idx -ge 0 -and $idx -lt $screens.Count) { return $screens[$idx] }
    return $null
  }
  return ($screens | Where-Object { $_.DeviceName -like "*$Spec*" } | Select-Object -First 1)
}

function Move-WindowToScreen([int]$ProcessId, $Screen) {
  if ($null -eq $Screen) { return $false }
  if (-not ('LarpBenchWin32' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class LarpBenchWin32 {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll", SetLastError = true)]
  public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
  [DllImport("user32.dll", SetLastError = true)]
  public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
}
"@
  }
  $SWP_NOZORDER = 0x0004
  $SWP_NOACTIVATE = 0x0010
  $b = $Screen.Bounds
  for ($i = 0; $i -lt 40; $i++) {
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    $proc.Refresh()
    if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
      $null = [LarpBenchWin32]::SetWindowPos(
        $proc.MainWindowHandle, [IntPtr]::Zero, $b.X, $b.Y, $b.Width, $b.Height,
        $SWP_NOZORDER -bor $SWP_NOACTIVATE
      )
      return $true
    }
    Start-Sleep -Milliseconds 250
  }
  return $false
}

function Save-WindowScreenshot([int]$ProcessId, [string]$OutPath) {
  try {
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($proc) {
      $proc.Refresh()
      if ($proc.MainWindowHandle -ne [IntPtr]::Zero -and ('LarpBenchWin32' -as [type])) {
        $rect = New-Object LarpBenchWin32+RECT
        if ([LarpBenchWin32]::GetWindowRect($proc.MainWindowHandle, [ref]$rect)) {
          $w = $rect.Right - $rect.Left
          $h = $rect.Bottom - $rect.Top
          if ($w -gt 64 -and $h -gt 64) {
            $bounds = New-Object System.Drawing.Rectangle($rect.Left, $rect.Top, $w, $h)
          }
        }
      }
    }
    $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
    $gfx.Dispose()
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)

    $sumR = 0L; $sumG = 0L; $sumB = 0L; $n = 0
    $stepY = [math]::Max(1, [int](($bmp.Height - 40) / 20))
    $stepX = [math]::Max(1, [int](($bmp.Width - 40) / 20))
    for ($y = 20; $y -lt ($bmp.Height - 20); $y += $stepY) {
      for ($x = 20; $x -lt ($bmp.Width - 20); $x += $stepX) {
        $c = $bmp.GetPixel($x, $y)
        $sumR += $c.R; $sumG += $c.G; $sumB += $c.B; $n++
      }
    }
    $bmp.Dispose()
    if ($n -eq 0) { return $null }
    return [pscustomobject]@{
      Path  = $OutPath
      MeanR = [math]::Round($sumR / $n, 1)
      MeanG = [math]::Round($sumG / $n, 1)
      MeanB = [math]::Round($sumB / $n, 1)
    }
  } catch {
    Write-Log "Warning: screenshot capture failed: $($_.Exception.Message)"
    return $null
  }
}

function Resolve-TargetExe {
  if ($GameExe) {
    return (Resolve-Path -LiteralPath $GameExe).Path
  }
  if ($GameDir) {
    $candidates = @(Get-ChildItem -LiteralPath $GameDir -Filter '*.exe' -File -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -notmatch '^(?i)(larp|crash|unins|setup|redist)' } |
      Sort-Object Length -Descending)
    if ($candidates.Count -gt 0) {
      return $candidates[0].FullName
    }
    throw "No title executable found under -GameDir '$GameDir'. Pass -GameExe explicitly."
  }
  throw "Either -GameExe or -GameDir must be specified."
}

function Build-RunEnv([string]$GeneratedInputPath) {
  $envMap = [ordered]@{}
  if ($DataDir) { $envMap['LARP_DATA_DIR'] = $DataDir }
  $envMap['LARP_INPUT_SCRIPT'] = $GeneratedInputPath
  $envMap['LARP_CARD_TIMES']   = if ($CardTimes) { '1' } else { '0' }
  if ($PerfOverlay) { $envMap['LARP_PERF_OVERLAY'] = '1' }
  if ($Resolution)  { $envMap['LARP_RESOLUTION']   = $Resolution }
  if ($DisplayMode) { $envMap['LARP_DISPLAY_MODE'] = $DisplayMode }
  if ($Monitor)     { $envMap['LARP_MONITOR']      = $Monitor }
  if ($FrameRate -gt 0) { $envMap['LARP_FRAME_RATE'] = [string]$FrameRate }
  if ($null -ne $NoTearing) { $envMap['LARP_NO_TEARING'] = if ($NoTearing) { '1' } else { '0' } }
  if ($UpscalerScale) { $envMap['LARP_UPSCALER_SCALE'] = $UpscalerScale }
  if ($FrameGen)      { $envMap['LARP_FRAME_GENERATION'] = $FrameGen }
  if ($BenchMode) {
    $envMap['LARP_BENCH_MODE']    = $BenchMode
    $envMap['LARP_BENCH_TRAFFIC'] = [string]$BenchTraffic
    if ($BenchSpeed -gt 0.0) { $envMap['LARP_BENCH_SPEED'] = [string]$BenchSpeed }
    if ($BenchMode -eq 'flythrough') { $envMap['LARP_BENCH_ALTITUDE'] = [string]$BenchAltitude }
    if ($BenchWaypoints) { $envMap['LARP_BENCH_WAYPOINTS'] = $BenchWaypoints }
  }
  foreach ($k in ($EnvOverrides.Keys | Sort-Object)) {
    $envMap[$k] = [string]$EnvOverrides[$k]
  }
  return $envMap
}

function Build-LarpArgs([string]$ResolvedGameExe) {
  $args = New-Object System.Collections.Generic.List[string]
  $args.Add('run')
  $args.Add($ResolvedGameExe)
  $args.Add('--execute')
  if ($Profile) {
    $args.Add('--console')
    $args.Add($Profile)
  }
  foreach ($a in $ExtraArgs) {
    $args.Add($a)
  }
  return $args.ToArray()
}

function Parse-LogSlice([string[]]$SliceLines, [int]$RunIdx, [double]$HoldEndSec, [string]$RawPath) {
  $fpsSamples = @()
  $intervalSamples = @()
  $czSamples = @()
  $passWeightedMs = @{}
  $totalCzFrames = 0
  $benchSpeeds = @()
  $benchMaxDist = $null
  $windowAccepted = ($MinDraws -le 0)

  foreach ($line in $SliceLines) {
    if ($line -match '(?<fps>\d+\.\d+) fps, (?<ms>\d+\.\d+) ms/frame \((?<prep>\d+\.\d+) ms preparing: copies (?<copy_ms>\d+\.\d+) ms (?<copy_mb>\d+\.\d+) MB; (?<gpu_wait>\d+\.\d+) ms on the GPU; (?<back_ms>\d+\.\d+) ms copying back (?<back_mb>\d+\.\d+) MB\), (?<draws>\d+) draws/frame') {
      $draws = [int]$Matches['draws']
      $windowAccepted = ($draws -ge $MinDraws)
      if ($windowAccepted) {
        $fpsSamples += [pscustomobject]@{
          Fps     = [double]$Matches['fps']
          Ms      = [double]$Matches['ms']
          PrepMs  = [double]$Matches['prep']
          GpuWait = [double]$Matches['gpu_wait']
          Draws   = $draws
          Frames  = 0
        }
      }
    } elseif ($line -match 'times between presents over (?<frames>\d+) frames: shortest (?<min>\d+\.\d+) ms, median (?<p50>\d+\.\d+), 95th percentile (?<p95>\d+\.\d+), 99th (?<p99>\d+\.\d+), longest (?<max>\d+\.\d+)') {
      if (-not $windowAccepted) { continue }
      $fr = [int]$Matches['frames']
      $intervalSamples += [pscustomobject]@{
        Frames = $fr
        P50    = [double]$Matches['p50']
        P95    = [double]$Matches['p95']
        P99    = [double]$Matches['p99']
      }
      if ($fpsSamples.Count -gt 0 -and $fpsSamples[$fpsSamples.Count - 1].Frames -eq 0) {
        $fpsSamples[$fpsSamples.Count - 1].Frames = $fr
      }
    } elseif ($line -match "the card's time by what ran \(LARP_CARD_TIMES\), per frame over (?<frames>\d+) frames: graphics queue (?<gfx>\d+\.\d+) ms in \d+ kinds, compute queue (?<cmp>\d+\.\d+) ms") {
      if (-not $windowAccepted) { continue }
      $cf = [int]$Matches['frames']
      $czSamples += [pscustomobject]@{
        Frames = $cf
        GfxMs  = [double]$Matches['gfx']
        CmpMs  = [double]$Matches['cmp']
      }
      $totalCzFrames += $cf
      if ($fpsSamples.Count -gt 0 -and $fpsSamples[$fpsSamples.Count - 1].Frames -eq 0) {
        $fpsSamples[$fpsSamples.Count - 1].Frames = $cf
      }
      $marker = 'the heaviest as ms a frame (stretches a frame, the longest stretch in ms): '
      $idx = $line.IndexOf($marker)
      if ($idx -ge 0) {
        $rest = $line.Substring($idx + $marker.Length)
        $endIdx = $rest.IndexOf('; the draws of all pipelines')
        if ($endIdx -ge 0) { $rest = $rest.Substring(0, $endIdx) }
        foreach ($entry in ($rest -split '; ')) {
          if ($entry -match '^(?<name>.+?)\s+(?<ms>\d+\.\d+)\s+\((?<stretches>\d+\.\d+),\s*(?<longest>\d+\.\d+)\)$') {
            $nm = $Matches['name'].Trim()
            $val = [double]$Matches['ms']
            if (-not $passWeightedMs.ContainsKey($nm)) { $passWeightedMs[$nm] = 0.0 }
            $passWeightedMs[$nm] += $val * $cf
          }
        }
      }
    } elseif ($line -match '\[bench-drive\]') {
      if ($line -match 'speed=([0-9]+(?:\.[0-9]+)?)\s*km/h') { $benchSpeeds += [double]$Matches[1] }
      if ($line -match 'dist=([0-9]+(?:\.[0-9]+)?)\s*m') {
        $d = [double]$Matches[1]
        if ($null -eq $benchMaxDist -or $d -gt $benchMaxDist) { $benchMaxDist = $d }
      }
    }
  }

  if ($fpsSamples.Count -eq 0) {
    throw "No FPS lines captured in measurement window ($($SliceLines.Count) lines)"
  }

  $allWeighted = (@($fpsSamples | Where-Object { $_.Frames -le 0 }).Count -eq 0)
  if ($allWeighted) {
    $totalW   = ($fpsSamples | Measure-Object -Property Frames -Sum).Sum
    $avgMs    = (($fpsSamples | ForEach-Object { $_.Ms * $_.Frames } | Measure-Object -Sum).Sum) / $totalW
    $avgFps   = if ($avgMs -gt 0.0) { 1000.0 / $avgMs } else { 0.0 }
    $avgPrep  = (($fpsSamples | ForEach-Object { $_.PrepMs * $_.Frames } | Measure-Object -Sum).Sum) / $totalW
    $avgDraws = (($fpsSamples | ForEach-Object { $_.Draws * $_.Frames } | Measure-Object -Sum).Sum) / $totalW
  } else {
    $avgFps   = ($fpsSamples | Measure-Object -Property Fps -Average).Average
    $avgMs    = ($fpsSamples | Measure-Object -Property Ms -Average).Average
    $avgPrep  = ($fpsSamples | Measure-Object -Property PrepMs -Average).Average
    $avgDraws = ($fpsSamples | Measure-Object -Property Draws -Average).Average
  }
  $totalFrames = ($intervalSamples | Measure-Object -Property Frames -Sum).Sum

  $p50Ms = $null; $p95Ms = $null; $p99Ms = $null; $worstP99 = $null; $onePctLow = $null
  if ($intervalSamples.Count -gt 0 -and $totalFrames -gt 0) {
    $p50Ms = (($intervalSamples | ForEach-Object { $_.P50 * $_.Frames } | Measure-Object -Sum).Sum) / $totalFrames
    $p95Ms = (($intervalSamples | ForEach-Object { $_.P95 * $_.Frames } | Measure-Object -Sum).Sum) / $totalFrames
    $p99Ms = (($intervalSamples | ForEach-Object { $_.P99 * $_.Frames } | Measure-Object -Sum).Sum) / $totalFrames
    $worstP99 = ($intervalSamples | Measure-Object -Property P99 -Maximum).Maximum
    $onePctLow = if ($p99Ms -gt 0) { 1000.0 / $p99Ms } else { 0.0 }
  }

  $gfxMs = $null; $cmpMs = $null; $fgMs = $null; $fgMarked = $false; $betweenListsMs = $null
  $topPasses = @()
  if ($totalCzFrames -gt 0) {
    $gfxMs = (($czSamples | ForEach-Object { $_.GfxMs * $_.Frames } | Measure-Object -Sum).Sum) / $totalCzFrames
    $cmpMs = (($czSamples | ForEach-Object { $_.CmpMs * $_.Frames } | Measure-Object -Sum).Sum) / $totalCzFrames
    $passes = @()
    foreach ($k in $passWeightedMs.Keys) {
      $passes += [pscustomobject]@{ Name = $k; Ms = [math]::Round($passWeightedMs[$k] / $totalCzFrames, 3) }
    }
    $passes = @($passes | Sort-Object Ms -Descending)

    $fgDirect = @($passes | Where-Object { $_.Name -match '(?i)layer:\s*(FG\b|FSR FG|DLSS FG|MVFG|upscaler)|frame gen|dlssfg' })
    if ($fgDirect.Count -gt 0) {
      $fgMs = ($fgDirect | Measure-Object -Property Ms -Sum).Sum
      $fgMarked = $true
    } else {
      $nw = ($passes | Where-Object { $_.Name -eq 'between lists: a submission sent and not begun, no wait put on the queue' } | Select-Object -First 1)
      $cb = ($passes | Where-Object { $_.Name -eq 'between lists: a list the queue had and not begun, after layer: copies back behind the lists' } | Select-Object -First 1)
      if ($nw -or $cb) {
        $fgMs = (if ($nw) { $nw.Ms } else { 0.0 }) + (if ($cb) { $cb.Ms } else { 0.0 })
      }
    }
    $bl = $passes | Where-Object { $_.Name -eq 'between lists' } | Select-Object -First 1
    if ($bl) { $betweenListsMs = $bl.Ms }
    $topPasses = @($passes | Where-Object { $_.Name -notlike 'between lists*' } | Select-Object -First 10)
  }

  return [pscustomobject]@{
    Run              = $RunIdx
    Windows          = $fpsSamples.Count
    Frames           = $totalFrames
    AvgFps           = [math]::Round($avgFps, 2)
    AvgMs            = [math]::Round($avgMs, 2)
    PrepMs           = [math]::Round($avgPrep, 2)
    ApproxOnePctLow  = if ($null -ne $onePctLow) { [math]::Round($onePctLow, 2) } else { $null }
    MeanWindowP50Ms  = if ($null -ne $p50Ms) { [math]::Round($p50Ms, 2) } else { $null }
    MeanWindowP95Ms  = if ($null -ne $p95Ms) { [math]::Round($p95Ms, 2) } else { $null }
    MeanWindowP99Ms  = if ($null -ne $p99Ms) { [math]::Round($p99Ms, 2) } else { $null }
    WorstWindowP99Ms = if ($null -ne $worstP99) { [math]::Round($worstP99, 2) } else { $null }
    GfxMs            = if ($null -ne $gfxMs) { [math]::Round($gfxMs, 2) } else { $null }
    CmpMs            = if ($null -ne $cmpMs) { [math]::Round($cmpMs, 2) } else { $null }
    FgMs             = if ($null -ne $fgMs) { [math]::Round($fgMs, 2) } else { $null }
    FgMarked         = $fgMarked
    BetweenListsMs   = $betweenListsMs
    Draws            = [math]::Round($avgDraws, 1)
    HoldEndSec       = $HoldEndSec
    TopPasses        = $topPasses
    BenchSpeedKmh    = if ($benchSpeeds.Count -gt 0) { [math]::Round(($benchSpeeds | Measure-Object -Average).Average, 1) } else { $null }
    BenchDistM       = if ($null -ne $benchMaxDist) { [math]::Round($benchMaxDist, 1) } else { $null }
    RawSlice         = $RawPath
  }
}

# --- Standalone save recovery ---
if ($RestoreSave) {
  if (-not $GameSavesDir) {
    throw "-RestoreSave requires -GameSavesDir."
  }
  $resolvedOutDir = if (Test-Path -LiteralPath $OutDir) { (Resolve-Path -LiteralPath $OutDir).Path } else { $OutDir }
  $backupRoot = if ($SaveBackupRoot) { $SaveBackupRoot } else { Join-Path $resolvedOutDir 'save-backups' }
  if (-not (Test-Path -LiteralPath $backupRoot)) {
    throw "No save backup directory found at: $backupRoot"
  }
  $latestBackup = Get-ChildItem -LiteralPath $backupRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'bench-orig-*' -or $_.Name -like 'bench-ab-orig-*' } |
    Sort-Object CreationTime -Descending |
    Select-Object -First 1
  if (-not $latestBackup) {
    throw "No pending save backup (bench-orig-* / bench-ab-orig-*) found in: $backupRoot"
  }
  Copy-DirClean -Src $latestBackup.FullName -Dst $GameSavesDir
  Remove-Item -LiteralPath $latestBackup.FullName -Recurse -Force -ErrorAction SilentlyContinue
  Write-Log "Restored user saves from $($latestBackup.FullName) to $GameSavesDir"
  return
}

# --- Main setup ---
if (-not $LarpExe) {
  throw "-LarpExe is required unless -RestoreSave is specified."
}
if (-not $DryRun) {
  if (-not (Test-Path -LiteralPath $LarpExe)) { throw "larp.exe not found: $LarpExe" }
  $resolvedLarp = (Resolve-Path -LiteralPath $LarpExe).Path
  $resolvedGame = Resolve-TargetExe
} else {
  $resolvedLarp = $LarpExe
  $resolvedGame = if ($GameExe) { $GameExe } elseif ($GameDir) { Join-Path $GameDir '<title>.exe' } else { '<title>.exe' }
}

if (-not (Test-Path -LiteralPath $OutDir)) {
  New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$resolvedOutDir = (Resolve-Path -LiteralPath $OutDir).Path

# Generate or validate LARP_INPUT_SCRIPT
$effectiveInputScript = $InputScript
if (-not $effectiveInputScript) {
  $effectiveInputScript = Join-Path $resolvedOutDir "$Label-input.txt"
  $inputLines = @('# Auto-generated by Invoke-LarpBench.ps1')
  foreach ($sec in $InputAt) {
    $inputLines += "${sec}s press A 200"
  }
  if (-not $BenchMode -and ($PanStickX -ne 0.0 -or $PanStickY -ne 0.0)) {
    $maxInput = ($InputAt | Measure-Object -Maximum).Maximum
    $panAt = if ($PanStartSec -gt 0) { $PanStartSec } else { $maxInput + 2 }
    $sx = $PanStickX.ToString('0.###', [System.Globalization.CultureInfo]::InvariantCulture)
    $sy = $PanStickY.ToString('0.###', [System.Globalization.CultureInfo]::InvariantCulture)
    $inputLines += "${panAt}s stick r $sx $sy"
  }
  Set-Content -LiteralPath $effectiveInputScript -Value $inputLines -Encoding Ascii
}

$runEnv = Build-RunEnv -GeneratedInputPath $effectiveInputScript
$larpArgs = Build-LarpArgs -ResolvedGameExe $resolvedGame
$hw = Get-HardwareSummary

if ($DryRun) {
  Write-Log "=== DRY RUN ==="
  Write-Log "LarpExe:     $resolvedLarp"
  Write-Log "Args:        $($larpArgs -join ' ')"
  Write-Log "InputScript: $effectiveInputScript"
  Write-Log "Hardware:    $($hw.Gpu) (driver $($hw.Driver)) | $($hw.Cpu) | $($hw.RamGb) GB | $($hw.Os)"
  Write-Log "Environment:"
  foreach ($k in $runEnv.Keys) { Write-Log "  $k=$($runEnv[$k])" }
  return
}

Assert-NoLarpRunning -AllowClose:$ForceClose

$useBenchSave = ($BenchSaveDir -ne '' -and $GameSavesDir -ne '')
$saveBackupDir = $null
if ($useBenchSave -and -not $SkipSaveBackupRestore) {
  if (-not (Test-Path -LiteralPath $BenchSaveDir)) { throw "BenchSaveDir not found: $BenchSaveDir" }
  $backupRoot = if ($SaveBackupRoot) { $SaveBackupRoot } else { Join-Path $resolvedOutDir 'save-backups' }
  if (-not (Test-Path -LiteralPath $backupRoot)) { New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null }
  $leftover = Get-ChildItem -LiteralPath $backupRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'bench-orig-*' } |
    Sort-Object CreationTime -Descending |
    Select-Object -First 1
  if ($leftover) {
    $saveBackupDir = $leftover.FullName
    Write-Log "Reusing leftover save backup from interrupted run: $saveBackupDir"
  } elseif (Test-Path -LiteralPath $GameSavesDir) {
    $saveBackupDir = Join-Path $backupRoot ("bench-orig-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Copy-DirClean -Src $GameSavesDir -Dst $saveBackupDir
    Write-Log "Backed up user saves to $saveBackupDir"
  }
}

$targetScreen = if ($Monitor) { Resolve-TargetScreen $Monitor } else { $null }

function Invoke-SingleRun([int]$RunIdx, [switch]$IsWarmRetry) {
  if ($useBenchSave) {
    Copy-DirClean -Src $BenchSaveDir -Dst $GameSavesDir
  }

  $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
  $errLog = Join-Path $resolvedOutDir "$Label-$ts-r$RunIdx.stderr.log"
  $outLog = Join-Path $resolvedOutDir "$Label-$ts-r$RunIdx.stdout.log"

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $resolvedLarp
  $psi.Arguments = (($larpArgs | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join ' ')
  $psi.WorkingDirectory = Split-Path -Parent $resolvedLarp
  $psi.UseShellExecute = $false
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardOutput = $true
  foreach ($k in $runEnv.Keys) {
    $psi.Environment[$k] = $runEnv[$k]
  }

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi

  $didWarmRetry = $false
  $errWriter = $null; $outWriter = $null
  try {
    $t0 = Get-Date
    Write-Log "=== Run $RunIdx`: launching $($psi.FileName) ($Label, Settle=${SettleSeconds}s, Measure=${MeasureSeconds}s, CardTimes=$CardTimes) ==="
    $null = $proc.Start()

    $errWriter = [System.IO.StreamWriter]::new($errLog, $false, [System.Text.UTF8Encoding]::new($false))
    $outWriter = [System.IO.StreamWriter]::new($outLog, $false, [System.Text.UTF8Encoding]::new($false))
    $errWriter.AutoFlush = $true
    $outWriter.AutoFlush = $true

    $errTask = $proc.StandardError.BaseStream.CopyToAsync($errWriter.BaseStream)
    $outTask = $proc.StandardOutput.BaseStream.CopyToAsync($outWriter.BaseStream)

    if ($targetScreen -and -not $targetScreen.Primary) {
      $null = Move-WindowToScreen -ProcessId $proc.Id -Screen $targetScreen
    }

    $holdEndSec = $null
    $warmChanged = $false
    $inWorldAt = $null
    $lastDraws = 0
    $lastFps = 0.0
    $deadline = (Get-Date).AddSeconds($EnterTimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
      Start-Sleep -Seconds 2
      if ($proc.HasExited) { throw "larp.exe exited (code $($proc.ExitCode)) before entering world" }
      if (-not (Test-Path -LiteralPath $errLog)) { continue }
      $raw = Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue
      if (-not $raw) { continue }

      if (-not $warmChanged -and ($raw | Where-Object { $_ -like '*warm_stamp changed*' } | Select-Object -First 1)) {
        if ($IsWarmRetry) { throw "Warm relaunch still logged 'warm_stamp changed'" }
        $warmChanged = $true
        Write-Log "Cold compile detected (warm_stamp changed); extending timeout to ${CompileTimeoutSeconds}s..."
        $deadline = (Get-Date).AddSeconds($CompileTimeoutSeconds)
      }

      if ($null -eq $holdEndSec) {
        $h = $raw | Where-Object { $_ -like '*every queued one is made*' } | Select-Object -First 1
        if ($h) {
          $holdEndSec = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
          Write-Log "Menu hold ended at +${holdEndSec}s"
          $maxInput = ($InputAt | Measure-Object -Maximum).Maximum
          if (-not $IsWarmRetry -and ($holdEndSec -ge ($maxInput - 1) -or ($warmChanged -and $holdEndSec -ge 15.0))) {
            Write-Log "Waiting up to 120s for pipeline library flush before warm retry..."
            $flushDeadline = (Get-Date).AddSeconds(120)
            while ((Get-Date) -lt $flushDeadline -and -not $proc.HasExited) {
              $fRaw = Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue
              if ($fRaw | Where-Object { (Strip-Ansi $_) -match 'pipeline library: flushed.*domain="graphics"' } | Select-Object -First 1) {
                Start-Sleep -Seconds 10
                break
              }
              Start-Sleep -Seconds 2
            }
            $didWarmRetry = $true
            break
          }
          $enterCap = (Get-Date).AddSeconds($EnterTimeoutSeconds)
          if ($deadline -gt $enterCap) { $deadline = $enterCap }
        }
      }

      $fpsLines = $raw | Where-Object { $_ -like '*fps, *draws/frame*' }
      if ($fpsLines) {
        $last = Strip-Ansi ($fpsLines | Select-Object -Last 1)
        if ($last -match '(?<fps>\d+\.\d+) fps,.*?(?<draws>\d+) draws/frame') {
          $lastFps = [double]$Matches['fps']
          $lastDraws = [int]$Matches['draws']
          if ($lastDraws -ge $MinDraws) {
            $inWorldAt = Get-Date
            Write-Log ("Entered world at +{0}s ({1} draws/frame, {2} fps)" -f [math]::Round(($inWorldAt - $t0).TotalSeconds, 1), $lastDraws, $lastFps)
            break
          }
        }
      }
    }

    if ($didWarmRetry) {
      Stop-LarpProcess -TargetPid $proc.Id
      Start-Sleep -Seconds 2
      return (Invoke-SingleRun -RunIdx $RunIdx -IsWarmRetry)
    }

    if ($null -eq $inWorldAt) {
      throw "Timed out waiting for world entry (last: $lastDraws draws/frame, $lastFps fps)"
    }

    Write-Log "Settling for ${SettleSeconds}s..."
    Start-Sleep -Seconds $SettleSeconds
    if ($proc.HasExited) { throw "larp.exe exited during settle phase" }

    $shotInfo = $null
    if ($CaptureScreenshot) {
      $shotPath = Join-Path $resolvedOutDir "$Label-$ts-r$RunIdx.png"
      $shotInfo = Save-WindowScreenshot -ProcessId $proc.Id -OutPath $shotPath
      if ($shotInfo) {
        Write-Log ("Screenshot saved: {0} (mean RGB={1},{2},{3})" -f $shotInfo.Path, $shotInfo.MeanR, $shotInfo.MeanG, $shotInfo.MeanB)
      }
    }

    $startCount = @(Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue).Count
    Write-Log "Measuring for ${MeasureSeconds}s (from log line $startCount)..."
    Start-Sleep -Seconds $MeasureSeconds
    if ($proc.HasExited) { throw "larp.exe exited during measurement phase" }

    $allLines = @(Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue)
    if ($allLines.Count -le $startCount) {
      throw "No new log lines written during measurement window"
    }
    $slice = @($allLines[$startCount..($allLines.Count - 1)] | ForEach-Object { Strip-Ansi $_ })
    $slicePath = Join-Path $resolvedOutDir "$Label-$ts-r$RunIdx.slice.log"
    $slice | Set-Content -LiteralPath $slicePath -Encoding UTF8

    $parsed = Parse-LogSlice -SliceLines $slice -RunIdx $RunIdx -HoldEndSec ([double](if ($null -ne $holdEndSec) { $holdEndSec } else { 0.0 })) -RawPath $slicePath
    if ($shotInfo) {
      $parsed | Add-Member -NotePropertyName Screenshot -NotePropertyValue $shotInfo
    }

    Write-Log ("Run {0}: {1:N2} fps | approx 1% low {2} | GPU Gfx {3} | Cmp {4} | Draws {5:N0}" -f `
      $RunIdx, $parsed.AvgFps, `
      $(if ($null -ne $parsed.ApproxOnePctLow) { "{0:N2} fps" -f $parsed.ApproxOnePctLow } else { '-' }), `
      $(if ($null -ne $parsed.GfxMs) { "{0:N2} ms" -f $parsed.GfxMs } else { '-' }), `
      $(if ($null -ne $parsed.CmpMs) { "{0:N2} ms" -f $parsed.CmpMs } else { '-' }), `
      $parsed.Draws)

    return $parsed
  } finally {
    if ($proc.Id -gt 0) {
      Stop-LarpProcess -TargetPid $proc.Id
    }
    try { if ($errTask) { $null = $errTask.Wait(2000) } } catch { }
    try { if ($outTask) { $null = $outTask.Wait(2000) } } catch { }
    if ($errWriter) { $errWriter.Dispose() }
    if ($outWriter) { $outWriter.Dispose() }
    $proc.Dispose()
  }
}

$results = @()
try {
  for ($r = 1; $r -le $Runs; $r++) {
    $results += Invoke-SingleRun -RunIdx $r
    if ($r -lt $Runs) { Start-Sleep -Seconds 3 }
  }
} finally {
  if ($useBenchSave -and -not $SkipSaveBackupRestore -and $saveBackupDir) {
    try {
      Copy-DirClean -Src $saveBackupDir -Dst $GameSavesDir
      Write-Log "Restored user saves from $saveBackupDir"
      Remove-Item -LiteralPath $saveBackupDir -Recurse -Force -ErrorAction SilentlyContinue
    } catch {
      Write-Log "WARNING: Failed to restore user saves! Backup preserved at: $saveBackupDir"
      throw
    }
  }
}

# Aggregate and write JSON / CSV / Markdown outputs
$summary = [pscustomobject]@{
  Label           = $Label
  Timestamp       = (Get-Date).ToUniversalTime().ToString('o')
  Hardware        = $hw
  Profile         = $Profile
  Resolution      = $Resolution
  MeasureSeconds  = $MeasureSeconds
  SettleSeconds   = $SettleSeconds
  CardTimes       = $CardTimes
  Runs            = $results.Count
  AvgFps          = [math]::Round(($results | Measure-Object -Property AvgFps -Average).Average, 2)
  AvgMs           = [math]::Round(($results | Measure-Object -Property AvgMs -Average).Average, 2)
  PrepMs          = [math]::Round(($results | Measure-Object -Property PrepMs -Average).Average, 2)
  ApproxOnePctLow = if (@($results | Where-Object { $null -ne $_.ApproxOnePctLow }).Count -gt 0) { [math]::Round(($results | Where-Object { $null -ne $_.ApproxOnePctLow } | Measure-Object -Property ApproxOnePctLow -Average).Average, 2) } else { $null }
  GfxMs           = if (@($results | Where-Object { $null -ne $_.GfxMs }).Count -gt 0) { [math]::Round(($results | Where-Object { $null -ne $_.GfxMs } | Measure-Object -Property GfxMs -Average).Average, 2) } else { $null }
  CmpMs           = if (@($results | Where-Object { $null -ne $_.CmpMs }).Count -gt 0) { [math]::Round(($results | Where-Object { $null -ne $_.CmpMs } | Measure-Object -Property CmpMs -Average).Average, 2) } else { $null }
  FgMs            = if (@($results | Where-Object { $null -ne $_.FgMs }).Count -gt 0) { [math]::Round(($results | Where-Object { $null -ne $_.FgMs } | Measure-Object -Property FgMs -Average).Average, 2) } else { $null }
  Draws           = [math]::Round(($results | Measure-Object -Property Draws -Average).Average, 1)
  Items           = $results
}

$jsonPath = if ($SummaryOut) { $SummaryOut } else { Join-Path $resolvedOutDir "$Label.summary.json" }
$csvPath  = Join-Path $resolvedOutDir "$Label.summary.csv"
$mdPath   = Join-Path $resolvedOutDir "$Label.summary.md"

$summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
$results | Select-Object Run, Windows, Frames, AvgFps, AvgMs, PrepMs, ApproxOnePctLow, MeanWindowP50Ms, MeanWindowP95Ms, MeanWindowP99Ms, WorstWindowP99Ms, GfxMs, CmpMs, FgMs, BetweenListsMs, Draws, HoldEndSec |
  Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8

$mdLines = @(
  "# Benchmark Summary: $Label",
  "",
  "- **Hardware:** $($hw.Gpu) (driver $($hw.Driver)) | $($hw.Cpu) | $($hw.RamGb) GB RAM | $($hw.Os)",
  "- **Settings:** console=$Profile, settle=${SettleSeconds}s, measure=${MeasureSeconds}s, card_times=$CardTimes",
  "- **Note:** Approx 1% Low is `1000 / MeanWindowP99Ms` (frame-weighted mean of per-window p99s, not a global percentile).",
  "",
  "| Run | Avg FPS | Frame ms | CPU Prep | Approx 1% Low | GPU Gfx | GPU Cmp | Draws |",
  "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
)
foreach ($r in $results) {
  $mdLines += ("| {0} | {1:N2} | {2:N2} | {3:N2} | {4} | {5} | {6} | {7:N0} |" -f `
    $r.Run, $r.AvgFps, $r.AvgMs, $r.PrepMs, `
    $(if ($null -ne $r.ApproxOnePctLow) { "{0:N2}" -f $r.ApproxOnePctLow } else { '-' }), `
    $(if ($null -ne $r.GfxMs) { "{0:N2} ms" -f $r.GfxMs } else { '-' }), `
    $(if ($null -ne $r.CmpMs) { "{0:N2} ms" -f $r.CmpMs } else { '-' }), `
    $r.Draws)
}
if ($results.Count -ge 2) {
  $r1 = $results[0]; $r2 = $results[1]
  $fpsDiff = if ($r1.AvgFps -gt 0) { (($r2.AvgFps - $r1.AvgFps) / $r1.AvgFps) * 100.0 } else { 0.0 }
  $mdLines += ""
  $mdLines += ("**Repeatability (Run 1 vs Run 2):** {0:+0.00;-0.00;0.00}% FPS" -f $fpsDiff)
}
$mdLines | Set-Content -LiteralPath $mdPath -Encoding UTF8

Write-Log "Wrote summary: $jsonPath, $csvPath, $mdPath"

<#
.SYNOPSIS
  Portable A/B comparison and flag-matrix runner built on Invoke-LarpBench.ps1.

.DESCRIPTION
  Compares two larp.exe builds (-LarpExeA vs -LarpExeB) or runs an arbitrary
  JSON matrix of environment/setting configs (-ConfigFile), performing a single
  save backup/restore around the entire matrix (restorable via
  Invoke-LarpBench.ps1 -RestoreSave after an abrupt termination) and writing
  Markdown, CSV, and JSON comparison tables.
#>
[CmdletBinding()]
param(
  [string]$LarpExe = '',
  [string]$LarpExeA = '',
  [string]$LarpExeB = '',
  [string]$LabelA = 'baseline',
  [string]$LabelB = 'candidate',

  [string]$GameExe = '',
  [string]$GameDir = '',
  [ValidateSet('series-s', 'series-x', '')]
  [string]$Profile = 'series-s',
  [string]$DataDir = '',

  [string]$ConfigFile = '',
  [string[]]$Only = @(),

  [int]$RunsPerConfig = 2,
  [int]$SettleSeconds = 15,
  [int]$MeasureSeconds = 30,
  [bool]$CardTimes = $true,
  [string]$Resolution = '',
  [string]$DisplayMode = '',
  [string]$Monitor = '',
  [int]$FrameRate = 0,
  [Nullable[bool]]$NoTearing = $null,

  [string]$BenchSaveDir = '',
  [string]$GameSavesDir = '',
  [string]$OutDir = '.\bench-ab-out',
  [string]$Label = 'ab',
  [switch]$CaptureScreenshot,
  [switch]$ForceClose,
  [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$benchScript = Join-Path $PSScriptRoot 'Invoke-LarpBench.ps1'
if (-not (Test-Path -LiteralPath $benchScript)) {
  throw "Invoke-LarpBench.ps1 not found beside this script: $benchScript"
}

if (-not (Test-Path -LiteralPath $OutDir)) {
  New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$resolvedOutDir = (Resolve-Path -LiteralPath $OutDir).Path

# Build config list from -ConfigFile or -LarpExeA/-LarpExeB
$configs = @()
if ($ConfigFile) {
  $rawCfg = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json
  foreach ($c in $rawCfg) {
    $envHash = @{}
    if ($c.PSObject.Properties['env'] -and $null -ne $c.env) {
      foreach ($p in $c.env.PSObject.Properties) {
        $envHash[$p.Name] = [string]$p.Value
      }
    }
    $exe = if ($c.PSObject.Properties['larp_exe'] -and $c.larp_exe) { [string]$c.larp_exe } else { $LarpExe }
    $ct  = if ($c.PSObject.Properties['card_times'] -and $null -ne $c.card_times) { [bool]$c.card_times } else { $CardTimes }
    $configs += [pscustomobject]@{
      Name      = [string]$c.name
      Note      = if ($c.PSObject.Properties['note']) { [string]$c.note } else { '' }
      LarpExe   = $exe
      CardTimes = $ct
      Env       = $envHash
    }
  }
} elseif ($LarpExeA -and $LarpExeB) {
  $configs = @(
    [pscustomobject]@{ Name = $LabelA; Note = (Split-Path -Leaf $LarpExeA); LarpExe = $LarpExeA; CardTimes = $CardTimes; Env = @{} },
    [pscustomobject]@{ Name = $LabelB; Note = (Split-Path -Leaf $LarpExeB); LarpExe = $LarpExeB; CardTimes = $CardTimes; Env = @{} }
  )
} else {
  throw "Provide either -ConfigFile <matrix.json> (with -LarpExe) or both -LarpExeA and -LarpExeB."
}

if ($Only.Count -gt 0) {
  $configs = @($configs | Where-Object { $Only -contains $_.Name })
  if ($configs.Count -eq 0) { throw "No configs matched -Only: $($Only -join ', ')" }
}

$useBenchSave = ($BenchSaveDir -ne '' -and $GameSavesDir -ne '')
$saveBackupDir = $null
if ($useBenchSave -and -not $DryRun) {
  if (-not (Test-Path -LiteralPath $BenchSaveDir)) { throw "BenchSaveDir not found: $BenchSaveDir" }
  $backupRoot = Join-Path $resolvedOutDir 'save-backups'
  if (-not (Test-Path -LiteralPath $backupRoot)) { New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null }
  $leftover = Get-ChildItem -LiteralPath $backupRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -like 'bench-ab-orig-*' } |
    Sort-Object CreationTime -Descending |
    Select-Object -First 1
  if ($leftover) {
    $saveBackupDir = $leftover.FullName
  } elseif (Test-Path -LiteralPath $GameSavesDir) {
    $saveBackupDir = Join-Path $backupRoot ("bench-ab-orig-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Copy-Item -LiteralPath $GameSavesDir -Destination $saveBackupDir -Recurse -Force
  }
}

$rows = @()
$baseFps = $null

try {
  $idx = 0
  foreach ($cfg in $configs) {
    $idx++
    $summaryPath = Join-Path $resolvedOutDir "$Label-$($cfg.Name).summary.json"
    [Console]::WriteLine("")
    [Console]::WriteLine(">>> [$idx/$($configs.Count)] $($cfg.Name) ($($cfg.Note))")

    try {
      $p = @{
        LarpExe               = $cfg.LarpExe
        Profile               = $Profile
        OutDir                = $resolvedOutDir
        Label                 = "$Label-$($cfg.Name)"
        Runs                  = $RunsPerConfig
        SettleSeconds         = $SettleSeconds
        MeasureSeconds        = $MeasureSeconds
        CardTimes             = $cfg.CardTimes
        EnvOverrides          = $cfg.Env
        SummaryOut            = $summaryPath
        SkipSaveBackupRestore = $true
      }
      if ($GameExe)     { $p.GameExe = $GameExe }
      if ($GameDir)     { $p.GameDir = $GameDir }
      if ($DataDir)     { $p.DataDir = $DataDir }
      if ($Resolution)  { $p.Resolution = $Resolution }
      if ($DisplayMode) { $p.DisplayMode = $DisplayMode }
      if ($Monitor)     { $p.Monitor = $Monitor }
      if ($FrameRate -gt 0) { $p.FrameRate = $FrameRate }
      if ($null -ne $NoTearing) { $p.NoTearing = $NoTearing }
      if ($useBenchSave) {
        $p.BenchSaveDir = $BenchSaveDir
        $p.GameSavesDir = $GameSavesDir
      }
      if ($CaptureScreenshot) { $p.CaptureScreenshot = $true }
      if ($ForceClose)        { $p.ForceClose = $true }
      if ($DryRun)            { $p.DryRun = $true }

      & $benchScript @p

      if ($DryRun) {
        $rows += [pscustomobject]@{ Config = $cfg.Name; Note = $cfg.Note; AvgFps = $null; ApproxOnePct = $null; GfxMs = $null; CmpMs = $null; Draws = $null; Status = 'dry-run' }
        continue
      }

      $s = Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
      if ($null -eq $baseFps) { $baseFps = [double]$s.AvgFps }
      $rows += [pscustomobject]@{
        Config       = $cfg.Name
        Note         = $cfg.Note
        AvgFps       = [double]$s.AvgFps
        ApproxOnePct = $s.ApproxOnePctLow
        GfxMs        = $s.GfxMs
        CmpMs        = $s.CmpMs
        Draws        = $s.Draws
        Status       = 'ok'
      }
    } catch {
      $msg = $_.Exception.Message -replace '[\r\n]+', ' '
      [Console]::WriteLine("!!! [$($cfg.Name)] FAILED: $msg")
      $rows += [pscustomobject]@{
        Config = $cfg.Name; Note = $cfg.Note; AvgFps = $null; ApproxOnePct = $null; GfxMs = $null; CmpMs = $null; Draws = $null; Status = "FAIL: $msg"
      }
    }
    if ($idx -lt $configs.Count -and -not $DryRun) { Start-Sleep -Seconds 3 }
  }
} finally {
  if ($useBenchSave -and -not $DryRun -and $saveBackupDir -and (Test-Path -LiteralPath $saveBackupDir)) {
    if (Test-Path -LiteralPath $GameSavesDir) { Remove-Item -LiteralPath $GameSavesDir -Recurse -Force }
    Copy-Item -LiteralPath $saveBackupDir -Destination $GameSavesDir -Recurse -Force
    Remove-Item -LiteralPath $saveBackupDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

$mdLines = @(
  "# A/B Matrix Results: $Label ($RunsPerConfig run/config)",
  "",
  "| Config | Note | Avg FPS | vs Base | Approx 1% Low | GPU Gfx | GPU Cmp | Draws | Status |",
  "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |"
)
foreach ($r in $rows) {
  if ($r.Status -ne 'ok') {
    $mdLines += "| $($r.Config) | $($r.Note) | - | - | - | - | - | - | $($r.Status) |"
    continue
  }
  $delta = if ($null -ne $baseFps -and $baseFps -gt 0 -and $r.Config -ne $rows[0].Config) {
    "{0:+0.00;-0.00;0.00}%" -f ((($r.AvgFps - $baseFps) / $baseFps) * 100.0)
  } else {
    'base'
  }
  $mdLines += ("| {0} | {1} | {2:N2} | {3} | {4} | {5} | {6} | {7:N0} | ok |" -f `
    $r.Config, $r.Note, $r.AvgFps, $delta, `
    $(if ($null -ne $r.ApproxOnePct) { "{0:N2}" -f $r.ApproxOnePct } else { '-' }), `
    $(if ($null -ne $r.GfxMs) { "{0:N2} ms" -f $r.GfxMs } else { '-' }), `
    $(if ($null -ne $r.CmpMs) { "{0:N2} ms" -f $r.CmpMs } else { '-' }), `
    $r.Draws)
}

$mdPath  = Join-Path $resolvedOutDir "$Label.ab.md"
$csvPath = Join-Path $resolvedOutDir "$Label.ab.csv"
$mdLines | Set-Content -LiteralPath $mdPath -Encoding UTF8
$rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8

foreach ($l in $mdLines) { [Console]::WriteLine($l) }
[Console]::WriteLine("Saved: $mdPath, $csvPath")

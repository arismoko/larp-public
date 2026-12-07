<#
.SYNOPSIS
  Verifies Invoke-LarpBench.ps1 CLI arguments, child environment, and -RestoreSave.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$benchScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'Invoke-LarpBench.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("larp-bench-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

try {
  $outDir = Join-Path $tmp 'out'
  $dataDir = Join-Path $tmp 'data'
  $fakeLarp = Join-Path $tmp 'larp.exe'
  $fakeGame = Join-Path $tmp 'title.exe'

  # 1. Verify exact CLI argument vector and LARP_DATA_DIR environment variable via -DryRun
  $lines = & $benchScript `
    -LarpExe $fakeLarp `
    -GameExe $fakeGame `
    -Profile series-s `
    -DataDir $dataDir `
    -OutDir $outDir `
    -DryRun 2>&1 | ForEach-Object { "$_" }
  $text = ($lines -join "`n")

  $expectedArgs = "Args:        run $fakeGame --execute --console series-s"
  if ($text -notlike "*$expectedArgs*") {
    throw "Expected '$expectedArgs' in DryRun output, got:`n$text"
  }
  if ($text -like "*--profile*" -or $text -like "*--data*") {
    throw "Unexpected legacy --profile/--data flag in DryRun output:`n$text"
  }
  $expectedEnv = "  LARP_DATA_DIR=$dataDir"
  if ($text -notlike "*$expectedEnv*") {
    throw "Expected '$expectedEnv' in DryRun environment, got:`n$text"
  }

  # 2. Verify standalone -RestoreSave restores leftover backup and removes it
  $backupDir = Join-Path (Join-Path $outDir 'save-backups') 'bench-orig-20260101-000000'
  $savesDir = Join-Path $tmp 'game-saves'
  New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
  New-Item -ItemType Directory -Path $savesDir -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $backupDir 'slot0.sav') -Value 'original-user-save' -Encoding Ascii
  Set-Content -LiteralPath (Join-Path $savesDir 'slot0.sav') -Value 'bench-save' -Encoding Ascii

  $null = & $benchScript -RestoreSave -GameSavesDir $savesDir -OutDir $outDir
  $restored = (Get-Content -LiteralPath (Join-Path $savesDir 'slot0.sav') -Raw).Trim()
  if ($restored -ne 'original-user-save') {
    throw "Expected restored save 'original-user-save', got '$restored'"
  }
  if (Test-Path -LiteralPath $backupDir) {
    throw "Expected backup directory '$backupDir' to be removed after restore"
  }

  [Console]::WriteLine('PASS: Test-LarpBenchArgs.ps1 (CLI args, LARP_DATA_DIR, -RestoreSave)')
} finally {
  if (Test-Path -LiteralPath $tmp) {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

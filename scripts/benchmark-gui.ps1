param([ValidateRange(1,8)][int]$WindowBlocks = 2, [switch]$SkipBuild,
  [string]$FixturePath = 'samples/generated/novel-20m.txt')
. "$PSScriptRoot\env.ps1"
Set-Location (Split-Path $PSScriptRoot)
$fixture = (Resolve-Path -LiteralPath $FixturePath).Path
$output = Join-Path (Get-Location) ('artifacts/gui-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force $output | Out-Null
if (-not $SkipBuild) {
  & $flutterCommand --no-version-check build windows --release --no-pub -t lib/diagnostics_main.dart
  if ($LASTEXITCODE) { exit $LASTEXITCODE }
}
$app = Join-Path (Get-Location) 'build/windows/x64/runner/Release/bandu_reader.exe'
$process = Start-Process -FilePath $app -ArgumentList @("--fixture=`"$fixture`"", "--output=`"$output`"", "--blocks=$WindowBlocks") -WindowStyle Hidden -PassThru
$samples = [Collections.Generic.List[object]]::new()
$watch = [Diagnostics.Stopwatch]::StartNew()
$report = $null
try {
  while (-not $process.HasExited -and $watch.Elapsed.TotalMinutes -lt 10) {
    $process.Refresh()
    $samples.Add([pscustomobject]@{
      ms = $watch.ElapsedMilliseconds
      workingSetBytes = $process.WorkingSet64
      privateCommitBytes = $process.PrivateMemorySize64
    })
    $report = Get-ChildItem -Path $output -Filter report.json -Recurse -File | Select-Object -First 1
    $errorFile = Get-ChildItem -Path $output -Filter error.txt -Recurse -File | Select-Object -First 1
    if ($errorFile) { throw (Get-Content $errorFile.FullName -Raw) }
    if ($report) { Start-Sleep -Milliseconds 1000; break }
    Start-Sleep -Milliseconds 100
  }
  $samples | Export-Csv (Join-Path $output 'process-memory.csv') -NoTypeInformation -Encoding utf8
  if (-not $report) { throw 'GUI harness did not produce a report.' }
  [pscustomobject]@{
    peakWorkingSetMiB = ($samples | Measure-Object workingSetBytes -Maximum).Maximum / 1MB
    peakPrivateCommitMiB = ($samples | Measure-Object privateCommitBytes -Maximum).Maximum / 1MB
    samples = $samples.Count
    report = $report.FullName
    windowBlocks = $WindowBlocks
  } | ConvertTo-Json | Tee-Object (Join-Path $output 'process-summary.json')
} finally {
  if (-not $process.HasExited) { Stop-Process -Id $process.Id }
}

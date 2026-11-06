param([Parameter(Mandatory)][string]$LibraryPath, [string]$Sealed)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/process-memory.ps1"
. "$PSScriptRoot/measurement-launch.ps1"
$root = Get-BanduRegularPath $LibraryPath
$marker = Get-Content -LiteralPath (Get-BanduContainedFile $root 'comic-probe-input.json') -Raw | ConvertFrom-Json
if (-not $marker.synthetic -or $marker.realRequests -ne 0 -or $marker.cycles -ne 30) { throw 'Explicit synthetic marker required.' }
if (Test-Path -LiteralPath (Join-Path $root 'reader.sqlite')) { throw 'A fresh diagnostic directory is required.' }
$taskWorkflowV2 = $marker.workflowVersion -eq 2
if ($marker.PSObject.Properties.Name -contains 'workflowVersion' -and -not $taskWorkflowV2) {
  throw 'Unknown image workflow revision.'
}
if ($taskWorkflowV2 -and -not ($root -match '-r(?:[2-9]|[1-9][0-9]+)$')) {
  throw 'The expanded image workload requires its explicit fresh r2-or-later root.'
}
Assert-BanduFreshMeasurement $root
$taskLaunch = New-BanduMeasurementLaunch -Root $root -Entry 'lib/comic_diagnostics_main.dart' -Workspace (Split-Path $PSScriptRoot) -Sampler 'scripts/benchmark-comics.ps1' -Sealed $Sealed -RequireSealed $taskWorkflowV2
$app = if ($null -ne $taskLaunch) { $taskLaunch.Application } else {
  Join-Path (Split-Path $PSScriptRoot) 'build/windows/x64/runner/Release/bandu_reader.exe'
}
$process = Start-Process -FilePath $app -ArgumentList @("--library=`"$root`"") -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $root 'stdout.log') -RedirectStandardError (Join-Path $root 'stderr.log')
$samples = [Collections.Generic.List[object]]::new()
$watch = [Diagnostics.Stopwatch]::StartNew()
$taskChildren = @()
$taskNextChildren = 0L
try {
  Set-BanduMeasurementProcess $taskLaunch $process
  while ($watch.Elapsed.TotalMinutes -lt $(if ($taskWorkflowV2) { 30 } else { 12 })) {
    $process.Refresh()
    if ($process.HasExited) { throw "Diagnostic exited early: $($process.ExitCode)" }
    if ($watch.ElapsedMilliseconds -ge $taskNextChildren) {
      $taskDescendants = [Collections.Generic.List[int]]::new()
      $taskParents = [Collections.Generic.Queue[int]]::new()
      $taskParents.Enqueue($process.Id)
      while ($taskParents.Count -gt 0) {
        $taskParent = $taskParents.Dequeue()
        foreach ($taskChild in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$taskParent")) {
          $taskDescendants.Add([int]$taskChild.ProcessId)
          $taskParents.Enqueue([int]$taskChild.ProcessId)
        }
      }
      $taskChildren = @($taskDescendants)
      $taskNextChildren = $watch.ElapsedMilliseconds + 2000
    }
    # The native app currently needs no helper process. A new child changes the
    # measurement contract; fail rather than silently omitting its memory.
    if ($taskChildren.Count -gt 0) { throw "Unexpected diagnostic child processes: $taskChildren" }
    $taskMemory = [BanduComicMemoryCounters]::Read($process.Handle)
    $samples.Add([pscustomobject]@{pid=$process.Id;ms=$watch.ElapsedMilliseconds;utcMs=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();workingSetBytes=$taskMemory.WorkingSetSize.ToUInt64();privateCommitBytes=$taskMemory.PrivateUsage.ToUInt64();osPeakWorkingSetBytes=$taskMemory.PeakWorkingSetSize.ToUInt64();osPeakPrivateCommitBytes=$taskMemory.PeakPagefileUsage.ToUInt64();observedChildren=0})
    if (Test-Path -LiteralPath (Join-Path $root 'error.txt')) { throw (Get-Content -LiteralPath (Join-Path $root 'error.txt') -Raw) }
    if (Test-Path -LiteralPath (Join-Path $root 'report.json')) {
      $report = Get-Content -LiteralPath (Join-Path $root 'report.json') -Raw | ConvertFrom-Json
      if (-not $report.verified -or $report.requests -ne 0 -or $report.cycles -ne 30 -or -not $report.libraryClosedBeforeReport) { throw 'Comic probe incomplete.' }
      $taskLaunchProvenance = Complete-BanduMeasurementLaunch $taskLaunch
      [pscustomobject]@{launchProvenance=$taskLaunchProvenance;peakWorkingSetMiB=($samples | Measure-Object workingSetBytes -Maximum).Maximum/1MB;
        peakPrivateCommitMiB=($samples | Measure-Object privateCommitBytes -Maximum).Maximum/1MB;
        osPeakWorkingSetMiB=$taskMemory.PeakWorkingSetSize.ToUInt64()/1MB;
        osPeakPrivateCommitMiB=$taskMemory.PeakPagefileUsage.ToUInt64()/1MB;
        pid=$process.Id;samples=$samples.Count;childCheckIntervalMs=2000;observedChildren=0;report=(Join-Path $root 'report.json')} | ConvertTo-Json -Depth 8 | Tee-Object (Join-Path $root 'process-summary.json')
      return
    }
    Start-Sleep -Milliseconds 200
  }
  throw 'Comic probe timed out.'
} finally {
  $samples | Export-Csv (Join-Path $root 'process-memory.csv') -NoTypeInformation -Encoding utf8
  if (-not $process.HasExited) { Stop-Process -Id $process.Id }
}

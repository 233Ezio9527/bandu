param([Parameter(Mandatory)][string]$LibraryPath,
  [ValidateSet('default','skia','impeller')][string]$Engine = 'default',
  [switch]$NoScreenshots,
  [string]$Sealed)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/process-memory.ps1"
. "$PSScriptRoot/measurement-launch.ps1"
$root = Get-BanduRegularPath $LibraryPath
$marker = Get-Content -LiteralPath (Get-BanduContainedFile $root 'memory-probe-input.json') -Raw | ConvertFrom-Json
if (-not $marker.synthetic -or $marker.realRequests -ne 0) { throw 'Synthetic fixture required.' }
$taskWorkflowV2 = $marker.textWorkflowRevision -eq 2
if ($marker.PSObject.Properties.Name -contains 'textWorkflowRevision' -and -not $taskWorkflowV2) {
  throw 'Unknown full text workflow revision.'
}
if ($taskWorkflowV2 -and (-not $marker.v1CompletionUi -or $marker.expectedSyntheticRequests -ne 2 -or
    -not $marker.requireOsForeground -or -not ($root -match '-r(?:[2-9]|[1-9][0-9]+)$'))) {
  throw 'The expanded workload requires its explicit fresh r2 marker, two offline requests and foreground observations.'
}

Assert-BanduFreshMeasurement $root
$taskLaunch = New-BanduMeasurementLaunch -Root $root -Entry 'lib/full_app_diagnostics_main.dart' -Workspace (Split-Path $PSScriptRoot) -Sampler 'scripts/benchmark-full-app.ps1' -Sealed $Sealed -RequireSealed $taskWorkflowV2
$app = if ($null -ne $taskLaunch) { $taskLaunch.Application } else {
  Join-Path (Split-Path $PSScriptRoot) 'build/windows/x64/runner/Release/bandu_reader.exe'
}
$probeArguments = @("--library=`"$root`"")
if ($Engine -ne 'default') { $probeArguments += "--renderer=$Engine" }
if ($NoScreenshots) { $probeArguments += '--no-screenshots' }
$taskWindowStyle = if ($taskWorkflowV2) { 'Normal' } else { 'Hidden' }
$process = Start-Process -FilePath $app -ArgumentList $probeArguments -WindowStyle $taskWindowStyle -PassThru -RedirectStandardOutput (Join-Path $root 'stdout.log') -RedirectStandardError (Join-Path $root 'stderr.log')
$samples = [Collections.Generic.List[object]]::new()
$watch = [Diagnostics.Stopwatch]::StartNew()
$taskNextChildren = 0L
$taskObservedChildren = 0
$taskTimeoutMinutes = if ($taskWorkflowV2) { 30 } elseif ($marker.selectiveRestoreOnly -or $marker.contentCleanupOnly) { 12 } elseif ($marker.cycles -eq 30) { 20 } elseif ($marker.summaryEditsUi) { 13 } elseif ($marker.ideaUi) { 10 } else { 6 }
try {
  Set-BanduMeasurementProcess $taskLaunch $process
  while ($watch.Elapsed.TotalMinutes -lt $taskTimeoutMinutes) {
    $process.Refresh()
    if ($process.HasExited) { throw "Probe exited early: $($process.ExitCode)" }
    if ($watch.ElapsedMilliseconds -ge $taskNextChildren) {
      $taskChildren = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)")
      $taskObservedChildren = [math]::Max($taskObservedChildren, $taskChildren.Count)
      if ($taskChildren.Count -gt 0) { throw 'Unexpected full-app probe child process; memory contract changed.' }
      $taskNextChildren = $watch.ElapsedMilliseconds + 2000
    }
    $taskMemory = [BanduComicMemoryCounters]::Read($process.Handle)
    $samples.Add([pscustomobject]@{pid=$process.Id;ms=$watch.ElapsedMilliseconds;utcMs=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();workingSetBytes=$taskMemory.WorkingSetSize.ToUInt64();privateCommitBytes=$taskMemory.PrivateUsage.ToUInt64();osPeakWorkingSetBytes=$taskMemory.PeakWorkingSetSize.ToUInt64();osPeakPrivateCommitBytes=$taskMemory.PeakPagefileUsage.ToUInt64();observedChildren=$taskObservedChildren})
    $errorFile = Join-Path $root 'error.txt'
    if (Test-Path -LiteralPath $errorFile) { throw (Get-Content -LiteralPath $errorFile -Raw) }
    if (Test-Path -LiteralPath (Join-Path $root 'report.json')) {
      $report = Get-Content -LiteralPath (Join-Path $root 'report.json') -Raw | ConvertFrom-Json
      if (-not $report.verified) { throw 'Probe verification failed.' }
      if ($taskWorkflowV2) {
        if ($report.textWorkflowRevision -ne 2 -or $report.attemptedRequests -ne 2 -or
            $report.syntheticDispatches -ne 2 -or $report.realNetworkRequests -ne 0) {
          throw 'Expected exactly two explicitly offline workflow requests and zero network requests.'
        }
        foreach ($taskGateName in @('text-workflow-ready.json', 'text-workflow-start.json', 'text-workflow-start-observation.json', 'text-workflow-probe.json')) {
          if (-not (Test-Path -LiteralPath (Join-Path $root $taskGateName))) { throw "Missing workflow evidence: $taskGateName" }
        }
      } elseif ($report.attemptedRequests -ne 0) { throw 'Unexpected request in the original workload.' }
      if (-not $report.libraryClosedBeforeReport) { throw 'Diagnostic library was not closed.' }
      if ($marker.selectiveRestoreOnly) {
        if (-not $report.selectiveRestoreVerified -or $report.contentCleanupVerified -or $report.historyMarkdownVerified) { throw 'Expected the dedicated selective-restore probe.' }
        $taskRestore = Get-Content -LiteralPath (Join-Path $root 'selective-restore-probe.json') -Raw | ConvertFrom-Json
        if (-not $taskRestore.verified -or $taskRestore.cycleCount -ne 4 -or $taskRestore.realApiRequests -ne 0 -or $taskRestore.backupActivated -or $taskRestore.personalDigestBefore -ne $taskRestore.personalDigestAfter -or $taskRestore.generatedRecords -ne 1000 -or $taskRestore.largestPrebuiltPayloadBytes -ne 3500000) { throw 'Selective-restore workload verification failed.' }
      } elseif ($marker.contentCleanupOnly) {
        if (-not $report.contentCleanupVerified -or $report.ideaContextsVerified -or $report.historyMarkdownVerified -or $report.pagingVerified -or $report.sourceVersionsVerified -or $report.encryptedBackupVerified -or $report.summaryFollowUpVerified) { throw 'Expected the dedicated content-cleanup probe.' }
        $taskCleanupPath = Join-Path $root 'content-cleanup-probe.json'
        if (-not (Test-Path -LiteralPath $taskCleanupPath)) { throw 'Content-cleanup evidence is missing.' }
        $taskCleanup = Get-Content -LiteralPath $taskCleanupPath -Raw | ConvertFrom-Json
        if (-not $taskCleanup.verified -or $taskCleanup.realApiRequests -ne 0 -or $taskCleanup.newSyntheticStreamRequests -ne 0 -or $taskCleanup.cycles -ne 4 -or $taskCleanup.generatedRecordsBefore -ne 1000 -or $taskCleanup.largestPrebuiltPayloadBytes -ne 3500000 -or $taskCleanup.maximumMountedMetadataRows -lt 1 -or $taskCleanup.maximumMountedMetadataRows -gt 20 -or $taskCleanup.clearedResultIds.Count -ne 80 -or -not $taskCleanup.oldOriginalDeleted -or $taskCleanup.backupActivated -or $taskCleanup.personalRecordsDigestBefore -ne $taskCleanup.personalRecordsDigestAfter) { throw 'Content-cleanup workload verification failed.' }
      } elseif ($marker.ideaContextsOnly) {
        if (-not $report.ideaContextsVerified -or $report.historyMarkdownVerified -or $report.pagingVerified -or $report.sourceVersionsVerified -or $report.encryptedBackupVerified -or $report.summaryFollowUpVerified) { throw 'Expected the dedicated idea-context probe.' }
      } elseif ($marker.pagingOnly) {
        if (-not $report.pagingVerified -or $report.historyMarkdownVerified -or $report.sourceVersionsVerified -or $report.encryptedBackupVerified -or $report.summaryFollowUpVerified) { throw 'Expected the dedicated paging probe.' }
      } elseif ($marker.sourceVersionsOnly) {
        if (-not $report.sourceVersionsVerified -or $report.historyMarkdownVerified -or $report.encryptedBackupVerified -or $report.summaryFollowUpVerified) { throw 'Expected the dedicated source-versions probe.' }
      } elseif ($marker.summaryOnly) {
        if (-not $report.summaryFollowUpVerified -or $report.historyMarkdownVerified -or $report.encryptedBackupVerified) { throw 'Expected the dedicated summary follow-up probe.' }
        if ($marker.historyVisibility -and -not $report.historyVisibilityVerified) { throw 'History visibility verification is missing.' }
      } elseif ($marker.encryptedOnly) {
        if (-not $report.encryptedBackupVerified -or $report.historyMarkdownVerified) { throw 'Expected the separate encrypted-backup probe.' }
      } elseif (-not $report.historyMarkdownVerified) { throw 'Incomplete history verification.' }
      if ($Engine -ne 'default' -and $report.rendererArgument -ne "--renderer=$Engine") { throw 'Renderer argument did not reach the diagnostic entry.' }
      if ($report.screenshotsCaptured -ne (-not [bool]$NoScreenshots)) { throw 'Screenshot mode differs from requested measurement.' }
      $taskLaunchProvenance = Complete-BanduMeasurementLaunch $taskLaunch
      [pscustomobject]@{
        launchProvenance=$taskLaunchProvenance
        peakWorkingSetMiB=($samples | Measure-Object workingSetBytes -Maximum).Maximum / 1MB
        peakPrivateCommitMiB=($samples | Measure-Object privateCommitBytes -Maximum).Maximum / 1MB
        osPeakWorkingSetMiB=$taskMemory.PeakWorkingSetSize.ToUInt64()/1MB
        osPeakPrivateCommitMiB=$taskMemory.PeakPagefileUsage.ToUInt64()/1MB
        observedChildren=$taskObservedChildren;childCheckIntervalMs=2000
        samples=$samples.Count; pid=$process.Id; requestedEngine=$Engine
        windowStyle=$taskWindowStyle;textWorkflowRevision=$(if ($taskWorkflowV2) { 2 } else { $null })
        arguments=$probeArguments; report=(Join-Path $root 'report.json')
      } | ConvertTo-Json -Depth 8 | Tee-Object (Join-Path $root 'process-summary.json')
      return
    }
    Start-Sleep -Milliseconds 200
  }
  throw 'Full-app probe timed out; inspect stage.json.'
} finally {
  $samples | Export-Csv (Join-Path $root 'process-memory.csv') -NoTypeInformation -Encoding utf8
  if (-not $process.HasExited) { Stop-Process -Id $process.Id }
}

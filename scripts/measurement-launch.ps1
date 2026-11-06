# Shared preflight and evidence checks only. This file never starts an App.
function Get-BanduRegularPath {
  param([Parameter(Mandatory)][string]$Path)
  if ($Path -match '(^|[\\/])\.\.([\\/]|$)') { throw 'Parent path segments are not allowed.' }
  $taskAbsolute = [IO.Path]::GetFullPath($Path)
  $taskCursor = $taskAbsolute
  while ($taskCursor) {
    $taskItem = Get-Item -LiteralPath $taskCursor -Force -ErrorAction Stop
    if (($taskItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
      throw "Linked measurement path: $taskCursor"
    }
    $taskParent = [IO.Directory]::GetParent($taskCursor)
    $taskCursor = if ($null -eq $taskParent) { $null } else { $taskParent.FullName }
  }
  return (Get-Item -LiteralPath $taskAbsolute -Force).FullName
}

function Test-BanduContainedPath {
  param([string]$Path, [string]$Root)
  return $Path.Equals($Root, [StringComparison]::OrdinalIgnoreCase) -or
    $Path.StartsWith($Root.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar,
      [StringComparison]::OrdinalIgnoreCase)
}

function Get-BanduContainedFile {
  param([string]$Root, [string]$Relative)
  $taskParts = $Relative.Split('/')
  if (-not $Relative -or $Relative -match '[\\:]' -or
      $Relative.StartsWith('/') -or @($taskParts | Where-Object { $_ -in '', '.', '..' }).Count) {
    throw "Invalid manifest path: $Relative"
  }
  $taskFile = Get-BanduRegularPath (Join-Path $Root $Relative)
  if (-not (Test-BanduContainedPath $taskFile $Root) -or -not [IO.File]::Exists($taskFile)) {
    throw "Non-owned measurement file: $Relative"
  }
  return $taskFile
}

function Get-BanduFileSha256 {
  param([string]$Path)
  return (Get-FileHash -LiteralPath (Get-BanduRegularPath $Path) -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-BanduFreshMeasurement {
  param([string]$Root)
  $taskRoot = Get-BanduRegularPath $Root
  $taskOutputs = @('stdout.log', 'stderr.log', 'process-memory.csv', 'process-summary.json',
    'stage.json', 'error.txt', 'report.json', 'phases.jsonl', 'launch-provenance.json',
    '*-ready.json', '*-start.json', '*-start-observation.json', '*-probe.json',
    'v1-ui-cycle-*.json')
  foreach ($taskItem in Get-ChildItem -LiteralPath $taskRoot -Force) {
    foreach ($taskPattern in $taskOutputs) {
      if ($taskItem.Name -like $taskPattern) {
        throw "Existing measurement output must be retained; use a fresh fixture: $($taskItem.Name)"
      }
    }
  }
}

function Get-BanduBundleHashes {
  param([string]$Bundle)
  $taskRoot = Get-BanduRegularPath $Bundle
  $taskDirectories = [Collections.Generic.Stack[string]]::new()
  $taskDirectories.Push($taskRoot)
  $taskHashes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  while ($taskDirectories.Count) {
    foreach ($taskItem in Get-ChildItem -LiteralPath $taskDirectories.Pop() -Force) {
      $taskPath = Get-BanduRegularPath $taskItem.FullName
      if (-not (Test-BanduContainedPath $taskPath $taskRoot)) { throw 'Bundle path escaped its root.' }
      if ($taskItem.PSIsContainer) { $taskDirectories.Push($taskPath) }
      else {
        $taskRelative = $taskPath.Substring($taskRoot.Length + 1).Replace('\', '/')
        $taskHashes.Add($taskRelative, (Get-BanduFileSha256 $taskPath))
      }
    }
  }
  return ,$taskHashes
}

function Assert-BanduHashMap {
  param($Actual, $Expected, [string]$Label)
  if ($Actual.Count -ne $Expected.Count) { throw "$Label inventory differs." }
  foreach ($taskName in $Expected.Keys) {
    if (-not $Actual.ContainsKey($taskName) -or $Actual[$taskName] -cne $Expected[$taskName]) {
      throw "$Label bytes differ: $taskName"
    }
  }
}

function Get-BanduMeasurementHashes {
  param($Context)
  $taskHashes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($taskName in $Context.ExpectedMeasurements.Keys) {
    $taskFile = Get-BanduContainedFile $Context.Workspace $taskName
    $taskHashes.Add($taskName, (Get-BanduFileSha256 $taskFile))
    $taskPreserved = Get-BanduContainedFile $Context.Root ('measurement-sources/' + $taskName)
    if ((Get-BanduFileSha256 $taskPreserved) -cne $Context.ExpectedMeasurements[$taskName]) {
      throw "Preserved measurement code changed: $taskName"
    }
  }
  Assert-BanduHashMap $taskHashes $Context.ExpectedMeasurements 'Measurement code'
  return ,$taskHashes
}

function Get-BanduMeasurementInputHashes {
  param($Context)
  $taskHashes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($taskInput in $Context.Inputs) {
    $taskOriginal = Get-BanduRegularPath $taskInput.path
    $taskPreserved = Get-BanduContainedFile $Context.Root $taskInput.preserved
    $taskHash = Get-BanduFileSha256 $taskOriginal
    if ($taskHash -cne $taskInput.sha256 -or (Get-BanduFileSha256 $taskPreserved) -cne $taskHash) {
      throw 'Immutable measurement input changed.'
    }
    $taskHashes.Add($taskOriginal, $taskHash)
  }
  return ,$taskHashes
}

function New-BanduMeasurementLaunch {
  param([string]$Root, [string]$Entry, [string]$Workspace, [string]$Sampler,
    [string]$Sealed, [bool]$RequireSealed)
  if (-not $Sealed) {
    if ($RequireSealed) { throw 'The v2 workload requires an explicit -Sealed manifest.' }
    return $null
  }
  $taskRoot = Get-BanduRegularPath $Root
  $taskWorkspace = Get-BanduRegularPath $Workspace
  $taskSealPath = Get-BanduRegularPath $Sealed
  $taskSeal = Get-Content -LiteralPath $taskSealPath -Raw | ConvertFrom-Json
  if ($taskSeal.entry -cne $Entry -or $taskSeal.sourceOnly -ne $false -or
      $taskSeal.sourceAndBinariesVerified -ne $true -or $taskSeal.measurementInputsVerified -ne $true -or
      -not (Get-BanduRegularPath $taskSeal.library).Equals($taskRoot, [StringComparison]::OrdinalIgnoreCase) -or
      -not (Get-BanduRegularPath $taskSeal.workspace).Equals($taskWorkspace, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Wrong sealed measurement entry/library/workspace or incomplete seal.'
  }
  $taskExpected = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  $taskPrefix = 'build/windows/x64/runner/Release/'
  foreach ($taskProperty in $taskSeal.files.PSObject.Properties) {
    if ($taskProperty.Name.StartsWith($taskPrefix, [StringComparison]::Ordinal)) {
      $taskExpected.Add($taskProperty.Name.Substring($taskPrefix.Length), [string]$taskProperty.Value)
    }
  }
  foreach ($taskRequired in @('bandu_reader.exe', 'data/app.so', 'flutter_windows.dll')) {
    if (-not $taskExpected.ContainsKey($taskRequired)) { throw "Missing sealed binary: $taskRequired" }
  }
  $taskMeasurements = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($taskProperty in $taskSeal.measurementFiles.PSObject.Properties) {
    $taskMeasurements.Add($taskProperty.Name, [string]$taskProperty.Value)
  }
  foreach ($taskRequired in @('scripts/measurement-launch.ps1', 'scripts/process-memory.ps1', $Sampler)) {
    if (-not $taskMeasurements.ContainsKey($taskRequired)) { throw "Missing measured launcher: $taskRequired" }
  }
  if (-not $taskSeal.measurementInputs) { throw 'The immutable marker input must be sealed.' }
  $taskMarker = switch ($Entry) {
    'lib/full_app_diagnostics_main.dart' { 'memory-probe-input.json' }
    'lib/pdf_diagnostics_main.dart' { 'pdf-probe-input.json' }
    'lib/comic_diagnostics_main.dart' { 'comic-probe-input.json' }
    default { throw 'Unsupported measurement entry.' }
  }
  $taskMarkerPath = Get-BanduContainedFile $taskRoot $taskMarker
  if ((Get-BanduFileSha256 $taskMarkerPath) -cne $taskSeal.markerSha256) { throw 'Sealed marker changed.' }
  $taskMarkerSealed = $false
  foreach ($taskInput in $taskSeal.measurementInputs) {
    if (-not ([string]$taskInput.preserved).StartsWith('measurement-inputs/', [StringComparison]::Ordinal)) {
      throw 'Measurement input preservation path is invalid.'
    }
    if ((Get-BanduRegularPath $taskInput.path).Equals($taskMarkerPath, [StringComparison]::OrdinalIgnoreCase)) {
      $taskMarkerSealed = $true
    }
  }
  if (-not $taskMarkerSealed) { throw 'Marker missing from immutable measurement inputs.' }
  $taskContext = [pscustomobject]@{Root=$taskRoot;Workspace=$taskWorkspace;
    Bundle=(Get-BanduRegularPath (Join-Path $taskRoot 'binaries'));
    ExpectedBundle=$taskExpected;ExpectedMeasurements=$taskMeasurements;
    Inputs=@($taskSeal.measurementInputs);SealPath=$taskSealPath;SealSha256=(Get-BanduFileSha256 $taskSealPath);
    Application=(Get-BanduContainedFile $taskRoot 'binaries/bandu_reader.exe');Provenance=$null}
  $taskBundle = Get-BanduBundleHashes $taskContext.Bundle
  Assert-BanduHashMap $taskBundle $taskExpected 'Preserved launch bundle'
  $taskCode = Get-BanduMeasurementHashes $taskContext
  $taskInputHashes = Get-BanduMeasurementInputHashes $taskContext
  $taskContext.Provenance = [ordered]@{format='bandu-sealed-memory-launch-v058';entry=$Entry;
    library=$taskRoot;workspace=$taskWorkspace;sealedManifestPath=$taskSealPath;
    sealedManifestSha256=$taskContext.SealSha256;executablePath=$taskContext.Application;
    executableSha256=$taskBundle['bandu_reader.exe'];prelaunchUtcMs=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds();
    processId=$null;processMainModulePath=$null;processObservedUtcMs=$null;completedUtcMs=$null;
    bundleFilesBefore=$taskBundle;measurementFilesBefore=$taskCode;measurementInputsBefore=$taskInputHashes;
    sealedManifestSha256After=$null;bundleFilesAfter=$null;measurementFilesAfter=$null;measurementInputsAfter=$null}
  return $taskContext
}

function Set-BanduMeasurementProcess {
  param($Context, [Diagnostics.Process]$Process)
  if ($null -eq $Context) { return }
  $Process.Refresh()
  $taskModule = Get-BanduRegularPath $Process.MainModule.FileName
  if (-not $taskModule.Equals($Context.Application, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The observed process executable differs from the sealed bundle.'
  }
  if ((Get-BanduFileSha256 $taskModule) -cne $Context.Provenance.executableSha256) {
    throw 'The observed executable bytes differ from the sealed bundle.'
  }
  $Context.Provenance.processId = $Process.Id
  $Context.Provenance.processMainModulePath = $taskModule
  $Context.Provenance.processObservedUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  # Keep the actual launch identity even when the workload later fails.
  $taskObservation = Join-Path $Context.Root 'launch-provenance.json'
  $taskBytes = [Text.UTF8Encoding]::new($false).GetBytes(($Context.Provenance | ConvertTo-Json -Depth 8))
  $taskStream = [IO.File]::Open($taskObservation, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
  try { $taskStream.Write($taskBytes, 0, $taskBytes.Length) }
  finally { $taskStream.Dispose() }
}

function Complete-BanduMeasurementLaunch {
  param($Context)
  if ($null -eq $Context) { return $null }
  if (-not $Context.Provenance.processId -or -not $Context.Provenance.processObservedUtcMs -or
      -not ([string]$Context.Provenance.processMainModulePath).Equals(
        $Context.Application, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The measured process executable was not observed.'
  }
  $taskSealHash = Get-BanduFileSha256 $Context.SealPath
  if ($taskSealHash -cne $Context.SealSha256) { throw 'Sealed manifest changed during measurement.' }
  $taskBundle = Get-BanduBundleHashes $Context.Bundle
  Assert-BanduHashMap $taskBundle $Context.ExpectedBundle 'Measured bundle after run'
  $Context.Provenance.bundleFilesAfter = $taskBundle
  $Context.Provenance.measurementFilesAfter = Get-BanduMeasurementHashes $Context
  $Context.Provenance.measurementInputsAfter = Get-BanduMeasurementInputHashes $Context
  $Context.Provenance.sealedManifestSha256After = $taskSealHash
  $Context.Provenance.completedUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  return $Context.Provenance
}

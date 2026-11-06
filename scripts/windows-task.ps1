param([ValidateSet('build', 'benchmark', 'full-memory', 'comic-memory', 'pdf-memory', 'integration', 'run', 'check', 'test')][string]$Task = 'build',
  [string]$FixturePath = 'samples/generated/novel-20m.txt',
  [string]$IntegrationTarget = 'integration_test/windows_reader_test.dart',
  [ValidateSet('profile', 'debug')][string]$IntegrationMode = 'profile',
  [ValidateSet('lib/main.dart', 'lib/full_app_diagnostics_main.dart', 'lib/pdf_diagnostics_main.dart', 'lib/comic_diagnostics_main.dart')][string]$BuildTarget = 'lib/main.dart',
  [string[]]$TestTargets = @(),
  [switch]$NoScreenshots)
. "$PSScriptRoot\env.ps1"
$sourceRoot = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot))
$aliasRoot = Join-Path (Split-Path $flutterRoot) 'workspaces-bandu-build-v058-source'
New-Item -ItemType Directory -Force $aliasRoot | Out-Null
$alias = Join-Path $aliasRoot 'bandu-prototype'
if (-not (Test-Path -LiteralPath $alias)) {
  New-Item -ItemType Junction -Path $alias -Value $sourceRoot | Out-Null
} else {
  $existingAlias = Get-Item -LiteralPath $alias
  if ($existingAlias.LinkType -ne 'Junction' -or [IO.Path]::GetFullPath($existingAlias.Target) -ne $sourceRoot) {
    throw 'The build alias belongs to a different directory.'
  }
}
$oldLocation = Get-Location
# Reuse this workspace's existing mapping. Native asset hook inputs contain
# absolute output paths, so switching drive letters between commands can leave
# the next invocation pointing at a mapping that has already been removed.
$existingMapping = subst.exe | Where-Object {
  $_.EndsWith($aliasRoot, [StringComparison]::OrdinalIgnoreCase)
} | Select-Object -First 1
$cachedDrive = $null
$cmakeCache = Join-Path $sourceRoot 'build/windows/x64/CMakeCache.txt'
if (Test-Path -LiteralPath $cmakeCache) {
  $cachedHome = @(Get-Content -LiteralPath $cmakeCache | Where-Object {
    $_.StartsWith('CMAKE_HOME_DIRECTORY:INTERNAL=', [StringComparison]::Ordinal)
  })
  if ($cachedHome.Count -ne 1) { throw 'The existing Windows CMake cache has no unique source directory.' }
  $cachedSource = $cachedHome[0].Substring('CMAKE_HOME_DIRECTORY:INTERNAL='.Length).Replace('\', '/')
  if ($cachedSource -match '^([R-X]):/bandu-prototype/windows$') {
    $cachedDrive = $Matches[1].ToUpperInvariant() + ':'
  }
}
$createdMapping = $false
if ($cachedDrive) {
  $drive = $cachedDrive
  $cachedMapping = subst.exe | Where-Object { $_.StartsWith($drive + '\:') } | Select-Object -First 1
  if ($cachedMapping) {
    if (-not $cachedMapping.EndsWith($aliasRoot, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'The drive used by this Windows CMake cache currently belongs to another workspace.'
    }
  } elseif (($drive + '\') -in [IO.Directory]::GetLogicalDrives()) {
    throw 'The drive used by this Windows CMake cache is currently occupied.'
  } else {
    subst.exe $drive $aliasRoot
    if ($LASTEXITCODE) { throw 'Cannot restore the cached ASCII build drive for this workspace.' }
    $createdMapping = $true
  }
} elseif ($existingMapping) {
  $drive = $existingMapping.Substring(0, 2)
} else {
  $drive = @('R:', 'S:', 'T:', 'U:', 'V:', 'W:', 'X:') | Where-Object {
    ($_ + '\') -notin [IO.Directory]::GetLogicalDrives()
  } | Select-Object -First 1
  if (-not $drive) { throw 'A free temporary drive letter is needed for Windows native compilation.' }
  subst.exe $drive $aliasRoot
  if ($LASTEXITCODE) { throw 'Cannot map the ASCII build path.' }
  $createdMapping = $true
}
try {
  Set-Location ($drive + '\bandu-prototype')
  . ($drive + '\bandu-prototype\scripts\prepare-windows.ps1')
  # Stage the pinned SDK's native files explicitly. This also recovers partial
  # ephemeral output left by an interrupted/failed native build.
  $engineMode = if ($Task -eq 'integration') { $IntegrationMode } else { 'release' }
  $taskEngineDirectory = if ($engineMode -eq 'debug') { 'windows-x64' } else { "windows-x64-$engineMode" }
  $engineCache = Join-Path $flutterRoot 'bin\cache\artifacts\engine'
  $ephemeral = Join-Path (Get-Location) 'windows\flutter\ephemeral'
  New-Item -ItemType Directory -Force "$ephemeral\cpp_client_wrapper" | Out-Null
  Get-ChildItem (Join-Path $engineCache $taskEngineDirectory) -File | ForEach-Object {
    $destination = Join-Path $ephemeral $_.Name
    $existing = Get-Item -LiteralPath $destination -ErrorAction SilentlyContinue
    if (-not $existing -or $existing.Length -ne $_.Length -or $existing.LastWriteTimeUtc -ne $_.LastWriteTimeUtc) {
      Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
    }
  }
  Get-ChildItem (Join-Path $engineCache 'windows-x64\cpp_client_wrapper') |
    Copy-Item -Destination "$ephemeral\cpp_client_wrapper" -Recurse -Force
  Copy-Item -LiteralPath (Join-Path $engineCache 'windows-x64\icudtl.dat') -Destination $ephemeral -Force
  switch ($Task) {
    test { & $flutterCommand --no-version-check test --no-pub @TestTargets }
    check {
      & $dartCommand analyze --fatal-infos lib test integration_test tool
      if ($LASTEXITCODE) { throw 'Static analysis failed.' }
      & $flutterCommand --no-version-check test --no-pub
    }
    build { & $flutterCommand --no-version-check build windows --release --no-pub --target $BuildTarget }
    full-memory {
      & $flutterCommand --no-version-check build windows --release --no-pub -t lib/full_app_diagnostics_main.dart
      if ($LASTEXITCODE) { throw 'Full-app diagnostic build failed.' }
      & ($drive + '\bandu-prototype\scripts\benchmark-full-app.ps1') -LibraryPath $FixturePath -NoScreenshots:$NoScreenshots
    }
    comic-memory {
      & $flutterCommand --no-version-check build windows --release --no-pub -t lib/comic_diagnostics_main.dart
      if ($LASTEXITCODE) { throw 'Comic diagnostic build failed.' }
      & ($drive + '\bandu-prototype\scripts\benchmark-comics.ps1') -LibraryPath $FixturePath
    }
    pdf-memory {
      & $flutterCommand --no-version-check build windows --release --no-pub -t lib/pdf_diagnostics_main.dart
      if ($LASTEXITCODE) { throw 'PDF diagnostic build failed.' }
      & ($drive + '\bandu-prototype\scripts\benchmark-pdfs.ps1') -LibraryPath $FixturePath
    }
    run { & $flutterCommand --no-version-check run -d windows --release --no-pub }
    benchmark { & ($drive + '\bandu-prototype\scripts\benchmark-gui.ps1') -FixturePath $FixturePath }
    integration {
      $fixture = [IO.Path]::GetFullPath($FixturePath)
      $output = Join-Path $sourceRoot 'artifacts\integration'
      $largeFixture = $drive + '\bandu-prototype\samples\generated\novel-20m.txt'
      & $flutterCommand --no-version-check drive -d windows "--$IntegrationMode" --enable-software-rendering --no-enable-impeller --no-pub --driver test_driver/integration_driver.dart --target $IntegrationTarget "--dart-define=BANDU_FIXTURE=$fixture" "--dart-define=BANDU_TEST_OUTPUT=$output" "--dart-define=BANDU_LARGE_FIXTURE=$largeFixture" "--dart-define=BANDU_AI_CREDENTIAL_FILE=$env:BANDU_AI_CREDENTIAL_FILE"
    }
  }
  if ($LASTEXITCODE) { throw "Windows $Task failed with code $LASTEXITCODE" }
} finally {
  Set-Location $oldLocation
  # Only remove the temporary mapping created by this invocation.
  $mapping = subst.exe | Where-Object { $_.StartsWith($drive + '\:') }
  if ($createdMapping -and $mapping -and $mapping.EndsWith($aliasRoot, [StringComparison]::OrdinalIgnoreCase)) {
    subst.exe $drive /D
  }
}

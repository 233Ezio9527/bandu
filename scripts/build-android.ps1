param([ValidateSet('debug', 'release')][string]$Mode = 'debug')
. "$PSScriptRoot\env.ps1"
$taskSource = Get-Item -LiteralPath (Split-Path $PSScriptRoot)
$taskSourceRoot = [IO.Path]::GetFullPath($(if ($taskSource.LinkType -eq 'Junction') { $taskSource.Target } else { $taskSource.FullName }))
$taskAliasRoot = Join-Path (Split-Path $flutterRoot) 'workspaces-bandu-build-v058-source'
$taskAlias = Join-Path $taskAliasRoot 'bandu-prototype'
New-Item -ItemType Directory -Force $taskAliasRoot | Out-Null
if (-not (Test-Path -LiteralPath $taskAlias)) {
  New-Item -ItemType Junction -Path $taskAlias -Value $taskSourceRoot | Out-Null
} else {
  $taskExistingAlias = Get-Item -LiteralPath $taskAlias
  if ($taskExistingAlias.LinkType -ne 'Junction' -or
      [IO.Path]::GetFullPath($taskExistingAlias.Target) -ne $taskSourceRoot) {
    throw 'The Android build alias belongs to a different directory.'
  }
}
$taskPreviousLocation = Get-Location
New-Item -ItemType Directory -Force "$env:GRADLE_USER_HOME\init.d" | Out-Null
Copy-Item -LiteralPath "$PSScriptRoot\gradle-mirror.init.gradle" -Destination "$env:GRADLE_USER_HOME\init.d\bandu-mirror.gradle"
# Flutter's --no-pub also skips variant-specific plugin registrant generation.
# After debug/native tests that leaves integration_test in the Java registrant,
# although Gradle excludes dev plugins from Release. Let the pinned SDK generate
# the correct registrant for this mode; pub get keeps the committed lockfile.
try {
  # gen_snapshot on this SDK cannot open Unicode workspace paths on Windows.
  Set-Location -LiteralPath $taskAlias
  & $flutterCommand --no-version-check build apk "--$Mode" --target-platform android-arm64
  $taskAndroidExitCode = $LASTEXITCODE
  if ($taskAndroidExitCode -eq 0) {
    $taskApkPath = Join-Path $taskAlias "build/app/outputs/flutter-apk/app-$Mode.apk"
    $taskRequiredLibraries = @('libpdfium.so', 'libsqlite3.so', 'libflutter.so', 'libdartjni.so')
    if ($Mode -eq 'release') { $taskRequiredLibraries += 'libapp.so' }
    function Test-BanduNativeLibraries {
      $taskArchive = [IO.Compression.ZipFile]::OpenRead($taskApkPath)
      try {
        foreach ($taskLibrary in $taskRequiredLibraries) {
          if (-not $taskArchive.GetEntry("lib/arm64-v8a/$taskLibrary")) { return $false }
        }
        return $true
      } finally { $taskArchive.Dispose() }
    }
    if (-not (Test-BanduNativeLibraries)) {
      # A transition between canonical/alias paths can leave native build
      # outputs absent after stale-output cleanup. Re-run the official pipeline
      # once from the same path; never copy binaries into an APK manually.
      Write-Warning 'Required native libraries are missing; retrying the Flutter build once from the same ASCII path.'
      & $flutterCommand --no-version-check build apk "--$Mode" --target-platform android-arm64
      $taskAndroidExitCode = $LASTEXITCODE
      if ($taskAndroidExitCode -eq 0 -and -not (Test-BanduNativeLibraries)) {
        throw 'Android APK still lacks required native libraries; this package cannot be released.'
      }
    }
  }
} finally {
  Set-Location -LiteralPath $taskPreviousLocation.Path
}
exit $taskAndroidExitCode

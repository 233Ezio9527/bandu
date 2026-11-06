param([string]$OutputPrefix, [ValidateSet('debug', 'release')][string]$Mode = 'debug')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/env.ps1"
Set-Location (Split-Path $PSScriptRoot)
$taskVersionLine = Get-Content -LiteralPath pubspec.yaml | Where-Object { $_ -match '^version:' }
if ($taskVersionLine -notmatch '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$') { throw 'Cannot read APK version.' }
$taskVersion = $Matches[1]; $taskBuild = $Matches[2]
if (-not $OutputPrefix) { $OutputPrefix = 'apk-' + $taskVersion }
if ($OutputPrefix -notmatch '^[a-zA-Z0-9_.-]{1,40}$') { throw 'Invalid evidence prefix.' }
$taskApk = Join-Path (Split-Path $flutterRoot) "workspaces-bandu-build-v058-source/bandu-prototype/build/app/outputs/flutter-apk/app-$Mode.apk"
$taskTools = Join-Path $env:ANDROID_HOME 'build-tools/36.0.0'
& "$taskTools/aapt.exe" dump badging $taskApk > "artifacts/$OutputPrefix-badging.txt"
if ($LASTEXITCODE) { throw 'APK metadata inspection failed.' }
$taskMetadata = Get-Content -LiteralPath "artifacts/$OutputPrefix-badging.txt" -Raw
if ($taskMetadata -notmatch ("versionCode='" + $taskBuild + "' versionName='" + [regex]::Escape($taskVersion) + "'")) { throw 'APK version mismatch.' }
if ($taskMetadata -notmatch "sdkVersion:'29'" -or $taskMetadata -notmatch "targetSdkVersion:'36'" -or $taskMetadata -notmatch "native-code: 'arm64-v8a'") { throw 'Unexpected Android platform contract.' }
& "$taskTools/apksigner.bat" verify --verbose --print-certs $taskApk > "artifacts/$OutputPrefix-signature.txt"
if ($LASTEXITCODE) { throw 'APK signature verification failed.' }
$taskCertificate = Get-Content -LiteralPath "artifacts/$OutputPrefix-signature.txt" -Raw
if ($taskCertificate -notmatch 'c7d5fdef8a556175d0cfd8e12f2e570ca839be04082949842234650d96213b01') { throw 'APK certificate changed.' }
& "$taskTools/zipalign.exe" -c -P 16 4 $taskApk > "artifacts/$OutputPrefix-zipalign.txt"
if ($LASTEXITCODE) { throw 'APK ZIP page alignment failed.' }
& D:/anaconda/python.exe -X utf8 tool/inspect_apk.py $taskApk > "artifacts/$OutputPrefix-elf.json"
if ($LASTEXITCODE) { throw 'APK ELF inspection failed.' }
$taskInspection = Get-Content -LiteralPath "artifacts/$OutputPrefix-elf.json" -Raw | ConvertFrom-Json
if ($taskInspection.libraries.Count -ne 5 -or @($taskInspection.libraries | Where-Object { -not $_.supports16KiBElfAlignment }).Count) { throw 'APK ELF alignment failed.' }
if ($Mode -eq 'release' -and -not @($taskInspection.libraries | Where-Object { $_.path -eq 'lib/arm64-v8a/libapp.so' }).Count) { throw 'Release APK lacks compiled Dart AOT library.' }
if ($Mode -eq 'release' -and $taskMetadata -match 'application-debuggable') { throw 'Release APK is still debuggable.' }
Write-Output "APK $taskVersion/${taskBuild} ${Mode}: identity, certificate, platform and all five ELF alignments verified."

param([switch]$SkipWindowsBuild, [switch]$IncludeAndroid, [ValidateSet('debug', 'release')][string]$AndroidMode = 'debug')
. "$PSScriptRoot\env.ps1"
Set-Location (Split-Path $PSScriptRoot)
$versionLine = Get-Content -LiteralPath pubspec.yaml | Where-Object { $_ -match '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+' }
if (-not $versionLine -or $versionLine -notmatch '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+') { throw 'Cannot read prototype version.' }
$prototypeVersion = $Matches[1]
if (-not $SkipWindowsBuild) {
  & "$PSScriptRoot\windows-task.ps1" build
  if ($LASTEXITCODE) { exit $LASTEXITCODE }
}
$dist = Join-Path (Get-Location) 'dist'
New-Item -ItemType Directory -Force $dist | Out-Null
$release = Join-Path (Get-Location) 'build\windows\x64\runner\Release'
if ((Get-Item -LiteralPath (Join-Path $release 'bandu_reader.exe')).VersionInfo.ProductVersion -notlike "$prototypeVersion+*") {
  throw 'Windows executable version differs from pubspec. Build the current normal Release first.'
}
$windowsConfiguration = Get-Content -LiteralPath 'windows/flutter/ephemeral/generated_config.cmake' -Raw
$targetMatch = [regex]::Match($windowsConfiguration, '"FLUTTER_TARGET=([^"]+)"')
$normalizedTarget = if ($targetMatch.Success) { $targetMatch.Groups[1].Value.Replace('\','/') -replace '/+', '/' } else { '' }
if (-not $targetMatch.Success -or $normalizedTarget -notmatch '(^|/)lib/main[.]dart$') {
  throw 'Package requires a successful normal Windows Release build targeting lib/main.dart; diagnostic entries cannot be distributed.'
}
$bundle = Join-Path $dist "bandu-prototype-$prototypeVersion-windows-x64"
if (Get-Process bandu_reader -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq (Join-Path $bundle 'bandu_reader.exe') }) {
  throw 'The destination reader is running. Close that version before repackaging it.'
}
New-Item -ItemType Directory -Force $bundle | Out-Null
Get-ChildItem -LiteralPath $release | Copy-Item -Destination $bundle -Recurse -Force
# App-local VC runtime files let the prototype run without installing the
# development toolchain on the reading computer.
$crt = Get-ChildItem 'D:\codex-toolchains\vs-build-tools\VC\Redist\MSVC' -Directory |
  Sort-Object Name -Descending | ForEach-Object {
    Join-Path $_.FullName 'x64\Microsoft.VC143.CRT'
  } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $crt) { throw 'Cannot locate the redistributable VC runtime.' }
Get-ChildItem -LiteralPath $crt -Filter '*.dll' | Copy-Item -Destination $bundle -Force
Copy-Item -LiteralPath README.md -Destination $bundle
$alternateDisplayName = (-join @([char]0x4F34, [char]0x8BFB, [char]0x2D, [char]0x5907, [char]0x7528, [char]0x663E, [char]0x793A)) + '.cmd'
Copy-Item -LiteralPath scripts/bandu-alternate-display.cmd -Destination (Join-Path $bundle $alternateDisplayName)
$archive = Join-Path $dist "bandu-prototype-$prototypeVersion-windows-x64.zip"
Compress-Archive -LiteralPath $bundle -DestinationPath $archive -Force
$apk = Join-Path (Get-Location) "build\app\outputs\flutter-apk\app-$AndroidMode.apk"
if ($IncludeAndroid -and (Test-Path -LiteralPath $apk)) {
  $aapt = Join-Path $env:ANDROID_HOME 'build-tools\36.0.0\aapt.exe'
  # Android's native CLI cannot read the Chinese workspace path reliably.
  $buildAlias = Join-Path (Split-Path $flutterRoot) 'workspaces-bandu-build-v058-source\bandu-prototype'
  $link = Get-Item -LiteralPath $buildAlias
  if ($link.LinkType -ne 'Junction' -or [IO.Path]::GetFullPath($link.Target) -ne [IO.Path]::GetFullPath((Get-Location).Path)) {
    throw 'The APK inspection alias belongs to a different workspace.'
  }
  $apkInspectionPath = Join-Path $buildAlias "build\app\outputs\flutter-apk\app-$AndroidMode.apk"
  $badging = & $aapt dump badging $apkInspectionPath
  if (-not ($badging | Select-String -SimpleMatch "versionName='$prototypeVersion'")) {
    throw 'APK version differs from pubspec. Build the new Android APK first.'
  }
  Copy-Item -LiteralPath $apk -Destination (Join-Path $dist "bandu-prototype-$prototypeVersion-android-arm64-$AndroidMode.apk") -Force
}
$packageChecksums = @(Get-ChildItem -LiteralPath $dist -File | Where-Object Extension -in @('.zip', '.apk') | ForEach-Object {
  $packageFile = $_
  $packageHasher = [System.Security.Cryptography.SHA256]::Create()
  $packageStream = $null
  try {
    $packageStream = [System.IO.File]::OpenRead($packageFile.FullName)
    $packageHash = [System.BitConverter]::ToString($packageHasher.ComputeHash($packageStream)).Replace('-', '')
    [pscustomobject]@{
      Algorithm = 'SHA256'
      Hash = $packageHash
      Path = $packageFile.FullName
    }
  } finally {
    if ($null -ne $packageStream) { $packageStream.Dispose() }
    $packageHasher.Dispose()
  }
})
$packageChecksums | ConvertTo-Json |
  Set-Content -LiteralPath (Join-Path $dist 'checksums.json') -Encoding utf8
Write-Output $dist
